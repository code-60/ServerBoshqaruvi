#!/bin/sh
# From the project root: sh Tests/acme-smoke.sh
# Prepare the disposable arm64 image once with Docker Desktop:
# docker --context desktop-linux build -t sb-pebble:qa12 - <<'END'
# FROM ghcr.io/letsencrypt/pebble@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef AS ca
# FROM ubuntu:24.04
# RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends certbot nginx openssl ca-certificates procps
# COPY --from=ca /app /usr/local/bin/pebble
# END
set -eu
case "$(docker --context desktop-linux context inspect --format '{{.Endpoints.docker.Host}}')" in
    unix://*) ;;
    *) echo 'Local Docker Desktop is required' >&2; exit 1 ;;
esac
# Ubuntu 24.04 ships Certbot 2.9, with a 30-day renewal threshold.
for days in 1 90; do
docker --context desktop-linux run --rm -i --init --pull=never --network=none \
    --env "DAYS=$days" \
    --add-host site.example.test:127.0.0.1 --add-host www.site.example.test:127.0.0.1 \
    --mount "type=bind,src=$PWD/ServerBoshqaruvi/Hosting.py,target=/opt/Hosting.py,readonly" \
    --mount "type=bind,src=$PWD/ServerBoshqaruvi/Operations/automation.py,target=/opt/automation.py,readonly" \
    --tmpfs /run/acmetest --tmpfs /var/lib/letsencrypt \
    sb-pebble:qa12 sh -eu <<'TEST'
cd /run/acmetest
certbot --version
pebble -version
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
    -subj '/CN=Local test root' -addext 'basicConstraints=critical,CA:TRUE' \
    -keyout root.key -out root.pem
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj '/CN=localhost' \
    -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' -keyout service.key -out service.req
openssl x509 -req -in service.req -CA root.pem -CAkey root.key -set_serial 2 -days 1 \
    -copy_extensions copy -out service.pem
cat > pebble.json <<CONFIG
{"pebble":{
  "listenAddress":"127.0.0.1:14000", "managementListenAddress":"127.0.0.1:15000",
  "certificate":"service.pem", "privateKey":"service.key", "httpPort":80, "tlsPort":443,
  "profiles":{"default":{"description":"Test certificate","validityPeriod":$((DAYS * 86400))}}
}}
CONFIG
export REQUESTS_CA_BUNDLE=/run/acmetest/root.pem
PEBBLE_AUTHZREUSE=0 PEBBLE_VA_NOSLEEP=1 pebble -config pebble.json >pebble.log 2>&1 &
service nginx start
python3 -IB - <<'PY'
from pathlib import Path
import hashlib, http.client, importlib.util, os, ssl, subprocess, time, urllib.request

spec = importlib.util.spec_from_file_location("panel", "/opt/Hosting.py")
panel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(panel)
panel.ACME_DIRECTORY = "https://localhost:14000/dir"
api = ssl.create_default_context(cafile="root.pem")
for i in range(30):
    try:
        with urllib.request.urlopen("https://localhost:15000/roots/0", context=api, timeout=2) as stream:
            Path("issuing.pem").write_bytes(stream.read())
            os.environ["SSL_CERT_FILE"] = "/run/acmetest/issuing.pem"
            tls = ssl.create_default_context(cafile="issuing.pem")
        break
    except urllib.error.URLError:
        if i == 29:
            raise
        time.sleep(0.2)

def challenges():
    return sum("GET /.well-known/acme-challenge/" in row and '" 200 ' in row
               for row in Path("/var/log/nginx/access.log").read_text().splitlines())


host = "site.example.test"
names = [host, "www." + host]


def request(action, **options):
    return panel.handle(dict(action=action, name=host, www=True, **options))


def certificate():
    items = request("certificates")["certificates"]
    (cert,) = [item for item in items if item["name"] == host]
    assert cert["domains"] == names and cert["linkedSites"] == [host]
    return cert


def check_tls(cert):
    for name in names:
        for attempt in range(40):
            con = http.client.HTTPSConnection(name, context=tls, timeout=3)
            try:
                con.connect()
                digest = hashlib.sha256(con.sock.getpeercert(binary_form=True)).hexdigest()
                if digest == cert["id"]:
                    con.request("GET", "/")
                    with con.getresponse() as reply:
                        assert reply.status == 200
                    break
            except ConnectionRefusedError:
                pass
            finally:
                con.close()
            time.sleep(0.1)
        else:
            raise AssertionError("Nginx did not serve the expected certificate")


request("createSite", spa=True)
print(request("issue", previous="", email="operator@example.test", terms=True)["message"])
before = certificate()
check_tls(before)
assert before["renewable"] and challenges() >= 2
print("PASS issuance, HTTP-01, SAN, trusted TLS and HTTP 200 for both names")
count = challenges()
result = request("renew", previous=host, certificate=host, certificateID=before["id"])
after = certificate()
check_tls(after)
if os.environ["DAYS"] == "1":
    assert after["id"] != before["id"] and challenges() >= count + 2
    assert "Сертификат обновлён" in result["message"]
    print("PASS renewal, second HTTP-01, new SHA-256 served by Nginx for both names")
else:
    assert after["id"] == before["id"] and challenges() == count
    assert "Сертификат не изменился" in result["message"]
    print("PASS renewal not due, no new challenge or fingerprint change")

# Execute the self-contained task without the SSH process on a disposable CA.
tasks = importlib.util.spec_from_file_location("tasks", "/opt/automation.py")
jobs = importlib.util.module_from_spec(tasks)
tasks.loader.exec_module(jobs)
jobs.hosting = panel
jobs.hosting_source = Path("/opt/Hosting.py").read_text().replace("https://acme-v02.api.letsencrypt.org/directory", panel.ACME_DIRECTORY)
jobs.module_source = Path("/opt/automation.py").read_text()
jobs.CRON.mkdir(exist_ok=True)
job = dict(kind="tls", name=host, mode="cron", at="03:00", bucket="")
jobs.install(job)
folder = jobs.JOBS / jobs.job_id(job)
subprocess.run(["/usr/bin/python3", "-IB", folder / "run.py"], check=True)
assert "Проверено применение" in (folder / "status").read_text()
updated = certificate()
check_tls(updated)
assert (updated["id"] != after["id"]) == (os.environ["DAYS"] == "1")
print("PASS standalone scheduled renewal and verified TLS fingerprint")
if os.environ["DAYS"] == "1":
    jobs.perform("disable", dict(job="SSL · " + host))
    jobs.DEPLOY.mkdir(parents=True, exist_ok=True)
    job["mode"] = "deploy"
    jobs.install(job)
    subprocess.run(["certbot", "renew", "--non-interactive", "--no-random-sleep-on-renew",
                    "--cert-name", host], check=True)
    assert "Проверено применение" in (folder / "status").read_text()
    applied = certificate()
    assert applied["id"] != updated["id"]
    check_tls(applied)
    print("PASS Certbot deploy hook and live HTTPS after independent renewal")
PY
TEST
done
