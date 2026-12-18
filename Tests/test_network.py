"""No live accounts, Docker services or external requests."""
import importlib.util
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SRC = Path(__file__).resolve().parents[1] / "ServerBoshqaruvi/Operations/network.py"
spec = importlib.util.spec_from_file_location("network", SRC)
net = importlib.util.module_from_spec(spec)
spec.loader.exec_module(net)


class Cloudflare(unittest.TestCase):
    def setUp(self):
        self.zone = dict(zone="example.test", zoneID="a"*32, token=secrets.token_urlsafe(24))
        self.key = dict(self.zone, type="A", name="www.example.test")
        self.edit = dict(self.key, ttl="300", proxy="Только DNS", content="192.0.2.9")
        self.item = dict(name=self.key["name"], type="A", id="b"*32, content="192.0.2.2", ttl=300, proxied=False)
        self.pick = dict(recordID=self.item["id"], version=net._version(self.item))
        self.cf = self.enterContext(patch.object(net, "_cf", side_effect=self.cf_reply))

    def cf_reply(self, token, method, path, payload=None):
        self.assertEqual(self.zone["token"], token)
        self.assertNotIn(token, path)
        self.assertNotIn(token, str(payload))
        if path == self.zone["zoneID"]:
            return {"result": dict(id=path, name=self.zone["zone"])}
        if "?" in path:
            return {"result": [self.item]}
        return {"result": dict(self.item, **(payload or {}))}

    def test_list_and_targeted_operations(self):
        text = net.perform("dnsList", dict(self.zone, name=self.key["name"], page="2"))
        self.assertIn("page=2", self.cf.call_args.args[2])
        self.assertIn(self.pick["recordID"], text)
        self.assertIn(self.pick["version"], text)
        self.assertNotIn(self.zone["token"], text)
        net.perform("dnsAdd", self.edit)
        self.assertEqual(self.cf.call_args.args[1], "POST")
        self.assertEqual(self.cf.call_args.args[-1]["type"], "A")
        net.perform("dnsEdit", dict(self.edit, **self.pick))
        self.assertEqual(self.cf.call_args.args[1], "PATCH")
        self.assertEqual(self.cf.call_args.args[-1], dict(ttl=300, content="192.0.2.9", proxied=False))
        net.perform("dnsDelete", dict(self.key, **self.pick))
        self.assertEqual(self.cf.call_args.args[1:3], ("DELETE", "a"*32 + "/dns_records/" + "b"*32))

    def test_refuse_mismatch_and_changed_record(self):
        for changes in (dict(zone="unrelated.test", name="@"), dict(name="outside.test"),
                        dict(name="notexample.test"), dict(zoneID="../invalid/"), dict(content="::1"),
                        dict(proxy="Cloudflare"), dict(ttl="59"), dict(priority="40"),
                        dict(content=self.zone["token"]), dict(name="@\ninvalid")):
            with self.subTest(changes=list(changes)), self.assertRaises(ValueError):
                net.perform("dnsAdd", dict(self.edit, **changes))
        self.item["ttl"] = 600
        with self.assertRaisesRegex(ValueError, "изменилась"):
            net.perform("dnsDelete", dict(self.key, **self.pick))
        self.assertTrue(all(c.args[1] == "GET" for c in self.cf.call_args_list))

    def test_record_validation(self):
        for kind, content in (("MX", "mail.example.test."), ("AAAA", "2001:db8::8"),
                              ("NS", "ns1.example.test"), ("CNAME", "backend.example.test"),
                              ("TXT", '"v=spf1 -all"')):
            values = dict(self.edit, name="_mail.example.test", type=kind, content=content)
            if kind == "MX":
                values["priority"] = "5"
            net.perform("dnsAdd", values)
            self.assertEqual(self.cf.call_args.args[-1]["content"], content.rstrip("."))
            self.assertEqual(self.cf.call_args.args[-1].get("priority"), 5 if kind == "MX" else None)

    def test_oversized_response(self):
        self.item["content"] = "A"*48001
        with self.assertRaisesRegex(ValueError, "48"):
            net.perform("dnsList", dict(self.zone, page="1"))


class CloudflareTransport(unittest.TestCase):
    def test_redirect_and_body_secrets_never_returned(self):
        token = secrets.token_urlsafe(24)
        with patch.object(net.http.client, "HTTPSConnection") as http:
            conn = http.return_value
            answer = conn.getresponse.return_value.__enter__.return_value
            for status in (301, 403, 503, 200):
                answer.status = status
                answer.read.return_value = json.dumps({"success": False, "errors": [token]}).encode()
                with self.assertRaises(ValueError) as error:
                    net._cf(token, "GET", "a"*32)
                self.assertNotIn(token, str(error.exception))
                self.assertEqual(http.call_args.args[0], "api.cloudflare.com")
                self.assertTrue(http.call_args.kwargs["context"].check_hostname)
                self.assertEqual(conn.request.call_args.args[3]["Authorization"], "Bearer " + token)
            self.assertEqual(conn.request.call_count, 4)


class MailDocker(unittest.TestCase):
    def test_scan_passes_only_read_only_descriptors_and_fails_closed(self):
        with tempfile.TemporaryDirectory() as temp, socket.socket(socket.AF_UNIX) as server:
            base = Path(temp).resolve()
            mailbox = base / "mailbox"
            mailbox.mkdir()
            content = b"synthetic test document"
            (mailbox / "message").write_bytes(content)
            endpoint = str(base / "clam")
            server.bind(endpoint)
            server.listen()
            server.settimeout(5)
            client = net._CLAMD_CLIENT.replace("/var/run/clamav/clamd.ctl", endpoint)
            for status, expected in ((b"OK", 0), (b"QA FOUND", 10), (b"read ERROR", 2)):
                with subprocess.Popen([sys.executable, "-I", "-c", client, str(mailbox)]) as proc:
                    with server.accept()[0] as ping:
                        self.assertEqual(ping.recv(6, socket.MSG_WAITALL), b"zPING\0")
                        ping.sendall(b"PONG\0")
                    with server.accept()[0] as scan:
                        self.assertEqual(scan.recv(8, socket.MSG_WAITALL), b"zFILDES\0")
                        _, fds, _, _ = socket.recv_fds(scan, 1, 1)
                        self.assertEqual(len(fds), 1)
                        with os.fdopen(fds[0], "rb") as stream:
                            self.assertEqual(stream.read(), content)
                            with self.assertRaises(OSError):
                                os.write(stream.fileno(), b"x")
                        scan.sendall(b"fd[1]: " + status + b"\0")
                    self.assertEqual(proc.wait(timeout=5), expected)

    def test_check_uses_repository_digest_and_ownership_label(self):
        identifier = b"b" * 64
        found = subprocess.CompletedProcess([], 0, identifier + b"\n")
        for image, label in ((net._IMAGE, "example.test"), ("other", "example.test"),
                             (net._IMAGE, "wrong.test"), (net._IMAGE, "")):
            details = subprocess.CompletedProcess([], 0, f"running {image} {label}\n".encode())
            with patch.object(net, "_docker", side_effect=[found, details]) as cli:
                if image == net._IMAGE and label == "example.test":
                    self.assertEqual(net._state("example.test"), "running")
                else:
                    with self.assertRaisesRegex(ValueError, "не принадлежит"):
                        net._state("example.test")
                self.assertEqual(cli.call_args.args[-1], identifier.decode())
                self.assertIn(".Config.Image", cli.call_args.args[-2])
                self.assertIn(net._LABEL, cli.call_args.args[-2])

    def test_inventory_never_pulls_and_explicit_download_verifies_digest(self):
        missing = subprocess.CompletedProcess([], 1, b"")
        fetched = subprocess.CompletedProcess([], 0, b"")
        with tempfile.TemporaryDirectory() as tmp, patch.object(net, "_MAIL", Path(tmp) / "mail"), \
             patch.object(net.shutil, "which", return_value="docker"), \
             patch.object(net, "_docker", return_value=missing) as cli:
            self.assertIn("mailImage", [a["id"] for a in net.inventory()["actions"]])
            self.assertEqual(cli.call_count, 1)
            self.assertEqual(cli.call_args.args[:2], ("image", "inspect"))
            for digest in ("wrong", net._IMAGE):
                check = subprocess.CompletedProcess([], 0, json.dumps([digest]).encode())
                cli.side_effect = [missing, missing, fetched, check]
                if digest == net._IMAGE:
                    self.assertIn("SHA-256", net.perform("mailImage", {}))
                else:
                    with self.assertRaisesRegex(ValueError, "подтвердить образ"):
                        net.perform("mailImage", {})
                self.assertEqual(cli.call_args_list[-2].args, ("image", "pull", net._IMAGE))


class Mail(unittest.TestCase):
    def setUp(self):
        self.temp = self.enterContext(tempfile.TemporaryDirectory())
        self.path = Path(self.temp).resolve() / "mail"
        self.enterContext(patch.object(net, "_MAIL", self.path))
        self.enterContext(patch.object(net, "_image_available", return_value=True))
        self.state = self.enterContext(patch.object(net, "_state", return_value="absent"))
        self.enterContext(patch.object(net.shutil, "which", return_value="docker"))
        self.docker = self.enterContext(patch.object(net, "_docker", return_value=subprocess.CompletedProcess([], 0)))
        self.run = self.enterContext(patch.object(net, "_run", return_value=subprocess.CompletedProcess(
            [], 0, b"$6$testsalt$" + b"A"*86 + b"\n")))
        self.account = dict(address="first@example.test", password=secrets.token_urlsafe(20), quota="1024")
        self.initial = dict(self.account, domain="example.test")
        self.config = self.path / "config"
        net.perform("mailPrepare", self.initial)

    def test_accounts_quota_and_password(self):
        self.assertNotIn(self.account["password"], str(self.run.call_args.args))
        self.assertEqual(self.run.call_args.kwargs["stdin"], (self.account["password"] + "\n").encode())
        self.assertNotIn(self.account["password"], (self.config / net._ACCOUNTS).read_text())
        self.assertEqual((self.config / net._ACCOUNTS).stat().st_mode & 0o777, 0o600)
        self.assertNotIn("SHA512", json.dumps(net.inventory()))
        net.perform("mailAdd", dict(self.account, address="second@example.test"))
        net.perform("mailQuota", dict(address="second@example.test", quota="50"))
        self.assertEqual(net._mail_data()[2]["second@example.test"], 50 * 1048576)
        self.assertEqual(net._mail_data()[2]["first@example.test"], 1024 * 1048576)
        self.assertFalse(self.docker.called)

    def test_refuse_invalid_or_duplicate_mailbox(self):
        for key, value in (("address", "../root@example.test"), ("address", "first@example.test"),
                           ("address", "a@other.test"), ("password", "short"), ("quota", "-1")):
            with self.assertRaises(ValueError):
                net.perform("mailAdd", {**self.account, "address": "new@example.test", key: value})
        self.assertEqual(len(net._mail_data()[1]), 1)
        with self.assertRaises(ValueError):
            net.perform("mailPrepare", self.initial)

    def test_vacation_text_is_literal_not_an_instruction(self):
        user = self.account["address"]
        message = 'Отпуск\n.\n;\nstop;'
        net.perform("mailVacation", dict(address=user, enabled="Включить", reply=message))
        path = self.config / (user + ".dovecot.sieve")
        self.assertIn(b"\r\n..\r\n;\r\nstop;\r\n.\r\n", path.read_bytes())
        net.perform("mailVacation", dict(address=user, enabled="Выключить"))
        self.assertNotIn("vacation :days", path.read_text())
        path.write_text("keep;")
        with self.assertRaisesRegex(ValueError, "Внешнее"):
            net.perform("mailVacation", dict(address=user, enabled="Включить", reply=message))
        self.assertEqual(path.read_text(), "keep;")

    def test_unsafe_paths_and_external_quotas(self):
        target = self.config / net._QUOTAS
        other = self.path / "external"
        target.rename(other)
        target.symlink_to(other)
        with self.assertRaises(ValueError):
            net.perform("mailQuota", dict(address=self.account["address"], quota="1"))
        self.assertEqual(other.read_text(), "first@example.test:1073741824\n")

    def test_unexpected_account_format_locks_writes(self):
        target = self.config / net._ACCOUNTS
        target.write_text("first@example.test|{SHA512-CRYPT}$6$invalid\n")
        self.assertFalse(any(a["id"].startswith("mail") for a in net.inventory()["actions"]))
        with self.assertRaises(ValueError):
            net.perform("mailPassword", dict(address=self.account["address"], password=self.account["password"]))

    def test_explicit_stop_is_limited_to_current_domain_and_checks_result(self):
        self.state.return_value = "running"
        with self.assertRaises(ValueError):
            net.perform("mailStop", dict(domain="other.test"))
        self.assertFalse(self.docker.called)
        self.state.side_effect = ("running", "running", "exited")
        self.assertIn("остановлена", net.perform("mailStop", dict(domain="example.test")))
        self.assertEqual(self.docker.call_args.args, ("stop", net._CONTAINER))

    def test_launch_is_explicit_and_protected(self):
        with patch.object(net, "_tls", return_value=(Path("/cert"), Path("/archive"))), \
             patch.object(net.socket, "socket"), patch.object(net, "_health", return_value="ok"):
            with self.assertRaises(ValueError):
                net.perform("mailLaunch", {"domain": "other.test"})
            net.perform("mailLaunch", {"domain": "example.test"})
            args = self.docker.call_args.args
            self.assertIn("--pull=never", args)
            self.assertIn("PERMIT_DOCKER=none", args)
            self.assertIn("ENABLE_CLAMAV=1", args)
            self.assertIn("ENABLE_AMAVIS=1", args)
            self.assertIn("SSL_TYPE=manual", args)
            self.assertNotIn("--privileged", args)
            self.assertEqual([x for x in args if x.endswith(",readonly")],
                             ["type=bind,src=/cert,dst=/cert,readonly",
                              "type=bind,src=/archive,dst=/archive,readonly"])

    def test_malware_scan_reports_errors_instead_of_success(self):
        self.state.return_value = "running"
        for code, message in ((0, "не обнаружил"), (10, "подозрительные"), (1, ""), (2, "")):
            self.docker.return_value = subprocess.CompletedProcess([], code)
            args = dict(address=self.account["address"])
            if code in (1, 2):
                with self.assertRaises(ValueError):
                    net.perform("mailScan", args)
            else:
                self.assertIn(message, net.perform("mailScan", args))
            self.assertEqual(self.docker.call_args.args[-1], "/var/mail/example.test/first")
            self.assertNotIn("--remove", self.docker.call_args.args)
