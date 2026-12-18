"""Ubuntu 24.04 web stack. The SSH runner supplies the existing Hosting module as hosting."""
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import shutil
import stat
import subprocess
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile

OS_RELEASE = Path("/etc/os-release")
LSWS = Path("/usr/local/lsws")
APACHE = Path("/etc/apache2/sites-enabled")
PHP = Path("/etc/php")
ENGINES = {"nginx": "Nginx", "apache2": "Apache", "openlitespeed": "OpenLiteSpeed"}
RUNTIMES = {"python3": "Python 3", "python3-venv": "Python venv", "nodejs": "Node.js",
            "npm": "npm", "perl": "Perl", "docker.io": "Docker Engine", "docker-compose-v2": "Docker Compose"}
VERSIONS = ("8.2", "8.3", "8.4", "8.5")
MODULES = ("mysql", "pgsql", "sqlite3", "bcmath", "curl", "gd", "intl", "mbstring", "xml", "zip",
           "soap", "imagick", "redis", "opcache", "ldap", "gmp")
CMS_MODULES = ("mysql", "curl", "gd", "intl", "mbstring", "xml", "zip")
BASE_ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C.UTF-8", "DEBIAN_FRONTEND": "noninteractive"}
APT = ["apt-get", "-o", "DPkg::Lock::Timeout=30", "-o", "Dpkg::Use-Pty=0"]


def _require(ok, message):
    if not ok:
        raise ValueError(message)


def _run(args, timeout=20, *, check=True, capture=True):
    # Never return raw logs to the Mac.
    try:
        result = subprocess.run(args, stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, text=True,
                                errors="replace", env=BASE_ENV, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError("Не удалось выполнить системную команду. Проверьте службы и обновите список.")
    _require(not check or result.returncode == 0, "Команда завершилась с ошибкой. Проверьте системный журнал.")
    return result.stdout


def _item(title, subtitle):
    return dict(title=title, subtitle=subtitle)


def _field(key, title, options=None, kind="text"):
    if options:
        return dict(key=key, title=title, kind="choice", options=options, value=options[0])
    return dict(key=key, title=title, kind=kind)


def _action(name, title, hint, *fields):
    return dict(id=name, title=title, hint=hint, fields=list(fields))


def _supported():
    try:
        values = dict(l.split("=", 1) for l in OS_RELEASE.read_text().splitlines() if "=" in l)
        return values["ID"].strip('"') == "ubuntu" and values["VERSION_ID"].strip('"') == "24.04"
    except (KeyError, OSError):
        return False


def _installed():
    records = _run(["dpkg-query", "-W", "-f=${Package}\\t${db:Status-Status}\\t${Version}\\n"])
    installed = {}
    for line in records.splitlines():
        cols = line.split("\t")
        if len(cols) == 3 and cols[1] == "installed":
            installed[cols[0]] = cols[2]
    return installed


def _packages():
    # Query exact names without apt-cache policy's slow regexp fallback for unknown PHP versions.
    # --simulate rechecks availability and pinning before any installation.
    names = _run(["apt-cache", "-o", "Dir::Cache::pkgcache=", "-o", "Dir::Cache::srcpkgcache=",
                  "pkgnames"], timeout=45, check=False)
    return _installed(), set(names.splitlines())


def _listening():
    ports = set()
    for file in (Path("/proc/net/tcp"), Path("/proc/net/tcp6")):
        if file.is_file():
            for l in file.read_text().splitlines()[1:]:
                cols = l.split()
                if cols[3] == "0A":
                    ports.add(int(cols[1].split(":")[-1], 16))
    return ports


def _engine_guard(installed):
    if any(k in installed for k in ENGINES) or LSWS.exists():
        return "На узле уже есть веб-сервер. Автоматическая замена отключена."
    if _listening().intersection({80, 443, 7080, 8088}):
        return "Порт веб-сервера занят. Сначала проверьте действующие службы."
    if any(next(folder.glob(mask), None) for folder, mask, _ in hosting.site_files()):
        return "Обнаружены конфигурации сайтов. Автоматическая установка веб-сервера отключена."
    return ""


def _plans(installed, candidates):
    choices = {}
    if not _engine_guard(installed):
        for key in ENGINES:
            choices[key] = [key]
    for key in RUNTIMES:
        if key.startswith("docker") and any(p in installed for p in ("docker-ce", "docker-ce-cli", "containerd.io")):
            continue
        choices[key] = [key]
    for version in VERSIONS:
        prefix = "php" + version + "-"
        choices[prefix + "fpm"] = [prefix + "fpm", prefix + "cli"]
        if prefix + "fpm" in installed:
            for mod in MODULES:
                choices[prefix + mod] = [prefix + mod]
            if version in ("8.3", "8.4"):
                choices["CMS PHP " + version] = [prefix + k for k in ("cli", *CMS_MODULES)]
    return {label: [p for p in pkgs if p not in installed] for label, pkgs in choices.items()
            if set(pkgs) - installed.keys() and all(p in installed or p in candidates for p in pkgs)}


def _install(label):
    installed, candidates = _packages()
    packages = _plans(installed, candidates).get(label)
    _require(packages, "Пакет недоступен, уже установлен или конфликтует с окружением.")
    args = [*APT, "--no-install-recommends", "--no-remove", "--no-upgrade", "install", *packages]
    simulation = _run([*args, "--simulate"], 80)
    additions = set(re.findall(r"(?m)^Inst ([a-z0-9+.-]+)", simulation))
    _require(set(packages) <= additions and not additions & installed.keys()
             and not re.search(r"(?m)^(Remv|Purg) ", simulation),
             "APT не подтвердил безопасный состав установки.")
    _require(not (set(ENGINES) - {label}) & additions
             and not any(pkg.startswith("libapache2-mod-php") for pkg in additions),
             "Зависимости пакета меняют действующий веб-сервер.")
    _run([*args, "-y"], 900)
    current = _installed()
    _require(all(p in current for p in packages), "Проверьте состояние пакетов после установки.")
    return "Установлены " + ", ".join(packages) + ". Проверьте состояние служб."


def _containers():
    if not Path("/var/run/docker.sock").is_socket() or not shutil.which("docker"):
        return {}
    lines = _run(["docker", "--host=unix:///var/run/docker.sock", "ps", "-a", "--no-trunc",
                  "--format", "{{.ID}}\t{{.Names}}\t{{.State}}"], check=False)
    result = {}
    for row in lines.splitlines()[:200]:
        parts = row.split("\t")
        if (len(parts) == 3 and re.fullmatch("[a-f0-9]{64}", parts[0])
                and re.fullmatch("[a-zA-Z0-9_.-]+", parts[1]) and parts[2] in ("running", "exited", "created")):
            result[parts[1] + " · " + parts[0]] = parts[2]
    return result


def _container(action, key):
    allowed = {"start": ("exited", "created"), "stop": ("running",), "restart": ("running",)}
    _require(action in allowed and _containers().get(key) in allowed[action],
             "Контейнер изменился или действие недоступно. Обновите список.")
    _run(["docker", "--host=unix:///var/run/docker.sock", action, key.split(" · ")[1]], 90)
    target = "exited" if action == "stop" else "running"
    _require(_containers().get(key) == target, "Проверьте состояние и журнал контейнера.")
    return "Контейнер остановлен." if action == "stop" else "Контейнер запущен."


def _extensions(version, sapi):
    folder = PHP / version / sapi / "conf.d"
    return sorted({m[1] for path in folder.glob("*.ini")
                   if path.is_file() and (m := re.fullmatch(r"\d+-([a-zA-Z0-9_]+)\.ini", path.name))})


def _validate_name(name):
    _require(hosting.DOMAIN.fullmatch(name) and len(name) <= 220 and not name.startswith("www."),
             "Введите основной домен без www, протокола или порта. Для IDN используйте Punycode.")


def _check_domain(name, www):
    _validate_name(name)
    occupied = set()
    for row in hosting.virtual_hosts():
        occupied.update([row["name"], *row["aliases"]])
    for target in [name, *hosting.site_aliases(name, www)]:
        _require(target not in occupied and not any(n.startswith("*.") and target.endswith(n[1:])
                                                    for n in occupied), "Домен уже используется.")


def _apache_host(name, www, root):
    alias = f"    ServerAlias www.{name}\n" if www else ""
    return f"""<VirtualHost *:80>
    ServerName {name}
{alias}    DocumentRoot "{root}"
    <Directory "{root}">
        Options -Indexes -ExecCGI -FollowSymLinks -SymLinksIfOwnerMatch
        AllowOverride None
        Require all granted
        <FilesMatch "(?i)(^\\.|\\.php|\\.phtml|\\.phar|\\.(sql|bak|ini|log|key|pem)$)">
            Require all denied
        </FilesMatch>
    </Directory>
    <LocationMatch "(^|/)\\.">
        Require all denied
    </LocationMatch>
</VirtualHost>
""".encode()


def _ols_main(config, name, www):
    # Own just one listener block. Never replace an existing listener or a custom mapping.
    tag = "# ServerBoshqaruvi HTTP\n"
    before, separator, text = config.partition(tag)
    _require(separator or 80 not in _listening(), "Порт 80 уже занят другой службой.")
    _require(not re.search(r"(?im)^\s*address\s+\S*:80\s*$", before)
             and not re.search(r"(?im)^\s*include\s+", before),
             "В OpenLiteSpeed есть другой слушатель HTTP или внешние включения.")
    _require(not re.search(r"(?i)(?<![\w.-])(?:www\.)?" + re.escape(name) + r"(?![\w.-])", config),
             "Домен уже есть в настройках OpenLiteSpeed.")
    mapping = f"    map sb-{name} {name}" + (f",www.{name}" if www else "") + "\n"
    prefix = "listener ServerBoshqaruvi {\n    address *:80\n    secure 0\n"
    if separator:
        _require(text.startswith(prefix) and text.endswith("}\n")
                 and all(re.fullmatch(r"    map sb-[a-z0-9.-]+ [a-z0-9.,-]+", l)
                         for l in text[len(prefix):-2].splitlines()),
                 "Блок слушателя OpenLiteSpeed изменился. Проверьте настройки.")
        mapping = text[len(prefix):-2] + mapping
    descriptor = (f"virtualHost sb-{name} {{\n    vhRoot {hosting.document_root(name).parent}/\n"
                  f"    allowSymbolLink 0\n    enableScript 0\n    restrained 1\n"
                  f"    configFile conf/vhosts/sb-{name}/vhconf.conf\n}}\n")
    return before.rstrip() + "\n\n" + descriptor + tag + prefix + mapping + "}\n"


def _test_server(engine):
    if engine == "apache2":
        _run(["apache2ctl", "configtest"])
    else:
        test = subprocess.run([str(LSWS / "bin/openlitespeed"), "-t"], env=BASE_ENV,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=30)
        # 1.9.6 returns 1 even for its stock, root-owned Example directory. Allow only that
        # specific UID/GID fallback and the same warning for our script-disabled static sites.
        lines = (test.stdout + "\n" + test.stderr).strip().splitlines()
        fallback = re.compile(
            r"[\d:. -]+ \[WARN\] \[\d+\] \[config:server:vhosts:vhost:(?:Example|sb-[a-z0-9.-]+)\] "
            r"[UG]id of (?:/usr/local/lsws/Example/html|/var/www/sb-[a-z0-9.-]+/public)/ is \d+, "
            r"smaller than minimum requirement \d+, use server [ug]id!")
        _require(test.returncode == 0 or (test.returncode == 1 and lines and all(fallback.fullmatch(l) for l in lines)),
                 "Проверка настроек OpenLiteSpeed завершилась с ошибкой. Проверьте журнал сервера.")


def _reload(engine):
    _test_server(engine)
    if engine == "apache2":
        hosting.control("apache2", "reload")
    else:
        # OpenLiteSpeed workers can inherit the control script's stdout and keep a pipe open.
        _run([str(LSWS / "bin/lswsctrl"), "restart"], 90, capture=False)


def _write_ols(path, data):
    old = path.stat()
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        tmp = Path(stream.name)
        try:
            stream.write(data)
            stream.flush()
            os.fchown(stream.fileno(), old.st_uid, old.st_gid)
            os.fchmod(stream.fileno(), old.st_mode & 0o777)
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def _verify_static(name, welcome):
    # A restart can finish before the new worker accepts requests. Check loopback, never public DNS.
    for _ in range(20):
        connection = http.client.HTTPConnection("127.0.0.1", 80, timeout=1)
        try:
            connection.request("GET", "/", headers={"Host": name})
            response = connection.getresponse()
            if response.status == 200 and response.read(len(welcome) + 1) == welcome:
                return
        except (OSError, http.client.HTTPException):
            pass
        finally:
            connection.close()
        time.sleep(0.25)
    raise ValueError("Веб-сервер не подтвердил стартовую страницу домена.")


def _new_domain(engine, name, www):
    _check_domain(name, www)
    installed = _installed()
    _require(engine in ENGINES and engine in installed and sum(p in installed for p in ENGINES) == 1,
             "Нужен один поддерживаемый веб-сервер.")
    if engine == "nginx":
        return hosting.configure_site(dict(action="createSite", name=name, www=www))["message"]
    root = hosting.document_root(name)
    _require(not os.path.lexists(root.parent) and hosting.WEB.resolve() == hosting.WEB,
             "Каталог домена занят или заменён ссылкой.")
    main = LSWS / "conf/httpd_config.conf"
    if engine == "apache2":
        config = APACHE / ("sb-" + name + ".conf")
        body = _apache_host(name, www, root)
        existing = _run(["apache2ctl", "-S"])
        _require(name not in existing and not re.search(r"(?im)\balias\s+\*\.", existing),
                 "Обнаружены пересекающиеся имена Apache.")
    else:
        _require(main.resolve() == main and main.is_file() and main.stat().st_size < 2_000_000,
                 "Конфигурация OpenLiteSpeed недоступна.")
        original = main.read_bytes()
        revised = _ols_main(original.decode(), name, www).encode()
        config = LSWS / "conf/vhosts" / ("sb-" + name) / "vhconf.conf"
        body = f"docRoot {root}/\n".encode() + rb"""index {
    useServer 0
    indexFiles index.html
    autoIndex 0
}
rewrite {
    enable 1
    autoLoadHtaccess 0
    rules <<<END_rules
RewriteRule (^|/)\. - [F,L]
RewriteRule \.(php[0-9]*|phtml|phar|sql|bak|ini|log|key|pem)$ - [F,L,NC]
END_rules
}
"""
        _require(not os.path.lexists(config.parent), "Каталог OpenLiteSpeed уже существует.")
    _require(config.resolve() == config and not os.path.lexists(config), "Конфигурация домена уже существует.")
    _test_server(engine)
    hosting.WEB.mkdir(mode=0o755, exist_ok=True)
    root.parent.mkdir(mode=0o755)
    index = root / "index.html"
    welcome = f"<!doctype html><meta charset=utf-8><title>{name}</title><h1>{name}</h1>\n".encode()
    try:
        root.mkdir(mode=0o755)
        with index.open("xb") as page:
            page.write(welcome)
        if engine == "openlitespeed":
            config.parent.mkdir(mode=0o755)
        with config.open("xb") as f:
            f.write(body)
        if engine == "openlitespeed":
            _require(main.read_bytes() == original, "Конфигурация OpenLiteSpeed изменилась.")
            _write_ols(main, revised)
        _reload(engine)
        if engine == "apache2":
            _require(name in _run(["apache2ctl", "-S"]), "Apache не подключил конфигурацию сайта.")
        for host in [name, *hosting.site_aliases(name, www)]:
            _verify_static(host, welcome)
    except Exception:
        if engine == "openlitespeed" and main.read_bytes() == revised:
            _write_ols(main, original)
        if config.is_file() and not config.is_symlink() and config.read_bytes() == body:
            config.unlink()
        if index.is_file() and not index.is_symlink() and index.read_bytes() == welcome:
            index.unlink()
        for folder in ([config.parent] if engine == "openlitespeed" else []) + [root, root.parent]:
            if folder.is_dir() and not folder.is_symlink() and not any(folder.iterdir()):
                folder.rmdir()
        _reload(engine)
        raise
    return f"Создан статический сайт {name} · {ENGINES[engine]} · каталог {root}."


# Pinned official full releases. Never accept a URL, filename or checksum from the form.
RELEASES = {
    "WordPress": ("https://downloads.wordpress.org/release/wordpress-7.2.zip",
                  "1c2cc8b25bf47aedc0bf5efcdd3188280cadab326ef40f2f90f84940517889a7", "wordpress/"),
    "Drupal": ("https://ftp.drupal.org/files/projects/drupal-11.5.1.zip",
               "b5fd91403436e377d96fd0969b32931cd921815bbc1abc56585dbf87271e9419", "drupal-11.5.1/"),
    "Joomla": ("https://github.com/joomla/joomla-cms/releases/download/6.2.2/Joomla_6.2.2-Stable-Full_Package.zip",
               "1866010a481cd5c089ab14c839849dcc345427343f0b372ad402a92a23ef6263", ""),
}
MAX_DOWNLOAD = 64 * 1024 * 1024


class _OfficialReleases(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        url = urllib.parse.urlsplit(newurl)
        _require(url.scheme == "https" and url.netloc in (
            "downloads.wordpress.org", "wordpress.org", "ftp.drupal.org", "ftp-origin.drupal.org",
            "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"),
            "Источник перенаправил запрос на неподтверждённый адрес.")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _download(cms):
    try:
        with urllib.request.build_opener(_OfficialReleases()).open(RELEASES[cms][0], timeout=80) as response:
            return response.read(MAX_DOWNLOAD + 1)
    except OSError:
        raise ValueError("Не удалось скачать официальный дистрибутив по HTTPS. Проверьте доступ к источнику.")


def _extract(cms, directory):
    content = _download(cms)
    _, digest, prefix = RELEASES[cms]
    _require(len(content) <= MAX_DOWNLOAD and hashlib.sha256(content).hexdigest() == digest,
             "Контрольная сумма SHA-256 не совпадает с проверенной версией CMS.")
    with zipfile.ZipFile(io.BytesIO(content)) as bundle:
        files = bundle.infolist()
        _require(len(files) <= 40000 and sum(i.file_size for i in files) <= 350 * 1024 * 1024,
                 "Архив превышает допустимый размер.")
        for entry in files:
            name = entry.filename[len(prefix):]
            mode = stat.S_IFMT(entry.external_attr >> 16)
            _require(entry.filename.startswith(prefix) and "\\" not in name
                     and not name.startswith("/") and ".." not in name.split("/")
                     and mode in (0, stat.S_IFREG, stat.S_IFDIR), "В архиве недопустимый путь или ссылка.")
            path = directory / name
            if entry.is_dir():
                path.mkdir(parents=True, exist_ok=True)
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                with bundle.open(entry) as src, path.open("xb") as dest:
                    shutil.copyfileobj(src, dest)
    _require((directory / "index.php").is_file(), "Не найден входной файл CMS.")


# Secrets are read from stdin, never from /proc/<pid>/cmdline, the environment or a public installer.
PHP_INIT = r"""
$p = json_decode(stream_get_contents(STDIN), true, 16, JSON_THROW_ON_ERROR);
$_SERVER['HTTP_HOST'] = $_SERVER['SERVER_NAME'] = $p['host'];
$_SERVER['SERVER_PORT'] = $p['https'] ? '443' : '80';
if ($p['https']) $_SERVER['HTTPS'] = 'on';
$_SERVER['REQUEST_URI'] = '/';
$_SERVER['SCRIPT_NAME'] = '/index.php';
$_SERVER['DOCUMENT_ROOT'] = getcwd();
$_SERVER['REMOTE_ADDR'] = '127.0.0.1';
// Some Ubuntu installations restrict traversal of the MySQL socket directory.
// Check the generated local account as the same unprivileged FPM user.
foreach (['localhost', '127.0.0.1'] as $candidate) {
    try {
        $probe = new PDO("mysql:host=".$candidate.";dbname=".$p['db'], $p['db'], $p['dbpass']);
        $probe = null;
        $p['dbhost'] = $candidate;
        break;
    } catch (PDOException $e) {}
}
if (!isset($p['dbhost'])) exit(78);
"""
INSTALLERS = {
    "WordPress": r"""
$config = "<?php\n";
$settings = ['DB_NAME'=>$p['db'], 'DB_USER'=>$p['db'], 'DB_PASSWORD'=>$p['dbpass'],
             'DB_HOST'=>$p['dbhost'], 'DB_CHARSET'=>'utf8mb4', 'DB_COLLATE'=>'', 'DISALLOW_FILE_EDIT'=>true];
foreach (['AUTH','SECURE_AUTH','LOGGED_IN','NONCE'] as $name) {
    $settings[$name.'_KEY'] = bin2hex(random_bytes(32));
    $settings[$name.'_SALT'] = bin2hex(random_bytes(32));
}
foreach ($settings as $key=>$value) $config .= "define('$key', ".var_export($value, true).");\n";
$config .= "define('WP_HOME', (!empty(\$_SERVER['HTTPS']) ? 'https://' : 'http://').".var_export($p['host'], true).");\n";
$config .= "define('WP_SITEURL', WP_HOME);\n";
$config .= "\$table_prefix='wp_';\nif (!defined('ABSPATH')) define('ABSPATH', __DIR__.'/');\nrequire ABSPATH.'wp-settings.php';\n";
if (!file_put_contents('wp-config.php', $config)) exit(1);
define('WP_INSTALLING', true);
require 'wp-load.php';
require_once 'wp-admin/includes/upgrade.php';
add_filter('pre_wp_mail','__return_true');
$r = wp_install($p['host'], $p['admin'], $p['email'], true, '', $p['password']);
if (empty($r['user_id'])) exit(1);
""",
    "Drupal": r"""
$loader = require 'autoload.php';
if (!copy('sites/default/default.settings.php','sites/default/settings.php')) exit(1);
require_once 'core/includes/install.core.inc';
$driver = 'Drupal\\mysql\\Driver\\Database\\mysql';
install_drupal($loader, [
    'interactive'=>false, 'site_path'=>'sites/default',
    'parameters'=>['profile'=>'standard','langcode'=>'en'],
    'forms'=>[
        'install_settings_form'=>['driver'=>$driver, $driver=>[
            'database'=>$p['db'], 'username'=>$p['db'], 'password'=>$p['dbpass'],
            'host'=>$p['dbhost'], 'port'=>'3306', 'prefix'=>'',
        ]],
        'install_configure_form'=>[
            'site_name'=>$p['host'], 'site_mail'=>$p['email'],
            'account'=>['name'=>$p['admin'], 'mail'=>$p['email'],
                         'pass'=>['pass1'=>$p['password'], 'pass2'=>$p['password']]],
            'enable_update_status_module'=>true, 'enable_update_status_emails'=>null,
        ],
    ],
]);
// Use Drupal's core default until the owner publishes a public page.
\Drupal::configFactory()->getEditable('system.site')->set('page.front', '/user/login')->save();
""",
    "Joomla": r"""
$_SERVER['argv'] = $argv = ['installation/joomla.php','install','--no-interaction',
    '--site-name='.$p['host'], '--admin-user='.$p['admin'], '--admin-username='.$p['admin'],
    '--admin-password='.$p['password'], '--admin-email='.$p['email'], '--db-type=mysqli',
    '--db-host='.$p['dbhost'], '--db-user='.$p['db'], '--db-pass='.$p['dbpass'], '--db-name='.$p['db'],
    '--db-prefix=sb_', '--db-encryption=0'];
$_SERVER['argc'] = $argc = count($argv);
require 'installation/joomla.php';
""",
}


def _initialize(cms, version, stage, user, params):
    # The archive has been authenticated and extracted without symlinks.
    for directory, _, files in os.walk(stage):
        for file in files:
            os.chown(Path(directory) / file, user.pw_uid, user.pw_gid)
        os.chown(directory, user.pw_uid, user.pw_gid)
    command = ["/usr/bin/php" + version, "-d", "memory_limit=512M", "-d", "sendmail_path=/bin/false",
               "-d", "display_errors=0", "-d", "log_errors=0", "-r", PHP_INIT + INSTALLERS[cms]]
    stage.parent.chmod(0o710)
    try:
        result = subprocess.run(command, input=json.dumps(params).encode(), cwd=stage, env=BASE_ENV,
                                user=user.pw_uid, group=user.pw_gid, extra_groups=[], umask=0o022,
                                timeout=320, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    finally:
        stage.parent.chmod(0o700)
    _require(result.returncode != 78, "Пользователь PHP не смог подключиться к локальному MySQL.")
    _require(result.returncode == 0, f"Установщик {cms} завершился с ошибкой. Проверьте PHP и MySQL.")
    filename, table, key = {
        "WordPress": ("wp-config.php", "wp_users", "user_login"),
        "Drupal": ("sites/default/settings.php", "users_field_data", "name"),
        "Joomla": ("configuration.php", "sb_users", "username"),
    }[cms]
    db = hosting.identifier(params["db"])
    _require(hosting.sql(f"SELECT COUNT(*) FROM {db}.{table} WHERE {key}='{params['admin']}'") == ["1"],
             "Установщик не подтвердил создание администратора.")
    cfg = stage / filename
    _require(cfg.resolve() == cfg and cfg.is_file() and cfg.stat().st_nlink == 1
             and 0 < cfg.stat().st_size <= 1024 * 1024, "Не найден штатный файл настроек CMS.")
    if cms == "Joomla":
        if (stage / "installation").exists():
            shutil.rmtree(stage / "installation")
        cfg.write_bytes(cfg.read_bytes().replace(os.fsencode(stage), os.fsencode(hosting.document_root(params["host"]))))
    cfg.chmod(0o640)


def _owned_directory(root):
    return root.resolve() == root and root.is_dir() and root.stat().st_uid == 0 and not root.stat().st_mode & 0o022


def _pristine(root, name):
    if not _owned_directory(root):
        return False
    files = root.iterdir()
    first = next(files, None)
    if first is None:
        return True
    welcome = f"<!doctype html><meta charset=utf-8><title>{name}</title><h1>{name}</h1>\n".encode()
    return (first.name == "index.html" and next(files, None) is None and not first.is_symlink()
            and first.is_file() and first.stat().st_nlink == 1 and first.stat().st_size == len(welcome)
            and first.read_bytes() == welcome)


def _eligible(site, hosts, modes):
    mode, name = site["mode"], site["name"]
    if not (site["managed"] and site["active"] and not site.get("cms")
            and mode in ("8.3", "8.4") and mode in modes):
        return False
    root = hosting.document_root(name)
    if any(other["path"] and (Path(other["path"]).resolve() == root
           or Path(other["path"]).resolve() in root.parents or root in Path(other["path"]).resolve().parents)
           for other in hosts if not (other["managed"] and other["name"] == name)):
        return False
    if not _pristine(root, name) or not _owned_directory(root.parent):
        return False
    needed = {"mysqli", "pdo_mysql", "dom", "gd", "intl", "mbstring", "curl", "xml", "zip"}
    return (Path("/usr/bin/php" + mode).is_file()
            and all(needed <= set(_extensions(mode, sapi)) for sapi in ("cli", "fpm")))


def _cms_site(name):
    _validate_name(name)
    hosting.check_web_stack()
    site = hosting.managed_site(name)
    skipped = []
    _require(_eligible(site, hosting.virtual_hosts(skipped=skipped), hosting.php_modes()) and not skipped,
             "Нужен отдельный пустой сайт Nginx с PHP-FPM 8.3 или 8.4 и расширениями CMS.")
    hosting.check_site_names(site, hosting.nginx_dump())
    if site["certificate"]:
        hosting.check_dates(hosting.lineage_certificate(site["certificate"]))
        hosting.check_certificate_names(site, site["certificate"])
    return site


def _publish(site, stage):
    # Publish only after the CMS reports a working administrator. Preserve late-arriving files.
    root = hosting.document_root(site["name"])
    # Keep the old directory outside automatic cleanup in case another process replaces the root.
    prior = root.parent / (".sb-prior-" + secrets.token_hex(12))
    _require(_cms_site(site["name"]) == site, "Во время установки настройки сайта изменились.")
    hosting.apply_site(dict(site, cms=stage.name))
    try:
        _require(not os.path.lexists(prior), "Не удалось сохранить стартовую страницу.")
        root.rename(prior)
        try:
            _require(_pristine(prior, site["name"]), "В каталоге появились данные. Публикация отменена.")
            stage.rename(root)
        except Exception:
            _require(not os.path.lexists(root), f"Каталог занят другим процессом. Прежние файлы сохранены в {prior}.")
            prior.rename(root)
            raise
    except Exception:
        hosting.apply_site(site)
        raise
    # The site is live. Never turn an old-directory cleanup problem into a database rollback.
    try:
        if _pristine(prior, site["name"]):
            (prior / "index.html").unlink(missing_ok=True)
            prior.rmdir()
    except OSError:
        pass


def _cms(values):
    cms, admin = values["cms"], values["admin"]
    email, password = values["email"], values["password"]
    _require(cms in RELEASES and re.fullmatch("[A-Za-z][A-Za-z0-9_]{3,29}", admin),
             "Логин должен начинаться с буквы и содержать 4–30 латинских букв, цифр или _.")
    _require(len(email) <= 190 and re.fullmatch(r"[a-zA-Z0-9_.+-]{1,64}@[a-zA-Z0-9.-]+\.[A-Za-z]{2,63}", email),
             "Проверьте адрес почты администратора.")
    _require(14 <= len(password) <= 64 and all(33 <= ord(c) <= 126 for c in password),
             "Нужен пароль длиной 14–64 символа ASCII без пробелов.")
    site = _cms_site(values["name"])
    name = site["name"]
    root = hosting.document_root(name)
    user = pwd.getpwnam("www-data")
    _require(user.pw_uid > 0 and user.pw_gid > 0, "Не найден непривилегированный пользователь веб-сервера.")
    _require(shutil.disk_usage(root).free >= 650 * 1024 * 1024, "Освободите не менее 650 МБ для установки.")
    db = "sb" + secrets.token_hex(8)
    params = dict(host=name, https=bool(site["certificate"]), admin=admin, email=email, password=password,
                  db=db, dbpass=secrets.token_hex(23) + "Mm6!")
    with tempfile.TemporaryDirectory(dir=root.parent, prefix=".sb-install-") as temporary:
        private = Path(temporary)
        os.chown(private, 0, user.pw_gid)
        stage = private / cms
        stage.mkdir()
        _extract(cms, stage)
        hosting.create_database(db)
        granted = False
        try:
            hosting.grant_access(dict(name=db, user=db, password=params["dbpass"]))
            granted = True
            _initialize(cms, site["mode"], stage, user, params)
            _publish(site, stage)
        except Exception:
            cleanup = []
            if granted:
                cleanup.append(f"DROP USER '{db}'@'localhost'")
            cleanup.append("DROP DATABASE " + hosting.identifier(db))
            failed = False
            for statement in cleanup:
                try:
                    hosting.sql(statement)
                except hosting.Problem:
                    failed = True
            if failed:
                raise ValueError(f"Установка прервана. Проверьте оставшиеся ресурсы MySQL с именем {db}.")
            raise
    login = {"WordPress": "/wp-admin/", "Drupal": "/user/login", "Joomla": "/administrator/"}[cms]
    return f"Установлена {cms} · {name}{login} · база {db}."


def _cms_actions(engines, hosts, modes):
    if engines != ["nginx"] or not shutil.which("mysql"):
        return []
    eligible = [site["name"] for site in hosts if _eligible(site, hosts, modes)]
    if eligible:
        return [_action("cms", "Установить CMS",
                        "Установщик создаст отдельную базу и локального пользователя MySQL. "
                        "Загрузит официальный архив по HTTPS, проверит SHA-256 и заменит только стартовую страницу. "
                        "Для входа в админку подключите SSL.",
                        _field("name", "Сайт Nginx", eligible), _field("cms", "Система", list(RELEASES)),
                        _field("admin", "Логин администратора"), _field("email", "Электронная почта"),
                        _field("password", "Пароль · 14–64 символа ASCII без пробелов", kind="secret"))]
    return []


def _stack_supported():
    return _supported() and all(shutil.which(c) for c in ("apt-get", "dpkg-query", "apt-cache"))


def cms_inventory():
    # Cards need installed packages and site eligibility, never the APT catalogue or Docker.
    if not _stack_supported():
        return dict(items=[], actions=[])
    installed = _installed()
    engines = [engine for engine in ENGINES if engine in installed]
    skipped = []
    hosts = hosting.virtual_hosts(skipped=skipped)
    actions = [] if skipped else _cms_actions(engines, hosts, hosting.php_modes())
    return dict(items=[], actions=actions)


def inventory():
    if not _stack_supported():
        return dict(items=[], actions=[], warning="Управление веб-стеком рассчитано на Ubuntu 24.04 LTS с APT.")
    installed, candidates = _packages()
    plans = _plans(installed, candidates)
    items, actions = [], []
    engines = [engine for engine in ENGINES if engine in installed]
    for key, label in {**ENGINES, **RUNTIMES, "docker-ce": "Docker CE"}.items():
        if key in installed:
            items.append(_item(label, installed[key]))
    modes = hosting.php_modes()
    for version in VERSIONS:
        if "php" + version + "-fpm" in installed:
            state = "Сокет доступен" if version in modes else "Сокет недоступен"
            extensions = _extensions(version, "fpm")
            items.append(_item(f"PHP-FPM {version}", state + " · " + (", ".join(extensions) or "Нет расширений")))
    if not engines:
        reason = _engine_guard(installed)
        if reason:
            items.append(_item("Веб-серверы", reason))
        elif "openlitespeed" not in candidates:
            items.append(_item("OpenLiteSpeed", "Пакет отсутствует в подключённых источниках APT."))
    elif len(engines) == 1:
        engine = engines[0]
        actions.append(_action("domain", "Добавить домен",
                               f"{ENGINES[engine]} создаст статический сайт на порту 80 и перечитает настройки. "
                               "Записи DNS не меняются.",
                               _field("engine", "Пакет веб-сервера", engines), _field("name", "Домен без www"),
                               _field("www", "Добавить адрес www", ["Нет", "Да"])))
    hosts = hosting.virtual_hosts()
    if engines == ["nginx"]:
        for site in hosts:
            if site.get("cms"):
                items.append(_item(site["name"], site["cms"] + " · PHP " + site["mode"]))
    elif engines == ["openlitespeed"]:
        for path in sorted((LSWS / "conf/vhosts").glob("sb-*/vhconf.conf")):
            domain = path.parent.name[3:]
            if hosting.DOMAIN.fullmatch(domain):
                items.append(_item(domain, f"OpenLiteSpeed · {hosting.document_root(domain)}"))
    installers = _cms_actions(engines, hosts, modes)
    if installers:
        actions.extend(installers)
    else:
        items.append(_item("WordPress 7.2 · Drupal 11.5.1 · Joomla 6.2.2",
                           "Для установки нужны пустой активный сайт Nginx приложения, локальный MySQL, "
                           "PHP-FPM 8.3 или 8.4 и расширения из набора CMS PHP. Версия PHP выбирается в «Сайтах»."))
    if plans:
        actions.append(_action("install", "Установить компонент",
                               "APT установит компонент и зависимые пакеты из настроенных источников. "
                               "Службы могут запуститься или перезапуститься. Docker меняет сетевые правила.",
                               _field("package", "Компонент", list(plans))))
    actions.append(_action("refresh", "Обновить каталог APT",
                           "Загрузит индексы из настроенных источников без установки или обновления пакетов."))
    containers = _containers()
    for key, state in containers.items():
        items.append(_item("Docker · " + key.split(" · ")[0], state))
    for op, title in (("start", "Запустить контейнер"), ("stop", "Остановить контейнер"),
                      ("restart", "Перезапустить контейнер")):
        choices = [k for k, state in containers.items() if (state == "running") == (op != "start")]
        if choices:
            actions.append(_action(op, title, "Изменит состояние контейнера и доступность его сервисов.",
                                   _field("container", "Локальный контейнер", choices)))
    if hosting.sites_read_only():
        return dict(items=items, actions=[], warning="Действующими сайтами управляет другая панель.")
    return dict(items=items, actions=actions)


def perform(action, values):
    _require(_supported() and not hosting.sites_read_only(),
             "Нужен отдельный сервер Ubuntu 24.04 LTS без внешней панели.")
    # The parent SSH process uses a private umask. Debian packages and web roots need readable defaults.
    old = os.umask(0o022)
    try:
        if action == "refresh":
            _run([*APT, "--error-on=any", "update"], 450)
            return "Индексы пакетов APT обновлены."
        if action == "install":
            return _install(values["package"])
        if action == "domain":
            _require(values["www"] in ("Да", "Нет"), "Проверьте выбор www.")
            return _new_domain(values["engine"], values["name"].strip().lower(), values["www"] == "Да")
        if action == "cms":
            return _cms(values)
        if action in ("start", "stop", "restart"):
            return _container(action, values["container"])
        raise ValueError("Операция недоступна.")
    finally:
        os.umask(old)
