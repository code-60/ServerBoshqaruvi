"""MIG-03B: managed sites in a temporary tree, with no server or ACME access."""
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from ServerBoshqaruvi import Hosting as panel


class SiteRouteTests(unittest.TestCase):
    name = "studio.example.test"
    alias = "www." + name
    fingerprint = "ab" * 32

    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.enterContext(patch.multiple(
            panel, ETC=root, ENABLED=root / "nginx/sites-enabled", WEB=root / "www",
            CERTS=root / "letsencrypt/live", PANEL_DIR=root / "panel", OPT=root / "opt",
        ))
        panel.ENABLED.mkdir(parents=True)
        self.config = panel.config_path(self.name)
        self.extra = ""
        self.sans = [self.name, self.alias]
        self.certbot = []
        self.enterContext(patch.object(panel, "php_modes", return_value=["8.3"]))
        self.enterContext(patch.object(panel.shutil, "which", return_value="/test/tool"))
        self.enterContext(patch.object(panel, "run", side_effect=self.command))
        self.control = self.enterContext(patch.object(panel, "control"))

    def certificate(self):
        folder = panel.CERTS / self.name
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "fullchain.pem").write_text("test leaf")
        (folder / "privkey.pem").touch()

    def command(self, args, **kwargs):
        if args == ["nginx", "-T"]:
            text = "".join(f"# configuration file {p}:\n{p.read_text()}\n" for p in panel.ENABLED.iterdir())
            text += "# configuration file /etc/custom.conf:\n" + self.extra
        elif args[0] == "certbot":
            self.certbot.append(args)
            self.certificate()
            text = ""
        else:
            self.assertEqual(args[:3], ["openssl", "x509", "-in"])
            self.assertEqual(Path(args[3]), panel.CERTS / self.name / "fullchain.pem")
            if "-checkhost" in args:
                host = args[args.index("-checkhost") + 1]
                verb = "does" if host in self.sans else "does NOT"
                text = f"Hostname {host} {verb} match certificate"
            else:
                text = "notAfter=Jan  1 00:00:00 2099 GMT\n"
                if "-ext" in args:
                    text += "notBefore=Jan  1 00:00:00 2020 GMT\n"
                    text += "sha256 Fingerprint=" + ":".join(["AB"] * 32) + "\n"
                    text += "X509v3 Subject Alternative Name:\n" + ", ".join("DNS:" + h for h in self.sans)
        return subprocess.CompletedProcess(args, 0, text, "")

    def request(self, action, **params):
        return panel.handle(dict(action=action, name=self.name, **params))

    def test_legacy_file_remains_managed_and_default_output_is_identical(self):
        legacy = f"""# ServerBoshqaruvi ["{self.name}","",true,""]
server {{
    listen 80;
    server_name {self.name};
    root {panel.document_root(self.name)};
    location ~ ^/\\.well-known/acme-challenge/[A-Za-z0-9_-]+$ {{ try_files $uri =404; }}
    index index.html;
    location ~ /\\. {{ deny all; }}
    location / {{ try_files $uri $uri/ =404; }}
    location ~* \\.php {{ return 404; }}
}}
"""
        self.request("createSite")
        self.assertEqual(self.config.read_text(), legacy)
        site = panel.managed_site(self.name)
        self.assertEqual((site["aliases"], site["spa"]), ([], False))
        self.request("editSite", www=True, spa=True)
        self.request("editSite", www=False, spa=False)
        self.assertEqual(self.config.read_text(), legacy)

    def test_spa_nested_routes_keep_assets_and_missing_files_out_of_fallback(self):
        self.request("createSite", www=True, spa=True)
        text = self.config.read_text()
        self.assertIn(f"server_name {self.name} {self.alias};", text)
        self.assertIn("location / { try_files $uri /index.html; }", text)
        rules = re.findall(r"location (~\*?) (\S+) \{ (.*?) \}", text)

        def first_rule(uri):
            return next((rule for kind, pattern, rule in rules
                         if re.search(pattern, uri, re.I if kind == "~*" else 0)), None)

        for uri in ("/", "/users/123/profile", "/news/"):
            self.assertIsNone(first_rule(uri))
        for uri in ("/assets/missing", "/fonts/not-found", "/nested/missing.js", "/index.html",
                    "/.well-known/acme-challenge/token"):
            self.assertEqual(first_rule(uri), "try_files $uri =404;")
        self.assertEqual(first_rule("/assets/config.php"), "return 404;")
        self.assertEqual(first_rule("/.hidden"), "deny all;")

    def test_pause_resume_and_tls_keep_flags_and_report_aliases(self):
        self.request("createSite", www=True, spa=True)
        self.certificate()
        self.request("attach", certificate=self.name, certificateID=self.fingerprint, previous="")
        initial = self.config.read_bytes()
        self.assertEqual(initial.count(f"server_name {self.name} {self.alias};".encode()), 2)
        self.assertIn(b"return 301 https://$host$request_uri;", initial)
        self.assertEqual(initial.count(b"acme-challenge"), 2)
        for action in ("sites", "certificates"):
            site, = self.request(action)["sites"]
            self.assertEqual((site["aliases"], site["spa"], site["certificate"]), ([self.alias], True, self.name))
        self.request("editSite", active=False)
        self.assertIn("return 503;", self.config.read_text())
        self.assertNotIn("try_files $uri /index.html", self.config.read_text())
        self.request("editSite", active=True)
        self.assertEqual(initial, self.config.read_bytes())
        self.request("detach", previous=self.name)
        self.assertEqual(self.config.read_bytes(), panel.nginx_config(self.name, "", True, "", True, True))

    def test_options_must_be_boolean_and_spa_requires_static_mode(self):
        for values in (dict(www=1), dict(spa="on"), dict(mode="8.3", spa=True)):
            with self.subTest(values=values), self.assertRaises(panel.Problem):
                self.request("createSite", **values)
        with self.assertRaises(panel.Problem):
            panel.handle(dict(action="createSite", name=self.alias, www=True))
        self.assertFalse(self.config.exists())
        self.request("createSite", www=True, mode="8.3")
        original = self.config.read_bytes()
        with self.assertRaisesRegex(panel.Problem, "SPA"):
            self.request("editSite", spa=True)
        self.assertEqual(self.config.read_bytes(), original)
        self.request("editSite", mode="", spa=True)
        self.assertTrue(panel.managed_site(self.name)["spa"])

    def test_conflicts_from_includes_and_wildcards_prevent_creation(self):
        for value in (self.alias.upper() + ".", "*.studio.example.test", ".studio.example.test", "www.*"):
            self.extra = f'server {{ listen 80; server_name "{value}"; }}'
            with self.subTest(value=value), self.assertRaisesRegex(panel.Problem, "уже используется"):
                self.request("createSite", www=True)
        self.assertFalse(panel.document_root(self.name).exists())
        self.control.assert_not_called()

    def test_external_alias_blocks_edit_and_own_alias_blocks_another_site(self):
        self.request("createSite")
        previous = self.config.read_bytes()
        apache = panel.ETC / "apache2/sites-enabled/other.conf"
        apache.parent.mkdir(parents=True)
        apache.write_text(f"<VirtualHost *:80>\nServerName other.test\nServerAlias {self.alias}\n</VirtualHost>")
        with self.assertRaisesRegex(panel.Problem, self.alias):
            self.request("editSite", www=True)
        self.assertEqual(self.config.read_bytes(), previous)
        apache.unlink()
        self.request("editSite", www=True)
        with self.assertRaisesRegex(panel.Problem, "уже используется"):
            panel.handle(dict(action="createSite", name=self.alias))

    def test_certificate_must_cover_alias_on_attach_and_edit(self):
        self.request("createSite", www=True)
        self.certificate()
        self.sans.remove(self.alias)
        with self.assertRaisesRegex(panel.Problem, self.alias):
            self.request("attach", certificate=self.name, certificateID=self.fingerprint)
        self.assertFalse(panel.managed_site(self.name)["certificate"])
        self.request("editSite", www=False)
        self.request("attach", certificate=self.name, certificateID=self.fingerprint)
        original = self.config.read_bytes()
        with self.assertRaisesRegex(panel.Problem, self.alias):
            self.request("editSite", www=True)
        self.assertEqual(self.config.read_bytes(), original)

    def test_issue_requests_both_names_and_renewal_preserves_them(self):
        self.request("createSite", www=True, spa=True)
        self.request("issue", email="admin@example.test", terms=True)
        issue, = self.certbot
        self.assertEqual([issue[i + 1] for i, flag in enumerate(issue) if flag == "-d"], [self.name, self.alias])
        original = self.config.read_bytes()
        self.request("renew", previous=self.name, certificateID=self.fingerprint)
        self.assertEqual(self.certbot[-1], ["certbot", "renew", "--non-interactive", "--cert-name", self.name])
        self.assertEqual(self.config.read_bytes(), original)
        self.sans.remove(self.alias)
        with self.assertRaisesRegex(panel.Problem, self.alias):
            self.request("renew", previous=self.name, certificateID=self.fingerprint)
        self.assertEqual(len(self.certbot), 2)

    def test_issuance_rechecks_conflicts_and_returned_names(self):
        self.request("createSite", www=True)
        original = self.config.read_bytes()
        self.extra = f"server_name {self.alias};"
        with self.assertRaisesRegex(panel.Problem, "уже используется"):
            self.request("issue", email="admin@example.test", terms=True)
        self.assertFalse(self.certbot)
        self.extra = ""
        self.sans.remove(self.alias)
        with self.assertRaisesRegex(panel.Problem, self.alias):
            self.request("issue", email="admin@example.test", terms=True)
        self.assertEqual(self.config.read_bytes(), original)

    def test_modified_template_and_external_panel_remain_protected(self):
        self.request("createSite", www=True, spa=True)
        original = self.config.read_bytes()
        self.config.write_bytes(original.replace(b"/index.html;", b"/other.html;"))
        self.assertIsNone(panel.managed_config(self.config))
        self.config.write_bytes(original)
        panel.PANEL_DIR.mkdir()
        for action in ("editSite", "attach", "issue", "renew"):
            with self.subTest(action=action), self.assertRaisesRegex(panel.Problem, "только для чтения"):
                self.request(action, www=False, spa=False)
        self.assertEqual(self.config.read_bytes(), original)
        self.assertFalse(self.certbot)
