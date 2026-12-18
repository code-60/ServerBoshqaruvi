"""Ubuntu hosting operations. Receives validated actions from the SSH dispatcher."""
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import socket
import ssl
import subprocess
import tempfile
import time


SYSTEM = {"postgres", "template0", "template1", "root", "public", "mysql",
          "sys", "information_schema", "performance_schema", "mariadb", "mariadb_sys"}
ENGINES = {"maria": "MariaDB", "pg": "PostgreSQL"}
ACCESS = ["Чтение", "Чтение и запись"]
FTP = Path("/etc/sb-ftps")
HOME = Path("/srv/sb-ftps")
UNIT = Path("/etc/systemd/system/sb-ftps.service")
PAM = Path("/etc/pam.d/sb-ftps")
PASSWORDS = FTP / "accounts"
PORT = 2121
PASSIVE = range(61000, 61050)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def field(key, title, options=None, secret=False):
    return dict(key=key, title=title, kind="choice" if options else "secret" if secret else "text",
                options=options or [], value=options[0] if options else "", optional=False)


def form(key, title, hint, *fields):
    return dict(id=key, title=title, hint=hint, fields=list(fields))


def run(argv, failure, text="", timeout=10):
    # Never include stdin or the client's stderr (which could echo a statement) in the response.
    env = dict(PATH="/usr/sbin:/usr/bin:/sbin:/bin", LC_ALL="C.UTF-8",
               PGCONNECT_TIMEOUT="5", DEBIAN_FRONTEND="noninteractive", NEEDRESTART_MODE="l")
    try:
        proc = subprocess.run(argv, input=text, capture_output=True, text=True, errors="replace", cwd="/",
                              timeout=timeout, env=env, start_new_session=True, umask=0o022)
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError(failure) from None
    require(proc.returncode == 0, failure)
    return proc.stdout.strip()


def valid_name(name):
    return bool(re.fullmatch(r"[a-z][a-z0-9_]{0,62}", name) and name not in SYSTEM and not name.startswith("pg_"))


def check_password(value):
    require(12 <= len(value) <= 96 and all(33 <= ord(c) <= 126 and c not in "'\\" for c in value),
            "Пароль должен содержать 12–96 печатных ASCII-символов без пробела, апострофа и обратной косой черты.")


def sql(engine, statement, database="postgres", failure=None):
    if engine == "pg":
        require(database == "postgres" or valid_name(database), "Недопустимое имя базы PostgreSQL.")
        argv = ["runuser", "-u", "postgres", "--", "psql", "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1",
                "-h", "/var/run/postgresql", "-U", "postgres", "-d", database]
        statement = "SET search_path=pg_catalog;\n" + statement
        failure = failure or "PostgreSQL не отвечает через локальный сокет с правами postgres."
    else:
        argv = ["mariadb", "--no-defaults", "--protocol=socket", "--user=root", "--connect-timeout=5",
                "--batch", "--skip-column-names"]
        failure = failure or "MariaDB не отвечает. Нужен доступ root через локальный сокет."
    return run(argv, failure, statement + "\n")


def databases(engine):
    if engine == "pg":
        version = sql("pg", "SHOW server_version_num;")
        require(version.isdecimal() and int(version) >= 160000, "Нужен PostgreSQL 16 или новее.")
        query = ("SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate "
                 "AND datname ~ '^[a-z][a-z0-9_]{0,62}$' ORDER BY datname;")
    else:
        require("MariaDB" in sql("maria", "SELECT VERSION();"), "Здесь работает другая СУБД. Откройте «Базы данных».")
        query = "SHOW DATABASES;"
    return [name for name in sql(engine, query).splitlines() if valid_name(name)]


def create_database(engine, name):
    require(valid_name(name), "Начните имя базы со строчной латинской буквы. До 63 символов, цифры и _ допустимы.")
    require(name not in databases(engine), "База с таким именем уже существует.")
    if engine == "pg":
        # A new database must not accept other logins via PostgreSQL's default PUBLIC grants.
        sql("pg", f"CREATE DATABASE \"{name}\" TEMPLATE template0 ENCODING 'UTF8' ALLOW_CONNECTIONS false;\n"
                  f'REVOKE ALL ON DATABASE "{name}" FROM PUBLIC;\n'
                  f'ALTER DATABASE "{name}" ALLOW_CONNECTIONS true;',
            failure="Не удалось завершить создание PostgreSQL. Проверьте наличие и доступность базы.")
    else:
        sql("maria", "CREATE DATABASE " + chr(96) + name + chr(96) + " CHARACTER SET utf8mb4;",
            failure="Не удалось создать базу MariaDB. Проверьте имя и права.")
    require(name in databases(engine), "База создана, но пока не видна в списке. Обновите раздел.")
    return f"Создана база {ENGINES[engine]} «{name}»."


def grant_database(engine, values):
    name, user, access, password = (values[k] for k in ("database", "user", "access", "password"))
    require(valid_name(name) and valid_name(user) and len(user) <= 32, "Недопустимое имя базы или нового пользователя.")
    require(access in ACCESS, "Выберите уровень доступа.")
    check_password(password)
    require(name in databases(engine), "Выбранная база недоступна. Обновите раздел.")
    write = access == ACCESS[1]
    if engine == "pg":
        # PostgreSQL roles are cluster-wide. Grant access to existing public data only in the selected DB.
        grants = "SELECT, INSERT, UPDATE, DELETE" if write else "SELECT"
        sequences = "USAGE, SELECT" if write else "SELECT"
        schema = f'CREATE SCHEMA "{user}" AUTHORIZATION "{user}";' if write else ""
        # In a new non-interactive session psql reads both password prompts from stdin.
        statement = f"""BEGIN;
SET LOCAL password_encryption = 'scram-sha-256';
CREATE ROLE "{user}" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;
\\password {user}
{password}
{password}
GRANT CONNECT ON DATABASE "{name}" TO "{user}";
GRANT USAGE ON SCHEMA public TO "{user}";
GRANT {grants} ON ALL TABLES IN SCHEMA public TO "{user}";
GRANT {sequences} ON ALL SEQUENCES IN SCHEMA public TO "{user}";
{schema}
COMMIT;"""
        sql("pg", statement, name, "Не удалось создать роль. Проверьте имя, наличие схемы public и права postgres.")
    else:
        # MariaDB database grants interpret underscore as a wildcard even inside quoted names.
        scope = chr(96) + name.replace("_", "\\_") + chr(96)
        account = f"'{user}'@'localhost'"
        rights = "ALL PRIVILEGES" if write else "SELECT, SHOW VIEW"
        sql("maria", f"CREATE USER {account} IDENTIFIED BY '{password}' ACCOUNT LOCK;",
            failure="Не удалось создать нового пользователя MariaDB. Проверьте имя и требования к паролю.")
        try:
            sql("maria", f"GRANT {rights} ON {scope}.* TO {account};\nALTER USER {account} ACCOUNT UNLOCK;",
                failure="Не удалось назначить доступ MariaDB.")
        except ValueError:
            sql("maria", f"DROP USER {account};", failure="Проверьте состояние только что созданной учётной записи MariaDB.")
            raise
    return f"{ENGINES[engine]} · {user} · {name} · {access}."


def free(port):
    try:
        with socket.socket() as sock:
            sock.bind(("0.0.0.0", port))
            return True
    except OSError:
        return False


def installable(engine):
    # Don't replace an existing stack or initialize over a previous installation.
    if engine == "maria":
        files = ["/etc/mysql", "/var/lib/mysql", "/run/mysqld", "/usr/sbin/mariadbd", "/usr/sbin/mysqld"]
        port = 3306
    else:
        files = ["/etc/postgresql", "/var/lib/postgresql", "/usr/lib/postgresql"]
        port = 5432
    return (Path("/run/systemd/system").is_dir() and shutil.which("apt-get")
            and not any(os.path.lexists(f) for f in files) and free(port))


def install(engine):
    require(installable(engine), "Установка заблокирована. Проверьте systemd, порт и наличие другой СУБД.")
    package = "mariadb-server" if engine == "maria" else "postgresql"
    run(["apt-get", "-y", "--no-remove", "--no-install-recommends", "install", package],
        "Установка не завершена. Проверьте список пакетов, зависимости и доступ к репозиторию Ubuntu.", timeout=900)
    databases(engine)
    return f"{ENGINES[engine]} установлена. Подключение через локальный сокет проверено."


def engine_info(engine, items, actions):
    title = ENGINES[engine]
    if installable(engine):
        items.append(dict(title=title, subtitle="Доступна установка на чистой системе"))
        actions.append(form(engine+"Install", "Установить " + title,
                            "APT установит сервер и зависимости из настроенных репозиториев Ubuntu. Служба займёт "
                            + ("порт 3306." if engine == "maria" else "порт 5432.")))
        return
    if not shutil.which("mariadb" if engine == "maria" else "psql"):
        items.append(dict(title=title, subtitle="Клиент не установлен. Для установки нужны systemd, свободный порт и чистая конфигурация."))
        return
    try:
        dbs = databases(engine)
    except ValueError as error:
        items.append(dict(title=title, subtitle=str(error)))
        return
    items.append(dict(title=title, subtitle="Локальный сокет · баз с поддерживаемыми именами " + str(len(dbs))))
    for name in dbs:
        items.append(dict(title=name, subtitle=title + " · локальная база"))
    actions.append(form(engine+"Create", "Создать базу " + title,
                        "Новая база в UTF-8. До 63 символов, строчные латинские буквы, цифры и подчёркивание.",
                        field("database", "Имя базы")))
    if dbs:
        note = ("Новая роль получит доступ к существующим таблицам public. Для записи также создаётся собственная схема. "
                "Действующие правила PUBLIC и pg_hba.conf не меняются." if engine == "pg" else
                "Новая учётная запись localhost. Запись даёт все права на выбранную базу без права выдачи доступа.")
        actions.append(form(engine+"Grant", "Выдать доступ " + title, note,
                            field("database", "База", dbs), field("user", "Новый пользователь · до 32 символов"),
                            field("access", "Доступ", ACCESS), field("password", "Пароль · 12–96 символов", secret=True)))


# A separate explicit FTPS instance. The distribution's /etc/vsftpd.conf, users and PAM stack stay untouched.
PAM_TEXT = """auth required pam_pwdfile.so pwdfile=/etc/sb-ftps/accounts
account required pam_permit.so
"""
UNIT_TEXT = """[Unit]
Description=ServerBoshqaruvi FTPS
After=network.target

[Service]
Type=simple
ExecStart=/usr/sbin/vsftpd /etc/sb-ftps/vsftpd.conf
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=/srv/sb-ftps
PrivateTmp=true
NoNewPrivileges=true
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
"""


def ftps_config(cert, key):
    return f"""listen=YES
listen_ipv6=NO
listen_port={PORT}
background=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=077
chroot_local_user=YES
secure_chroot_dir=/etc/sb-ftps/empty
pam_service_name=sb-ftps
session_support=NO
chmod_enable=NO
ssl_enable=YES
implicit_ssl=NO
force_local_logins_ssl=YES
force_local_data_ssl=YES
require_ssl_reuse=YES
ssl_sslv2=NO
ssl_sslv3=NO
ssl_tlsv1=NO
ssl_ciphers=ECDHE+AESGCM:ECDHE+CHACHA20
rsa_cert_file={cert}
rsa_private_key_file={key}
port_enable=NO
pasv_enable=YES
pasv_min_port={PASSIVE.start}
pasv_max_port={PASSIVE.stop-1}
max_clients=25
max_per_ip=5
max_login_fails=3
"""


def trusted(path, private=False):
    # Let’s Encrypt's live directories contain links into the root-owned archive.
    resolved = path.resolve(strict=True)
    parts = [resolved, *resolved.parents, *path.parents]
    for p in parts:
        st = p.stat()
        require(st.st_uid == 0 and st.st_mode & 0o022 == 0, "Путь должен принадлежать root без записи для группы и остальных.")
    require(resolved.is_file() and (not private or resolved.stat().st_mode & 0o077 == 0),
            "Нужен обычный файл. Закрытый ключ должен быть доступен только root.")


def certificate(host, cert, key):
    require(len(host) <= 253 and len(host.split(".")) > 1 and
            all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", p) for p in host.split(".")),
            "Укажите доменное имя сервера FTPS в нижнем регистре.")
    for name in (cert, key):
        path = Path(name)
        roots = [Path("/etc/ssl"), Path("/etc/letsencrypt"), Path("/etc/serverboshqaruvi")]
        require(re.fullmatch(r"/etc/[A-Za-z0-9/._-]{1,500}", name) and ".." not in path.parts and
                any(path.is_relative_to(p) and path.resolve().is_relative_to(p) for p in roots),
                "Укажите файлы в /etc/letsencrypt, /etc/ssl или /etc/serverboshqaruvi.")
        trusted(path, name == key)
    try:
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert, key, password=lambda: b"")
    except (OSError, ValueError):
        raise ValueError("Не удалось проверить соответствие сертификата и незашифрованного ключа.") from None
    run(["openssl", "verify", "-purpose", "sslserver", "-verify_hostname", host, "-untrusted", cert, cert],
        "Проверьте срок, имя и цепочку доверия сертификата FTPS.")


def service(*args):
    return run(["systemctl", *args], "Не удалось выполнить операцию с отдельной службой sb-ftps.", timeout=45)


def ready():
    return Path("/run/systemd/system").is_dir() and shutil.which("systemctl")


def dependencies():
    return (ready() and Path("/usr/sbin/vsftpd").is_file() and shutil.which("openssl") and
            any(Path("/usr/lib").glob("*/security/pam_pwdfile.so")) and Path("/usr/sbin/nologin").is_file())


def control_tls(host):
    # A loopback handshake verifies the certificate actually presented by the running listener.
    import ftplib
    for attempt in range(10):
        ftp = ftplib.FTP_TLS(context=ssl.create_default_context(), timeout=3)
        try:
            ftp.connect("127.0.0.1", PORT)
            ftp.host = host
            ftp.auth()
            return
        except ConnectionRefusedError:
            time.sleep(0.25)
        except ftplib.all_errors:
            break
        finally:
            ftp.close()
    raise ValueError("Проверка TLS на локальном порту 2121 не прошла. Проверьте службу sb-ftps.")


def exclusive(path, value, mode=0o600):
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, mode), "w") as file:
        file.write(value)


def setup_ftps(values):
    require(dependencies(), "Нужны systemd, vsftpd 3.0.5, libpam-pwdfile и OpenSSL.")
    host, cert, key = (values[k] for k in ("host", "cert", "key"))
    certificate(host, cert, key)
    paths = (FTP, HOME, UNIT, PAM)
    require(not any(os.path.lexists(p) for p in paths) and
            service("show", UNIT.name, "--property=LoadState", "--value") == "not-found",
            "Обнаружена существующая настройка sb-ftps. Перезапись запрещена.")
    for p in paths:
        parent = p.parent
        require(parent.resolve() == parent and parent.stat().st_uid == 0 and parent.stat().st_mode & 0o022 == 0,
                "Нужны обычные системные каталоги под управлением root.")
    require(free(PORT) and all(free(p) for p in PASSIVE), "Порт 2121 или порт пассивной передачи уже занят.")
    created = []
    started = False
    try:
        for path, mode in ((FTP, 0o700), (HOME, 0o711), (FTP/"empty", 0o555)):
            path.mkdir(mode=mode)
            created.append(path)
            path.chmod(mode)
        for path, value in ((FTP/"settings.json", json.dumps(values)), (PASSWORDS, ""),
                            (FTP/"vsftpd.conf", ftps_config(cert, key)), (PAM, PAM_TEXT), (UNIT, UNIT_TEXT)):
            exclusive(path, value, 0o644 if path in (UNIT, PAM) else 0o600)
            created.append(path)
        service("daemon-reload")
        started = True
        service("enable", "--now", UNIT.name)
        control_tls(host)
    except (OSError, ValueError):
        if started:
            service("disable", "--now", UNIT.name)
        for p in reversed(created):
            if p.is_dir():
                p.rmdir()
            else:
                p.unlink()
        service("daemon-reload")
        raise
    return f"FTPS настроен на {host}:{PORT}. TLS проверен. Создайте отдельный доступ к папке files."


def managed_accounts():
    for p in (FTP/"settings.json", PASSWORDS, FTP/"vsftpd.conf", UNIT, PAM):
        require(not p.is_symlink(), "Настройки FTPS должны быть обычными файлами.")
        trusted(p, p == PASSWORDS)
    settings = json.loads((FTP/"settings.json").read_text())
    require(isinstance(settings, dict) and set(settings) == {"host", "cert", "key"} and
            all(isinstance(v, str) for v in settings.values()) and
            UNIT.read_text() == UNIT_TEXT and PAM.read_text() == PAM_TEXT and
            (FTP/"vsftpd.conf").read_text() == ftps_config(settings["cert"], settings["key"]) and
            HOME.is_dir() and HOME.resolve() == HOME and HOME.stat().st_uid == 0 and HOME.stat().st_mode & 0o022 == 0,
            "Настройки sb-ftps изменились. Сверьте их на сервере.")
    records = {}
    for entry in PASSWORDS.read_text().splitlines():
        name, _, digest = entry.partition(":")
        require(re.fullmatch(r"sbf_[a-z][a-z0-9_]{0,23}", name) and name not in records and
                (digest == "!" or re.fullmatch(r"\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}", digest)),
                "Повреждён список учётных записей FTPS.")
        records[name] = digest
    return settings, records


def write_accounts(records):
    path = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=FTP, delete=False) as file:
            path = Path(file.name)
            for name, digest in sorted(records.items()):
                file.write(f"{name}:{digest}\n")
        path.replace(PASSWORDS)
    finally:
        if path:
            path.unlink(missing_ok=True)


def account(name):
    try:
        return pwd.getpwnam(name)
    except KeyError:
        return None


def ftps_user(action, values):
    settings, records = managed_accounts()
    creating = action == "ftpCreate"
    name = values["user"]
    if creating:
        require(re.fullmatch(r"[a-z][a-z0-9_]{0,23}", name), "Имя до 24 знаков, строчные латинские буквы, цифры и _.")
        name = "sbf_" + name
    else:
        require(name in records, "Выберите учётную запись sb-ftps.")
    if action == "ftpDisable":
        records[name] = "!"
        write_accounts(records)
        return f"Новые входы для {name} запрещены. Открытые сеансы и файлы сохранены."
    password = values["password"]
    check_password(password)
    control_tls(settings["host"])
    digest = run(["openssl", "passwd", "-6", "-stdin"], "Не удалось подготовить пароль FTPS.", password + "\n")
    require(re.fullmatch(r"\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}", digest), "Ошибка обработки пароля FTPS.")
    home = HOME / name
    if creating:
        require(name not in records and not account(name) and not os.path.lexists(home),
                "Имя или каталог уже занят. Существующие учётные записи не изменяются.")
        run(["useradd", "--system", "--user-group", "--no-create-home", "--no-log-init", "--shell", "/usr/sbin/nologin",
             "--home-dir", str(home), name], "Не удалось создать изолированную учётную запись FTPS.")
    user = account(name)
    require(user and user.pw_uid != 0 and user.pw_dir == str(home) and user.pw_shell == "/usr/sbin/nologin",
            "Системная учётная запись изменилась. Вход не включён.")
    if creating:
        home.mkdir(mode=0o755)
        home.chmod(0o755)
        (home/"files").mkdir(mode=0o700)
        os.chown(home/"files", user.pw_uid, user.pw_gid, follow_symlinks=False)
    require(home.resolve() == home and home.is_dir() and home.stat().st_uid == 0 and home.stat().st_mode & 0o022 == 0,
            "Недопустимый корневой каталог FTPS.")
    records[name] = digest
    write_accounts(records)
    return f"Явный FTPS · {settings['host']}:{PORT} · {name} · запись в /files."


def ftps_info(items, actions):
    if not os.path.lexists(FTP):
        if not dependencies():
            items.append(dict(title="FTP с TLS", subtitle="Нужны systemd, vsftpd 3.0.5, libpam-pwdfile и OpenSSL."))
            return
        items.append(dict(title="FTP с TLS", subtitle="Можно настроить отдельную службу sb-ftps"))
        actions.append(form("ftpSetup", "Настроить защищённый FTP",
                            "Запуск sb-ftps на IPv4 с явным TLS. Порты 2121, 61000–61049. Правила сети не изменяются.",
                            field("host", "Домен FTPS"), field("cert", "Путь к полной цепочке PEM"),
                            field("key", "Путь к закрытому ключу на сервере")))
        return
    settings, records = managed_accounts()
    try:
        service("is-active", UNIT.name)
        status = "активна"
    except ValueError:
        status = "остановлена"
    items.append(dict(title="FTPS · " + settings["host"], subtitle=f"Служба {status} · явный TLS · порт {PORT} · пассивный режим"))
    for name, value in records.items():
        items.append(dict(title=name, subtitle="Вход закрыт" if value == "!" else f"FTPS · {HOME/name}/files"))
    passwd = field("password", "Пароль FTPS · 12–96 символов", secret=True)
    if status == "активна":
        actions.append(form("ftpCreate", "Добавить пользователя FTPS",
                            "Будет создан логин sbf_имя без входа в shell. Запись только в своей папке files.",
                            field("user", "Имя после sbf_"), passwd))
        if records:
            actions.append(form("ftpPassword", "Задать пароль и открыть вход",
                                "Новый пароль действует только для FTPS, в том числе для отключённой записи.",
                                field("user", "Пользователь", list(records)), passwd))
    active = [name for name, value in records.items() if value != "!"]
    if active:
        actions.append(form("ftpDisable", "Закрыть вход по FTPS",
                            "Запрещает новые входы. Сохранит файлы и текущие сеансы.",
                            field("user", "Пользователь", active)))


def inventory():
    items, actions = [], []
    for engine in ENGINES:
        engine_info(engine, items, actions)
    try:
        ftps_info(items, actions)
    except (ValueError, OSError, RuntimeError):
        items.append(dict(title="FTP с TLS", subtitle="Не удалось проверить конфигурацию sb-ftps. Изменения отключены."))
    return dict(items=items, actions=actions)


def perform(action, values):
    require(isinstance(values, dict) and all(isinstance(v, str) for v in values.values()), "Неверные поля формы.")
    try:
        for engine in ENGINES:
            if action == engine+"Install" and not values:
                return install(engine)
            if action == engine+"Create" and set(values) == {"database"}:
                return create_database(engine, values["database"])
            if action == engine+"Grant" and set(values) == {"database", "user", "access", "password"}:
                return grant_database(engine, values)
        if action == "ftpSetup" and set(values) == {"host", "cert", "key"}:
            return setup_ftps(values)
        if ((action in ("ftpCreate", "ftpPassword") and set(values) == {"user", "password"})
                or (action == "ftpDisable" and set(values) == {"user"})):
            return ftps_user(action, values)
    except (OSError, RuntimeError, UnicodeError, json.JSONDecodeError):
        raise ValueError("Не удалось проверить файлы, права или службу. Сверьте состояние на сервере.") from None
    raise ValueError("Неизвестное действие или неполная форма.")
