"""Cloudflare DNS and a dedicated Docker Mailserver instance on a managed host."""
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import subprocess
import tempfile
import time
import urllib.parse


def _require(ok, message):
    if not ok:
        raise ValueError(message)


def _field(key, title, kind="text", *, value="", options=(), optional=False):
    return dict(key=key, title=title, kind=kind, value=value, options=list(options), optional=optional)


def _action(identifier, title, hint, fields):
    return dict(id=identifier, title=title, hint=hint, fields=fields)


def _domain(raw, record=False):
    name = raw.strip().lower().removesuffix(".")
    labels = name.split(".")
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    _require(len(name) <= 253 and len(labels) >= 2 and not labels[-1].isdigit()
             and all(re.fullmatch(label, x) or (record and i == 0 and x == "*")
                     or (record and re.fullmatch(r"_[a-z0-9_-]{1,62}", x))
                     for i, x in enumerate(labels)),
             "Проверьте полное доменное имя. Для международных имён используйте Punycode.")
    return name


def _number(raw, low, high, title):
    _require(re.fullmatch(r"[0-9]{1,10}", raw) and low <= int(raw) <= high,
             f"{title}. Укажите целое число от {low} до {high}.")
    return int(raw)


# Only a fixed HTTPS origin is allowed. No redirects, proxies or API credentials on disk.
_TYPES = ("A", "AAAA", "CNAME", "MX", "TXT", "NS")
_DNS_HINT = ("Токен с правом чтения зоны и нужными правами DNS передаётся через SSH "
             "на выбранный сервер и оттуда в Cloudflare. В приложении он не сохраняется.")


def _dns_actions():
    zone = [_field("zone", "Домен зоны"), _field("zoneID", "ID зоны Cloudflare"),
            _field("token", "API Token Cloudflare", "secret")]
    key = [_field("name", "Полное имя записи или @"), _field("type", "Тип", "choice", value="A", options=_TYPES)]
    identity = [_field("recordID", "ID записи из списка"), _field("version", "Версия из списка")]
    params = [_field("content", "Значение записи"), _field("ttl", "TTL в секундах, 1 для авто", value="1"),
              _field("priority", "Приоритет, только для MX", optional=True),
              _field("proxy", "Прокси для A, AAAA и CNAME", "choice", value="Только DNS",
                     options=["Только DNS", "Cloudflare"])]
    return [
        _action("dnsList", "Записи Cloudflare", _DNS_HINT,
                zone + [_field("name", "Полное имя, @ или все записи", optional=True),
                        _field("page", "Страница по 20 записей", value="1")]),
        _action("dnsAdd", "Добавить запись DNS", "Публикует новую запись в указанной зоне. " + _DNS_HINT,
                zone + key + params),
        _action("dnsEdit", "Изменить запись DNS", "Заменяет значение, TTL, прокси и приоритет. "
                "Меняется маршрут трафика. Сначала получите свежую версию записи. " + _DNS_HINT,
                zone + key + identity + params),
        _action("dnsDelete", "Удалить запись DNS", "Удаляет указанную запись в зоне. "
                "Сайт или почта могут стать недоступными. " + _DNS_HINT, zone + key + identity)
    ]


def _cf(token, method, path, payload=None):
    conn = http.client.HTTPSConnection("api.cloudflare.com", timeout=18, context=ssl.create_default_context())
    try:
        conn.request(method, "/client/v4/zones/" + path, json.dumps(payload) if payload else None,
                     {"Authorization": "Bearer " + token, "Content-Type": "application/json"})
        with conn.getresponse() as response:
            if response.status in (401, 403):
                raise ValueError("Проверьте токен Cloudflare, права доступа к зоне и DNS.")
            if response.status in (409, 400):
                raise ValueError("Cloudflare отклонил запись. Проверьте значение и конфликты имён.")
            _require(200 <= response.status < 300,
                     f"Ответ Cloudflare HTTP {response.status}. Обновите список перед повтором.")
            result = json.loads(response.read(1024 * 1024 + 1))
            _require(isinstance(result, dict) and result.get("success") is True and "result" in result,
                     "Ответ Cloudflare не подтверждает операцию. Обновите список перед повтором.")
            return result
    except (http.client.HTTPException, OSError, UnicodeError, json.JSONDecodeError):
        raise ValueError("Нет подтверждённого ответа Cloudflare. Проверьте записи перед повтором.") from None
    finally:
        conn.close()


def _version(item):
    return hashlib.sha256(json.dumps(item, sort_keys=True).encode()).hexdigest()[:16]


def _record_data(values, kind):
    raw = values["content"].strip()
    _require(values["token"] not in raw, "Значение записи не должно включать API Token.")
    _require(0 < len(raw.encode()) <= 4096 and raw.isprintable(), "Введите значение записи в одну строку.")
    if kind in ("A", "AAAA"):
        try:
            address = ipaddress.ip_address(raw)
        except ValueError:
            raise ValueError("Значение должно быть IP-адресом.") from None
        _require("%" not in raw and address.version == (4 if kind == "A" else 6), "Неверное семейство IP.")
        raw = str(address)
    elif kind != "TXT":
        raw = _domain(raw)
    ttl = _number(values["ttl"], 1, 86400, "TTL")
    _require(ttl == 1 or ttl >= 60, "Для автоматического TTL используйте 1, иначе минимум 60 секунд.")
    data = dict(content=raw, ttl=ttl)
    proxy = values["proxy"] == "Cloudflare"
    if kind in ("A", "AAAA", "CNAME"):
        _require(not proxy or ttl == 1, "Для прокси Cloudflare нужен автоматический TTL.")
        data["proxied"] = proxy
    else:
        _require(not proxy, "Для этого типа доступен только DNS.")
    if kind == "MX":
        data["priority"] = _number(values.get("priority", ""), 0, 65535, "Приоритет MX")
    else:
        _require(not values.get("priority"), "Приоритет применяется только к MX.")
    return data


def _dns(action, values):
    zone = _domain(values["zone"])
    zid = values["zoneID"]
    token = values["token"]
    _require(re.fullmatch(r"[a-f0-9]{32}", zid), "Нужен ID зоны из Cloudflare.")
    _require(re.fullmatch(r"[A-Za-z0-9_.-]{16,256}", token), "Проверьте формат API Token.")
    raw = values.get("name", "").strip()
    name = zone if raw == "@" else _domain(raw, record=True) if raw else ""
    _require((action == "dnsList" and not name) or name == zone or name.endswith("." + zone),
             "Укажите полное имя внутри выбранной зоны или @.")
    path = zid + "/dns_records"
    target = _cf(token, "GET", zid)["result"]
    _require(isinstance(target, dict) and target.get("id") == zid and target.get("name") == zone,
             "ID зоны не соответствует выбранному домену.")
    if action == "dnsList":
        page = _number(values["page"], 1, 999999, "Страница")
        query = {"page": page, "per_page": 20, "order": "name"}
        if name:
            query["name"] = name
        items = _cf(token, "GET", path + "?" + urllib.parse.urlencode(query))["result"]
        _require(isinstance(items, list) and all(isinstance(i, dict) for i in items), "Ошибка списка DNS.")
        lines = [f"{zone} · страница {page} · записей {len(items)}"]
        for item in items:
            owner = _domain(item.get("name", ""), record=True)
            _require((owner == zone or owner.endswith("." + zone)) and (not name or owner == name),
                     "В ответе есть записи за пределами запроса.")
            fields = [f"{owner} · {item.get('type')} · TTL {item.get('ttl')}"]
            if item.get("priority") is not None:
                fields.append("MX " + str(item["priority"]))
            if item.get("proxied"):
                fields.append("Прокси Cloudflare")
            lines.extend([" · ".join(fields), str(item.get("content", "")),
                          f"ID {item.get('id')} · версия {_version(item)}", ""])
        return "\n".join(lines).replace(token, "•••")
    kind = values["type"]
    body = None if action == "dnsDelete" else _record_data(values, kind)
    if action == "dnsAdd":
        method = "POST"
        body.update(name=name, type=kind)
    else:
        identifier = values["recordID"]
        _require(re.fullmatch(r"[a-f0-9]{32}", identifier), "Проверьте ID записи.")
        path += "/" + identifier
        current = _cf(token, "GET", path)["result"]
        _require(isinstance(current, dict) and current.get("id") == identifier and current.get("name") == name
                 and current.get("type") == kind and _version(current) == values["version"],
                 "Запись изменилась или не совпадает с выбором. Обновите список DNS.")
        method = "DELETE" if body is None else "PATCH"
    result = _cf(token, method, path, body)["result"]
    _require(isinstance(result, dict) and result.get("id")
             and (method == "POST" or result["id"] == values["recordID"])
             and (method == "DELETE" or (result.get("type") == kind and result.get("name") == name)),
             "Не удалось подтвердить результат. Обновите список DNS.")
    verb = {"POST": "добавил", "PATCH": "изменил", "DELETE": "удалил"}[method]
    return f"Cloudflare {verb} запись {name} · {kind}. Обновите список для проверки."


# One dedicated DMS file provisioner. Never adopt an existing mail stack.
_MAIL = Path("/var/lib/serverboshqaruvi/mail")
_LE = Path("/etc/letsencrypt")
# Official multi-platform manifest for Docker Mailserver 17.0.0.
_IMAGE = ("ghcr.io/docker-mailserver/docker-mailserver@"
          "sha256:38b84af8852c578a9a1cc8a5fbd5f2c9b6caddfac7048d0c2b46b4d2f5b122b7")
_CONTAINER = "serverboshqaruvi-mail"
_LABEL = "uz.serverboshqaruvi.mail"
_ACCOUNTS = "postfix-accounts.cf"
_QUOTAS = "dovecot-quotas.cf"
_PORTS = (25, 587, 993)
_SIEVE_MARK = "# ServerBoshqaruvi vacation v1\n"
_CRYPT = r"\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}"

# DMS 17 includes clamd but not the clamdscan client. Reuse the resident engine
# instead of loading another copy of the signature database for each scan.
# Runs as the unprivileged mailbox owner inside our pinned container.
_CLAMD_CLIENT = r"""
import os, socket, stat, sys, time

def request(descriptor=None):
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(30)
        client.connect("/var/run/clamav/clamd.ctl")
        if descriptor is None:
            client.sendall(b"zPING\0")
        else:
            client.sendall(b"zFILDES\0")
            socket.send_fds(client, [b"x"], [descriptor])
        answer = bytearray()
        while not answer.endswith(b"\0"):
            part = client.recv(1024)
            if not part or len(answer) > 4096:
                sys.exit(2)
            answer.extend(part)
        return answer[:-1]

def incomplete(_):
    sys.exit(2)

if request() != b"PONG":
    sys.exit(2)
if len(sys.argv) == 1:
    sys.exit(0)
folder = sys.argv[1]
if not os.path.isdir(folder) or os.path.realpath(folder) != folder:
    sys.exit(2)
deadline = time.monotonic() + 840
for _, dirs, files, parent in os.fwalk(folder, onerror=incomplete, follow_symlinks=False):
    for name in files:
        if time.monotonic() >= deadline:
            sys.exit(2)
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                sys.exit(2)
            answer = request(fd)
        finally:
            os.close(fd)
        if answer.endswith(b" FOUND"):
            sys.exit(10)
        if not answer.endswith(b": OK"):
            sys.exit(2)
"""


def _clamd(*paths):
    return _docker("exec", "--user", "docker", _CONTAINER, "python3", "-I", "-c",
                   _CLAMD_CLIENT, *paths, timeout=900 if paths else 35)


def _run(args, *, stdin=b"", timeout=15):
    try:
        return subprocess.run(args, input=stdin, capture_output=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError("Системная команда почты не завершилась. Проверьте состояние перед повтором.") from None


def _docker(*args, timeout=15):
    return _run(["docker", "--host=unix:///var/run/docker.sock", *args], timeout=timeout)


def _image_available():
    if not shutil.which("docker"):
        return False
    stored = _docker("image", "inspect", "--format", "{{json .RepoDigests}}", _IMAGE)
    return stored.returncode == 0 and _IMAGE.encode() in stored.stdout


def _fetch_image():
    _require(not _image_available(), "Почтовый образ уже загружен.")
    status = _docker("image", "pull", _IMAGE, timeout=1080)
    _require(not status.returncode and _image_available(),
             "Не удалось подтвердить образ. Проверьте локальный Docker, доступ к ghcr.io и место на диске.")
    return "Docker Mailserver 17.0.0 загружен по SHA-256. Новый контейнер не запускался."


def _state(domain):
    result = _docker("container", "ls", "--all", "--filter", f"name=^/{_CONTAINER}$",
                     "--format", "{{.ID}}", "--no-trunc")
    _require(not result.returncode, "Проверьте доступность локального Docker.")
    identifier = result.stdout.decode().strip()
    if not identifier:
        return "absent"
    _require(re.fullmatch(r"[0-9a-f]{64}", identifier), "Не удалось определить почтовый контейнер.")
    # 'docker ps' may replace an immutable digest with a short image ID or tag.
    details = _docker("container", "inspect", "--format",
                      '{{.State.Status}} {{.Config.Image}} {{index .Config.Labels "' + _LABEL + '"}}', identifier)
    fields = details.stdout.decode().split()
    _require(not details.returncode and len(fields) == 3 and fields[1:] == [_IMAGE, domain],
             "Контейнер с таким именем не принадлежит этой конфигурации.")
    return fields[0]


def _box(raw, domain):
    address = raw.strip().lower()
    local, _, suffix = address.partition("@")
    _require(suffix == domain and re.fullmatch(r"[a-z0-9][a-z0-9_.-]{0,63}", local)
             and ".." not in local and not local.endswith(".") and len(address) <= 254,
             "Введите полный адрес ящика выбранного домена.")
    return address


def _quota(raw):
    return _number(raw, 1, 1048576, "Квота в МиБ") * 1024 * 1024


def _password_hash(value):
    _require(12 <= len(value) and len(value.encode()) <= 128 and value.isprintable() and value == value.strip(),
             "Для ящика нужен пароль из 12 и более печатных символов до 128 байт без пробелов по краям.")
    result = _run(["openssl", "passwd", "-6", "-stdin"], stdin=(value + "\n").encode())
    digest = result.stdout.strip()
    _require(not result.returncode and re.fullmatch(_CRYPT.encode(), digest),
             "Не удалось подготовить пароль ящика.")
    return "{SHA512-CRYPT}" + digest.decode("ascii")


def _read(path):
    _require(path.resolve() == path and path.is_file() and path.stat().st_size <= 1024 * 1024,
             "Проверьте файлы отдельной почтовой службы.")
    return path.read_text(encoding="utf-8")


def _write(path, text):
    _require(path.parent.resolve() == path.parent and not path.is_symlink(),
             "Путь к конфигурации почты изменился.")
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8", delete=False) as tmp:
        try:
            tmp.write(text)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, path)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def _mail_data():
    domain = _domain(_read(_MAIL / "domain").strip())
    accounts, quotas = {}, {}
    config = _MAIL / "config"
    for line in _read(config / _ACCOUNTS).splitlines():
        user, _, encoded = line.partition("|")
        user = _box(user, domain)
        _require(user not in accounts and re.fullmatch(r"\{SHA512-CRYPT\}" + _CRYPT, encoded),
                 "Обнаружен внешний формат ящиков. Изменения остановлены.")
        accounts[user] = encoded
    for line in _read(config / _QUOTAS).splitlines():
        user, _, size = line.partition(":")
        user = _box(user, domain)
        _require(user not in quotas and re.fullmatch(r"[0-9]{1,13}", size)
                 and 1 <= int(size) <= 2**40 and int(size) % 1048576 == 0, "Проверьте формат квот.")
        quotas[user] = int(size)
    _require(accounts.keys() == quotas.keys() and accounts, "Списки ящиков и квот расходятся.")
    return domain, accounts, quotas


def _store(config, accounts, quotas):
    limits = config / _QUOTAS
    previous = _read(limits) if limits.exists() else ""
    _write(limits, "".join(f"{addr}:{size}\n" for addr, size in quotas.items()))
    try:
        _write(config / _ACCOUNTS, "".join(f"{addr}|{pw}\n" for addr, pw in accounts.items()))
    except Exception:
        _write(limits, previous)
        raise


def _prepare(values):
    domain = _domain(values["domain"])
    _domain("mail." + domain)
    box = _box(values["address"], domain)
    quota = _quota(values["quota"])
    encoded = _password_hash(values["password"])
    _require(_MAIL.resolve() == _MAIL and not os.path.lexists(_MAIL), "Каталог почты уже существует.")
    _MAIL.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=_MAIL.parent) as name:
        temp = Path(name)
        for directory in ("config", "mail", "state", "logs"):
            (temp / directory).mkdir(mode=0o700)
        _write(temp / "domain", domain + "\n")
        _store(temp / "config", {box: encoded}, {box: quota})
        temp.rename(_MAIL)
    return f"Подготовлены {domain} и ящик {box}. Выполните запуск после настройки DNS и TLS."


def _tls(host):
    live = _LE / "live" / host
    archive = _LE / "archive" / host
    _require(live.resolve() == live and live.is_dir() and archive.resolve() == archive and archive.is_dir(),
             f"Установите сертификат Let’s Encrypt для {host} и проверьте папки live и archive.")
    for file in ("cert.pem", "chain.pem", "fullchain.pem", "privkey.pem"):
        path = live / file
        _require(path.is_file() and path.resolve().parent == archive, "Проверьте пути файлов сертификата почты.")
    verify = _run(["openssl", "verify", "-purpose", "sslserver", "-verify_hostname", host,
                   "-untrusted", str(live / "chain.pem"), str(live / "cert.pem")])
    _require(not verify.returncode and (live / "fullchain.pem").read_bytes().strip() ==
             (live / "cert.pem").read_bytes().strip() + b"\n" + (live / "chain.pem").read_bytes().strip(),
             "Проверьте доверие к сертификату, срок, имя сервера и цепочку.")
    public = _run(["openssl", "x509", "-in", str(live / "cert.pem"), "-pubkey", "-noout"])
    actual = _run(["openssl", "pkey", "-in", str(live / "privkey.pem"), "-pubout", "-passin", "stdin"], stdin=b"\n")
    _require(not public.returncode and not actual.returncode and actual.stdout and actual.stdout == public.stdout,
             "Не удалось подтвердить соответствие сертификата и ключа.")
    return live, archive


def _launch(domain):
    host = "mail." + domain
    _require(_image_available(), "Нет предварительно загруженного образа " + _IMAGE)
    _require(_state(domain) == "absent", "Контейнер уже существует. Проверьте состояние.")
    live, archive = _tls(host)
    for port in _PORTS:
        try:
            with socket.socket() as listener:
                listener.bind(("0.0.0.0", port))
        except OSError:
            raise ValueError(f"Порт {port} занят или недоступен. Существующая служба сохранена.") from None
    flags = ["run", "--detach", "--pull=never", "--restart=unless-stopped", "--name", _CONTAINER,
             "--label", _LABEL + "=" + domain, "--hostname", host, "--stop-timeout=60"]
    for port in _PORTS:
        flags += ["--publish", f"{port}:{port}"]
    for folder, target in (("config", "/tmp/docker-mailserver"), ("mail", "/var/mail"),
                           ("state", "/var/mail-state"), ("logs", "/var/log/mail")):
        path = _MAIL / folder
        _require(path.is_dir() and path.resolve() == path, "Изменена структура каталогов почты.")
        flags += ["--mount", f"type=bind,src={path},dst={target}"]
    for path in (live, archive):
        flags += ["--mount", f"type=bind,src={path},dst={path},readonly"]
    for option in ("SSL_TYPE=manual", f"SSL_CERT_PATH={live}/fullchain.pem", f"SSL_KEY_PATH={live}/privkey.pem",
                   "PERMIT_DOCKER=none", "SPOOF_PROTECTION=1", "ENABLE_QUOTAS=1",
                   "ENABLE_CLAMAV=1", "ENABLE_AMAVIS=1", "ENABLE_UPDATE_CHECK=0"):
        flags += ["--env", option]
    result = _docker(*flags, _IMAGE, timeout=120)
    _require(not result.returncode, "Не удалось запустить почту. Проверьте Docker, порты и журнал контейнера.")
    return _health(domain, wait=True)


def _health(domain, wait=False):
    deadline = time.monotonic() + (75 if wait else 0)
    while True:
        _require(_state(domain) == "running", "Почтовая служба не запущена. Проверьте Docker и журнал.")
        ok = not _docker("exec", _CONTAINER, "dms-healthcheck", timeout=30).returncode
        scanner = not _clamd().returncode
        if (ok and scanner) or time.monotonic() >= deadline:
            break
        time.sleep(3)
    return ("Контейнер запущен. " + ("Проверка DMS прошла. " if ok else "Готовность DMS не подтверждена. ")
            + ("ClamAV отвечает." if scanner else "ClamAV ещё не готов. Проверьте загрузку сигнатур.")
            + " Внешняя доставка не проверялась.")


def _vacation(address, values):
    reply = _MAIL / "config" / (address + ".dovecot.sieve")
    if os.path.lexists(reply):
        _require(_read(reply).startswith(_SIEVE_MARK), "Внешнее правило Sieve сохранено.")
    script = _SIEVE_MARK
    if values["enabled"] == "Включить":
        text = values.get("reply", "").strip().replace("\r\n", "\n")
        _require(1 <= len(text.encode()) <= 4096 and all(c.isprintable() or c == "\n" for c in text),
                 "Введите текст ответа до 4096 байт без управляющих символов.")
        # Sieve text literals require CRLF and SMTP-style dot stuffing.
        lines = "\r\n".join(("." if line.startswith(".") else "") + line for line in text.split("\n"))
        script += 'require "vacation";\r\nvacation :days 1 text:\r\n' + lines + "\r\n.\r\n;\r\n"
    else:
        script += "keep;\n"
    _write(reply, script)


def _mail_actions(domain, state, image):
    credentials = [_field("address", "Полный почтовый адрес"),
                   _field("password", "Пароль ящика от 12 символов", "secret"),
                   _field("quota", "Квота в МиБ", value="1024")]
    if not domain:
        return [_action("mailPrepare", "Подготовить почту домена",
                        "Создаст отдельную конфигурацию Docker Mailserver и первый ящик. "
                        "Для запуска понадобятся DNS и TLS для mail.<домен>. Открытия портов пока нет.",
                        [_field("domain", "Домен для почты"), *credentials])]
    actions = []
    address = [credentials[0]]
    if state == "absent" and image:
        actions.append(_action("mailLaunch", "Запустить почтовый сервер",
            f"Создаст постоянный контейнер mail.{domain} и откроет порты 25, 587 и 993. "
            "Нужны свободные порты, DNS, TLS в /etc/letsencrypt/live и память для ClamAV. "
            "Проверьте MX, PTR, SPF, DKIM и DMARC отдельно.",
            [_field("domain", "Повторите домен " + domain)]))
    if state in ("created", "exited"):
        actions.append(_action("mailStart", "Включить почтовую службу",
                               f"Возобновит приём и отправку для {domain} на портах 25, 587, 993.", []))
    if state == "running":
        actions += [
            _action("mailCheck", "Проверить DMS и ClamAV", "Локальная проверка без отправки писем.", []),
            _action("mailScan", "Проверить ящик на вирусы",
                    "ClamAV проверит файлы ящика до первого обнаружения угрозы. Письма сохранятся.", address),
            _action("mailStop", "Остановить почтовую службу",
                    f"Остановит приём и отправку почты для {domain} до запуска службы. Ящики сохранятся.",
                    [_field("domain", "Повторите домен " + domain)])]
    change = (f"Применяется к {domain}. " + ("Контейнер перезапустится, почта временно прервётся."
                                              if state == "running" else "Вступит в силу при запуске."))
    actions += [
        _action("mailAdd", "Создать ящик", change, credentials),
        _action("mailQuota", "Изменить квоту", "При переполнении доставка остановится. " + change,
                address + [credentials[2]]),
        _action("mailPassword", "Заменить пароль", "Потребуется новый вход в почтовом клиенте. " + change,
                address + [credentials[1]]),
        _action("mailVacation", "Настроить автоответ", "Один ответ отправителю в сутки. " + change,
                address + [_field("enabled", "Автоответ", "choice", options=["Включить", "Выключить"],
                                  value="Включить"), _field("reply", "Ответ при включении", "multiline", optional=True)])]
    return actions


def inventory():
    items = [dict(title="Cloudflare DNS", subtitle="API Token вводится при каждой операции. Нужны Zone Read и DNS Read или Edit.")]
    actions = _dns_actions()
    try:
        image = _image_available()
        if not image:
            items.append(dict(title="Для запуска почты нужны Docker и Docker Mailserver 17.0.0",
                              subtitle="Пока нет локального образа. Установите Docker в разделе «Веб-стек и CMS»." if not shutil.which("docker")
                              else "Загрузите официальный образ. Данные и порты при этом не меняются."))
            if shutil.which("docker"):
                actions.append(_action("mailImage", "Загрузить образ почтового сервера",
                                       "Загрузит Docker Mailserver 17.0.0 из ghcr.io по зафиксированному SHA-256. "
                                       "Потребуется место на диске. Контейнер не запускается.", []))
        if not os.path.lexists(_MAIL):
            actions += _mail_actions("", "absent", image)
        else:
            domain, accounts, quotas = _mail_data()
            state = _state(domain) if shutil.which("docker") else "unknown"
            title = {"running": "работает", "exited": "остановлен", "created": "создан", "absent": "подготовлен"}.get(state, state)
            items.append(dict(title="mail." + domain, subtitle=f"Docker Mailserver · {title} · ящиков {len(accounts)}"))
            if state in ("absent", "running", "exited", "created"):
                actions += _mail_actions(domain, state, image)
            for box in sorted(accounts)[:75]:
                reply = _MAIL / "config" / (box + ".dovecot.sieve")
                vacation = "нет"
                if os.path.lexists(reply):
                    rule = _read(reply)
                    vacation = ("включён" if "vacation :days" in rule else "нет") if rule.startswith(_SIEVE_MARK) else "внешнее правило"
                items.append(dict(title=box, subtitle=f"Квота {quotas[box] // 1048576} МиБ · автоответ {vacation}"))
            if len(accounts) > 75:
                items.append(dict(title="Показаны первые 75 ящиков", subtitle="Управление доступно по точному адресу."))
    except (OSError, ValueError, RuntimeError):
        return dict(items=items, actions=_dns_actions(), warning="Проверьте Docker и конфигурацию почты. Запись отключена.")
    return dict(items=items, actions=actions)


def _mail(action, values):
    if action == "mailImage":
        return _fetch_image()
    if action == "mailPrepare":
        return _prepare(values)
    domain, accounts, quotas = _mail_data()
    if action == "mailLaunch":
        _require(_domain(values["domain"]) == domain, "Домен не совпадает с подготовленной конфигурацией.")
        return _launch(domain)
    state = _state(domain)
    if action == "mailCheck":
        return _health(domain)
    if action == "mailStop":
        _require(_domain(values["domain"]) == domain and state == "running",
                 "Проверьте домен и состояние почтовой службы.")
        _require(not _docker("stop", _CONTAINER, timeout=90).returncode and _state(domain) == "exited",
                 "Остановка не подтверждена. Проверьте состояние контейнера.")
        return f"Почтовая служба {domain} остановлена. Ящики сохранены."
    if action == "mailStart":
        _require(state in ("created", "exited"), "Состояние контейнера изменилось.")
        _tls("mail." + domain)
        _require(not _docker("start", _CONTAINER, timeout=60).returncode, "Не удалось запустить почту.")
        return _health(domain, wait=True)
    _require(state in ("absent", "running", "exited", "created"), "Проверьте состояние почтового контейнера.")
    box = _box(values["address"], domain)
    _require((box not in accounts) == (action == "mailAdd"), "Такой ящик уже существует или не найден.")
    if action == "mailScan":
        _require(state == "running", "Сначала запустите почтовую службу.")
        mailbox = f"/var/mail/{domain}/{box.partition('@')[0]}"
        scan = _clamd(mailbox)
        _require(scan.returncode in (0, 10), "Проверка не завершена. Проверьте ящик, службу ClamAV и сигнатуры.")
        return (f"В {box} найдены подозрительные файлы. Данные сохранены." if scan.returncode
                else f"Проверка {box} завершена. ClamAV не обнаружил угроз.")
    if action == "mailVacation":
        _vacation(box, values)
    else:
        if action in ("mailAdd", "mailQuota"):
            quotas[box] = _quota(values["quota"])
        if action in ("mailAdd", "mailPassword"):
            accounts[box] = _password_hash(values["password"])
        _store(_MAIL / "config", accounts, quotas)
    if state == "running":
        _require(not _docker("restart", _CONTAINER, timeout=120).returncode,
                 "Настройки записаны. Перезапуск не подтверждён, проверьте почтовую службу.")
        return f"Настройки {box} записаны. " + _health(domain, wait=True)
    return f"Настройки {box} сохранены. Для применения запустите почтовую службу."


def perform(action, values):
    try:
        _require(isinstance(action, str), "Выберите операцию.")
        specs = _dns_actions() if action.startswith("dns") else inventory()["actions"]
        spec = next((item for item in specs if item["id"] == action), None)
        _require(spec and isinstance(values, dict) and values.keys() <= {f["key"] for f in spec["fields"]},
                 "Проверьте операцию и её параметры.")
        for field in spec["fields"]:
            value = values.get(field["key"], "")
            _require(isinstance(value, str) and "\x00" not in value and len(value.encode()) <= 16384
                     and (field["optional"] or value.strip()) and (not field["options"] or value in field["options"]),
                     "Проверьте поле «" + field["title"] + "».")
        result = _dns(action, values) if action.startswith("dns") else _mail(action, values)
        _require(len(result.encode()) <= 48000, "Ответ больше 48 КБ. Уточните полное имя записи.")
        return result
    except (OSError, RuntimeError, UnicodeError):
        raise ValueError("Проверьте доступность службы и файлов. Перед повтором обновите данные.") from None
