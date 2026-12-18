"""Nginx certificate import, web firewall and on-demand scanning. Invoked by runner.py."""
import hashlib
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

PORTS = ("80", "443")


def choice(key, title, options):
    return dict(key=key, title=title, kind="choice", options=options, value=options[0])


def action(key, title, hint, field):
    return dict(id=key, title=title, hint=hint, fields=[field])


def firewall():
    if not shutil.which("ufw"):
        return None
    result = hosting.run(["ufw", "status"], check=False)
    if result.returncode or not result.stdout.startswith("Status: active"):
        return None
    return result.stdout.splitlines()[1:]


def tagged(port, line):
    return bool(re.fullmatch(port + r"/tcp(?: \(v6\))?\s+ALLOW(?: IN)?\s+Anywhere(?: \(v6\))?\s+# sb-web-" + port, line.strip()))


def rules(lines):
    free, owned = [], []
    ssh = os.getenv("SSH_CONNECTION", "").split()
    for port in PORTS:
        if len(ssh) == 4 and ssh[-1] == port:
            continue
        current = [line for line in lines if re.match(port + r"(?:/tcp)?\s", line.strip())]
        if not current:
            free.append(port)
        elif all(tagged(port, line) for line in current):
            owned.append(port)
    return free, owned


def inventory():
    actions, items = [], []
    sites = sorted(s["name"] for s in hosting.virtual_hosts() if s["managed"])
    items.append(dict(title="Сертификат организации",
                      subtitle="Подготовьте fullchain.pem и privkey.pem в /etc/serverboshqaruvi/certificates/<домен>/ под root. Права ключа 0600."))
    if sites and shutil.which("openssl"):
        actions.append(action("importTLS", "Подключить сертификат",
                              "Проверим доверие к цепочке, сроки, имена и соответствие ключа. Заменим привязку HTTPS сайта и перечитаем Nginx. Продление ручное.",
                              choice("site", "Сайт Nginx", sites)))
    lines = firewall()
    if lines is None:
        items.append(dict(title="UFW", subtitle="Для управления нужна установленная и активная служба UFW."))
    else:
        free, owned = rules(lines)
        items.append(dict(title="UFW · активен", subtitle="Изменяются только отдельные правила HTTP и HTTPS."))
        for port in PORTS:
            state = "Правило приложения" if port in owned else "Явное правило не найдено" if port in free else "Внешнее правило"
            items.append(dict(title="TCP " + port, subtitle=state))
        if free:
            actions.append(action("allowWeb", "Открыть веб-порт", "UFW разрешит входящие подключения с любого адреса. Остальные правила остаются в силе.",
                                  choice("port", "Порт TCP", free)))
        if owned:
            actions.append(action("closeWeb", "Убрать разрешение UFW", "Удалим правило приложения. Сайты на этом порту могут стать недоступны.",
                                  choice("port", "Порт TCP", owned)))
    scanner = bool(shutil.which("clamscan"))
    items.append(dict(title="ClamAV", subtitle="Проверка файлов по запросу" if scanner else "Для проверки нужны clamscan и базы сигнатур."))
    if scanner and sites:
        actions.append(action("scanSite", "Проверить файлы сайта",
                              "ClamAV проверит каталог сайта с установленными лимитами сканера. Файлы останутся на месте, нагрузка может возрасти.",
                              choice("site", "Сайт Nginx", sites)))
    return dict(items=items, actions=actions)


def secure_dir(path):
    for parent in (path, *path.parents):
        if parent.is_symlink() or not parent.is_dir() or parent.stat().st_uid != 0 or parent.stat().st_mode & 0o022:
            raise ValueError("Нужны каталоги root без ссылок и без права записи для других пользователей.")


def checked_file(folder, name):
    path = folder / name
    mask = 0o077 if name == "privkey.pem" else 0o022
    if path.is_symlink() or not path.is_file():
        raise ValueError("Файл " + name + " отсутствует или заменён ссылкой.")
    st = path.stat()
    if st.st_uid != 0 or st.st_mode & mask or st.st_nlink != 1 or not 0 < st.st_size <= 2_000_000:
        raise ValueError("Проверьте владельца, права, размер и ссылки для " + name + ".")
    return path


def install(site):
    hosting.check_web_stack()
    base = hosting.ETC / "serverboshqaruvi"
    source = base / "certificates" / site["name"]
    secure_dir(source)
    chain = checked_file(source, "fullchain.pem")
    key = checked_file(source, "privkey.pem")
    if b"PRIVATE" in chain.read_bytes():
        raise ValueError("Публичная цепочка не должна содержать ключ.")
    try:
        details = hosting.certificate_info(chain)
    except ValueError:
        raise ValueError("Ошибка чтения цепочки PEM.")
    hosting.check_dates(details)
    for name in [site["name"], *site["aliases"]]:
        hosting.run(["openssl", "verify", "-purpose", "sslserver", "-verify_hostname", name,
                     "-untrusted", str(chain), str(chain)])
    leaf_pub = hosting.run(["openssl", "x509", "-in", str(chain), "-pubkey", "-noout"]).stdout
    key_pub = hosting.run(["openssl", "pkey", "-in", str(key), "-passin", "pass:", "-pubout"],
                          stdin=subprocess.DEVNULL).stdout
    if not leaf_pub.strip() or key_pub != leaf_pub:
        raise ValueError("Сертификат и ключ не образуют пару.")
    identifier = "sb-manual-" + hashlib.sha256(chain.read_bytes()).hexdigest()
    target = hosting.certificate_dir(identifier)
    target.parent.mkdir(mode=0o700, exist_ok=True)
    secure_dir(target.parent)
    if os.path.lexists(target):
        secure_dir(target)
        if any(checked_file(target, f.name).read_bytes() != f.read_bytes() for f in (chain, key)):
            raise ValueError("В хранилище есть другая версия файлов.")
    else:
        with tempfile.TemporaryDirectory(dir=target.parent) as staging:
            for file in (chain, key):
                dst = Path(staging) / file.name
                shutil.copyfile(file, dst)
                dst.chmod(0o600)
            if "sb-manual-" + hosting.digest(Path(staging) / chain.name) != identifier:
                raise ValueError("Цепочка изменилась во время копирования.")
            Path(staging).rename(target)
    hosting.update_tls(dict(action="attach", name=site["name"], previous=site["certificate"],
                            www=bool(site["aliases"]), certificate=identifier, certificateID=details["id"]))
    return "Сертификат подключён к " + site["name"] + ". SHA-256 " + details["id"]


def perform(operation, values):
    if operation in ("allowWeb", "closeWeb"):
        port = values["port"]
        lines = firewall()
        remove = operation == "closeWeb"
        if lines is None or port not in rules(lines)[int(remove)]:
            raise ValueError("Набор правил изменился. Обновите раздел.")
        hosting.run(["ufw"] + (["delete"] if remove else []) + ["allow", port + "/tcp", "comment", "sb-web-" + port])
        fresh = firewall()
        if fresh is None or port not in rules(fresh)[int(not remove)]:
            raise ValueError("Проверьте UFW. Результат изменения не подтверждён.")
        return "Правило TCP " + port + (" удалено." if remove else " добавлено.")
    if operation == "importTLS":
        return install(hosting.managed_site(values["site"]))
    if operation == "scanSite":
        site = hosting.managed_site(values["site"])
        result = hosting.run(["clamscan", "--recursive", "--infected", "--no-summary",
                              "--follow-dir-symlinks=0", "--follow-file-symlinks=0", site["path"]],
                             check=False, timeout=850, stdout=subprocess.DEVNULL)
        if result.returncode == 1:
            return "ClamAV обнаружил угрозы. Файлы не удалялись. Требуется проверка."
        if result.returncode or result.stderr.strip():
            raise ValueError("Проверка неполная. Проверьте базы сигнатур и доступ к файлам.")
        return "В проверенных файлах ClamAV не обнаружил угроз."
    raise ValueError("Недоступное действие.")
