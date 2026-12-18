"""One request per SSH channel. Ubuntu 24.04, standard library only."""
import datetime
import time
import xml.etree.ElementTree as ET
from collections import defaultdict
import fcntl
import hashlib
import json
import os
from pathlib import Path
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
MGRCTL = Path("/usr/local/mgr5/sbin/mgrctl")
ISP_APACHE = re.compile(r"apache2-isp[-@]php([0-9])([0-9]+)")
ENABLED = ETC / "nginx/sites-enabled"
WEB = Path("/var/www")
CERTS = Path("/etc/letsencrypt/live")
BACKUPS = Path("/var/backups/serverboshqaruvi")
SERVICES = ("nginx", "apache2", "mysql", "mariadb", "redis-server", "certbot.timer")
DOMAIN = re.compile(r"(?=.{3,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?")
SYSTEM_DATABASES = {"mysql", "information_schema", "performance_schema", "sys"}
SYSTEMD = Path("/run/systemd/system").is_dir()


class Problem(Exception):
    pass


class UnconfirmedChange(Problem):
    """The panel may have received a mutation, but did not confirm its outcome."""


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


def nginx_config(domain, mode, active, certificate):
    root = document_root(domain)
    options = json.dumps([domain, mode, active, certificate], separators=(",", ":"))
    common = f"""    server_name {domain};
    root {root};
    location ~ ^/\\.well-known/acme-challenge/[A-Za-z0-9_-]+$ {{ try_files $uri =404; }}
"""
    if not active:
        locations = "    location / { return 503; }\n"
    else:
        index = "index.php index.html" if mode else "index.html"
        locations = f"    index {index};\n" + """\
    location ~ /\\. { deny all; }
    location / { try_files $uri $uri/ =404; }
"""
        if mode:
            locations += f"""    location ~ \\.php$ {{
        try_files $uri =404;
        include fastcgi.conf;
        fastcgi_pass unix:/run/php/php{mode}-fpm.sock;
    }}
"""
        locations += "    location ~* \\.php { return 404; }\n"
    content = f"# ServerBoshqaruvi {options}\nserver {{\n    listen 80;\n" + common
    if certificate:
        content += f"""    location / {{ return 301 https://{domain}$request_uri; }}
}}
server {{
    listen 443 ssl;
    ssl_certificate {CERTS}/{certificate}/fullchain.pem;
    ssl_certificate_key {CERTS}/{certificate}/privkey.pem;
""" + common
    return (content + locations + "}\n").encode()


def managed_config(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 16000:
        return None
    content = path.read_bytes()
    if not content.startswith(b"# ServerBoshqaruvi "):
        return None
    try:
        domain, mode, active, cert = json.loads(content.split(b"\n", 1)[0].split(b" ", 2)[2])
        if not (DOMAIN.fullmatch(domain) and config_path(domain) == path
                and re.fullmatch(r"(\d+\.\d+)?", mode) and type(active) is bool
                and re.fullmatch(r"[a-zA-Z0-9._-]*", cert) and cert not in (".", "..")):
            return None
        if content != nginx_config(domain, mode, active, cert):
            return None
        return dict(name=domain, path=str(document_root(domain)), engine="Nginx",
                    mode=mode, active=active, certificate=cert, managed=True)
    except (ValueError, TypeError, IndexError):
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
                   engine=" + ".join(sorted(group["engines"], reverse=True)), managed=False, active=True,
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
                    owned.update(aliases=[], tls=bool(cert), certs={str(CERTS / cert / "fullchain.pem")} if cert else set())
                    managed.append(owned)
                    continue
                raw = read_config(path)
                sections = nginx_servers(raw) if engine == "Nginx" else apache_servers(raw)
                initial_count = len(external)
                for config in sections:
                    if certificate_files is not None:
                        # Even the default virtual host may have a certificate and no DNS name.
                        certificate_files.update(config["ssl_certificate"] + config["sslcertificatefile"])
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
        if MGRCTL.exists() and files:
            labels = {Path(v).stem for v in files if Path(v).parent.parent == WEB / "httpd-cert"}
            if len(labels) == 1:
                site["certificate"] = labels.pop()
        if certificate_files is not None and site["managed"]:
            certificate_files.update(files)
        if details and files:
            for value in files:
                if value not in expiry:
                    expiry[value] = certificate_expiry(value)
            if all(expiry[value] is not None for value in files):
                site["expires"] = min(expiry[value] for value in files)
    return sorted(hosts, key=lambda x: (x["name"], x["path"]))


def sites_read_only():
    return MGRCTL.exists() or any(next(folder.glob(mask), None) is not None
                                   for folder, mask, _ in site_files() if folder.name == "vhosts")


def check_web_stack():
    require(not sites_read_only(), "Сайты доступны только для чтения.")
    require(ENABLED.is_dir() and shutil.which("nginx"), "Требуется Nginx с каталогом /etc/nginx/sites-enabled.")
    require(not any(Path(p).exists() for p in ("/usr/local/psa",
            "/usr/local/hestia", "/usr/local/cpanel", "/usr/local/vesta")),
            "Конфигурацией управляет другая панель. Измените сайт через неё.")
    require(WEB.resolve() == WEB and ENABLED.resolve() == ENABLED, "Проверка путей конфигурации не пройдена.")


def isp_call(function, *, change=False, **params):
    # Local API uses the SSH user's privileges. Never send a password or return raw panel XML.
    require(MGRCTL.is_file() and os.access(MGRCTL, os.X_OK), "Клиент ispmanager недоступен.")
    argv = [str(MGRCTL), "-m", "ispmgr", "-o", "xml", function]
    argv.extend(f"{key}={value}" for key, value in params.items())
    try:
        result = run(argv, check=False, timeout=90 if change else 12, stdin=subprocess.DEVNULL)
        root = ET.fromstring(result.stdout)
    except (Problem, OSError, ET.ParseError) as error:
        if change:
            raise UnconfirmedChange("Нет ответа ispmanager. Закройте форму и обновите список перед повтором.") from error
        raise Problem("API ispmanager не отвечает. Доступен только просмотр.") from error
    require(root.find(".//error") is None,
            f"ispmanager отклонил запрос {function}. Проверьте права и настройки панели.")
    valid = result.returncode == 0 and root.tag == "doc"
    if change and (not valid or root.find("ok") is None):
        raise UnconfirmedChange("ispmanager не подтвердил результат. Проверьте состояние в панели перед повтором.")
    require(valid, "Не удалось прочитать данные ispmanager. Доступен только просмотр.")
    return root


def isp_items(function):
    flags = {"active", "disabled", "suspended", "letsencrypt"}
    return [{field.tag: (field.text or ("on" if field.tag in flags else "")).strip() for field in node}
            for node in isp_call(function).findall("elem")]


def valid_owner(owner):
    return bool(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}", owner)) and owner != "root"


def isp_sites(sites):
    records = isp_items("webdomain")
    owners = set()
    for row in records:
        name = row.get("name", "").lower()
        owner = row.get("owner", "")
        if not DOMAIN.fullmatch(name) or not valid_owner(owner):
            continue
        owners.add(owner)
        matches = [s for s in sites if s["name"] == name]
        if len(matches) > 1 or sum(r.get("name", "").lower() == name for r in records) != 1:
            continue
        if matches:
            site = matches[0]
        else:
            site = dict(name=name, engine="ispmanager", aliases=[], path=clean_path(row.get("docroot", "")),
                        managed=False, tls=False, certificate="", mode="", active=True)
            sites.append(site)
        site["owner"] = owner
        site["managed"] = False
        if "active" in row or "disabled" in row or "suspended" in row:
            site["active"] = (row.get("active", "on") in ("on", "yes", "1", "true")
                              and row.get("disabled", "off") == "off" and row.get("suspended", "off") == "off")
            site["stateKnown"] = True
        if not site["mode"]:
            version = re.search(r"\b(\d+\.\d+)", row.get("php_version", ""))
            if version:
                site["mode"] = version[1]
        cert = row.get("ssl_cert", "")
        if cert and cert not in ("off", "ssl_not_used") and re.fullmatch(r"[\w.-]+", cert):
            site.update(certificate=cert, tls=True)
    try:
        owners.update(row["name"] for row in isp_items("user") if valid_owner(row.get("name", ""))
                      and row.get("disabled", "off") == "off")
    except Problem:
        if not owners:
            raise
    require(owners, "В ispmanager не найден доступный владелец сайта. Доступен только просмотр.")
    sites.sort(key=lambda site: site["name"])
    return sorted(owners)


def covers_domain(pattern, name):
    pattern = pattern.lower()
    return pattern == name or (pattern.startswith("*.") and name.partition(".")[2] == pattern[2:])


def isp_change(req):
    name, owner = req["name"].strip().lower(), req.get("owner", "")
    action = req["action"]
    require(DOMAIN.fullmatch(name) and valid_owner(owner), "Проверьте домен и владельца сайта.")
    sites = virtual_hosts()
    owners = isp_sites(sites)
    if action == "createSite":
        require(owner in owners, "Владелец не найден в ispmanager. Обновите список сайтов.")
        require(not any(covers_domain(d, name) for s in sites for d in [s["name"], *s["aliases"]]),
                "Домен уже используется сайтом или его псевдонимом.")
        isp_call("site.edit", change=True, site_name=name, site_owner=owner,
                 site_home="www/" + name, site_ssl_cert="ssl_not_used",
                 site_php_mode="php_not_used", lp_db_source="db_not_use", sok="ok")
        return dict(message=f"ispmanager подтвердил создание сайта {name}.")
    site = next((s for s in sites if s["name"] == name and s.get("owner") == owner), None)
    require(site, "Сайт или владелец изменился в ispmanager. Обновите список.")
    if action == "editSite":
        require(type(req.get("active")) is bool, "Укажите состояние публикации.")
        enabled = req["active"]
        isp_call("webdomain.resume" if enabled else "webdomain.suspend", change=True, elid=name)
        return dict(message=f"ispmanager подтвердил изменение публикации {name}.")

    # Check the current binding via the panel before any SSL mutation.
    form = isp_call("site.edit", elid=name)
    require(form.findtext("site_name", "").lower() == name and form.findtext("site_owner", owner) == owner,
            "ispmanager не подтвердил домен и владельца.")
    current = form.findtext("site_ssl_cert")
    require(current is not None, "Панель не сообщила текущую настройку SSL.")
    current = "" if current in ("", "off", "ssl_not_used") else current
    require(current == req.get("previous", "") and (not site["certificate"] or site["certificate"] == current),
            "Привязка сертификата изменилась или не определена. Обновите список.")
    if action == "detach":
        require(current and form.findtext("site_hsts") != "on",
                "Проверьте текущую привязку SSL и политику HSTS в ispmanager.")
        isp_call("site.edit", change=True, elid=name, site_name=name,
                 site_ssl_cert="ssl_not_used", site_redirect_http="off", sok="ok")
        return dict(message="ispmanager подтвердил отключение HTTPS. Сертификат сохранён.")

    inventory = certificate_inventory()
    require(inventory.get("isp") and not inventory["readOnly"], "Не удалось проверить сертификаты ispmanager.")
    eligible = [c for c in inventory["certificates"] if c.get("owner") == owner and c.get("selectable")
                and any(covers_domain(d, name) for d in c["domains"])]
    if action == "issue":
        mail = req.get("email", "")
        require(req.get("terms") is True and len(mail) <= 254
                and re.fullmatch(r"[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", mail),
                "Укажите почту и подтвердите согласие с условиями Let’s Encrypt.")
        require(not any(r.get("owner") == owner and r.get("name") == name + "_le"
                        for r in isp_items("sslcert")), "В ispmanager уже есть сертификат с этим именем.")
        require(not current and not site["tls"] and not inventory["skipped"]
                and not any(c.get("owner") == owner and c["expires"] > time.time()
                            and any(covers_domain(d, name) for d in c["domains"])
                            for c in inventory["certificates"]),
                "Сначала проверьте существующие сертификаты и доступность всех файлов.")
        isp_call("letsencrypt.generate", change=True, domain_name=name, domain=name,
                 username=owner, email=mail, name=name + "_csr", crtname=name + "_le", keylen="3072",
                 enable_cert="on", wildcard="off", dns_check="off", skip_check_a_record="off", sok="ok")
        return dict(message="ispmanager принял заявку Let’s Encrypt. Проверьте результат выпуска после обновления.")
    if action == "attach":
        match = next((c for c in eligible if c["id"] == req.get("certificateID")
                      and c["name"] == req.get("certificate") and c["starts"] <= time.time() < c["expires"]), None)
        require(match, "Домен, владелец, отпечаток или срок сертификата не совпадает.")
        isp_call("site.edit", change=True, elid=name, site_name=name, site_ssl_cert=match["name"], sok="ok")
        return dict(message="ispmanager подтвердил привязку сертификата.")
    require(action == "renew" and current and any(c["name"] == current and c.get("renewable")
            and c["id"] == req.get("certificateID") for c in eligible),
            "Не удалось подтвердить выбранный сертификат Let’s Encrypt.")
    isp_call("letsencrypt.check.update", change=True, force_update="yes", cert_name=current, user_name=owner)
    return dict(message="ispmanager принял запрос продления. Проверьте результат в списке сертификатов.")


def site_inventory():
    skipped = []
    sites = virtual_hosts(details=True, skipped=skipped)
    response = dict(sites=sites, modes=[], skipped=len(skipped), warning="", readOnly=True, isp=MGRCTL.exists())
    try:
        if response["isp"]:
            response["owners"] = isp_sites(sites)
        else:
            check_web_stack()
            response["modes"] = php_modes()
        response["readOnly"] = False
    except Problem as error:
        response["warning"] = str(error)
        if not sites_read_only():
            # External sites remain browsable when this server has no supported Nginx.
            response["readOnly"] = False
            response["modes"] = php_modes()
    return response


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


def apply_site(site, create=False):
    check_web_stack()
    name = site["name"]
    path = config_path(name)
    previous = None
    current = nginx_dump()
    if create:
        hosts = {domain for item in virtual_hosts() for domain in [item["name"], *item["aliases"]]}
        for group in re.findall(r"(?m)^\s*server_name\s+([^;{}]+);", current):
            hosts.update(item.strip('"').lower() for item in group.split())
        require(name not in hosts and not os.path.lexists(path), "Домен или файл конфигурации уже используется.")
    else:
        require(managed_config(path), "Файл изменился вне приложения.")
        previous = path.read_bytes()
    body = nginx_config(name, site["mode"], site["active"], site["certificate"])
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
    mode = request.get("mode", "")
    require(not mode or mode in php_modes(), "Выбранный сокет PHP-FPM недоступен.")
    create = request["action"] == "createSite"
    if create:
        site = dict(name=name, mode=mode, active=True, certificate="")
    else:
        site = managed_site(name)
        site.update(mode=mode, active=request["active"])
        require(type(site["active"]) is bool, "Неизвестный режим сайта.")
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


def certificate_inventory():
    require(shutil.which("openssl"), "Для чтения сертификатов нужен OpenSSL.")
    references = set()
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
    for value in sorted(references):
        paths.setdefault(value, Path(value).stem)

    isp = MGRCTL.exists()
    response = dict(readOnly=True, isp=isp, sites=sites, certbot=bool(shutil.which("certbot")))
    panel_certs = {}
    try:
        if isp:
            isp_sites(sites)
            panel_certs = {(r.get("owner"), r.get("name")): r for r in isp_items("sslcert")}
            for site in sites:
                if not site.get("owner") or site["certificate"] or (not site["tls"] and site["engine"] != "ispmanager"):
                    continue
                # webdomain can omit the certificate when it is set through an include.
                form = isp_call("site.edit", elid=site["name"])
                if (form.findtext("site_name", "").lower() == site["name"]
                        and form.findtext("site_owner", site["owner"]) == site["owner"]):
                    label = form.findtext("site_ssl_cert", "")
                    if (site["owner"], label) in panel_certs:
                        site.update(certificate=label, tls=True)
        else:
            check_web_stack()
        response["readOnly"] = False
    except Problem as error:
        response["warning"] = str(error)
    seen = set()
    certificates = {}
    for value, label in paths.items():
        path = public_certificate_path(value)
        if path is None:
            skipped.append(value)
            continue
        if path in seen:
            continue
        seen.add(path)
        try:
            cert = certificate_info(path)
        except (OSError, Problem, ValueError, OverflowError):
            skipped.append(value)
            continue
        cert["name"] = label
        if isp and Path(value).parent.parent == WEB / "httpd-cert":
            owner = Path(value).parent.name
            row = panel_certs.get((owner, label))
            cert["owner"] = owner
            cert["selectable"] = bool(row and re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]{0,252}", label))
            cert["renewable"] = bool(row and (row.get("letsencrypt") == "on"
                                      or "letsencrypt" in re.sub("[^a-z]", "", row.get("type", "").lower())))
        elif not isp and Path(value).parent.parent == CERTS:
            cert["selectable"] = (Path(value).name == "fullchain.pem" and not Path(value).parent.is_symlink()
                                  and bool(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]*", label)))
            cert["renewable"] = response["certbot"]
        if cert.get("selectable") or cert["id"] not in certificates:
            certificates[cert["id"]] = cert
    items = sorted(certificates.values(), key=lambda cert: (cert["expires"], cert["name"], cert["id"]))
    response.update(certificates=items, skipped=len(skipped))
    return response


def available_certificates():
    # Check private key availability only during an explicitly requested change.
    result = []
    for folder in sorted(CERTS.glob("*")):
        if (not folder.is_dir() or folder.is_symlink()
                or not re.fullmatch(r"[A-Za-z0-9._-]+", folder.name)):
            continue
        cert = folder / "fullchain.pem"
        key = folder / "privkey.pem"
        if not cert.is_file() or not key.is_file():
            continue
        info = run(["openssl", "x509", "-in", str(cert), "-noout", "-enddate", "-ext",
                    "subjectAltName"], check=False)
        if info.returncode:
            continue
        match = re.search(r"notAfter=(.+)", info.stdout)
        if not match:
            continue
        result.append(dict(name=folder.name, expires=ssl.cert_time_to_seconds(match.group(1)),
                           domains=re.findall(r"DNS:([^,\s]+)", info.stdout)))
    return result


def update_tls(request):
    check_web_stack()
    name = request["name"]
    site = managed_site(name)
    action = request["action"]
    if "previous" in request:
        require(site["certificate"] == request["previous"], "Привязка SSL изменилась. Обновите список.")
    if action == "detach":
        require(site["certificate"], "Сайт уже работает по HTTP.")
        site["certificate"] = ""
        return apply_site(site)
    cert = request.get("certificate", "")
    if action in ("attach", "renew") and "certificateID" in request:
        selected = cert if action == "attach" else site["certificate"]
        require(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9._-]*", selected), "Проверьте имя сертификата.")
        path = public_certificate_path(str(CERTS / selected / "fullchain.pem"))
        require(path, "Сертификат недоступен. Обновите список.")
        try:
            details = certificate_info(path)
        except (OSError, ValueError, OverflowError):
            raise Problem("Сертификат не читается. Обновите список.")
        require(details["id"] == request["certificateID"], "Сертификат изменился. Обновите список.")
        require(action == "renew" or details["starts"] <= time.time() < details["expires"],
                "Сертификат недействителен на текущую дату.")
    if action == "issue":
        mail = request["email"]
        require(re.fullmatch(r"[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", mail)
                and len(mail) <= 254, "Проверьте адрес электронной почты.")
        require(request.get("terms") is True, "Требуется согласие с условиями Let's Encrypt.")
        require(not site["certificate"] and not os.path.lexists(CERTS / name)
                and not (CERTS.parent / "renewal" / (name + ".conf")).exists(),
                "Сертификат уже существует. Используйте подключение или продление.")
        run(["certbot", "certonly", "--non-interactive", "--webroot", "-w", site["path"],
             "-d", name, "--cert-name", name, "--email", mail, "--agree-tos",
             "--server", "https://acme-v02.api.letsencrypt.org/directory"], timeout=240)
        cert = name
    elif action == "renew":
        cert = site["certificate"]
        require(cert and cert == name, "Для общего сертификата используйте его исходный способ продления.")
        run(["certbot", "renew", "--non-interactive", "--cert-name", cert], timeout=240)
    require(cert in [item["name"] for item in available_certificates()], "Сертификат или закрытый ключ недоступен.")
    file = str(CERTS / cert / "fullchain.pem")
    run(["openssl", "x509", "-in", file, "-checkend", "0", "-noout"])
    match = run(["openssl", "x509", "-in", file, "-checkhost", name, "-noout"]).stdout
    require("does match certificate" in match, "Сертификат не подходит для выбранного домена.")
    site["certificate"] = cert
    result = apply_site(site)
    if action == "renew":
        return dict(message="Certbot проверил срок и выполнил продление при необходимости. Nginx перечитал сертификат.")
    return result


def database_actionable(name):
    return bool(re.fullmatch(r"[A-Za-z0-9_]{1,64}", name)) and name.lower() not in SYSTEM_DATABASES


def identifier(name):
    require(database_actionable(name),
            "Имя базы должно содержать от 1 до 64 латинских букв, цифр или знаков подчёркивания.")
    return chr(96) + name + chr(96)


def sql(statement):
    proc = run(["mysql", "--protocol=socket", "--batch", "--skip-column-names", "--connect-timeout=6"],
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
    tables = sql("SHOW FULL TABLES FROM " + existing_database(name))
    access = sql("SELECT DISTINCT GRANTEE FROM information_schema.SCHEMA_PRIVILEGES "
                 f"WHERE REPLACE(TABLE_SCHEMA, CHAR(92), '')='{name}'")
    return dict(detail="Прямые права на базу\n" + ("\n".join(access) or "Нет отдельных назначений")
                + "\n\nТаблицы и представления\n" + ("\n".join(tables) or "База пуста"))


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
                              source=content["source"], size=(folder / content["file"]).stat().st_size))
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
    require(isinstance(content, dict) and content.get("kind") in ("site", "database")
            and content.get("file") == ("site.tar.gz" if content["kind"] == "site" else "database.sql")
            and isinstance(content.get("source"), str) and content["source"]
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


def create_backup(kind, name, requested):
    if kind == "site":
        require(not sites_read_only(), "Сайты доступны только для чтения.")
        source = site_source(name, requested)
    elif kind == "database":
        existing_database(name)
    else:
        raise Problem("Неизвестный тип копии.")
    backup_store(create=True)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M%S")
    target = BACKUPS / (stamp + "-" + uuid.uuid4().hex[:12])
    staging = Path(tempfile.mkdtemp(dir=BACKUPS))
    try:
        if kind == "site":
            archive = staging / "site.tar.gz"
            run(["tar", "--one-file-system", "-czf", str(archive), "-C", source, "."], timeout=850)
        else:
            archive = staging / "database.sql"
            with archive.open("xb") as stream:
                run(["mysqldump", "--protocol=socket", "--single-transaction", "--quick",
                     "--no-tablespaces", "--hex-blob", "--skip-triggers", "--set-gtid-purged=OFF",
                     name], stdout=stream, timeout=850)
        archive.chmod(0o600)
        metadata = dict(kind=kind, source=name, file=archive.name, digest=digest(archive))
        (staging / "manifest.json").write_text(json.dumps(metadata))
        staging.rename(target)
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    return dict(message=f"Создана копия {name} · {target.name}")


def restore_backup(request):
    backup_store()
    key = request["name"]
    require(re.fullmatch(r"\d{8}-\d{6}-[a-f0-9]{12}", key), "Неизвестная копия.")
    folder = BACKUPS / key
    meta = read_manifest(folder)
    path = folder / meta["file"]
    require(digest(path) == meta["digest"], "Контрольная сумма не совпала. Восстановление остановлено.")
    if request["action"] == "verify":
        return dict(message="SHA-256 совпадает с контрольной суммой при создании.")
    if meta["kind"] == "site":
        dest = Path(tempfile.mkdtemp(prefix="restore-", dir=BACKUPS))
        try:
            with tarfile.open(path, "r:gz") as archive:
                require(hasattr(tarfile, "data_filter"), "Для безопасной распаковки обновите Python 3.")
                archive.extractall(dest, filter="data")
        except Exception:
            shutil.rmtree(dest)
            raise Problem("Не удалось безопасно распаковать архив сайта.")
        return dict(message=f"Копия распакована в {dest}", folder=str(dest))
    name = request["target"]
    create_database(name)
    try:
        with path.open("rb") as stream:
            run(["mysql", "--protocol=socket", "--binary-mode", "--database", name],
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
    if action in ("createSite", "editSite", "attach", "issue", "renew", "detach"):
        if req.get("isp"):
            require(MGRCTL.is_file(), "Панель ispmanager недоступна.")
            return isp_change(req)
        require(not MGRCTL.exists(), "Изменения на этом сервере доступны только через API ispmanager.")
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
    if req["action"] in {"sites", "services", "journal", "databases", "tables", "certificates", "backups", "verify"}:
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
        result = dict(error=str(error), unconfirmed=isinstance(error, UnconfirmedChange))
    except Exception as error:
        result = dict(error=f"Операция прервана ({type(error).__name__}). Проверьте состояние сервера.")
    print(json.dumps(result, ensure_ascii=True))
