"""Regression tests for the isolated SSH operation runner and scheduled tasks."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from ServerBoshqaruvi import Hosting as host
from ServerBoshqaruvi.Operations import runner, security, automation as jobs


class OperationTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(host, "sites_read_only", return_value=False))
        for module in [security, jobs]:
            self.enterContext(patch.object(module, "hosting", host, create=True))
        self.sample = SimpleNamespace(inventory=lambda: dict(items=[], actions=[
            dict(id="go", fields=[dict(key="target", title="Цель", kind="choice", options=["one"]),
                                  dict(key="pass", title="Пароль", kind="secret")])]), perform=Mock(return_value="ok"))
        self.values = dict(target="one", **{"pass": "local-sample"})
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.enterContext(patch.multiple(jobs, JOBS=self.root / "jobs", CRON=self.root / "cron",
                                         DEPLOY=self.root / "deploy", LOCK=self.root / "lock"))
        jobs.CRON.mkdir()
        jobs.DEPLOY.mkdir()
        self.plan = dict(kind="site", name="demo.example.test", mode="cron", at="06:47", bucket="")

    def test_recheck_and_protection(self):
        for params in [dict(self.values, target="other"), dict(self.values, extra="1"), {},
                       dict(self.values, target="\0"), dict(self.values, target="x"*16400)]:
            with self.assertRaises(ValueError):
                runner.dispatch(host, self.sample, "go", params)
        host.sites_read_only.return_value = True
        self.assertFalse(runner.dispatch(host, self.sample, "", {})["actions"])
        with self.assertRaises(ValueError):
            runner.dispatch(host, self.sample, "go", self.values)
        self.sample.perform.assert_not_called()

    def test_redacted_errors(self):
        self.sample.perform.side_effect = ValueError(self.values["pass"])
        with self.assertRaises(ValueError) as error:
            runner.dispatch(host, self.sample, "go", self.values)
        self.assertNotIn(self.values["pass"], str(error.exception))
        self.sample.perform.side_effect = None
        self.sample.perform.return_value = self.values["pass"]
        with self.assertRaises(ValueError):
            runner.dispatch(host, self.sample, "go", self.values)

    def test_firewall_external_and_own(self):
        ours = ["80/tcp      ALLOW       Anywhere   # sb-web-80",
                "80/tcp (v6)  ALLOW IN   Anywhere (v6) # sb-web-80"]
        self.assertEqual(security.rules(ours), (["443"], ["80"]))
        with patch.dict(os.environ, SSH_CONNECTION="127.0.0.1 30567 127.0.0.1 80"):
            self.assertEqual(security.rules(ours), (["443"], []))
        self.assertEqual(security.rules(ours + ["80/tcp ALLOW 192.0.2.1"]), (["443"], []))
        with patch.object(security, "firewall", return_value=ours), patch.object(host, "run") as command:
            with self.assertRaises(ValueError):
                security.perform("closeWeb", {"port": "22"})
            command.assert_not_called()

    def test_firewall_lifecycle(self):
        empty = ["To                         Action      From"]
        rule = ["443/tcp  ALLOW  Anywhere # sb-web-443"]
        with patch.object(security, "firewall", side_effect=[empty, rule, rule, empty]), patch.object(host, "run") as command:
            for action in ("allowWeb", "closeWeb"):
                security.perform(action, {"port": "443"})
            self.assertEqual(command.call_count, 2)

    def test_scan_status(self):
        with patch.object(host, "managed_site", return_value={"path": "/var/www/sb-example.test/public"}), \
                patch.object(host, "run", return_value=SimpleNamespace(returncode=1)) as command:
            self.assertIn("угрозы", security.perform("scanSite", {"site": "example.test"}))
            self.assertNotIn("--remove", command.call_args.args[0])
            command.return_value = SimpleNamespace(returncode=2)
            with self.assertRaises(ValueError):
                security.perform("scanSite", {"site": "example.test"})

    def test_dates_and_routes(self):
        for at in ("12:60", "24:00", "* * * * *", "03:15\n", "1:30", "07:05 echo"):
            with self.assertRaises(ValueError):
                jobs.route(dict(self.plan, at=at))
        for bad in ("../../bucket", "ab", "bucket.example", "bucket/dir", "UPPER"):
            with self.assertRaises(ValueError):
                jobs.route(dict(self.plan, bucket=bad))
        path, contents = jobs.route(self.plan)
        self.assertEqual(path.parent, jobs.CRON)
        self.assertIn(b"47 6 * * * root /usr/bin/python3 -IB ", contents)
        self.assertNotIn(self.plan["name"].encode(), contents)
        deploy = dict(self.plan, kind="tls", mode="deploy")
        self.assertEqual(jobs.route(deploy)[0].parent, jobs.DEPLOY)

    def test_no_foreign_schedule_overwrites(self):
        path = jobs.route(self.plan)[0]
        path.write_text("outside")
        with patch.object(jobs, "trusted"), self.assertRaises(ValueError):
            jobs.install(self.plan)
        self.assertEqual(path.read_text(), "outside")

    def test_job_integrity(self):
        with patch.object(jobs, "trusted"), patch.object(jobs, "hosting_source", "pass", create=True), \
                patch.object(jobs, "module_source", Path(jobs.__file__).read_text(), create=True):
            jobs.install(self.plan)
            folder = jobs.JOBS / jobs.job_id(self.plan)
            self.assertEqual(jobs.read_job(folder), self.plan)
            compile((folder / "run.py").read_text(), "run.py", "exec")
            with self.assertRaises(ValueError):
                jobs.install(self.plan)
            (folder / "run.py").write_text("changed")
            with self.assertRaises(ValueError):
                jobs.read_job(folder)

    def test_wrong_lineage_and_panel(self):
        plan = dict(self.plan, kind="tls", mode="deploy")
        with patch.object(jobs, "read_job", return_value=plan), patch.dict(os.environ, RENEWED_LINEAGE="/other"), \
                patch.object(jobs, "with_status") as execute:
            jobs.scheduled(self.root)
            execute.assert_not_called()
        host.sites_read_only.return_value = True
        with self.assertRaises(ValueError):
            jobs.run_job(self.plan)

    def test_s3_bytes_invalid_or_remote_mismatch(self):
        backup = "20261201-010203-abcdef012345"
        folder = self.root / backup
        folder.mkdir()
        file = folder / "database.sql"
        file.write_text("SELECT 1")
        meta = folder / "manifest.json"
        meta.write_text(json.dumps(dict(kind="database", source="app", file=file.name, digest=host.digest(file))))
        def response(path):
            return SimpleNamespace(stdout=json.dumps(dict(ContentLength=path.stat().st_size,
                ChecksumSHA256=base64.b64encode(hashlib.sha256(path.read_bytes()).digest()).decode())))
        with patch.object(host, "BACKUPS", self.root), patch.object(host, "backup_store"), patch.object(host, "run") as command:
            command.side_effect = [None, response(file), None, response(meta)]
            self.assertIn(backup, jobs.upload(backup, "example-backups"))
            self.assertIn("--if-none-match", command.call_args_list[0].args[0])
            self.assertIn(str(meta), command.call_args_list[2].args[0])
            command.reset_mock()
            command.side_effect = [None, response(meta)]
            with self.assertRaises(ValueError):
                jobs.upload(backup, "example-backups")
            self.assertEqual(command.call_count, 2)
            file.write_text("SELECT 2")
            with self.assertRaises(ValueError):
                jobs.upload(backup, "example-backups")
            self.assertEqual(command.call_count, 2)

    def test_scheduled_overlap_serialized(self):
        with patch.object(jobs, "read_job", return_value=self.plan), patch.object(jobs, "with_status") as execute, \
                patch.object(jobs.fcntl, "flock", side_effect=[BlockingIOError(), None]) as lock:
            jobs.scheduled(self.root)
            self.assertEqual(lock.call_count, 2)
            execute.assert_called_once_with(self.root, self.plan)

    def test_mariadb_client(self):
        with patch.object(host.shutil, "which", return_value="/usr/bin/mariadb"), \
                patch.object(host, "run", return_value=subprocess.CompletedProcess([], 0, "1\n")) as command:
            self.assertEqual(host.sql("SELECT 1"), ["1"])
            self.assertEqual(command.call_args.args[0][0], "mariadb")
