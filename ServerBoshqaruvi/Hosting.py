"""One request per SSH channel. Ubuntu 24.04, standard library only."""
import configparser
import datetime
import time
from collections import defaultdict
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import ssl
import subprocess
import sys
import tarfile
import tempfile
import uuid

ETC = Path("/etc")
OPT = Path("/opt")
PANEL_DIR = Path("/usr/local/mgr5")
ISP_APACHE = re.compile(r"apache2-isp[-@]php([0-9])([0-9]+)")
ENABLED = ETC / "nginx/sites-enabled"
WEB = Path("/var/www")
CERTS = Path("/etc/letsencrypt/live")
ACME_DIRECTORY = "https://acme-v02.api.letsencrypt.org/directory"
BACKUPS = Path("/var/backups/serverboshqaruvi")
SERVICES = ("nginx", "apache2", "mysql", "mariadb", "redis-server", "certbot.timer")
DOMAIN = re.compile(r"(?=.{3,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?")
SYSTEM_DATABASES = {"mysql", "information_schema", "performance_schema", "sys"}
SYSTEMD = Path("/run/systemd/system").is_dir()


class Problem(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Problem(message)


def run(args, *, text=None, timeout=25, check=True, stdin=None, stdout=subprocess.PIPE):
    try:
        result = subprocess.run(args, input=text, text=True, errors="replace",
                                stdin=stdin, stdout=stdout, stderr=subprocess.PIPE, timeout=timeout)
    except FileNotFoundError:
        raise Problem(f"На сервере отсутствует {args[0]}.")
    except subprocess.TimeoutExpired:
        raise Problem(f"{args[0]} не завершился вовремя. Обновите данные перед повтором.")
    if check and result.returncode:
        # Command output can contain configuration, certificate or database secrets.
        raise Problem(f"Ошибка {args[0]} (код {result.returncode}). Проверьте настройки и журнал службы.")
    return result


def service_names():
    names = list(SERVICES)
    for path in Path("/etc/init.d").glob("php*-fpm"):
        if re.fullmatch(r"php\d+\.\d+-fpm", path.name):
            names.append(path.name)
    return names


def service_status(name):
    if SYSTEMD:
        result = run(["systemctl", "show", "-p", "LoadState,ActiveState", name], check=False, timeout=8)
        props = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
        if props.get("LoadState") == "not-found":
            return None
        require(result.returncode == 0 and props.get("LoadState") and props.get("ActiveState"),
                f"Не удалось получить состояние службы {name} через systemd.")
        return props["ActiveState"]
    if (Path("/etc/init.d") / name).is_file():
        result = run(["service", name, "status"], check=False)
        return {0: "active", 3: "inactive"}.get(result.returncode, "unknown")
    return None


def services():
    items = []
    skipped = []
    for name in service_names():
        try:
            state = service_status(name)
        except Problem:
            skipped.append(name)
            continue
        if state:
            items.append(dict(name=name, state=state))
    warning = ""
    if skipped:
        warning = "Не удалось получить состояние служб: " + ", ".join(skipped) + "."
        require(items, warning)
    return dict(services=items, journal=SYSTEMD and bool(shutil.which("journalctl")), warning=warning)


def control(name, action):
    require(name in service_names() and service_status(name), "Служба не найдена.")
    require(action in ("start", "stop", "restart", "reload"), "Недопустимое действие.")
    if action != "stop" and name in ("nginx", "apache2"):
        run(["nginx", "-t"] if name == "nginx" else ["apache2ctl", "configtest"])
    args = ["systemctl", action, name] if SYSTEMD else ["service", name, action]
    run(args, timeout=100)
    return dict(message=f"{name} · команда выполнена.")


def journal(name):
    require(name in service_names() and SYSTEMD, "Журнал systemd недоступен.")
    output = run(["journalctl", "--no-pager", "-q", "-u", name, "-n", "80", "-o", "short-iso"]).stdout
    return dict(detail=output[-36000:] or "Записей нет.")


def php_modes():
    return sorted(path.name[3:-9] for path in Path("/run/php").glob("php*-fpm.sock")
                  if re.fullmatch(r"php\d+\.\d+-fpm\.sock", path.name) and path.is_socket())


def config_path(domain):
    return ENABLED / f"sb-{domain}.conf"


def document_root(domain):
    return WEB / ("sb-" + domain) / "public"


def atomic_write(path, body):
    # The staging file must be outside the sites-enabled wildcard.
    with tempfile.NamedTemporaryFile(dir=path.parent.parent, delete=False) as tmp:
        staged = Path(tmp.name)
        try:
            tmp.write(body)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(staged, path)
        finally:
            staged.unlink(missing_ok=True)


def site_aliases(domain, www):
    require(type(www) is bool, "Укажите, нужен ли сайту адрес с www.")
    if not www:
        return []
    require(not domain.startswith("www.") and DOMAIN.fullmatch("www." + domain),
            "Для www укажите основной домен без www и проверьте длину имени.")
    return ["www." + domain]


def certificate_dir(name):
    if re.fullmatch(r"sb-manual-[0-9a-f]{64}", name):
        return ETC / "serverboshqaruvi/issued" / name
    return CERTS / name


def nginx_config(domain, mode, active, certificate, www=False, spa=False, cms=""):
    root = document_root(domain)
    aliases = site_aliases(domain, www)
    require(type(spa) is bool and not (spa and mode), "Режим SPA доступен только для статического сайта.")
    # Preserve the exact bytes used to recognise existing four-field configurations.
    fields = [domain, mode, active, certificate]
    if www or spa or cms:
        fields.extend([www, spa])
    if cms:
        require(cms in ("WordPress", "Drupal", "Joomla") and mode in ("8.3", "8.4"),
                "Установленная CMS требует PHP-FPM 8.3 или 8.4.")
        fields.append(cms)
    options = json.dumps(fields, separators=(",", ":"))
    common = f"""    server_name {" ".join([domain, *aliases])};
    root {root};
    location ~ ^/\\.well-known/acme-challenge/[A-Za-z0-9_-]+$ {{ try_files $uri =404; }}
"""
    if cms:
        pattern = (r"(www\.)?" if www else "") + domain.replace(".", "\\.")
        common += f"    if ($host !~ ^{pattern}$) {{ return 404; }}\n"
    if not active:
        locations = "    location / { return 503; }\n"
    else:
        index = "index.php index.html" if mode else "index.html"
        locations = f"    index {index};\n    location ~ /\\. {{ deny all; }}\n"
        if cms:
            locations += r"""    location ~* ^/(vendor/|installation/|core/install\.php|wp-admin/(install|setup-config)\.php|wp-config\.php|configuration\.php|sites/[^/]+/settings\.php) { return 404; }
    location ~* ^/(wp-content/uploads|sites/[^/]+/files|images|media|tmp|cache)/.*\.php { return 404; }
    location ~* \.(sql|log|bak|ini|yaml|yml|twig|module|inc|install|profile|engine|theme|make|sh|lock|info|po|md|dist)$ { return 404; }
    location = /composer.json { return 404; }
    location / { try_files $uri $uri/ /index.php?$query_string; }
"""
        elif not spa:
            locations += "    location / { try_files $uri $uri/ =404; }\n"
        if mode:
            locations += f"""    location ~ \\.php$ {{
        try_files $uri =404;
        include fastcgi.conf;
        fastcgi_pass unix:/run/php/php{mode}-fpm.sock;
    }}
"""
        locations += "    location ~* \\.php { return 404; }\n"
        if spa:
            # Keep missing assets (including index.html itself) out of the SPA fallback.
            locations += """\
    location ~* ^/(assets|fonts)(/|$) { try_files $uri =404; }
    location ~ \\.[^/]+$ { try_files $uri =404; }
    location / { try_files $uri /index.html; }
"""
    content = f"# ServerBoshqaruvi {options}\nserver {{\n    listen 80;\n" + common
    if certificate:
        if www and not cms:
            # Redirect only the two configured names even if this is the default server.
            pattern = domain.replace(".", "\\.")
            content += f"    if ($host !~ ^(www\\.)?{pattern}$) {{ return 404; }}\n"
        redirect = "$host" if www else domain
        content += f"""    location / {{ return 301 https://{redirect}$request_uri; }}
}}
server {{
    listen 443 ssl;
    ssl_certificate {certificate_dir(certificate)}/fullchain.pem;
    ssl_certificate_key {certificate_dir(certificate)}/privkey.pem;
""" + common
    return (content + locations + "}\n").encode()


def managed_config(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 16000:
        return None
    content = path.read_bytes()
    if not content.startswith(b"# ServerBoshqaruvi "):
        return None
    try:
        fields = json.loads(content.split(b"\n", 1)[0].split(b" ", 2)[2])
        if not isinstance(fields, list) or len(fields) not in (4, 6, 7):
            return None
        domain, mode, active, cert = fields[:4]
        www, spa = fields[4:6] or (False, False)
        cms = fields[6] if len(fields) == 7 else ""
        if not (DOMAIN.fullmatch(domain) and config_path(domain) == path
                and re.fullmatch(r"(\d+\.\d+)?", mode) and type(active) is bool
                and re.fullmatch(r"[a-zA-Z0-9._-]*", cert) and cert not in (".", "..")):
            return None
        if content != nginx_config(domain, mode, active, cert, www, spa, cms):
            return None
        return dict(name=domain, path=str(document_root(domain)), engine="Nginx",
                    aliases=site_aliases(domain, www), spa=spa, cms=cms,
                    mode=mode, active=active, certificate=cert, managed=True)
    except (Problem, ValueError, TypeError, IndexError):
        return None


def site_files():
    yield ENABLED, "*", "Nginx"
    yield ETC / "nginx/conf.d", "*.conf", "Nginx"
    yield ETC / "apache2/sites-enabled", "*.conf", "Apache"
    yield ETC / "nginx/vhosts", "**/*.conf", "Nginx"
    alternatives = (p for p in ETC.glob("apache2-isp*") if ISP_APACHE.fullmatch(p.name))
    for apache in [ETC / "apache2", *sorted(alternatives)]:
        for folder in ("vhosts", "conf/vhosts"):
            yield apache / folder, "**/*.conf", "Apache"


def read_config(path):
    if not path.is_file() or path.stat().st_size > 2_000_000:
        raise ValueError("Unsupported config")
    return path.read_text(errors="replace")


def clean_path(value):
    value = value.strip().strip("'\"")
    if value.startswith("/") and "$" not in value and ".." not in Path(value).parts and value.isprintable():
        return str(Path(value))
    return ""


def endpoint(value):
    return value.strip("'\"").removeprefix("unix:").replace("/var/run/", "/run/", 1)


def php_pools():
    # ispmanager often names the socket after the owner or domain, without a version.
    pools = defaultdict(set)
    folders = [(p, p.parents[1].name) for p in (ETC / "php").glob("*/fpm/pool.d")]
    for folder in OPT.glob("php*/etc/php-fpm.d"):
        match = re.fullmatch(r"php(\d)(\d+)", folder.parents[1].name)
        if match:
            folders.append((folder, ".".join(match.groups())))
    for folder, version in folders:
        if not re.fullmatch(r"\d+\.\d+", version):
            continue
        for file in folder.rglob("*.conf"):
            try:
                pool = ""
                for line in read_config(file).splitlines():
                    section = re.match(r"\s*\[([^\]]+)\]", line)
                    if section:
                        pool = section[1]
                    listen = re.match(r"\s*listen\s*=\s*([^;#\s]+)", line)
                    if listen:
                        pools[endpoint(listen[1].replace("$pool", pool))].add(version)
            except (OSError, ValueError):
                continue
    return pools


def php_versions(config, pools, file):
    versions = set()
    handlers = config["fastcgi_pass"] + config["sethandler"] + config["proxypassmatch"]
    for handler in handlers:
        address = re.search(r"unix:([^|\s\"']+)|fcgi://([^/\s]+)", handler)
        target = endpoint((address[1] or address[2]) if address else handler)
        if target in pools:
            versions.update(pools[target])
        elif match := re.search(r"/php(\d+\.\d+)-fpm\.sock$", target):
            versions.add(match[1])
    for directive in config["fcgiwrapper"] + config["fcgidwrapper"] + config["scriptalias"]:
        if match := re.search(r"/(?:php-bin-isp-php|opt/php)(\d)(\d+)/", directive):
            versions.add(".".join(match.groups()))
    if file.is_relative_to(ETC):
        instance = ISP_APACHE.fullmatch(file.relative_to(ETC).parts[0])
        if instance:
            versions.add(".".join(instance.groups()))
    if not versions and any("x-httpd-php" in line for line in handlers + config["addtype"] + config["addhandler"]):
        for path in (ETC / "apache2/mods-enabled").glob("php*.load"):
            if match := re.fullmatch(r"php(\d+\.\d+)\.load", path.name):
                versions.add(match[1])
    return versions


def nginx_servers(raw):
    # Keep only server-level settings and nested FastCGI targets. Location roots
    # (e.g. ACME challenges) must never replace the site's document root.
    tokens = r"""#[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s;{}#'"]+|[;{}]"""
    raw = re.sub(r"\$\{(\w+)\}", r"$\1", raw)
    words = []
    depth = 0
    server = None
    for part in re.finditer(tokens, raw):
        token = part[0]
        if token.startswith("#"):
            continue
        if token == "{":
            if words == ["server"] and server is None:
                server = defaultdict(list)
                depth = 1
            elif server is not None:
                depth += 1
        elif token == "}":
            if server is not None:
                depth -= 1
                if depth == 0:
                    yield server
                    server = None
        elif token == ";":
            if server is not None and len(words) > 1 and (depth == 1 or words[0] == "fastcgi_pass"):
                server[words[0]].append(" ".join(words[1:]))
        else:
            words.append(token.strip("'\""))
            continue
        words.clear()


def apache_servers(raw):
    raw = re.sub(r"(?m)^\s*#.*$", "", raw)
    for section in re.findall(r"(?is)<VirtualHost\b[^>]*>(.*?)</VirtualHost\s*>", raw):
        config = defaultdict(list)
        for key, value in re.findall(r"(?m)^[ \t]*(\w+)[ \t]+(.+)$", section):
            config[key.lower()].append(value.strip().strip("'\""))
        yield config


def external_site(config, engine, file, pools):
    names = []
    for group in config["server_name"] + config["servername"] + config["serveralias"]:
        for item in group.split():
            name = re.sub(r":\d+$", "", item.strip("'\"")).lower().rstrip(".")
            if DOMAIN.fullmatch(name.removeprefix("*.")) and name not in names:
                names.append(name)
    if not names:
        return None
    name = file.stem.lower() if file.stem.lower() in names else names[0]
    roots = config["root"] + config["documentroot"]
    root = roots[0] if roots else ""
    for assignment in config["set"]:
        variable, _, value = assignment.partition(" ")
        if variable.startswith("$") and (root == variable or root.startswith(variable + "/")):
            root = value + root[len(variable):]
    certs = config["ssl_certificate"] + config["sslcertificatefile"]
    tls = bool(certs or "on" in config["ssl"] or any(v.lower() == "on" for v in config["sslengine"])
               or any("ssl" in line.split() for line in config["listen"]))
    return dict(name=name, aliases=set(names) - {name}, path=clean_path(root), engines={engine},
                versions=php_versions(config, pools, file), tls=tls, certs=set(certs))


def merge_sites(records):
    # Attach redirects without a root only when there is one possible target.
    groups = []
    by_name = defaultdict(list)
    for site in sorted(records, key=lambda s: (not s["path"], -len(s["aliases"]))):
        matches = [other for other in by_name[site["name"]]
                   if not site["path"] or site["path"] == other["path"]]
        if not matches:
            # A redirect or backend may list the www alias before the primary name.
            matches = [other for alias in site["aliases"] for other in by_name[alias]
                       if other["name"] == alias and (not site["path"] or site["path"] == other["path"])]
        if len(matches) > 1:
            matches = [other for other in matches if other["path"] == site["path"]]
        if len(matches) == 1:
            group = matches[0]
            for key in ("engines", "versions", "certs", "aliases"):
                group[key].update(site[key])
            group["aliases"].add(site["name"])
            group["aliases"].discard(group["name"])
            group["tls"] |= site["tls"]
        else:
            group = site
            groups.append(group)
        for name in {group["name"], *group["aliases"]}:
            if group not in by_name[name]:
                by_name[name].append(group)
    for group in groups:
        versions = group["versions"]
        yield dict(name=group["name"], aliases=sorted(group["aliases"]), path=group["path"],
                   engine=" + ".join(sorted(group["engines"], reverse=True)), managed=False, active=True, spa=False,
                   mode=next(iter(versions)) if len(versions) == 1 else "", certificate="",
                   tls=group["tls"], certs=group["certs"])


def public_certificate_name(path):
    return (path.suffix.lower() in {".crt", ".cer", ".crtca", ".pem"}
            and not re.search(r"(^|[._-])(?:priv(?:ate)?)?key\d*($|[._-])", path.stem.lower()))


def public_certificate_path(value):
    filename = clean_path(value)
    if not filename or not public_certificate_name(Path(filename)):
        return None
    try:
        path = Path(filename).resolve(strict=True)
        if public_certificate_name(path) and path.is_file() and path.stat().st_size <= 2_000_000:
            return path
    except (OSError, ValueError, RuntimeError):
        pass
    return None


def certificate_expiry(value):
    try:
        path = public_certificate_path(value)
        if not path:
            return None
        result = run(["openssl", "x509", "-in", str(path), "-noout", "-enddate"],
                     check=False, timeout=4, stdin=subprocess.DEVNULL)
        if result.returncode == 0 and result.stdout.startswith("notAfter="):
            return ssl.cert_time_to_seconds(result.stdout.strip().removeprefix("notAfter="))
    except (Problem, OSError, ValueError, OverflowError, RuntimeError):
        pass
    return None


def virtual_hosts(*, details=False, skipped=None, certificate_files=None):
    managed, external = [], []
    pools = php_pools() if details else {}
    for folder, mask, engine in site_files():
        for path in sorted(folder.glob(mask)):
            try:
                if path.is_dir():
                    continue
                owned = managed_config(path) if folder == ENABLED else None
                if owned:
                    cert = owned["certificate"]
                    owned.update(tls=bool(cert), certs={str(certificate_dir(cert) / "fullchain.pem")} if cert else set())
                    managed.append(owned)
                    continue
                raw = read_config(path)
                sections = nginx_servers(raw) if engine == "Nginx" else apache_servers(raw)
                initial_count = len(external)
                for config in sections:
                    if certificate_files is not None:
                        # Even the default virtual host may have a certificate and no DNS name.
                        for value in config["ssl_certificate"] + config["sslcertificatefile"]:
                            certificate_files.setdefault(value, set())
                    site = external_site(config, engine, path, pools)
                    if site:
                        external.append(site)
                if folder.name == "vhosts" and len(external) == initial_count and skipped is not None:
                    skipped.append(path)
            except (OSError, ValueError):
                if skipped is not None:
                    skipped.append(path)
    hosts = managed + list(merge_sites(external))
    expiry = {}
    for site in hosts:
        files = site.pop("certs")
        if certificate_files is not None:
            for value in files:
                certificate_files.setdefault(value, set()).add(site["name"])
        if details and files:
            for value in files:
                if value not in expiry:
                    expiry[value] = certificate_expiry(value)
            if all(expiry[value] is not None for value in files):
                site["expires"] = min(expiry[value] for value in files)
    return sorted(hosts, key=lambda x: (x["name"], x["path"]))


def sites_read_only():
    return PANEL_DIR.exists() or any(next(folder.glob(mask), None) is not None
                                      for folder, mask, _ in site_files() if folder.name == "vhosts")


def check_web_stack():
    require(not sites_read_only(),
            "Обнаружена внешняя конфигурация хостинга. Сайты и SSL доступны только для чтения.")
    require(ENABLED.is_dir() and shutil.which("nginx"), "Требуется Nginx с каталогом /etc/nginx/sites-enabled.")
    require(not any(Path(p).exists() for p in ("/usr/local/psa",
            "/usr/local/hestia", "/usr/local/cpanel", "/usr/local/vesta")),
            "Конфигурацией управляет другая панель. Измените сайт через неё.")
    require(WEB.resolve() == WEB and ENABLED.resolve() == ENABLED, "Проверка путей конфигурации не пройдена.")


def site_inventory():
    skipped = []
    sites = virtual_hosts(details=True, skipped=skipped)
    # File access and backups remain available on a standalone Apache server.
    read_only = sites_read_only()
    warning = ""
    try:
        check_web_stack()
    except Problem as error:
        warning = str(error)
    return dict(sites=sites, modes=[] if read_only else php_modes(), skipped=len(skipped),
                warning=warning, readOnly=read_only)


def managed_site(domain):
    require(DOMAIN.fullmatch(domain), "Нужен домен без протокола, пути и порта.")
    site = managed_config(config_path(domain))
    require(site, "Конфигурация внешняя или изменилась. Обновите список сайтов.")
    root = document_root(domain)
    require(root.is_dir() and root.resolve() == root, "Каталог сайта недоступен или заменён ссылкой.")
    return site


def nginx_dump():
    result = run(["nginx", "-T"], check=False)
    require(result.returncode == 0, "Проверка Nginx не прошла. Проверьте синтаксис конфигурации.")
    require("conflicting server name" not in result.stderr, "Nginx обнаружил конфликт доменных имён.")
    return result.stdout


def check_site_names(site, current, create=False):
    name = site["name"]
    hosts = set()
    for other in virtual_hosts():
        if not create and other["managed"] and other["name"] == name:
            continue
        hosts.update([other["name"], *other["aliases"]])
    # nginx -T also contains includes outside the directories we inventory.
    own = f"# configuration file {config_path(name)}:"
    for section in re.split(r"(?m)(?=^# configuration file )", current):
        if not create and section.partition("\n")[0] == own:
            continue
        text = re.sub(r"(?m)#.*$", "", section)
        for group in re.findall(r"(?m)(?:^|[;{}])\s*server_name\s+([^;{}]+)(?=;)", text):
            hosts.update(item.strip("'\"").lower().rstrip(".") for item in group.split())
    for target in [name, *site["aliases"]]:
        # Nginx wildcards may match several labels. A leading dot includes the apex.
        conflict = any(host == target or (host.startswith("*.") and target.endswith(host[1:]))
                       or (host.startswith(".") and (target == host[1:] or target.endswith(host)))
                       or (host.endswith(".*") and target.startswith(host[:-1])) for host in hosts)
        require(not conflict, f"Домен {target} уже используется другим сайтом.")


def apply_site(site, create=False):
    check_web_stack()
    name = site["name"]
    path = config_path(name)
    previous = None
    check_site_names(site, nginx_dump(), create)
    if create:
        require(not os.path.lexists(path), "Файл конфигурации уже используется.")
    else:
        require(managed_config(path), "Файл изменился вне приложения.")
        previous = path.read_bytes()
    body = nginx_config(name, site["mode"], site["active"], site["certificate"], bool(site["aliases"]),
                        site["spa"], site.get("cms", ""))
    root = document_root(name)
    directory = root.parent
    index = root / "index.html"
    welcome = f"<!doctype html><meta charset=utf-8><title>{name}</title><h1>{name}</h1>\n".encode()
    created = False
    try:
        if create:
            WEB.mkdir(mode=0o755, exist_ok=True)
            require(not os.path.lexists(directory), "Каталог домена уже существует.")
            directory.mkdir(mode=0o755)
            created = True
            root.mkdir(mode=0o755)
            index.write_bytes(welcome)
        atomic_write(path, body)
        require(f"# configuration file {path}:" in nginx_dump(), "Nginx не подключает этот файл сайта.")
        control("nginx", "reload")
    except Exception:
        reload_failed = False
        if path.is_file() and not path.is_symlink() and path.read_bytes() == body:
            if previous is None:
                path.unlink()
            else:
                atomic_write(path, previous)
            try:
                control("nginx", "reload")
            except Problem:
                reload_failed = True
        # Another process may have populated the new directory during the reload.
        if created and not os.path.lexists(path) and root.resolve() == root:
            if (index.is_file() and not index.is_symlink()
                    and index.stat().st_size == len(welcome) and index.read_bytes() == welcome):
                index.unlink()
            if root.is_dir() and not any(root.iterdir()):
                root.rmdir()
            if directory.is_dir() and not any(directory.iterdir()):
                directory.rmdir()
        if reload_failed:
            raise Problem("Конфигурация возвращена. Проверьте службу Nginx и перечитайте её настройки.")
        raise
    return dict(message=f"Конфигурация {name} применена.")


def configure_site(request):
    name = request["name"].lower()
    require(DOMAIN.fullmatch(name), "Укажите полное доменное имя латиницей, без протокола и пути.")
    create = request["action"] == "createSite"
    if create:
        site = dict(name=name, mode="", active=True, certificate="", aliases=[], spa=False)
    else:
        site = managed_site(name)
        site["active"] = request.get("active", site["active"])
        require(type(site["active"]) is bool, "Неизвестный режим сайта.")
    mode = request.get("mode", site["mode"])
    require(mode == "" or mode in php_modes(), "Выбранный сокет PHP-FPM недоступен.")
    if site.get("cms") and mode != site["mode"]:
        require(mode in ("8.3", "8.4"), "Установленная CMS требует PHP-FPM 8.3 или 8.4.")
        modules = ETC / "php" / mode / "fpm/conf.d"
        required = ("mysqli", "pdo_mysql", "dom", "gd", "intl", "mbstring", "curl", "xml", "zip")
        require(all(any(p.is_file() for p in modules.glob(f"*-{ext}.ini")) for ext in required),
                "Установите расширения CMS для новой версии PHP.")
    aliases = site_aliases(name, request.get("www", bool(site["aliases"])))
    spa = request.get("spa", site["spa"])
    require(type(spa) is bool and not (spa and mode), "Режим SPA доступен только для статического сайта.")
    check_names = site["certificate"] and aliases != site["aliases"]
    site.update(mode=mode, spa=spa, aliases=aliases)
    if check_names:
        check_web_stack()
        if aliases:
            check_dates(lineage_certificate(site["certificate"]))
        check_certificate_names(site, site["certificate"])
    return apply_site(site, create)


def certificate_info(path):
    # Inspect only the leaf, even for full chains. Do not return the PEM or the full subject.
    info = run(["openssl", "x509", "-in", str(path), "-noout", "-dates", "-sha256", "-fingerprint",
                "-subject", "-nameopt", "sep_multiline,sname,esc_ctrl", "-ext", "subjectAltName"],
               check=False, timeout=4, stdin=subprocess.DEVNULL)
    if info.returncode:
        raise ValueError("Unreadable certificate")
    text = info.stdout
    start = re.search(r"(?m)^notBefore=(.+)$", text)
    end = re.search(r"(?m)^notAfter=(.+)$", text)
    fingerprint = re.search(r"(?im)^sha256 fingerprint=((?:[0-9a-f]{2}:){31}[0-9a-f]{2})$", text)
    if not (start and end and fingerprint):
        raise ValueError("Invalid certificate")
    alt_names = text.partition("X509v3 Subject Alternative Name:")[2]
    names = re.findall(r"DNS:([^,\s]+)", alt_names)
    if not alt_names:
        names = re.findall(r"(?m)^\s*CN=([^\n]+)$", text)
    domains = sorted({name.lower().rstrip(".") for name in names
                      if DOMAIN.fullmatch(name.lower().rstrip(".").removeprefix("*."))})
    return dict(id=fingerprint[1].replace(":", "").lower(), domains=domains,
                starts=ssl.cert_time_to_seconds(start[1]), expires=ssl.cert_time_to_seconds(end[1]))


def renewal_scheduler():
    # An active scheduler is evidence of a check, not proof of issuance or deployment.
    for timer in ("certbot.timer", "snap.certbot.renew.timer"):
        try:
            if service_status(timer) == "active":
                return True, f"Проверка продления · активен {timer}."
        except Problem:
            continue
    for file in [ETC / "cron.d/certbot", ETC / "crontab"]:
        try:
            if file.is_symlink() or not file.is_file() or file.stat().st_size > 65536:
                continue
            for line in file.read_text().splitlines():
                job = line.partition("#")[0].strip()
                if not re.search(r"\bcertbot\s+(?:-[\w-]+\s+)*renew\b", job):
                    continue
                if SYSTEMD and "/run/systemd/system" in job and "! -d" in job:
                    continue
                if service_status("cron") == "active":
                    return True, "В cron есть команда продления Certbot. Проверьте её условия и журнал."
        except (OSError, UnicodeError, Problem):
            continue
    return False, "Задание продления Certbot не подтверждено. Проверьте таймер или cron."


def renewal_schedule():
    return renewal_scheduler()[1]


def renewal_problem(site, cert, leaf):
    name = site["name"]
    names = {name, *site["aliases"]}
    if site["certificate"] not in ("", name) or set(cert["linkedSites"]) - {name}:
        return "Общий сертификат нужно продлевать у его владельца."
    if not leaf or leaf["id"] != cert["id"]:
        return "Для продления нужен тот же сертификат в cert.pem и fullchain.pem."
    if set(cert["domains"]) != names:
        return "Для продления набор имён сертификата должен совпадать с именами сайта."
    path = CERTS.parent / "renewal" / (name + ".conf")
    try:
        if path.resolve() != path or not path.is_file() or path.stat().st_size > 65536:
            return "Не найден обычный файл продления Certbot для этого сайта."
        # Certbot writes a ConfigObj file with top-level paths and a nested [[webroot_map]].
        config = configparser.ConfigParser(interpolation=None, delimiters=("=",), inline_comment_prefixes=("#",))
        config.read_string("[lineage]\n" + path.read_text())
        params = config["renewalparams"]
        if (params.get("authenticator") != "webroot" or params.get("server") != ACME_DIRECTORY
                or params.get("installer", "None") != "None"):
            return "Поддерживается продление Let’s Encrypt через webroot без внешнего установщика."
        for field in ("cert", "chain", "fullchain", "privkey"):
            if config["lineage"].get(field) != str(CERTS / name / (field + ".pem")):
                return "Пути выпуска в настройках Certbot не совпадают с выбранным сертификатом."
        mapping = dict(config["[webroot_map]"]) if "[webroot_map]" in config else {}
        roots = {v.strip().rstrip("/") for v in params.get("webroot_path", "").split(",") if v.strip()}
        expected = site["path"]
        if ((mapping and (set(mapping) != names or any(v.rstrip("/") != expected for v in mapping.values())))
                or (roots and roots != {expected}) or not (mapping or roots)):
            return "Имена или папка проверки Certbot отличаются от настроек сайта."
    except (OSError, RuntimeError, UnicodeError, KeyError, configparser.Error):
        return "Не удалось прочитать настройки продления Certbot."
    return ""


def issue_problem(site, certificates, skipped):
    if skipped:
        return "Список сертификатов неполный. Проверьте пропущенные файлы."
    name = site["name"]
    if os.path.lexists(CERTS / name) or os.path.lexists(CERTS.parent / "renewal" / (name + ".conf")):
        return "В Certbot уже есть выпуск с этим именем."
    now = time.time()
    for item in certificates:
        if not item.get("selectable") or not (item["starts"] <= now < item["expires"]):
            continue
        domains = item["domains"]
        if all(host in domains or "*." + host.partition(".")[2] in domains
               for host in [name, *site["aliases"]]):
            return "Подключите имеющийся сертификат, который подходит для всех имён сайта."
    return ""


def certificate_inventory():
    require(shutil.which("openssl"), "Для чтения сертификатов нужен OpenSSL.")
    references = {}
    skipped = []
    sites = virtual_hosts(skipped=skipped, certificate_files=references)
    # Inspect both forms. They can differ during a renewal, and one may be missing.
    paths = {}
    for path in sorted((WEB / "httpd-cert").rglob("*")):
        if public_certificate_name(path):
            paths[str(path)] = path.stem
    for filename in ("fullchain.pem", "cert.pem"):
        for path in sorted(CERTS.glob("*/" + filename)):
            paths[str(path)] = path.parent.name
    for path in sorted((ETC / "serverboshqaruvi/issued").glob("sb-manual-*/fullchain.pem")):
        if path.parent == certificate_dir(path.parent.name):
            paths[str(path)] = path.parent.name
    for value in sorted(references):
        paths.setdefault(value, Path(value).stem)

    response = dict(readOnly=True, sites=sites, certbot=bool(shutil.which("certbot")))
    try:
        check_web_stack()
        response["readOnly"] = False
    except Problem as error:
        response["warning"] = str(error)

    certificates = {}
    by_path = {}
    linked = defaultdict(set)
    for value, label in paths.items():
        path = public_certificate_path(value)
        if path is None:
            skipped.append(value)
            continue
        try:
            if path not in by_path:
                by_path[path] = certificate_info(path)
        except (OSError, Problem, ValueError, OverflowError):
            skipped.append(value)
            continue
        cert = dict(by_path[path], name=label)
        # Link sites by the certificate actually referenced on disk. Two files
        # with the same name or DNS names can contain different certificates.
        linked[cert["id"]].update(references.get(value, ()))
        if not response["readOnly"] and Path(value).parent.parent == CERTS:
            cert["selectable"] = (Path(value).name == "fullchain.pem" and not Path(value).parent.is_symlink()
                                  and bool(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]*", label)))
            cert["renewable"] = False
        if cert.get("selectable") or cert["id"] not in certificates:
            certificates[cert["id"]] = cert
    for fingerprint, cert in certificates.items():
        cert["linkedSites"] = sorted(linked[fingerprint])
    items = sorted(certificates.values(), key=lambda cert: (cert["expires"], cert["name"], cert["id"]))
    managed = [site for site in sites if site["managed"] and not response["readOnly"]]
    if managed and response["certbot"]:
        response["certbotSchedule"] = renewal_schedule()
        by_name = {cert["name"]: cert for cert in items if cert.get("selectable")}
        for site in managed:
            if not site["certificate"]:
                site["issueWarning"] = issue_problem(site, items, skipped)
            current = site["certificate"] or site["name"]
            if cert := by_name.get(current):
                leaf = public_certificate_path(str(CERTS / current / "cert.pem"))
                issue = renewal_problem(site, cert, by_path.get(leaf))
                if not issue and skipped:
                    issue = "Для продления проверьте пропущенные файлы и привязки."
                site["renewalWarning"] = issue
                if not issue:
                    cert["renewable"] = True
    response.update(certificates=items, skipped=len(skipped))
    return response


def lineage_certificate(name):
    require(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]*", name), "Проверьте имя сертификата.")
    folder = certificate_dir(name)
    path = public_certificate_path(str(folder / "fullchain.pem"))
    require(path and not folder.is_symlink(), "Сертификат недоступен. Обновите список.")
    try:
        return certificate_info(path)
    except (OSError, ValueError, OverflowError):
        raise Problem("Сертификат не читается. Обновите список.")


def check_dates(details):
    require(details["starts"] <= time.time() < details["expires"],
            "Сертификат недействителен на текущую дату.")


def check_certificate_names(site, certificate):
    path = str(certificate_dir(certificate) / "fullchain.pem")
    for host in [site["name"], *site["aliases"]]:
        # OpenSSL versions differ on whether a mismatch returns a nonzero status.
        try:
            match = run(["openssl", "x509", "-in", path, "-checkhost", host, "-noout"]).stdout
        except Problem as error:
            raise Problem(f"Не удалось подтвердить сертификат для домена {host}. {error}") from error
        require("does match certificate" in match, f"Сертификат не подходит для домена {host}.")


def check_acme_site(site, action, selected):
    current = nginx_dump()
    section = f"# configuration file {config_path(site['name'])}:"
    require(section in current, "Nginx не подключает конфигурацию сайта.")
    check_site_names(site, current)
    inventory = certificate_inventory()
    require(not inventory["readOnly"] and inventory["certbot"], "Для выпуска и продления нужен Certbot.")
    fresh = next((s for s in inventory["sites"] if s["managed"] and s["name"] == site["name"]), None)
    require(fresh and all(fresh[k] == v for k, v in site.items()), "Настройки сайта изменились. Обновите список.")
    if action == "issue":
        require(not site["certificate"], "Для сайта уже настроен HTTPS.")
        require(not fresh["issueWarning"], fresh["issueWarning"])
        return
    require(site["certificate"] in ("", site["name"]), "Общий сертификат нужно продлевать у его владельца.")
    warning = fresh.get("renewalWarning", "Не удалось проверить выпуск Certbot. Обновите список.")
    require(not warning, warning)
    require(any(cert["name"] == site["name"] and cert["id"] == selected and cert.get("renewable")
                for cert in inventory["certificates"]), "Сертификат изменился. Обновите список.")
    # The effective Nginx dump may include additional hosts outside our inventory.
    for block in re.split(r"(?m)(?=^# configuration file )", current):
        if block.partition("\n")[0] != section:
            require(str(CERTS / site["name"]) + "/" not in re.sub(r"(?m)#.*$", "", block),
                    "Этот выпуск используется в другой конфигурации Nginx.")


def update_tls(request):
    check_web_stack()
    name = request["name"]
    site = managed_site(name)
    action = request["action"]
    require(site["certificate"] == request.get("previous", ""),
            "Привязка SSL изменилась. Обновите список.")
    require(request.get("www", False) is bool(site["aliases"]), "Имена сайта изменились. Обновите список.")
    if action == "detach":
        require(site["certificate"], "Сайт уже работает по HTTP.")
        site["certificate"] = ""
        return apply_site(site)
    cert = request.get("certificate", "") if action == "attach" else name
    selected = request.get("certificateID", "")
    if action in ("attach", "renew"):
        require(re.fullmatch("[0-9a-f]{64}", selected), "Для проверки нужен SHA-256 сертификата. Обновите список.")
        details = lineage_certificate(cert)
        require(details["id"] == selected, "Сертификат изменился. Обновите список.")
        if action == "attach":
            check_dates(details)
        require((certificate_dir(cert) / "privkey.pem").is_file(), "Закрытый ключ недоступен.")
        check_certificate_names(site, cert)
    if action == "issue":
        mail = request["email"]
        require(re.fullmatch(r"[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", mail)
                and len(mail) <= 254, "Проверьте адрес электронной почты.")
        require(request.get("terms") is True, "Требуется согласие с условиями Let's Encrypt.")
        check_acme_site(site, action, selected)
        domains = [arg for host in [name, *site["aliases"]] for arg in ("-d", host)]
        run(["certbot", "certonly", "--non-interactive", "--webroot", "-w", site["path"],
             *domains, "--cert-name", name, "--email", mail, "--agree-tos",
             "--server", ACME_DIRECTORY], timeout=240)
    elif action == "renew":
        check_acme_site(site, action, selected)
        # Our own deploy hook must not wait for the lock held by this process.
        os.environ["SB_RENEWING"] = name
        try:
            run(["certbot", "renew", "--non-interactive", "--no-random-sleep-on-renew",
                 "--cert-name", name], timeout=240)
        finally:
            os.environ.pop("SB_RENEWING", None)

    # Certbot can return zero without changing anything. It can also take long
    # enough for the site settings to change outside this SSH session.
    check_web_stack()
    require(managed_site(name) == site, "Настройки сайта изменились. Проверьте сертификат и обновите список.")
    final = lineage_certificate(cert)
    if action == "attach":
        require(final["id"] == selected, "Сертификат изменился. Обновите список.")
    else:
        require((certificate_dir(cert) / "privkey.pem").is_file(), "Закрытый ключ недоступен.")
        check_certificate_names(site, cert)
    check_dates(final)
    if action == "renew":
        changed = final["id"] != selected
        state = "Сертификат обновлён." if changed else "Проверка завершена. Сертификат не изменился."
        if not site["certificate"]:
            return dict(message=state + " HTTPS остаётся отключённым.")
        # Reload the bound certificate without rewriting the site's configuration.
        try:
            control("nginx", "reload")
        except Problem as error:
            raise Problem(state + " Не удалось перечитать файлы Nginx. " + str(error)) from error
        return dict(message=state + " Nginx перечитал файлы.")
    site["certificate"] = cert
    return apply_site(site)


def database_actionable(name):
    return bool(re.fullmatch(r"[A-Za-z0-9_]{1,64}", name)) and name.lower() not in SYSTEM_DATABASES


def identifier(name):
    require(database_actionable(name),
            "Имя базы должно содержать от 1 до 64 латинских букв, цифр или знаков подчёркивания.")
    return chr(96) + name + chr(96)


def db_client():
    return "mariadb" if shutil.which("mariadb") else "mysql"


def sql(statement):
    proc = run([db_client(), "--protocol=socket", "--batch", "--skip-column-names", "--connect-timeout=6"],
               text=statement + ";\n", check=False)
    if proc.returncode:
        reasons = {"1045": "MySQL отклонил вход через локальный сокет.", "1698": "Нет доступа root к сокету MySQL.",
                   "2002": "Нет соединения с локальным MySQL.", "1007": "Такая база уже существует.",
                   "1396": "Пользователь уже существует или операция запрещена.",
                   "1819": "Пароль не соответствует правилам MySQL.", "1049": "База больше не существует."}
        code = re.search(r"ERROR (\d+)", proc.stderr)
        raise Problem(reasons.get(code.group(1) if code else "", "MySQL отклонил запрос. Проверьте доступ через сокет и права."))
    return proc.stdout.splitlines()


def databases():
    output = sql("""SELECT s.SCHEMA_NAME, COUNT(t.TABLE_NAME), COALESCE(SUM(t.DATA_LENGTH+t.INDEX_LENGTH),0)
                    FROM information_schema.SCHEMATA s LEFT JOIN information_schema.TABLES t
                    ON s.SCHEMA_NAME=t.TABLE_SCHEMA GROUP BY s.SCHEMA_NAME ORDER BY s.SCHEMA_NAME""")
    items = []
    for row in output:
        name, count, size = row.split("\t")
        if name.lower() not in SYSTEM_DATABASES:
            items.append(dict(name=name, count=int(count), size=int(size), actionable=database_actionable(name)))
    return dict(databases=items)


def existing_database(name):
    quoted = identifier(name)
    sql(f"USE {quoted}")
    return quoted


def database_details(name):
    existing_database(name)
    # Protect identifiers from the batch client's escaping of tabs and newlines.
    rows = sql(f"""SELECT HEX(CONVERT(TABLE_NAME USING utf8mb4)), TABLE_TYPE,
                 COALESCE(DATA_LENGTH,0)+COALESCE(INDEX_LENGTH,0)
                 FROM information_schema.TABLES WHERE BINARY TABLE_SCHEMA='{name}'
                 ORDER BY TABLE_NAME LIMIT 2001""")
    grants = sql(f"""SELECT HEX(CONVERT(GRANTEE USING utf8mb4)), PRIVILEGE_TYPE, IS_GRANTABLE
                   FROM information_schema.SCHEMA_PRIVILEGES
                   WHERE BINARY REPLACE(TABLE_SCHEMA, CHAR(92), '')='{name}'
                   ORDER BY GRANTEE, PRIVILEGE_TYPE LIMIT 5001""")
    tables = []
    for row in rows[:2000]:
        label, kind, size = row.split("\t")
        tables.append(dict(name=bytes.fromhex(label).decode(), view=kind == "VIEW", size=int(size)))
    accounts = {}
    for row in grants[:5000]:
        who, privilege, grantable = row.split("\t")
        account = bytes.fromhex(who).decode()
        entry = accounts.setdefault(account, dict(name=account, privileges=[], grantable=False))
        entry["privileges"].append(privilege)
        entry["grantable"] |= grantable == "YES"
    return dict(tables=tables, accounts=list(accounts.values()), moreTables=len(rows) > 2000,
                moreGrants=len(grants) > 5000)


def grant_access(request):
    name = request["name"]
    existing_database(name)
    user = request["user"]
    password = request["password"]
    require(re.fullmatch(r"[A-Za-z][A-Za-z0-9_]{0,31}", user) and user.lower() != "root",
            "Начните имя пользователя с буквы. Допустимы латиница, цифры и _ до 32 символов.")
    require(12 <= len(password) <= 128 and all(33 <= ord(c) <= 126 and c not in "'\\" for c in password),
            "Нужно 12–128 печатных ASCII-символов без пробелов, одинарной кавычки и обратной косой черты.")
    partial = sql("SHOW VARIABLES LIKE 'partial_revokes'")
    scope = identifier(name)
    if not partial or not partial[0].endswith("\tON"):
        scope = scope.replace("_", "\\_")
    account = f"'{user}'@'localhost'"
    sql(f"CREATE USER {account} IDENTIFIED BY '{password}'")
    try:
        sql(f"GRANT ALL PRIVILEGES ON {scope}.* TO {account}")
    except Problem:
        try:
            sql(f"DROP USER {account}")
        except Problem:
            raise Problem(f"Права не назначены. Проверьте созданную учётную запись {account}.")
        raise
    return dict(message=f"{user}@localhost получил доступ к базе {name}.")


def create_database(name):
    sql("CREATE DATABASE " + identifier(name) + " CHARACTER SET utf8mb4")
    return dict(message=f"База {name} создана.")


POSTGRES_SOCKET = ["-h", "/var/run/postgresql", "-p", "5432", "-U", "postgres", "-w"]
POSTGRES_ARCHIVE = ["--format=custom", "--no-owner", "--no-acl", "--no-tablespaces",
                    "--no-publications", "--no-subscriptions", "--no-security-labels"]


def postgres_name(name):
    return (isinstance(name, str) and re.fullmatch(r"[a-z][a-z0-9_]{0,62}", name)
            and not name.startswith("pg_") and name not in SYSTEM_DATABASES
            and name not in {"postgres", "template0", "template1", "root", "public", "mariadb", "mariadb_sys"})


def postgres_run(args, *, statement=None, stdin=None, stdout=subprocess.DEVNULL, passfile=None):
    env = dict(PATH="/usr/sbin:/usr/bin:/sbin:/bin", LC_ALL="C.UTF-8", PGCONNECT_TIMEOUT="6")
    if passfile:
        env.update(PGPASSFILE=f"/proc/self/fd/{passfile.fileno()}", PGREQUIREAUTH="scram-sha-256")
    try:
        result = subprocess.run(args, input=statement, text=True, stdin=stdin, stdout=stdout, stderr=subprocess.DEVNULL,
                                timeout=25 if statement else 850, env=env, cwd="/", user="postgres", group="postgres",
                                start_new_session=True, extra_groups=[], pass_fds=(passfile.fileno(),) if passfile else ())
    except (KeyError, OSError, subprocess.TimeoutExpired):
        raise Problem("Проверьте локальную службу PostgreSQL и наличие утилит psql, pg_dump и pg_restore.") from None
    require(result.returncode == 0, f"Ошибка {args[0]}. Проверьте доступ к PostgreSQL и совместимость версий.")
    return result.stdout


def postgres_query(statement, database="postgres"):
    return postgres_run(["psql", *POSTGRES_SOCKET, "-X", "-qAt", "-v", "ON_ERROR_STOP=1", "-d", database],
                        statement="SET search_path = pg_catalog;\n" + statement + "\n", stdout=subprocess.PIPE).splitlines()


def postgres_databases():
    rows = postgres_query("""SHOW server_version_num;
        SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate
        AND datname ~ '^[a-z][a-z0-9_]{0,62}$' ORDER BY datname;""")
    require(rows and rows[0].isdecimal() and int(rows[0]) >= 160000, "Нужен PostgreSQL 16 или новее.")
    return [name for name in rows[1:] if postgres_name(name)]


def verify_postgres(path):
    # Decode every section without connecting or executing the generated SQL.
    with path.open("rb") as archive:
        postgres_run(["pg_restore", *POSTGRES_ARCHIVE, "--file=/dev/null"], stdin=archive)


def restore_postgres(path, name):
    require(postgres_name(name), "Имя новой базы PostgreSQL должно начинаться со строчной латинской буквы. "
            "Допустимы строчные латинские буквы, цифры и _ до 63 символов.")
    require(name not in postgres_databases(), "Такая база PostgreSQL уже существует.")
    role = "sb_restore_" + uuid.uuid4().hex
    password = os.urandom(32).hex()
    expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=2)
    # Never connect as a superuser and SET ROLE for an archive. The session itself must be unprivileged.
    postgres_query(f"""CREATE DATABASE "{name}" TEMPLATE template0 ENCODING 'UTF8' ALLOW_CONNECTIONS false;""")
    try:
        postgres_query(f"""BEGIN;
            REVOKE ALL ON DATABASE "{name}" FROM PUBLIC;
            ALTER DATABASE "{name}" ALLOW_CONNECTIONS true;
            CREATE ROLE {role} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT
                NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 1 VALID UNTIL '{expires.isoformat()}';
            GRANT CONNECT, CREATE ON DATABASE "{name}" TO {role};
            COMMIT;""")
        postgres_query(f"GRANT CREATE ON SCHEMA public TO {role};", name)
        try:
            # Keep the one-time password out of argv, the environment and persistent files.
            with os.fdopen(os.memfd_create("pgpass"), "wb") as secret, path.open("rb") as archive:
                os.fchmod(secret.fileno(), 0o600)
                os.fchown(secret.fileno(), pwd.getpwnam("postgres").pw_uid, -1)
                secret.write(f"127.0.0.1:5432:{name}:{role}:{password}\n".encode())
                secret.flush()
                postgres_query(f"BEGIN;\nSET LOCAL password_encryption='scram-sha-256';\n"
                               f"\\password {role}\n{password}\n{password}\nALTER ROLE {role} LOGIN;\nCOMMIT;")
                postgres_run(["pg_restore", *POSTGRES_ARCHIVE, "--single-transaction", "--exit-on-error", "-w",
                              "-h", "127.0.0.1", "-p", "5432", "-U", role, "-d", name], stdin=archive, passfile=secret)
        finally:
            # Keep the objects under a private, non-login role. Never run further admin SQL in the restored DB.
            postgres_query(f"ALTER ROLE {role} NOLOGIN PASSWORD NULL;\n"
                           f'REVOKE ALL ON DATABASE "{name}" FROM {role};')
    except (Problem, OSError, KeyError):
        raise Problem(f"Проверьте новую базу {name} и роль {role}. Восстановление не подтверждено. "
                      "Нужен локальный вход SCRAM на 127.0.0.1:5432 и архив без требований прав администратора.") from None
    return dict(message=f"Дамп PostgreSQL восстановлен в новую базу {name}. Права доступа не перенесены.")


def backup_store(*, create=False):
    require(BACKUPS.resolve() == BACKUPS, "Каталог копий заменён ссылкой.")
    if create:
        BACKUPS.mkdir(mode=0o700, exist_ok=True)
    require(BACKUPS.is_dir(), "Каталог копий недоступен.")
    stat = BACKUPS.stat()
    require(stat.st_uid == 0 and stat.st_mode & 0o077 == 0, "Каталог копий должен принадлежать root с правами 0700.")


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def backup_list():
    if not BACKUPS.exists():
        return dict(backups=[], skipped=0)
    backup_store()
    items = []
    skipped = 0
    for folder in sorted(BACKUPS.iterdir(), reverse=True):
        if not re.fullmatch(r"\d{8}-\d{6}-[a-f0-9]{12}", folder.name):
            continue
        try:
            content = read_manifest(folder)
            items.append(dict(name=folder.name, path=str(folder), kind=content["kind"],
                              source=content["source"], size=(folder / content["file"]).stat().st_size,
                              digest=content["digest"], metadata=content.get("siteVersion") == 2))
        except (OSError, Problem):
            skipped += 1
    return dict(backups=items, skipped=skipped)


def read_manifest(folder):
    require(folder.is_dir() and not folder.is_symlink(), "Папка копии недоступна.")
    meta = folder / "manifest.json"
    require(meta.is_file() and not meta.is_symlink() and meta.stat().st_size < 4096, "Метаданные копии повреждены.")
    try:
        content = json.loads(meta.read_text())
    except (ValueError, RecursionError):
        raise Problem("Метаданные копии повреждены.")
    filenames = {"site": "site.tar.gz", "database": "database.sql", "postgres": "database.dump"}
    require(isinstance(content, dict) and isinstance(content.get("kind"), str) and content["kind"] in filenames
            and content.get("file") == filenames[content["kind"]]
            and isinstance(content.get("source"), str) and content["source"]
            and (content["kind"] != "postgres" or postgres_name(content["source"]))
            and ("siteVersion" not in content or (content["kind"] == "site" and content["siteVersion"] == 2))
            and isinstance(content.get("digest"), str) and re.fullmatch(r"[0-9a-f]{64}", content["digest"]),
            "Ошибка формата копии.")
    path = folder / content["file"]
    require(path.is_file() and not path.is_symlink(), "Архив подменён или отсутствует.")
    return content


def site_source(name, requested):
    if not requested:
        return managed_site(name)["path"]
    root = Path(requested)
    require(root.is_absolute() and root.resolve() == root and root.is_dir()
            and any(parent in root.parents for parent in (WEB, Path("/srv/www"))),
            "Для копии нужен каталог сайта внутри /var/www или /srv/www без символических ссылок.")
    require(any(item["name"] == name and item["path"] == requested for item in virtual_hosts()),
            "Путь сайта изменился. Обновите список и проверьте каталог.")
    return requested


def write_site_archive(source, path):
    import grp
    import pwd
    import stat

    device = os.stat(source, follow_symlinks=False).st_dev

    def add(relative, parent=None):
        name = source if parent is None else relative.name
        before = os.stat(name, dir_fd=parent, follow_symlinks=False)
        directory = stat.S_ISDIR(before.st_mode)
        require(before.st_dev == device and (directory or (parent is not None and stat.S_ISREG(before.st_mode))),
                "Копия сайта поддерживает только каталоги и обычные файлы одной файловой системы.")
        # Resolve children relative to the already opened directory, never through a link.
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        try:
            info = os.fstat(fd)
            require(os.path.samestat(before, info), "Состав сайта изменился во время копирования.")
            item = tarfile.TarInfo(str(relative))
            item.mode = stat.S_IMODE(info.st_mode)
            require(not item.mode & ~0o775, "Не поддерживаются специальные права или запись для всех.")
            try:
                item.uname = pwd.getpwuid(info.st_uid).pw_name
                item.gname = grp.getgrgid(info.st_gid).gr_name
            except KeyError:
                raise Problem("Для владельца или группы файлов сайта не найдено системное имя.")
            item.mtime = info.st_mtime_ns // 1_000_000_000
            item.pax_headers["SB.mtime_ns"] = str(info.st_mtime_ns)
            if directory:
                item.type = tarfile.DIRTYPE
                archive.addfile(item)
                for child in os.listdir(fd):
                    add(relative / child, fd)
            else:
                item.size = info.st_size
                with os.fdopen(fd, "rb", closefd=False) as stream:
                    item.pax_headers["SB.sha256"] = hashlib.file_digest(stream, "sha256").hexdigest()
                    stream.seek(0)
                    archive.addfile(item, stream)
            require(os.fstat(fd).st_ctime_ns == info.st_ctime_ns, "Сайт изменился во время копирования.")
        finally:
            os.close(fd)

    with tarfile.open(path, "x:gz", format=tarfile.PAX_FORMAT) as archive:
        add(Path("."))


def site_metadata(archive, version):
    import grp
    import pwd

    entries = {}
    for item in archive:
        relative = Path(item.name)
        require(item.name and not relative.is_absolute() and ".." not in relative.parts,
                "Путь в копии сайта выходит за пределы каталога.")
        if not version:
            require("SB.mtime_ns" not in item.pax_headers and "SB.sha256" not in item.pax_headers,
                    "Версия копии сайта отсутствует в описании.")
            continue
        parent = entries.get(relative.parent)
        require(item.name == str(relative) and relative not in entries and item.size >= 0
                and ((item.isdir() and item.size == 0) or item.type == tarfile.REGTYPE)
                and (item.isdir() if relative == Path(".") else parent and parent[0].isdir()),
                "Повреждена структура каталогов в копии сайта.")
        stamp = item.pax_headers.get("SB.mtime_ns", "")
        require(not item.mode & ~0o775 and re.fullmatch(r"-?\d{1,19}", stamp)
                and int(stamp) // 1_000_000_000 == item.mtime,
                "Повреждено время изменения или недопустимы права в копии сайта.")
        try:
            uid = pwd.getpwnam(item.uname).pw_uid
            gid = grp.getgrnam(item.gname).gr_gid
        except (KeyError, ValueError):
            raise Problem("В системе отсутствует владелец или группа из копии сайта.")
        if item.isfile():
            with archive.extractfile(item) as stream:
                require(hashlib.file_digest(stream, "sha256").hexdigest() == item.pax_headers.get("SB.sha256"),
                        "Контрольная сумма файла в копии сайта не совпала.")
        entries[relative] = (item, uid, gid, int(stamp))
    require(not version or entries, "Копия сайта пуста.")
    return entries


def restore_site(path, version, verify):
    legacy = " Старая копия без точного восстановления прав, владельцев и времени." if not version else ""
    dest = None
    try:
        with tarfile.open(path, "r:gz") as archive:
            entries = site_metadata(archive, version)
            if verify:
                return dict(message="SHA-256 копии сайта проверен." + legacy)
            require(callable(getattr(tarfile, "data_filter", None)), "Для безопасной распаковки обновите Python 3.")
            dest = Path(tempfile.mkdtemp(prefix="restore-", dir=BACKUPS))
            archive.extractall(dest, filter="data")
            # Finish children first. Changes inside a directory must not reset its restored mtime.
            for relative, (item, uid, gid, stamp) in reversed(entries.items()):
                target = dest / relative
                if item.isfile():
                    require(digest(target) == item.pax_headers["SB.sha256"], "Ошибка проверки извлечённого файла.")
                os.chown(target, uid, gid, follow_symlinks=False)
                os.chmod(target, item.mode, follow_symlinks=False)
                os.utime(target, ns=(stamp, stamp), follow_symlinks=False)
                actual = target.lstat()
                require((actual.st_uid, actual.st_gid, actual.st_mode & 0o7777, actual.st_mtime_ns)
                        == (uid, gid, item.mode, stamp), "Не удалось точно восстановить метаданные сайта.")
        return dict(message=f"Копия распакована в {dest}." + legacy, folder=str(dest))
    except Exception as error:
        if dest is not None:
            shutil.rmtree(dest)
        if isinstance(error, Problem):
            raise
        raise Problem("Не удалось безопасно проверить или распаковать архив сайта.") from error


def create_backup(kind, name, requested):
    if kind == "site":
        require(not sites_read_only(), "Сайты доступны только для чтения.")
        source = site_source(name, requested)
    elif kind == "database":
        existing_database(name)
    elif kind == "postgres":
        require(postgres_name(name) and name in postgres_databases(), "Выберите доступную базу PostgreSQL.")
    else:
        raise Problem("Неизвестный тип копии.")
    backup_store(create=True)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%S")
    target = BACKUPS / (stamp + "-" + uuid.uuid4().hex[:12])
    staging = Path(tempfile.mkdtemp(dir=BACKUPS))
    try:
        if kind == "site":
            archive = staging / "site.tar.gz"
            write_site_archive(source, archive)
        elif kind == "postgres":
            archive = staging / "database.dump"
            with archive.open("xb") as stream:
                postgres_run(["pg_dump", *POSTGRES_SOCKET, *POSTGRES_ARCHIVE, "-d", name], stdout=stream)
            verify_postgres(archive)
        else:
            archive = staging / "database.sql"
            with archive.open("xb") as stream:
                maria = bool(shutil.which("mariadb-dump"))
                dump = ["mariadb-dump" if maria else "mysqldump", "--protocol=socket",
                        "--single-transaction", "--quick", "--no-tablespaces", "--hex-blob", "--skip-triggers"]
                if not maria:
                    dump.append("--set-gtid-purged=OFF")
                run(dump + [name], stdout=stream, timeout=850)
        archive.chmod(0o600)
        metadata = dict(kind=kind, source=name, file=archive.name, digest=digest(archive))
        if kind == "site":
            metadata["siteVersion"] = 2
        (staging / "manifest.json").write_text(json.dumps(metadata))
        staging.rename(target)
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    return dict(backupID=target.name, message=f"Создана копия {name} · {target.name}")


def restore_backup(request):
    backup_store()
    key = request["name"]
    require(re.fullmatch(r"\d{8}-\d{6}-[a-f0-9]{12}", key), "Неизвестная копия.")
    folder = BACKUPS / key
    meta = read_manifest(folder)
    path = folder / meta["file"]
    require(digest(path) == meta["digest"], "Контрольная сумма не совпала. Восстановление остановлено.")
    if meta["kind"] == "site":
        return restore_site(path, meta.get("siteVersion"), request["action"] == "verify")
    if meta["kind"] == "postgres":
        verify_postgres(path)
        if request["action"] == "verify":
            return dict(message="SHA-256 совпадает. Архив PostgreSQL полностью прочитан.")
        require(request["target"] != meta["source"], "Для восстановления выберите новое имя базы PostgreSQL.")
        return restore_postgres(path, request["target"])
    if request["action"] == "verify":
        return dict(message="SHA-256 совпадает с контрольной суммой при создании.")
    name = request["target"]
    create_database(name)
    try:
        with path.open("rb") as stream:
            run([db_client(), "--protocol=socket", "--binary-mode", "--database", name],
                stdin=stream, timeout=850)
    except Problem:
        # Never overwrite or drop a database that could now contain unrelated writes.
        raise Problem(f"Импорт прерван. Новая база {name} может содержать часть данных. Проверьте её перед повтором.")
    return dict(message=f"Дамп восстановлен в новую базу {name}.")


def handle(req):
    action = req["action"]
    name = req.get("name", "")
    if action == "sites":
        return site_inventory()
    # A request from the old integration must never become a direct write.
    require(not req.get("isp") and not req.get("owner"), "Устаревший запрос. Обновите список.")
    if action in ("createSite", "editSite"):
        return configure_site(req)
    if action == "certificates":
        return certificate_inventory()
    if action in ("issue", "attach", "detach", "renew"):
        return update_tls(req)
    if action == "services":
        return services()
    if action == "control":
        return control(name, req["verb"])
    if action == "journal":
        return journal(name)
    if action == "databases":
        return databases()
    if action == "postgresDatabases":
        return dict(databases=[dict(name=n, count=0, size=0, actionable=True) for n in postgres_databases()])
    if action == "createDatabase":
        return create_database(name)
    if action == "tables":
        return database_details(name)
    if action == "grant":
        return grant_access(req)
    if action == "backups":
        return backup_list()
    if action == "backup":
        return create_backup(req["kind"], name, req.get("target", ""))
    if action in ("verify", "restore"):
        return restore_backup(req)
    raise Problem("Неизвестная операция.")


def main():
    os.environ["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"
    os.environ["LC_ALL"] = "C.UTF-8"
    os.umask(0o022)
    require(os.geteuid() == 0, "Для управления нужен вход под root.")
    req = json.loads(sys.stdin.buffer.readline(8192))
    if req["action"] in {"sites", "services", "journal", "databases", "postgresDatabases", "tables", "certificates", "backups", "verify"}:
        return handle(req)
    # Serialize mutations across app windows and clients on this server.
    with open("/run/serverboshqaruvi.lock", "a") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Problem("На сервере уже выполняется операция. Обновите список позже.")
        # Complete atomic config updates and rollback even if the SSH client leaves.
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        return handle(req)


if __name__ == "__main__":
    try:
        result = main()
    except Problem as error:
        result = dict(error=str(error))
    except Exception as error:
        result = dict(error=f"Операция прервана ({type(error).__name__}). Проверьте состояние сервера.")
    print(json.dumps(result, ensure_ascii=True))
