"""Dispatch one fixed, bundled module per SSH channel. Never import code from the remote cwd."""
import fcntl
import json
import os
from pathlib import Path
import signal
import sys
from types import ModuleType


def load(name, source, **bindings):
    module = ModuleType(name)
    vars(module).update(bindings)
    exec(compile(source, name + ".py", "exec"), vars(module))
    return module


def guarded(hosting):
    return hosting.sites_read_only() or any(Path(p).exists() for p in (
        "/usr/local/psa", "/usr/local/hestia", "/usr/local/cpanel", "/usr/local/vesta"))


def dispatch(hosting, module, operation, values):
    cms_only = operation == "cms" or (not operation and values == {"view": "cms"})
    available = module.cms_inventory() if cms_only and hasattr(module, "cms_inventory") else module.inventory()
    if guarded(hosting):
        if operation:
            raise ValueError("Обнаружена внешняя панель. Операция недоступна.")
        available.update(actions=[], warning="Настройки контролирует внешняя панель. Доступен только просмотр.")
    if not operation:
        return available
    actions = [a for a in available.get("actions", []) if a["id"] == operation]
    if len(actions) != 1:
        raise ValueError("Операция недоступна. Обновите раздел.")
    fields = actions[0].get("fields", [])
    if not isinstance(values, dict) or values.keys() - {f["key"] for f in fields}:
        raise ValueError("Неверный набор параметров.")
    validated = {}
    for f in fields:
        value = values.get(f["key"], "")
        if not isinstance(value, str) or "\0" in value or len(value.encode()) > 16384:
            raise ValueError("Проверьте значение поля «" + f["title"] + "».")
        if not f.get("optional") and not value.strip():
            raise ValueError("Заполните поле «" + f["title"] + "».")
        if f.get("kind") == "choice" and value and value not in f.get("options", []):
            raise ValueError("Состав вариантов изменился. Обновите раздел.")
        validated[f["key"]] = value
    try:
        message = module.perform(operation, validated)
    except (ValueError, hosting.Problem) as exc:
        if any(f.get("kind") == "secret" and validated[f["key"]] and validated[f["key"]] in str(exc) for f in fields):
            raise ValueError("Сервис отклонил операцию. Проверьте параметры.") from None
        raise
    if any(f.get("kind") == "secret" and validated[f["key"]] and validated[f["key"]] in message for f in fields):
        raise ValueError("Ответ скрыт. Проверьте состояние сервиса.")
    return dict(message=message)


def main():
    os.environ.update(PATH="/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin", LC_ALL="C.UTF-8")
    os.umask(0o077)
    if os.geteuid() != 0:
        raise ValueError("Нужен вход под root.")
    data = json.loads(sys.stdin.buffer.readline(2_000_000))
    hosting = load("hosting", data["hosting"])
    module = load("operations", data["module"], hosting=hosting, hosting_source=data["hosting"], module_source=data["module"])
    action = data["action"]
    try:
        if not action:
            return dispatch(hosting, module, "", data.get("values", {}))
        with open("/run/serverboshqaruvi.lock", "a") as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError("На сервере выполняется другая операция.")
            signal.signal(signal.SIGHUP, signal.SIG_IGN)
            return dispatch(hosting, module, action, data["values"])
    except (hosting.Problem, ValueError) as error:
        if type(error) not in (hosting.Problem, ValueError):
            raise
        return dict(error=str(error)[:800])


if __name__ == "__main__":
    try:
        response = main()
    except Exception as error:
        response = dict(error=f"Не удалось завершить операцию ({type(error).__name__}). Обновите данные.")
    print(json.dumps(response, ensure_ascii=False))
