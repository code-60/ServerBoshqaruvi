"""Local regression checks. No real tools, credentials, SSH session or root access."""
import json
from pathlib import Path
import secrets
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from ServerBoshqaruvi import Hosting as panel


class HostingTests(unittest.TestCase):
    domain = "studio.example.test"

    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.enterContext(patch.multiple(
            panel, ENABLED=root / "nginx" / "sites-enabled",
            WEB=root / "www", CERTS=root / "letsencrypt" / "live",
            BACKUPS=root / "backups",
        ))
        panel.ENABLED.mkdir(parents=True)
        panel.CERTS.mkdir(parents=True)
        panel.document_root(self.domain).mkdir(parents=True)
        self.run_command = self.enterContext(patch.object(panel, "run"))
        self.enterContext(patch.object(panel, "check_web_stack"))
        self.config = panel.config_path(self.domain)
        self.original = panel.nginx_config(self.domain, "", True, "")
        self.config.write_bytes(self.original)

    def test_modified_and_linked_configs_are_external(self):
        self.assertTrue(panel.managed_site(self.domain)["managed"])
        self.config.write_bytes(self.original + b"# manual change\n")
        self.assertRaises(panel.Problem, panel.managed_site, self.domain)
        other = self.config.with_suffix(".original")
        other.write_bytes(self.original)
        self.config.unlink()
        self.config.symlink_to(other)
        self.assertIsNone(panel.managed_config(self.config))

    def test_rollback_on_nginx_failure(self):
        site = panel.managed_site(self.domain)
        site["active"] = False
        with patch.object(panel, "nginx_dump", side_effect=["", panel.Problem("invalid")]), \
                patch.object(panel, "control") as control:
            with self.assertRaisesRegex(panel.Problem, "invalid"):
                panel.apply_site(site)
            self.assertEqual(self.config.read_bytes(), self.original)
            control.assert_called_once_with("nginx", "reload")

    def test_duplicate_name_in_another_include(self):
        name = "taken.example.test"
        with patch.object(panel, "virtual_hosts", return_value=[]), \
                patch.object(panel, "nginx_dump", return_value="  server_name " + name + ";"):
            self.assertRaises(panel.Problem, panel.handle, dict(action="createSite", name=name))
        self.assertFalse(panel.document_root(name).exists())

    def test_issue_requires_explicit_terms(self):
        request = dict(action="issue", name=self.domain, email="admin@example.test", terms=False)
        self.assertRaises(panel.Problem, panel.handle, request)
        self.run_command.assert_not_called()

    def test_certbot_webroot_and_scoped_renewal(self):
        self.run_command.return_value.stdout = "Hostname does match certificate"
        with patch.object(panel, "available_certificates", return_value=[dict(name=self.domain)]), \
                patch.object(panel, "apply_site") as apply:
            panel.handle(dict(action="issue", name=self.domain, email="admin@example.test", terms=True))
            args = self.run_command.call_args_list[0].args[0]
            self.assertEqual(args[:2], ["certbot", "certonly"])
            self.assertEqual(args[args.index("-w") + 1], str(panel.document_root(self.domain)))
            self.assertEqual(args[args.index("-d") + 1], self.domain)
            self.assertEqual(apply.call_args.args[0]["certificate"], self.domain)
            self.config.write_bytes(panel.nginx_config(self.domain, "", True, self.domain))
            self.run_command.reset_mock()
            panel.handle(dict(action="renew", name=self.domain))
            self.assertEqual(self.run_command.call_args_list[0].args[0],
                             ["certbot", "renew", "--non-interactive", "--cert-name", self.domain])

    def test_database_scope(self):
        for name in ("mysql", "Sys", "information_schema", "../app", "a b"):
            self.assertRaises(panel.Problem, panel.identifier, name)
        for partial, expected in (("OFF", r"studio\_db"), ("ON", "studio_db")):
            with patch.object(panel, "sql", side_effect=[[], ["partial_revokes\t" + partial], [], []]) as sql:
                panel.handle(dict(action="grant", name="studio_db", user="studio", password=secrets.token_hex(18)))
                self.assertEqual(sql.call_args.args[0], "GRANT ALL PRIVILEGES ON " + chr(96) + expected
                                 + chr(96) + ".* TO 'studio'@'localhost'")

    def test_corruption_prevents_restore(self):
        key = "20261218-000000-123456abcdef"
        folder = panel.BACKUPS / key
        folder.mkdir(parents=True)
        dump = folder / "database.sql"
        dump.write_bytes(b"original")
        (folder / "manifest.json").write_text(json.dumps(
            dict(file=dump.name, kind="database", digest=panel.digest(dump))))
        dump.write_bytes(b"changed")
        with patch.object(panel, "backup_store"):
            self.assertRaises(panel.Problem, panel.handle, dict(action="restore", name=key, target="copy"))
        self.run_command.assert_not_called()

    def test_journal_only_for_known_services(self):
        with patch.object(panel, "SYSTEMD", True), patch.object(panel, "service_names", return_value=["nginx"]):
            self.run_command.return_value.stdout = "LoadState=loaded\nActiveState=active\n"
            self.assertEqual(panel.service_status("nginx"), "active")
            self.assertRaises(panel.Problem, panel.journal, "other")
            self.run_command.return_value.stdout = "line\n"
            self.assertEqual(panel.journal("nginx"), {"detail": "line\n"})
            self.assertEqual(self.run_command.call_args.args[0][:5], ["journalctl", "--no-pager", "-q", "-u", "nginx"])


if __name__ == "__main__":
    unittest.main()
