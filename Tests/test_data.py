"""Unit tests run without system access. Additional integration tests require a fresh disposable container.

docker --context desktop-linux build -t sb-data03-local:qa - <<'END'
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends postgresql mariadb-server vsftpd python3 openssl libpam-pwdfile systemd procps ca-certificates
END
docker --context desktop-linux run --rm --init --network=none --pull=never -e SB_TEST_DATA=disposable \
  -v "$PWD/ServerBoshqaruvi/Operations/data.py:/opt/ServerBoshqaruvi/Operations/data.py:ro" \
  -v "$PWD/ServerBoshqaruvi/Hosting.py:/opt/ServerBoshqaruvi/Hosting.py:ro" \
  -v "$PWD/Tests/test_data.py:/opt/Tests/test_data.py:ro" sb-data03-local:qa python3 -IB /opt/Tests/test_data.py -v
"""
import ftplib
import importlib.util
import io
import json
import os
from pathlib import Path
import secrets
import ssl
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("sb_data", Path(__file__).resolve().parents[1] / "ServerBoshqaruvi/Operations/data.py")
data = importlib.util.module_from_spec(spec)
spec.loader.exec_module(data)
spec = importlib.util.spec_from_file_location("hosting", Path(__file__).resolve().parents[1] / "ServerBoshqaruvi/Hosting.py")
panel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(panel)


class DataChecks(unittest.TestCase):
    def test_postgres_backup_targets(self):
        with patch.object(panel, "postgres_query") as query:
            for name in ("postgres", "template0", "template1", "pg_clone", "-d", "a;b", "db\n", "a" * 64, ""):
                with self.assertRaises(panel.Problem):
                    panel.handle(dict(action="backup", kind="postgres", name=name))
                with self.assertRaises(panel.Problem):
                    panel.restore_postgres(None, name)
            query.assert_not_called()
            query.return_value = ["150002", "app"]
            with self.assertRaises(panel.Problem):
                panel.postgres_databases()

    def test_unsupported_names_and_actions(self):
        with patch.object(data, "run") as run:
            for name in ("pg_user", "a;b", "db\n", "information_schema", "root", "template1", "a" * 64, ""):
                with self.assertRaises(ValueError):
                    data.perform("pgCreate", {"database": name})
            with self.assertRaises(ValueError):
                data.perform("exec", {})
            with self.assertRaises(ValueError):
                data.perform("mariaCreate", {"database": "abc", "flags": "--help"})
            run.assert_not_called()

    def test_local_scope(self):
        password = secrets.token_urlsafe(24)
        with patch.object(data, "databases", return_value=["my_db"]), patch.object(data, "run") as run:
            data.perform("mariaGrant", dict(database="my_db", user="reader", password=password, access=data.ACCESS[0]))
            self.assertNotIn(password, str(run.call_args_list[0].args[0]))
            self.assertIn(r"my\_db", run.call_args.args[2])
            self.assertIn("'reader'@'localhost'", run.call_args.args[2])
            self.assertNotIn("ALL PRIVILEGES", run.call_args.args[2])

    def test_existing_user_not_replaced(self):
        with patch.object(data, "databases", return_value=["sample"]), patch.object(data, "sql", side_effect=ValueError()) as sql:
            with self.assertRaises(ValueError):
                data.perform("mariaGrant", dict(database="sample", user="reader", password=secrets.token_hex(20),
                                                access=data.ACCESS[1]))
            self.assertEqual(sql.call_count, 1)
            self.assertTrue(sql.call_args.args[1].startswith("CREATE USER"))

    def test_bad_password_and_credential_redaction(self):
        for value in ("", "a" * 100, "a" * 13 + "\n", "aa'b" * 6):
            with self.assertRaises(ValueError):
                data.check_password(value)
        secret = secrets.token_hex(20)
        with patch.object(data.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, stderr=secret)):
            with self.assertRaisesRegex(ValueError, "^safe$"):
                data.run(["psql"], "safe", secret)

    def test_stack_conflict_and_ftp_configuration(self):
        with patch.object(data, "installable", return_value=False), patch.object(data, "run") as run:
            with self.assertRaises(ValueError):
                data.perform("mariaInstall", {})
            run.assert_not_called()
        for path in ("/tmp/key", "/etc/ssl/../../tmp/key", "/etc/ssl/file\nport=ok"):
            with self.assertRaises(ValueError):
                data.certificate("ftp.example.test", path, path)
        config = data.ftps_config("cert", "key")
        for setting in ["force_local_logins_ssl=YES", "force_local_data_ssl=YES", "anonymous_enable=NO",
                        "chroot_local_user=YES", "require_ssl_reuse=YES"]:
            self.assertIn(setting, config.splitlines())


class SecureFTP(ftplib.FTP_TLS):
    """Use the control channel's TLS session on each passive data connection."""
    def ntransfercmd(self, cmd, rest=None):
        connection, size = ftplib.FTP.ntransfercmd(self, cmd, rest)
        return self.context.wrap_socket(connection, server_hostname=self.host, session=self.sock.session), size


ISOLATED = (os.environ.get("SB_TEST_DATA") == "disposable" and Path("/.dockerenv").exists()
            and Path(__file__).resolve() == Path("/opt/Tests/test_data.py")
            and {p.parent.name for p in Path("/sys/class/net").glob("*/flags") if int(p.read_text(), 16) & 1} == {"lo"})


@unittest.skipUnless(ISOLATED, "requires disposable Ubuntu with no network")
class Ubuntu(unittest.TestCase):
    def test_databases(self):
        for engine, service in (("pg", "postgresql"), ("maria", "mariadb")):
            subprocess.run(["service", service, "start"], check=True)
            for name in ("store_1", "storex1"):
                data.perform(engine + "Create", dict(database=name))
            with self.assertRaises(ValueError):
                data.perform(engine + "Create", dict(database="store_1"))
            writer, reader = secrets.token_hex(21), secrets.token_hex(21)
            for user, password in (("writer", writer), ("reader", reader)):
                data.perform(engine + "Grant", dict(database="store_1", user=user, password=password,
                                                    access=data.ACCESS[int(user == "writer")]))
            # The role can work in its database, but cannot write to a similarly named neighbour.
            for user, secret, database, success in (("writer", writer, "store_1", True),
                                                    ("reader", reader, "store_1", False),
                                                    ("writer", writer, "storex1", False)):
                if engine == "pg":
                    target = ["psql", "-X", "-w", "-h", "127.0.0.1", "-U", user, "-d", database, "-v", "ON_ERROR_STOP=1"]
                    env = {"PGPASSWORD": secret}
                else:
                    target = ["mariadb", "--no-defaults", "--protocol=socket", "--user=" + user, database]
                    env = {"MYSQL_PWD": secret}
                result = subprocess.run(target, env=env, input=f"CREATE TABLE {user}_test(value INT);", text=True,
                                        capture_output=True)
                self.assertEqual(result.returncode == 0, success)
            state = data.inventory()
            self.assertIn(engine + "Grant", [form["id"] for form in state["actions"]])
            self.assertNotIn(writer, json.dumps(state))
            if engine == "maria":
                self.check_maria_restore()
            else:
                self.check_postgres_restore()

    def check_postgres_restore(self):
        self.assertEqual(panel.handle(dict(action="postgresDatabases"))["databases"],
                         [dict(name=n, count=0, size=0, actionable=True) for n in ("store_1", "storex1")])
        data.sql("pg", """CREATE TABLE public.sales (label text, payload bytea);
            INSERT INTO public.sales VALUES ('Кириллица', decode('0001ff','hex'));
            GRANT SELECT ON public.sales TO reader;
            CREATE MATERIALIZED VIEW public.actor AS SELECT session_user::text AS username;""", "store_1")
        key = panel.handle(dict(action="backup", kind="postgres", name="store_1"))["backupID"]
        folder = panel.BACKUPS / key
        archive = folder / "database.dump"
        self.assertEqual(archive.stat().st_mode & 0o777, 0o600)
        self.assertIn(("postgres", key), {(r["kind"], r["name"]) for r in panel.backup_list()["backups"]})
        panel.handle(dict(action="verify", name=key))
        target = "restored_1"
        panel.handle(dict(action="restore", name=key, target=target))
        source = "SELECT label || encode(payload, 'hex') FROM public.sales;"
        self.assertEqual(data.sql("pg", source, "store_1"), "Кириллица0001ff")
        self.assertEqual(data.sql("pg", source, target), "Кириллица0001ff")
        # The materialized view evaluates its expression during pg_restore.
        session = data.sql("pg", "SELECT username FROM public.actor;", target)
        self.assertRegex(session, r"^sb_restore_[0-9a-f]{32}$")
        self.assertEqual(data.sql("pg", f"""SELECT rolcanlogin OR rolsuper OR rolcreatedb OR rolcreaterole
                OR rolreplication OR rolbypassrls OR rolpassword IS NOT NULL FROM pg_authid WHERE rolname='{session}';
            SELECT has_table_privilege('reader','public.sales','select')
                OR has_database_privilege('reader','restored_1','connect');""", target), "f\nf")
        for destination in ("store_1", "storex1", "postgres", target):
            with self.assertRaises(panel.Problem):
                panel.handle(dict(action="restore", name=key, target=destination))
        with archive.open("ab") as stream:
            stream.write(b"broken")
        with self.assertRaisesRegex(panel.Problem, "сумма"):
            panel.handle(dict(action="restore", name=key, target="rejected"))
        self.assertNotIn("rejected", panel.postgres_databases())
        archive.write_bytes(b"invalid archive")
        meta = panel.read_manifest(folder)
        meta["digest"] = panel.digest(archive)
        (folder / "manifest.json").write_text(json.dumps(meta))
        with self.assertRaisesRegex(panel.Problem, "pg_restore"):
            panel.handle(dict(action="verify", name=key))
        # Force a late error on REFRESH under a non-admin session after the table has been copied.
        data.sql("pg", """CREATE MATERIALIZED VIEW public.require_original AS
            SELECT 1 / (session_user = 'postgres')::int AS value;""", "store_1")
        key = panel.handle(dict(action="backup", kind="postgres", name="store_1"))["backupID"]
        with self.assertRaisesRegex(panel.Problem, "Проверьте новую базу"):
            panel.handle(dict(action="restore", name=key, target="rolled_back"))
        self.assertEqual(data.sql("pg", "SELECT to_regclass('public.sales') IS NULL;", "rolled_back"), "t")
        self.assertEqual(data.sql("pg", """SELECT count(*) FROM pg_authid WHERE rolname ~ '^sb_restore_'
            AND (rolcanlogin OR rolpassword IS NOT NULL);"""), "0")
        self.assertEqual(data.sql("pg", source, "store_1"), "Кириллица0001ff")

    def check_maria_restore(self):
        self.assertEqual(panel.db_client(), "mariadb")
        panel.sql("""USE store_1;
                     CREATE TABLE sales (label VARCHAR(32), payload BLOB);
                     INSERT INTO sales VALUES ('Кириллица', X'0001FF');
                     CREATE VIEW sales_view AS SELECT * FROM sales""")
        expected = panel.sql("SELECT HEX(label), HEX(payload) FROM store_1.sales_view")
        self.assertEqual(expected, ["Кириллица".encode().hex().upper() + "\t0001FF"])
        details = panel.handle(dict(action="tables", name="store_1"))
        self.assertIn(("sales", False), {(r["name"], r["view"]) for r in details["tables"]})
        self.assertIn(("sales_view", True), {(r["name"], r["view"]) for r in details["tables"]})
        self.assertTrue(any("reader" in a["name"] and "SELECT" in a["privileges"] for a in details["accounts"]))
        key = panel.handle(dict(action="backup", kind="database", name="store_1"))["backupID"]
        panel.handle(dict(action="verify", name=key))
        panel.handle(dict(action="restore", name=key, target="restored_1"))
        panel.sql("DELETE FROM store_1.sales")
        self.assertEqual(panel.sql("SELECT HEX(label), HEX(payload) FROM restored_1.sales_view"), expected)
        self.assertFalse(panel.handle(dict(action="tables", name="restored_1"))["accounts"])
        with self.assertRaises(panel.Problem):
            panel.handle(dict(action="restore", name=key, target="restored_1"))

    def test_ftps(self):
        # Only the service manager is substituted. Run the exact generated command after verifying the unit.
        def manager(action, *extra):
            if action == "show":
                return "not-found"
            if action == "enable":
                subprocess.run(["systemd-analyze", "verify", data.UNIT], check=True)
                daemon = subprocess.Popen(["/usr/sbin/vsftpd", "/etc/sb-ftps/vsftpd.conf"])
                self.addCleanup(daemon.wait, timeout=5)
                self.addCleanup(daemon.terminate)

        host = "ftp.example.test"
        tls = Path("/etc/ssl/sb-test")
        tls.mkdir()
        def openssl(*args):
            subprocess.run(["openssl", *args], cwd=tls, capture_output=True, check=True)

        openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=Test root",
                "-addext", "basicConstraints=critical,CA:TRUE", "-keyout", "root.key", "-out", "root.pem")
        openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=" + host, "-addext", "subjectAltName=DNS:"+host,
                "-keyout", "cert.key", "-out", "cert.req")
        openssl("x509", "-req", "-in", "cert.req", "-CA", "root.pem", "-CAkey", "root.key", "-set_serial", "2",
                "-days", "1", "-copy_extensions", "copy", "-out", "site.pem")
        Path("/usr/local/share/ca-certificates/sbtest.crt").write_bytes((tls/"root.pem").read_bytes())
        subprocess.run(["update-ca-certificates"], capture_output=True, check=True)
        cert = dict(host=host, cert=str(tls/"site.pem"), key=str(tls/"cert.key"))
        old_config = Path("/etc/vsftpd.conf").read_bytes()
        context = ssl.create_default_context()
        context.maximum_version = ssl.TLSVersion.TLSv1_2

        def login(password):
            with SecureFTP(context=context, timeout=6) as ftp:
                ftp.connect("127.0.0.1", data.PORT)
                ftp.host = host
                ftp.login("sbf_alpha", password)
                ftp.prot_p()
                self.assertEqual(ftp.nlst(), ["files"])
                ftp.cwd("files")
                sample = secrets.token_bytes(64)
                ftp.storbinary("STOR transfer", io.BytesIO(sample))
                output = bytearray()
                ftp.retrbinary("RETR transfer", output.extend)
                self.assertEqual(sample, output)

        with patch.object(data, "service", manager), patch.object(data, "ready", return_value=True):
            oldmask = os.umask(0o077)
            self.addCleanup(os.umask, oldmask)
            with self.assertRaises(ValueError):
                data.perform("ftpSetup", dict(cert, key=str(tls/"root.key")))
            self.assertFalse(data.FTP.exists())
            data.perform("ftpSetup", cert)
            with self.assertRaises(ValueError):
                data.perform("ftpSetup", cert)
            password, second = secrets.token_urlsafe(27), secrets.token_urlsafe(27)
            data.perform("ftpCreate", dict(user="alpha", password=password))
            with self.assertRaises(ValueError):
                data.perform("ftpCreate", dict(user="alpha", password=second))
            with ftplib.FTP(timeout=4) as clear:
                clear.connect("127.0.0.1", data.PORT)
                with self.assertRaises(ftplib.error_perm):
                    clear.sendcmd("USER sbf_alpha")
            login(password)
            data.perform("ftpDisable", dict(user="sbf_alpha"))
            with self.assertRaises(ftplib.error_perm):
                login(password)
            data.perform("ftpPassword", dict(user="sbf_alpha", password=second))
            login(second)
            self.assertEqual(Path("/etc/vsftpd.conf").read_bytes(), old_config)
            self.assertNotIn(second, json.dumps(data.inventory()))


if __name__ == "__main__":
    unittest.main()
