#!/bin/sh
# Isolated S3-compatible test, no real endpoints or user profiles.
# The local sb-cron-qa:13 image is based on sb-backup:qa13 (see operations-smoke.sh).
# Add AWS CLI v2 to /usr/local/bin/aws and install moto[server] in /opt/test.
set -eu
case "$(docker --context desktop-linux context inspect --format '{{.Endpoints.docker.Host}}')" in
  unix://*) ;;
  *) exit 1 ;;
esac
docker --context desktop-linux run --rm -i --init --network=none --pull=never \
  -v "$PWD/ServerBoshqaruvi:/opt/app:ro" sb-cron-qa:13 sh -eu <<'RUN'
if ! command -v aws >/dev/null; then
    ln -s /opt/aws-cli-test/aws/dist/aws /usr/local/bin/aws
fi
export AWS_ENDPOINT_URL=http://127.0.0.1:5000 AWS_DEFAULT_REGION=us-east-1 AWS_ACCESS_KEY_ID="$(openssl rand -hex 10)" AWS_SECRET_ACCESS_KEY="$(openssl rand -hex 20)"
/opt/test/bin/moto_server -H 127.0.0.1 > /tmp/moto.log 2>&1 &
for i in $(seq 1 60); do
    if curl -fsS "$AWS_ENDPOINT_URL/" >/dev/null 2>&1; then break; fi
    sleep 1
done
aws s3api create-bucket --bucket sb-test-backups
service nginx start
python3 -IB -u - <<'PY'
from pathlib import Path
import importlib.util, subprocess
def module(name):
    spec=importlib.util.spec_from_file_location("lab", "/opt/app/"+name+".py")
    lab=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(lab)
    return lab
host=module("Hosting")
jobs=module("Operations/automation")
jobs.hosting=host
host.handle(dict(action="createSite",name="lab.example.test"))
b=host.create_backup("site","lab.example.test","")["backupID"]
try:
    print(jobs.upload(b,"sb-test-backups"))
except Exception:
    subprocess.run(["aws","s3api","head-object","--bucket","sb-test-backups","--key",f"serverboshqaruvi/{b}/site.tar.gz","--checksum-mode","ENABLED"])
    raise
for name in ("site.tar.gz","manifest.json"):
    data=subprocess.check_output(["aws","s3","cp",f"s3://sb-test-backups/serverboshqaruvi/{b}/{name}","-"])
    assert data==(host.BACKUPS/b/name).read_bytes()
try:
    jobs.upload(b,"sb-test-backups")
except host.Problem:
    print("PASS duplicate refused and original bytes confirmed")
else:
    raise AssertionError
PY
RUN
