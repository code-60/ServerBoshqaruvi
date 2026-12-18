#!/bin/sh
# Run from the repository root. Start with the image described in Tests/smoke.py.
# docker --context desktop-linux build -t sb-backup:qa13 - <<'END'
# FROM sb-smoke-ubuntu:release11
# RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cron ca-certificates
# END
set -eu
case "$(docker --context desktop-linux context inspect --format '{{.Endpoints.docker.Host}}')" in
  unix://*) ;;
  *) exit 1 ;;
esac
docker --context desktop-linux run --rm --init --network=none --pull=never -i \
  -v "$PWD/ServerBoshqaruvi:/opt/app:ro" sb-backup:qa13 sh -eu <<'BOOT'
service cron start
service nginx start
d=/etc/serverboshqaruvi/certificates/cron.example.test
mkdir -p "$d"
cd "$d"
umask 077
openssl req -x509 -newkey ed25519 -nodes -subj '/CN=Lab Root' -days 1 \
  -keyout /run/ca.key -out /run/ca.crt -addext 'basicConstraints=critical,CA:TRUE'
export SSL_CERT_FILE=/run/ca.crt
openssl req -newkey ed25519 -nodes -subj '/CN=cron.example.test' -keyout privkey.pem \
  -out /run/request -addext 'subjectAltName=DNS:cron.example.test,DNS:www.cron.example.test'
openssl x509 -req -in /run/request -CA /run/ca.crt -CAkey /run/ca.key -set_serial 3 -days 1 \
  -copy_extensions copy -out fullchain.pem
python3 -IB -u - <<'PY'
from pathlib import Path
import datetime, json, os, subprocess, time
root = Path("/opt/app")
source = (root/"Hosting.py").read_text()
runner = (root/"Operations/runner.py").read_text()
def call(module, action="", expect_refusal=False, **values):
    req = dict(heading="lab", action=action, module=(root/"Operations"/(module+".py")).read_text(),
               hosting=source, values=values)
    result = json.loads(subprocess.check_output(["python3", "-IB", "-c", runner], input=json.dumps(req).encode()+b"\n"))
    if expect_refusal:
        assert "внешняя панель" in result["error"], result
    else:
        assert "error" not in result, result
    return result

registry = {"__name__": "hosting"}
exec(source, registry)
name = "cron.example.test"
os.umask(0o022)
registry["handle"](dict(action="createSite", name=name, www=True))
assert "importTLS" in [a["id"] for a in call("security")["actions"]]
print(call("security", "importTLS", site=name)["message"])
owned = registry["managed_site"](name)
assert owned["certificate"].startswith("sb-manual-")
jobs = {"__name__": "automation", "hosting": type("Hosting", (), registry)}
exec((root/"Operations/automation.py").read_text(), jobs)
jobs["tls_check"](name)
assert any(c["linkedSites"] == [name] for c in registry["certificate_inventory"]()["certificates"])
print("PASS imported certificate, verified HTTPS and inventory")
at = (datetime.datetime.now()+datetime.timedelta(seconds=67)).strftime("%H:%M")
print(call("automation", "site", name=name, at=at)["message"], at)
job = "Сайт · " + name
folder, = jobs["JOBS"].glob("sb-*")
before = registry["backup_list"]()["backups"]
assert not before
for _ in range(85):
    if (folder/"status").exists():
        break
    time.sleep(1)
else:
    raise RuntimeError("Cron job did not run")
print((folder/"status").read_text())
copy, = registry["backup_list"]()["backups"]
assert copy["source"] == name
print(call("automation", "run", job=job)["message"])
assert len(registry["backup_list"]()["backups"]) == 2
print(call("automation", "disable", job=job)["message"])
assert not folder.exists() and not (jobs["CRON"]/folder.name).exists()
assert len(registry["backup_list"]()["backups"]) == 2
print("PASS real cron scheduling, manual repeat, disable and archive preservation")
Path("/usr/local/mgr5").mkdir(parents=True)
for module in ("stack", "network", "data", "security", "automation", "limits"):
    state = call(module)
    assert state["actions"] == [] and "внешняя панель" in state["warning"]
    call(module, "invalid", expect_refusal=True)
    print("PASS external panel guard", module)
PY
BOOT
