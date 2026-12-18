"""Root-owned, explicit jobs for the current version of the bundled SSH backend."""
import base64
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import tempfile
import time

JOBS = Path("/var/lib/serverboshqaruvi-jobs")
CRON = Path("/etc/cron.d")
DEPLOY = Path("/etc/letsencrypt/renewal-hooks/deploy")
LOCK = Path("/run/serverboshqaruvi.lock")
S3_MAX = 5_000_000_000


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def field(key, title, options=None, value="", optional=False):
    return dict(key=key, title=title, value=options[0] if options else value,
                kind="choice" if options else "text", options=options or [], optional=optional)


def action(key, title, hint, *fields):
    return dict(id=key, title=title, hint=hint, fields=list(fields))


def trusted(path, directory=True):
    for item in (path, *path.parents):
        ok = item.is_dir() if directory or item != path else item.is_file()
        check(ok and not item.is_symlink() and item.stat().st_uid == 0 and not item.stat().st_mode & 0o022,
              "Проверьте владельца, тип и права системного пути для заданий.")


def job_id(job):
    return "sb-" + hashlib.sha256((job["kind"] + "/" + job["name"]).encode()).hexdigest()[:20]


def validate(job):
    kind, name = job["kind"], job["name"]
    check(kind in ("database", "postgres", "site", "tls"), "Неизвестный тип задания.")
    check(hosting.database_actionable(name) if kind in ("database", "postgres") else hosting.DOMAIN.fullmatch(name),
          "Неверное имя цели.")
    check(job["mode"] == "cron" or (kind == "tls" and job["mode"] == "deploy"), "Неверный тип расписания.")
    check(re.fullmatch(r"(?:[01]\d|2[0-3]):[0-5]\d", job["at"], re.ASCII), "Введите время в формате ЧЧ:ММ.")
    if job["bucket"]:
        check(kind != "tls", "Хранилище доступно только для копий.")
        check_bucket(job["bucket"])


def check_bucket(bucket):
    check(re.fullmatch(r"[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket), "Нужно имя бакета S3 без пути и точек.")


def aws_cli():
    return shutil.which("aws") or ("/usr/local/bin/aws" if os.access("/usr/local/bin/aws", os.X_OK) else None)


def upload(backup, bucket):
    check_bucket(bucket)
    check(re.fullmatch(r"[0-9]{8}-[0-9]{6}-[a-f0-9]{12}", backup), "Выберите копию.")
    aws = aws_cli() or "aws"
    hosting.backup_store()
    folder = hosting.BACKUPS / backup
    manifest = hosting.read_manifest(folder)
    payload = folder / manifest["file"]
    check(payload.stat().st_size <= S3_MAX, "Одиночный объект S3 ограничен 5 ГБ.")
    check(hosting.digest(payload) == manifest["digest"], "SHA-256 архива не совпадает. Отправка отменена.")
    for file in (payload, folder / "manifest.json"):
        checksum = base64.b64encode(bytes.fromhex(hosting.digest(file))).decode()
        key = "serverboshqaruvi/" + backup + "/" + file.name
        args = ["--bucket", bucket, "--key", key, "--output", "json", "--no-cli-pager"]
        hosting.run([aws, "s3api", "put-object", *args, "--body", str(file), "--if-none-match", "*",
                     "--checksum-algorithm", "SHA256", "--checksum-sha256", checksum, "--server-side-encryption", "AES256"], timeout=440)
        result = hosting.run([aws, "s3api", "head-object", *args, "--checksum-mode", "ENABLED"], timeout=40)
        remote = json.loads(result.stdout)
        check(remote.get("ContentLength") == file.stat().st_size, "Размер объекта S3 отличается от исходного файла.")
        actual = remote.get("ChecksumSHA256")
        if not actual:
            # Some endpoints omit checksum headers. Verify bytes before publishing the manifest.
            check(shutil.disk_usage(folder).free > file.stat().st_size + 1073741824,
                  "Недостаточно места для повторного чтения из S3. Проверьте хранилище.")
            with tempfile.TemporaryFile(dir=folder) as tmp:
                hosting.run([aws, "s3", "cp", "s3://" + bucket + "/" + key, "-", "--only-show-errors"],
                            timeout=440, stdout=tmp)
                tmp.seek(0)
                actual = base64.b64encode(hashlib.file_digest(tmp, "sha256").digest()).decode()
        check(actual == checksum, "S3 не подтвердил SHA-256 объекта. Проверьте хранилище.")
    return "S3 подтвердил архив и описание · s3://" + bucket + "/serverboshqaruvi/" + backup + "/"


def route(job):
    validate(job)
    key = job_id(job)
    script = JOBS / key / "run.py"
    if job["mode"] == "deploy":
        return DEPLOY / key, ("#!/bin/sh\nexec /usr/bin/python3 -IB " + str(script) + "\n").encode()
    hour, minute = map(int, job["at"].split(":"))
    return CRON / key, f"{minute} {hour} * * * root /usr/bin/python3 -IB {script}\n".encode()


def read_job(folder):
    check(folder.parent == JOBS and re.fullmatch("sb-[a-f0-9]{20}", folder.name), "Неизвестное задание.")
    for file in ("job.json", "run.py"):
        trusted(folder / file, False)
    job = json.loads((folder / "job.json").read_text())
    check(job_id(job) == folder.name and hosting.digest(folder / "run.py") == job["digest"], "Задание изменено.")
    path, body = route(job)
    trusted(path, False)
    if job["mode"] == "deploy":
        check(os.access(path, os.X_OK), "Certbot не может выполнить обработчик на этом разделе.")
    check(path.read_bytes() == body, "Расписание изменено другим приложением.")
    return job


def protected():
    return hosting.sites_read_only() or any(Path(name).exists() for name in (
        "/usr/local/psa", "/usr/local/hestia", "/usr/local/cpanel", "/usr/local/vesta"))


def eligible_tls():
    if not shutil.which("certbot") or not shutil.which("openssl"):
        return {}
    state = hosting.certificate_inventory()
    certs = {c["name"]: c["id"] for c in state["certificates"] if c.get("renewable")}
    return {s["name"]: certs[s["name"]] for s in state["sites"]
            if s["managed"] and s["active"] and s["certificate"] == s["name"] and s["name"] in certs}


def tls_check(name):
    expected = hosting.lineage_certificate(hosting.managed_site(name)["certificate"])["id"]
    context = ssl.create_default_context()
    for delay in (0.2, 0.6, 1, 2):
        time.sleep(delay)
        try:
            with socket.create_connection(("127.0.0.1", 443), timeout=4) as sock:
                with context.wrap_socket(sock, server_hostname=name) as tls:
                    if hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest() == expected:
                        return
        except OSError:
            continue
    raise ValueError("Не подтверждён новый сертификат на локальном HTTPS. Проверьте Nginx.")


def run_job(job):
    validate(job)
    check(not protected(), "Обнаружена другая панель. Задание остановлено.")
    name = job["name"]
    if job["kind"] == "tls":
        fingerprint = eligible_tls().get(name)
        check(fingerprint, "Параметры привязки или продления изменились.")
        if job["mode"] == "deploy":
            hosting.nginx_dump()
            hosting.control("nginx", "reload")
        else:
            check(not hosting.renewal_scheduler()[0], "Появилось внешнее расписание Certbot. Проверьте дублирование.")
            hosting.update_tls(dict(action="renew", name=name, certificateID=fingerprint,
                                    previous=name, www=bool(hosting.managed_site(name)["aliases"])))
        tls_check(name)
        return "Проверено применение сертификата для " + name
    if job["kind"] == "site":
        hosting.managed_site(name)
    check(shutil.disk_usage(hosting.BACKUPS if hosting.BACKUPS.exists() else hosting.BACKUPS.parent).free > 1073741824,
          "Для запуска задания нужен запас свободного места более 1 ГиБ.")
    result = hosting.create_backup(job["kind"], name, "")
    if job["bucket"]:
        try:
            return upload(result["backupID"], job["bucket"])
        except Exception:
            raise ValueError(result["message"] + ". Не подтверждена отправка в S3. Локальная копия сохранена.") from None
    return result["message"]


def scheduled(folder):
    os.environ.update(PATH="/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin", LC_ALL="C.UTF-8")
    os.umask(0o077)
    job = read_job(folder)
    if job["mode"] == "deploy" and (os.getenv("RENEWED_LINEAGE") != str(hosting.CERTS / job["name"]) or
                                    os.getenv("SB_RENEWING") == job["name"]):
        return
    with LOCK.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            # Do not let Certbot and a concurrent request wait indefinitely on each other.
            if job["mode"] == "deploy":
                raise ValueError("Сервер занят. Проверьте применение сертификата.")
            fcntl.flock(lock, fcntl.LOCK_EX)
        check(read_job(folder) == job, "Задание изменилось.")
        with_status(folder, job)


def with_status(folder, job):
    status = "ошибка, проверьте журнал и состояние сервера"
    try:
        status = run_job(job)
        return status
    except (ValueError, hosting.Problem) as exc:
        if type(exc) in (ValueError, hosting.Problem):
            status = str(exc)
        raise
    finally:
        stamp = datetime.datetime.now().astimezone().strftime("%d.%m.%Y %H:%M %Z")
        (folder / "status").write_text(stamp + " · " + status[:350])


def install(job):
    path, body = route(job)
    trusted(path.parent)
    trusted(JOBS.parent)
    JOBS.mkdir(mode=0o700, exist_ok=True)
    trusted(JOBS)
    folder = JOBS / job_id(job)
    check(not os.path.lexists(path) and not os.path.lexists(folder), "Задание для этой цели уже существует.")
    program = ("from types import ModuleType\nhosting=ModuleType('hosting')\nexec(" + repr(hosting_source)
               + ",vars(hosting))\n" + module_source + "\nscheduled(Path(__file__).parent)\n")
    folder.mkdir(mode=0o700)
    created = False
    try:
        script = folder / "run.py"
        script.write_text(program)
        job["digest"] = hosting.digest(script)
        (folder / "job.json").write_text(json.dumps(job))
        with path.open("xb") as file:
            created = True
            file.write(body)
        path.chmod(0o700 if job["mode"] == "deploy" else 0o600)
        read_job(folder)
    except Exception:
        if created:
            path.unlink(missing_ok=True)
        shutil.rmtree(folder)
        raise
    return "Задание создано · " + job["name"]


def cron_active():
    try:
        return hosting.service_status("cron") == "active" and CRON.is_dir()
    except hosting.Problem:
        return False


def inventory(running=None):
    cron = cron_active()
    aws = bool(aws_cli())
    actions = []
    items = [dict(title="Ежедневные копии", subtitle="cron активен" if cron else "Нужна активная служба cron и каталог /etc/cron.d."),
             dict(title="Amazon S3", subtitle="Найдена AWS CLI. Нужны права записи и проверки объекта." if aws else "Нужна AWS CLI v2 с настроенным доступом root."),
             dict(title="Let’s Encrypt", subtitle=hosting.renewal_schedule())]
    if running is None:
        running = {}
    for folder in sorted(JOBS.glob("sb-*")):
        try:
            job = read_job(folder)
            label = dict(tls="SSL", site="Сайт", database="MySQL / MariaDB", postgres="PostgreSQL")[job["kind"]] + " · " + job["name"]
            info = "После продления Certbot" if job["mode"] == "deploy" else "Ежедневно в " + job["at"]
            if job["bucket"]:
                info += " · S3 " + job["bucket"]
            if (folder / "status").exists():
                trusted(folder / "status", False)
                info += "\n" + (folder / "status").read_text()[:450]
            items.append(dict(title=label, subtitle=info))
            running[label] = folder
        except (OSError, KeyError, TypeError, ValueError):
            items.append(dict(title="Повреждённое задание", subtitle="Проверьте задания root в " + str(JOBS)))
    if running:
        picker = field("job", "Задание", sorted(running))
        actions.append(action("disable", "Отключить задание", "Удалим расписание приложения и историю последнего запуска. Существующие копии и сертификаты сохранятся.", picker))
        backups = [k for k in running if not k.startswith("SSL · ")]
        if backups:
            actions.append(action("run", "Создать копию сейчас", "Запустим сохранённое задание, включая его настройки выгрузки в S3.", field("job", "Задание", backups)))
    bucket = [field("bucket", "Бакет Amazon S3", optional=True)] if aws else []
    if cron:
        targets = [("site", "сайта", sorted(s["name"] for s in hosting.virtual_hosts() if s["managed"]))]
        try:
            targets.append(("database", "MySQL / MariaDB", [s["name"] for s in hosting.databases()["databases"] if s["actionable"]]))
        except hosting.Problem:
            items.append(dict(title="MySQL / MariaDB", subtitle="Сокет для резервного копирования недоступен."))
        if shutil.which("pg_dump"):
            try:
                targets.append(("postgres", "PostgreSQL", hosting.postgres_databases()))
            except hosting.Problem:
                items.append(dict(title="PostgreSQL", subtitle="Сокет для резервного копирования недоступен."))
        for kind, title, names in targets:
            if names:
                actions.append(action(kind, "Расписание для " + title, "Установим локальный сценарий и ежедневное задание cron от root. Копии остаются на диске до ручной очистки. При указании бакета они также отправляются в S3.",
                                      field("name", "Источник", names), field("at", "Время сервера, ЧЧ:ММ", value="03:15"), *bucket))
    if aws:
        backups = [b["name"] for b in hosting.backup_list()["backups"] if b["size"] <= S3_MAX]
        if backups:
            actions.append(action("upload", "Отправить копию в S3", "Архив и описание будут переданы в указанный бакет под префиксом serverboshqaruvi/. Без замены существующих объектов.",
                                  field("backup", "Копия", backups), field("bucket", "Бакет Amazon S3")))
    enabled = hosting.renewal_scheduler()[0]
    names = sorted(eligible_tls())
    if names and enabled and (not DEPLOY.is_dir() or os.statvfs(DEPLOY).f_flag & os.ST_NOEXEC):
        items.append(dict(title="Применение SSL", subtitle="Для обработчика Certbot нужен каталог renewal-hooks/deploy с правом исполнения."))
    elif names and enabled:
        actions.append(action("deploy", "Применять продление SSL", "После продления выбранного сертификата Certbot запустит проверку и перечитает Nginx. Проверим SHA-256 через локальный HTTPS.", field("name", "Домен", names)))
    elif names and not enabled and cron:
        actions.append(action("renew", "Автопродление SSL", "Ежедневный запуск Certbot через cron только для выбранного домена с проверкой HTTPS. Выпуск зависит от готовности домена.", field("name", "Домен", names), field("at", "Время сервера, ЧЧ:ММ", value="04:27")))
    return dict(items=items, actions=actions)


def perform(operation, values):
    if operation == "upload":
        return upload(values["backup"], values["bucket"])
    if operation in ("disable", "run"):
        jobs = {}
        inventory(jobs)
        folder = jobs.get(values["job"])
        check(folder, "Задание не найдено.")
        job = read_job(folder)
        if operation == "run":
            check(job["kind"] != "tls", "Используйте раздел SSL.")
            return with_status(folder, job)
        check({p.name for p in folder.iterdir()} <= {"job.json", "run.py", "status"}, "В папке задания есть посторонние файлы.")
        route(job)[0].unlink()
        shutil.rmtree(folder)
        return "Задание отключено."
    check(operation in ("site", "database", "postgres", "renew", "deploy"), "Неверное действие.")
    return install(dict(kind="tls" if operation in ("renew", "deploy") else operation, name=values["name"],
                        at=values.get("at", "00:00"), bucket=values.get("bucket", ""), mode="deploy" if operation == "deploy" else "cron"))
