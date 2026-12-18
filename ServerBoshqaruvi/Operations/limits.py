"""Explicit per-user controls and resource limits for local, unprivileged Docker containers."""
import grp
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import stat
import subprocess


MIB = 1024 ** 2
DOCKER = ["docker", "--host", "unix:///var/run/docker.sock"]
COLUMNS = ("Id", "Name", "Config.User", "State.Running", "HostConfig.Privileged", "HostConfig.CapAdd",
           "HostConfig.PidMode", "HostConfig.NetworkMode", "HostConfig.IpcMode", "HostConfig.Devices",
           "HostConfig.CpuQuota", "HostConfig.CpuPeriod", "HostConfig.NanoCpus", "HostConfig.Memory",
           "HostConfig.MemorySwap")
CPU_MAX = min(os.cpu_count() or 1, 512) * 100


def require(condition, message="Проверьте цель и доступность управления."):
    if not condition:
        raise ValueError(message)


def call(args, accepted=(0,)):
    try:
        proc = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", cwd="/",
                              timeout=12, env={"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"})
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError("Не удалось получить ответ службы. Проверьте состояние перед повтором.") from None
    require(proc.returncode in accepted, "Система отклонила операцию. Обновите раздел и проверьте состояние службы.")
    return proc.stdout.strip()


def amount(value, minimum, maximum):
    require(re.fullmatch(r"[1-9][0-9]{0,8}", value) and minimum <= int(value) <= maximum,
            f"Введите целое число от {minimum} до {maximum}.")
    return int(value)


def users():
    # Only local logins with a private primary group, no supplementary groups, and an explicit negative sudo check.
    if not shutil.which("sudo") or shutil.which("doas"):
        return {}
    home = Path("/home")
    if not home.is_dir() or home.is_symlink() or home.stat().st_uid != 0 or home.stat().st_mode & 0o022:
        return {}
    result = {}
    for row in Path("/etc/passwd").read_text().splitlines():
        username, _, uid, gid, _, directory, _ = row.split(":")
        if (not re.fullmatch("[a-z][a-z0-9_-]{0,30}", username)
                or not 1000 <= int(uid) < 60000 or not 1000 <= int(gid) < 60000
                or directory != "/home/" + username):
            continue
        try:
            user = pwd.getpwnam(username)
            if (user.pw_uid != int(uid) or user.pw_gid != int(gid) or user.pw_dir != directory
                    or pwd.getpwuid(user.pw_uid).pw_name != username
                    or grp.getgrgid(user.pw_gid).gr_name != username
                    or set(os.getgrouplist(username, user.pw_gid)) != {user.pw_gid}):
                continue
            folder = Path(directory)
            st = folder.lstat()
            if not stat.S_ISDIR(st.st_mode) or st.st_uid != user.pw_uid or os.path.ismount(directory):
                continue
            verdict = call(["sudo", "-n", "-l", "-U", username], (0, 1))
            if re.fullmatch("User " + username + r" is not allowed to run sudo on [A-Za-z0-9_.-]+\.", verdict):
                result[f"{username} · UID {uid}"] = user
        except (KeyError, OSError, ValueError):
            continue
    return result


def isolate(user):
    directory = os.open(user.pw_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(directory)
        require(info.st_uid == user.pw_uid and not info.st_mode & 0o7000 and info.st_mode & 0o700 == 0o700)
        require("system.posix_acl_access" not in os.listxattr(directory), "Папка использует расширенные права ACL.")
        os.fchmod(directory, 0o700)
        require(stat.S_IMODE(os.fstat(directory).st_mode) == 0o700)
    finally:
        os.close(directory)
    return f"Доступ к {user.pw_dir} ограничен владельцем. Вложенные права сохранены."


def quotas_enabled():
    if not all(shutil.which(s) for s in ("quota", "quotaon", "setquota", "findmnt")):
        return False
    try:
        fs = call(["findmnt", "-nr", "-M", "/home", "-o", "FSTYPE"])
        return (fs == "ext4" and bool(re.fullmatch(r"user quota on /home \([^)]+\) is on",
                                                  call(["quotaon", "-p", "-u", "/home"], (0, 1)))))
    except ValueError:
        return False


def quota_usage(uid):
    # Request one local filesystem, raw grace times, numeric sizes in KiB and no wrapping.
    rows = call(["quota", "-ulvwp", "--filesystem=/home", str(uid)], (0, 1)).splitlines()
    error = "Не удалось надёжно определить действующие квоты. Изменения остановлены."
    require(len(rows) >= 3, error)
    values = rows[-1].split()
    require(len(values) == 9 and values[0].startswith("/dev/"), error)
    numbers = [v.rstrip("*") for v in values[1:]]
    require(all(s.isdecimal() for s in numbers), error)
    used, soft, hard, _, _, files_soft, files_hard, _ = map(int, numbers)
    return used, soft, hard, files_soft, files_hard


def set_quota(user, values):
    require(quotas_enabled(), "Нужен отдельный раздел ext4 /home с включёнными квотами пользователей.")
    soft = amount(values["soft"], 1, 16_777_216) * 1024
    hard = amount(values["hard"], 1, 16_777_216) * 1024
    uid = user.pw_uid
    used, _, _, inode_soft, inode_hard = quota_usage(uid)
    require(used <= soft <= hard, "Мягкий порог должен покрывать текущее использование и не превышать жёсткий.")
    call(["setquota", "-u", str(uid), str(soft), str(hard), str(inode_soft), str(inode_hard), "/home"])
    require(quota_usage(uid)[1:] == (soft, hard, inode_soft, inode_hard), "Квоты отправлены. Проверьте результат на сервере.")
    return f"{user.pw_name} · /home · {soft//1024} и {hard//1024} МиБ. Квоты числа файлов сохранены."


def group(user):
    return Path("/sys/fs/cgroup/user.slice") / f"user-{user.pw_uid}.slice"


def active_slice(user):
    cgroup = group(user)
    return (Path("/run/systemd/system").is_dir() and shutil.which("systemctl") and
            all((cgroup / f).is_file() for f in ("cpu.max", "memory.max", "memory.current", "pids.max", "pids.current")))


def set_slice(user, values):
    require(active_slice(user), "Нужен активный пользовательский slice systemd с контроллерами CPU, памяти и процессов.")
    target = group(user)
    cpu = amount(values["cpu"], 1, CPU_MAX)
    memory = amount(values["memory"], 128, 4_194_304) * MIB
    tasks = amount(values["tasks"], 32, 1_000_000)
    require(memory >= int((target/"memory.current").read_text()) + 32*MIB and
            tasks >= int((target/"pids.current").read_text()) + 8,
            "Оставьте запас не менее 32 МиБ памяти и 8 задач сверх текущего использования.")
    call(["systemctl", "set-property", target.name, f"CPUQuota={cpu}%", f"MemoryMax={memory}", f"TasksMax={tasks}"])
    actual, period = (target/"cpu.max").read_text().split()
    require(actual.isdecimal() and int(actual)*100 == int(period)*cpu and
            (target/"memory.max").read_text().strip() == str(memory) and
            (target/"pids.max").read_text().strip() == str(tasks),
            "Команда отправлена, но значения cgroup не совпадают. Сверьте лимиты перед повтором.")
    return f"{user.pw_name} · CPU {cpu}% · {memory//MIB} МиБ · до {tasks} задач."


def docker_targets():
    if not shutil.which("docker") or not Path("/var/run/docker.sock").is_socket():
        return {}
    ids = call(DOCKER + ["ps", "--no-trunc", "--format", "{{.ID}}"]).splitlines()
    if not ids:
        return {}
    require(len(ids) <= 256 and all(re.fullmatch("[a-f0-9]{64}", ident) for ident in ids))
    # Never collect container environment, arguments or mounted host paths.
    fmt = "\t".join("{{json ." + f + "}}" for f in COLUMNS) + "\t{{len .Mounts}}"
    rows = call(DOCKER + ["inspect", "--type", "container", "--format", fmt, *ids])
    result = {}
    for line in rows.splitlines():
        parts = line.split("\t")
        if len(parts) != len(COLUMNS) + 1 or parts[-1] != "0":
            continue
        rec = {key: json.loads(raw) for key, raw in zip(COLUMNS, parts)}
        match = re.fullmatch(r"([1-9][0-9]{3,8})(?::[1-9][0-9]{3,8})?", rec["Config.User"])
        if (not match or rec["Id"] not in ids or not re.fullmatch(r"/[A-Za-z0-9][\w.-]*", rec["Name"])
                or not rec["State.Running"] or rec["HostConfig.Privileged"]
                or rec["HostConfig.CapAdd"] or rec["HostConfig.Devices"]
                or rec["HostConfig.PidMode"] not in ("", "private")
                or rec["HostConfig.IpcMode"] not in ("", "private", "none")
                or rec["HostConfig.NetworkMode"] == "host"
                or rec["HostConfig.CpuQuota"] or rec["HostConfig.CpuPeriod"]):
            continue
        result[rec["Name"][1:] + " · " + rec["Id"][:12]] = rec
    return result


def update_container(container, values):
    ident = container["Id"]
    cpu = amount(values["cpu"], 1, CPU_MAX)
    memory = amount(values["memory"], 128, 4_194_304)
    stats = call(DOCKER + ["stats", "--no-stream", "--format", "{{.MemUsage}}", ident])
    used = re.fullmatch(r"([0-9.]+)(B|KiB|MiB|GiB|TiB)\s*/.*", stats)
    require(used and re.fullmatch(r"\d+(?:\.\d+)?", used[1]), "Не удалось определить текущее потребление памяти.")
    scale = {"B": 1, "KiB": 1024, "MiB": MIB, "GiB": 1024*MIB, "TiB": 1024**2*MIB}
    require(memory*MIB >= float(used[1])*scale[used[2]] + 32*MIB, "Оставьте не менее 32 МиБ запаса.")
    swap = amount(values["total"], 128, 8_388_608)
    require(swap >= memory, "Общий предел памяти и подкачки не может быть меньше лимита RAM.")
    call(DOCKER + ["update", "--cpus", f"{cpu/100:.2f}", "--memory", f"{memory}m", "--memory-swap", f"{swap}m", ident])
    check = call(DOCKER + ["inspect", "--type", "container", "--format",
                           "{{.HostConfig.NanoCpus}} {{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}", ident])
    require(check == f"{cpu*10_000_000} {memory*MIB} {swap*MIB}", "После обновления Docker сообщил другие лимиты. Проверьте состояние.")
    return f"{container['Name'][1:]} · CPU {cpu}% · {memory} МиБ."


def form(action, title, hint, choices, *params):
    fields = [dict(key="target", title="Цель", kind="choice", options=list(choices), value=next(iter(choices)), optional=False)]
    fields += [dict(key=k, title=v, kind="text", options=[], value="", optional=False) for k, v in params]
    return dict(id=action, title=title, hint=hint, fields=fields)


def inventory():
    actions, items = [], []
    resources = (("cpu", f"CPU, % от одного ядра · 1–{CPU_MAX}"), ("memory", "Память, МиБ · от 128"))
    try:
        tenants = users()
    except (OSError, ValueError):
        tenants = {}
    if not tenants:
        items.append(dict(title="Пользователи", subtitle="Нет проверенных локальных пользователей с личной группой без sudo."))
    active = {}
    open_homes = {}
    for label, user in tenants.items():
        try:
            access = stat.S_IMODE(os.lstat(user.pw_dir).st_mode)
            if access & 0o077:
                open_homes[label] = user
            info = f"{user.pw_dir} · права {access:04o}"
            if active_slice(user):
                active[label] = user
                info += " · systemd"
            items.append(dict(title=label, subtitle=info))
        except OSError:
            continue
    if open_homes:
        actions.append(form("limitHome", "Закрыть домашнюю папку",
                            "Права 0700 только для самой папки. Веб-сервер и другие пользователи могут потерять доступ.",
                            open_homes))
    if active:
        actions.append(form("limitSystemd", "Лимиты пользователя",
                            "Постоянные лимиты для текущего slice и будущих сеансов. При нехватке памяти процессы могут завершиться.",
                            active, *resources, ("tasks", "Количество задач · от 32")))
    else:
        items.append(dict(title="Лимиты systemd", subtitle="Нет подходящих активных сеансов с CPU, памятью и PID в cgroup v2."))
    if tenants and quotas_enabled():
        actions.append(form("limitQuota", "Квота диска на /home",
                            "Заменит оба порога пользователя на разделе /home. Квоты количества файлов сохранятся.",
                            tenants, ("soft", "Мягкий порог, МиБ"), ("hard", "Жёсткий предел, МиБ")))
    else:
        items.append(dict(title="Дисковые квоты", subtitle="Нужны пользователь, quota и отдельный ext4-раздел /home с активными квотами."))
    try:
        containers = docker_targets()
    except (OSError, ValueError, TypeError):
        containers = {}
    if containers:
        for label, info in containers.items():
            cpu = info["HostConfig.NanoCpus"] / 10_000_000
            memory = info["HostConfig.Memory"] / MIB
            items.append(dict(title=label, subtitle="Docker · CPU " + (f"{cpu:g}%" if cpu else "без лимита")
                              + " · RAM " + (f"{memory:g} МиБ" if memory else "без лимита")))
        actions.append(form("limitDocker", "Лимиты Docker",
                            "Применит ограничения работающему контейнеру. RAM и подкачка указываются суммарно. При нехватке памяти возможна остановка.",
                            containers, *resources, ("total", "RAM и подкачка вместе, МиБ")))
    else:
        items.append(dict(title="Лимиты Docker", subtitle="Нужен локальный Docker с непривилегированным контейнером без томов и числовым UID от 1000."))
    return dict(items=items, actions=actions)


def perform(action, values):
    required = {"limitHome": set(), "limitSystemd": {"cpu", "memory", "tasks"},
                "limitQuota": {"soft", "hard"}, "limitDocker": {"cpu", "memory", "total"}}
    require(action in required and isinstance(values, dict) and set(values) == required[action] | {"target"}
            and all(isinstance(v, str) for v in values.values()), "Проверьте значения полей.")
    try:
        target = values["target"]
        if action == "limitDocker":
            container = docker_targets().get(target)
            require(container, "Контейнер отсутствует или изменился.")
            return update_container(container, values)
        user = users().get(target)
        require(user, "Учётная запись не прошла повторную проверку.")
        if action == "limitHome":
            return isolate(user)
        if action == "limitQuota":
            return set_quota(user, values)
        return set_slice(user, values)
    except (OSError, KeyError, TypeError, json.JSONDecodeError, UnicodeError):
        raise ValueError("Не удалось подтвердить параметры цели. Обновите список и проверьте результат.") from None
