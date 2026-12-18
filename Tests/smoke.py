"""Local integration test after an arm64 release build on macOS.

python3 Tests/smoke.py DerivedData/Release11/Release DerivedData/sftp-packages/checkouts

Use local Docker Desktop. Prepare its image once, separately, with no build context:
docker --context desktop-linux build -t sb-smoke-ubuntu:release11 - <<'END'
FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends tini \
 && DEBIAN_FRONTEND=noninteractive tini -s -- apt-get install -y --no-install-recommends \
 openssh-server python3 openssl nginx mysql-server php8.3-fpm curl procps \
 && rm -f /etc/ssh/ssh_host_*_key*
END

Optional PostgreSQL checks: set SB_SMOKE_POSTGRES=1 and prepare the image with cron from
operations-smoke.sh, then run:
docker --context desktop-linux build -t sb-smoke-postgres:qa13 - <<'END'
FROM sb-backup:qa13
RUN DEBIAN_FRONTEND=noninteractive tini -s -- apt-get install -y --no-install-recommends postgresql
END
"""
import os
from pathlib import Path
import secrets
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "ServerBoshqaruvi"
DOCKER = ["docker", "--context", "desktop-linux"]
POSTGRES = os.environ.get("SB_SMOKE_POSTGRES") == "1"
IMAGE = "sb-smoke-postgres:qa13" if POSTGRES else "sb-smoke-ubuntu:release11"


def build(work, release, checkouts):
    maps = [checkouts / "swift-atomics/Sources/_AtomicsShims/include/module.modulemap"]
    maps += sorted(checkouts.glob("swift-nio/Sources/CNIO*/include/module.modulemap"))
    flags = [flag for path in maps for flag in ("-Xcc", f"-fmodule-map-file={path}")]
    sources = ("Hosting", "SFTPChannel", "SFTPClient", "SSHConnection", "SSHPasswordFile", "ServerOverview")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-target", "arm64-apple-macos14",
                    "-I", release, *flags, "-o", work / "smoke", ROOT / "Tests/Smoke.swift",
                    *(APP / (name + ".swift") for name in sources), *sorted(release.glob("*.o"))], check=True)
    bundled = release / "ServerBoshqaruvi.app/Contents/Resources/Hosting.py"
    if bundled.read_bytes() != (APP / "Hosting.py").read_bytes():
        raise RuntimeError("Rebuild first: Hosting.py changed")
    shutil.copyfile(bundled, work / "Hosting.py")
    for source in (APP / "Operations").glob("*.py"):
        if source.read_bytes() != (bundled.parent / "Operations" / source.name).read_bytes():
            raise RuntimeError("Rebuild first: " + source.name)
    shutil.copytree(bundled.parent / "Operations", work / "Operations")


SETUP = r"""
mkdir -p /run/sshd /root/smoke
ln -s /root/smoke/пример.bin /root/smoke-link
ssh-keygen -q -t ed25519 -N '' -f /run/smoke_key
cat >/run/sshd_smoke.conf <<'EOF'
HostKey /run/smoke_key
PermitRootLogin yes
AuthenticationMethods password
PasswordAuthentication yes
Subsystem sftp internal-sftp
EOF
name=smoke.example.test
cert=/etc/letsencrypt/live/$name
mkdir -p "$cert"
openssl req -x509 -newkey ed25519 -nodes -days 5 -subj "/CN=$name" \
    -addext "subjectAltName=DNS:$name" -keyout "$cert/privkey.pem" -out "$cert/fullchain.pem"
service mysql start
mysql --protocol=socket <<'SQL'
CREATE DATABASE smoke_seed;
CREATE TABLE smoke_seed.orders (amount INT);
INSERT INTO smoke_seed.orders VALUES (7), (42);
CREATE VIEW smoke_seed.summary AS SELECT SUM(amount) AS total FROM smoke_seed.orders;
SQL
service php8.3-fpm start
service nginx start
"""

VERIFY = r"""
name=smoke.example.test
root=/var/www/sb-$name/public
echo '<?php echo 6 * 7;' > "$root/smoke.php"
test "$(curl -fsS --noproxy '*' --max-time 5 --cacert "/etc/letsencrypt/live/$name/fullchain.pem" \
    --resolve "$name:443:127.0.0.1" "https://$name/smoke.php")" = 42
test "$(mysql --protocol=socket -NB smoke_copy -e 'SELECT SUM(amount) FROM orders')" = 49
cmp "$root/index.html" /var/backups/serverboshqaruvi/restore-*/index.html
echo "PASS HTTPS hostname, PHP, restored database rows and site contents"
"""


if POSTGRES:
    SETUP += r"""
service postgresql start
service cron start
runuser -u postgres -- createdb smoke_pg
runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -d smoke_pg -c 'CREATE TABLE orders AS SELECT 42 AS amount'
"""
    VERIFY += r"""
test "$(runuser -u postgres -- psql -X -qAt -d smoke_copy -c 'SELECT SUM(amount) FROM orders')" = 42
echo "PASS PostgreSQL restored rows"
"""


def exercise(work, cid):
    inside = [*DOCKER, "exec", "-i", cid]
    subprocess.run([*inside, "sh", "-eu"], input=SETUP.encode(), check=True, timeout=90)
    password = secrets.token_urlsafe(36)
    subprocess.run([*inside, "chpasswd"], input=f"root:{password}\n".encode(), check=True)
    key = subprocess.check_output([*inside, "ssh-keygen", "-lf", "/run/smoke_key.pub"], text=True).split()[1]

    class SSH(socketserver.BaseRequestHandler):
        # Each accepted socket runs one fresh inetd-style OpenSSH connection, no published ports.
        def handle(self):
            subprocess.run([*inside, "/usr/sbin/sshd", "-i", "-e", "-f", "/run/sshd_smoke.conf"],
                           stdin=self.request, stdout=self.request)

    with socketserver.ThreadingTCPServer(("127.0.0.1", 0), SSH) as server:
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            subprocess.run([work / "smoke", str(server.server_address[1]), key], input=(password + "\n").encode(), check=True)
        finally:
            server.shutdown()
    subprocess.run([*inside, "sh", "-eu"], input=VERIFY.encode(), check=True, timeout=20)


def run(work):
    host = subprocess.check_output([*DOCKER, "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"], text=True)
    if not host.startswith("unix://"):
        raise RuntimeError("Local Docker Desktop is required")
    cid = subprocess.check_output([*DOCKER, "run", "-d", "--pull=never", "--rm", "--init", "--network=none",
                                   "--name", "sb-smoke-" + secrets.token_hex(6), IMAGE, "sleep", "infinity"], text=True).strip()
    try:
        exercise(work, cid)
    finally:
        subprocess.run([*DOCKER, "rm", "-f", cid], check=True, stdout=subprocess.DEVNULL)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    os.umask(0o077)
    base = ROOT / "DerivedData/verification11"
    base.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=base) as tmp:
        build(Path(tmp), Path(sys.argv[1]), Path(sys.argv[2]))
        run(Path(tmp))
