"""Local regression checks. No real tools, credentials, SSH session or root access."""
import io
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
            panel, ETC=root, OPT=root / "opt", PANEL_DIR=root / "panel", ENABLED=root / "nginx" / "sites-enabled",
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

    def test_new_site_can_be_retried_after_double_reload_failure(self):
        name = "retry.example.test"
        config = panel.config_path(name)
        root = panel.document_root(name)
        current = f"# configuration file {config}:"
        with patch.object(panel, "nginx_dump", side_effect=["", current, "", current]), \
                patch.object(panel, "control", side_effect=[panel.Problem("reload failed"),
                                                         panel.Problem("rollback reload failed"), None]):
            with self.assertRaisesRegex(panel.Problem, "Конфигурация возвращена"):
                panel.handle(dict(action="createSite", name=name))
            self.assertFalse(config.exists())
            self.assertFalse(root.parent.exists())
            panel.handle(dict(action="createSite", name=name))
            self.assertTrue(panel.managed_site(name)["active"])
            self.assertTrue((root / "index.html").is_file())

    def test_rollback_keeps_changed_site_files(self):
        name = "changed.example.test"
        root = panel.document_root(name)

        def fail_with_new_files():
            if root.exists():
                (root / "index.html").write_text("custom page")
                (root / "other.txt").write_text("keep")
                raise panel.Problem("configuration rejected")
            return ""

        with patch.object(panel, "nginx_dump", side_effect=fail_with_new_files), patch.object(panel, "control"):
            with self.assertRaisesRegex(panel.Problem, "configuration rejected"):
                panel.handle(dict(action="createSite", name=name))
        self.assertFalse(panel.config_path(name).exists())
        self.assertEqual((root / "index.html").read_text(), "custom page")
        self.assertEqual((root / "other.txt").read_text(), "keep")

    def test_issue_requires_explicit_terms(self):
        request = dict(action="issue", name=self.domain, email="admin@example.test", terms=False)
        self.assertRaises(panel.Problem, panel.handle, request)
        self.run_command.assert_not_called()

    def test_certbot_webroot_and_scoped_renewal(self):
        self.run_command.return_value.stdout = "Hostname does match certificate"
        folder = panel.CERTS / self.domain
        folder.mkdir()
        (folder / "privkey.pem").touch()
        with patch.object(panel, "lineage_certificate", return_value=dict(id="a" * 64, starts=0, expires=10**11)), \
                patch.object(panel, "check_acme_site"), patch.object(panel, "control"), \
                patch.object(panel, "apply_site") as apply:
            panel.handle(dict(action="issue", name=self.domain, email="admin@example.test", terms=True))
            args = self.run_command.call_args_list[0].args[0]
            self.assertEqual(args[:2], ["certbot", "certonly"])
            self.assertEqual(args[args.index("-w") + 1], str(panel.document_root(self.domain)))
            self.assertEqual(args[args.index("-d") + 1], self.domain)
            self.assertEqual(apply.call_args.args[0]["certificate"], self.domain)
            self.config.write_bytes(panel.nginx_config(self.domain, "", True, self.domain))
            self.run_command.reset_mock()
            result = panel.handle(dict(action="renew", name=self.domain, previous=self.domain,
                                       certificateID="a" * 64))
            self.assertIn("не изменился", result["message"])
            self.run_command.assert_any_call(
                ["certbot", "renew", "--non-interactive", "--no-random-sleep-on-renew",
                 "--cert-name", self.domain], timeout=240)

    def test_legacy_panel_actions_never_fall_back_to_direct_changes(self):
        with patch.object(panel, "configure_site") as configure, patch.object(panel, "update_tls") as tls:
            for action in ("createSite", "editSite", "attach", "detach", "issue", "renew"):
                with self.subTest(action=action), self.assertRaisesRegex(panel.Problem, "Устаревший"):
                    panel.handle(dict(action=action, name=self.domain, isp=True, owner="team"))
            configure.assert_not_called()
            tls.assert_not_called()
            self.run_command.assert_not_called()

    def test_standalone_edits_keep_certificate_and_php(self):
        self.config.write_bytes(panel.nginx_config(self.domain, "8.3", True, "shared"))
        with patch.object(panel, "php_modes", return_value=["8.3"]), patch.object(panel, "control"), \
                patch.object(panel, "nginx_dump", return_value=f"# configuration file {self.config}:"):
            for active in (False, True):
                panel.handle(dict(action="editSite", name=self.domain, mode="8.3", active=active))
                site = panel.managed_site(self.domain)
                self.assertEqual((site["active"], site["mode"], site["certificate"]), (active, "8.3", "shared"))

    def test_attachment_and_renewal_recheck_certificate(self):
        folder = panel.CERTS / self.domain
        folder.mkdir()
        (folder / "fullchain.pem").write_text("fixture")
        with patch.object(panel, "certificate_info", return_value=dict(id="a" * 64)):
            for action in ("attach", "renew"):
                previous = "" if action == "attach" else self.domain
                self.config.write_bytes(panel.nginx_config(self.domain, "", True, previous))
                with self.assertRaisesRegex(panel.Problem, "Сертификат изменился"):
                    panel.handle(dict(action=action, name=self.domain, certificate=self.domain,
                                      previous=previous, certificateID="b" * 64))
        self.run_command.assert_not_called()

    def test_stale_binding_does_not_detach(self):
        self.config.write_bytes(panel.nginx_config(self.domain, "", True, "new"))
        with self.assertRaisesRegex(panel.Problem, "Привязка SSL изменилась"):
            panel.handle(dict(action="detach", name=self.domain, previous="old"))
        self.assertEqual(panel.managed_site(self.domain)["certificate"], "new")
        self.run_command.assert_not_called()

    def test_database_scope(self):
        for name in ("mysql", "Sys", "information_schema", "../app", "a b"):
            self.assertRaises(panel.Problem, panel.identifier, name)
        for partial, expected in (("OFF", r"studio\_db"), ("ON", "studio_db")):
            with patch.object(panel, "sql", side_effect=[[], ["partial_revokes\t" + partial], [], []]) as sql:
                panel.handle(dict(action="grant", name="studio_db", user="studio", password=secrets.token_hex(18)))
                self.assertEqual(sql.call_args.args[0], "GRANT ALL PRIVILEGES ON " + chr(96) + expected
                                 + chr(96) + ".* TO 'studio'@'localhost'")

    def test_database_inventory_marks_unsupported_names(self):
        rows = ["mysql\t1\t10", "app-db\t5\t202", "app_db\t0\t0", "A" * 65 + "\t1\t38"]
        with patch.object(panel, "sql", return_value=rows) as sql:
            items = panel.handle(dict(action="databases"))["databases"]
            self.assertEqual([db["name"] for db in items], ["app-db", "app_db", "A" * 65])
            self.assertEqual([db["actionable"] for db in items], [False, True, False])
            self.assertEqual(items[0]["size"], 202)
            for action in ("tables", "grant", "backup"):
                with self.assertRaisesRegex(panel.Problem, "Имя базы"):
                    panel.handle(dict(action=action, name="app-db", kind="database"))
            sql.assert_called_once()
            self.assertFalse(panel.BACKUPS.exists())

    def test_backup_inventory_skips_only_invalid_manifests(self):
        panel.BACKUPS.mkdir()
        ready = panel.BACKUPS / "20261218-000000-123456abcdef"
        ready.mkdir()
        dump = ready / "database.sql"
        dump.write_bytes(b"data")
        meta = dict(kind="database", source="app", file=dump.name, digest=panel.digest(dump))
        (ready / "manifest.json").write_text(json.dumps(meta))
        broken = [None, [], {}, {**meta, "source": 4}, {**meta, "digest": "bad"}, {**meta, "digest": []},
                  {k: v for k, v in meta.items() if k != "digest"}]
        for i, bad in enumerate(broken, 1):
            folder = panel.BACKUPS / f"20261218-00000{i}-123456abcdef"
            folder.mkdir()
            (folder / dump.name).write_bytes(b"data")
            (folder / "manifest.json").write_text(json.dumps(bad))
        (panel.BACKUPS / "restore-123").mkdir()
        with patch.object(panel, "backup_store"):
            result = panel.handle(dict(action="backups"))
            self.assertEqual(result["skipped"], len(broken))
            self.assertEqual([item["name"] for item in result["backups"]], [ready.name])
            result = panel.handle(dict(action="verify", name=ready.name))
            self.assertIn("SHA-256", result["message"])
            with self.assertRaises(panel.Problem):
                panel.handle(dict(action="restore", name=folder.name, target="copy"))
            self.run_command.assert_not_called()

    def test_verify_missing_backup_creates_no_folder_or_lock(self):
        req = json.dumps(dict(action="verify", name="20261218-000000-123456abcdef")).encode()
        with patch.dict(panel.os.environ), patch.object(panel.os, "umask"), \
                patch.object(panel.os, "geteuid", return_value=0), \
                patch.object(panel.sys, "stdin", buffer=io.BytesIO(req)), \
                patch("builtins.open", side_effect=AssertionError("verify opened a lock")):
            with self.assertRaises(panel.Problem):
                panel.main()
        self.assertFalse(panel.BACKUPS.exists())
        self.assertEqual(panel.backup_list(), dict(backups=[], skipped=0))

    def test_corruption_prevents_restore(self):
        key = "20261218-000000-123456abcdef"
        folder = panel.BACKUPS / key
        folder.mkdir(parents=True)
        dump = folder / "database.sql"
        dump.write_bytes(b"original")
        (folder / "manifest.json").write_text(json.dumps(
            dict(file=dump.name, kind="database", source="app", digest=panel.digest(dump))))
        dump.write_bytes(b"changed")
        with patch.object(panel, "backup_store"):
            with self.assertRaisesRegex(panel.Problem, "Контрольная сумма не совпала"):
                panel.handle(dict(action="restore", name=key, target="copy"))
        self.run_command.assert_not_called()

    def test_journal_only_for_known_services(self):
        with patch.object(panel, "SYSTEMD", True), patch.object(panel, "service_names", return_value=["nginx"]):
            self.run_command.return_value.returncode = 0
            self.run_command.return_value.stdout = "LoadState=loaded\nActiveState=active\n"
            self.assertEqual(panel.service_status("nginx"), "active")
            self.assertRaises(panel.Problem, panel.journal, "other")
            self.run_command.return_value.stdout = "line\n"
            self.assertEqual(panel.journal("nginx"), {"detail": "line\n"})
            self.assertEqual(self.run_command.call_args.args[0][:5], ["journalctl", "--no-pager", "-q", "-u", "nginx"])

    def test_systemd_distinguishes_absent_units_from_read_errors(self):
        missing = panel.subprocess.CompletedProcess([], 4, "LoadState=not-found\nActiveState=inactive\n")
        running = panel.subprocess.CompletedProcess([], 0, "LoadState=loaded\nActiveState=active\n")
        failed = panel.subprocess.CompletedProcess([], 1, "", "status unavailable")
        with patch.object(panel, "SYSTEMD", True), \
                patch.object(panel, "service_names", return_value=["nginx", "apache2", "mysql"]):
            self.run_command.side_effect = [running, missing, failed]
            result = panel.services()
            self.assertEqual(result["services"], [dict(name="nginx", state="active")])
            self.assertIn("mysql", result["warning"])
            self.assertNotIn("apache2", result["warning"])
            self.run_command.side_effect = [missing] * 3
            self.assertEqual(panel.services()["services"], [])
            self.run_command.side_effect = [failed] * 3
            with self.assertRaisesRegex(panel.Problem, "служб"):
                panel.services()


class SiteInventoryTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        etc = self.root / "etc"
        self.enterContext(patch.multiple(
            panel, ETC=etc, OPT=self.root / "opt", PANEL_DIR=self.root / "panel",
            ENABLED=etc / "nginx/sites-enabled", WEB=self.root / "www",
            CERTS=self.root / "live", BACKUPS=self.root / "backups",
        ))
        self.run_command = self.enterContext(patch.object(panel, "run"))
        self.enterContext(patch.object(panel, "php_modes", return_value=["8.3", "8.4", "8.5"]))

    def write(self, name, body):
        path = self.root / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text(body)
        return path

    def test_ispmanager_inventory_and_read_only(self):
        self.write("panel/sbin/mgrctl", "").chmod(0o755)
        cert = self.write("www/httpd-cert/user/shop.crtca", "public test certificate")
        self.write("etc/nginx/vhosts/user/shop.test.conf", """
            server { listen 80; server_name shop.test www.shop.test; return 301 https://$host$request_uri; }
            server {
                listen 443 ssl;
                server_name WWW.shop.test shop.test;
                set $root_path "/var/www/user/data/www/shop.test";
                location /.well-known { root /special; }
                root $root_path;
                ssl_certificate "%s";
                ssl_certificate_key /private/example.key;
                # server_name ignore.test;
            }
        """ % cert)
        self.write("etc/apache2/vhosts/user/shop.test.conf", """
            <VirtualHost 127.0.0.1:8080>
                ServerName shop.test:8080
                ServerAlias alias.test *.shop.test
                DocumentRoot "/var/www/user/data/www/shop.test/"
                SetHandler "proxy:unix:/var/run/php/php8.4-fpm.sock|fcgi://localhost"
            </VirtualHost>
        """)
        self.run_command.return_value.returncode = 0
        self.run_command.return_value.stdout = "notAfter=Jan  1 00:00:00 2030 GMT\n"
        with patch.object(panel, "control") as control, patch.object(panel, "atomic_write") as write:
            response = panel.handle({"action": "sites"})
            control.assert_not_called()
            write.assert_not_called()
        self.assertTrue(response["readOnly"])
        self.assertIn("только для чтения", response["warning"])
        self.assertEqual(response["skipped"], 0)
        self.assertNotIn("/private/", json.dumps(response))
        self.assertNotIn(str(cert), json.dumps(response))
        site, = response["sites"]
        self.assertEqual(site["name"], "shop.test")
        self.assertEqual(site["aliases"], ["*.shop.test", "alias.test", "www.shop.test"])
        self.assertEqual(site["engine"], "Nginx + Apache")
        self.assertEqual(site["path"], "/var/www/user/data/www/shop.test")
        self.assertEqual(site["mode"], "8.4")
        self.assertTrue(site["tls"])
        self.assertEqual(site["expires"], 1893456000)
        self.run_command.assert_called_once()
        self.assertEqual(self.run_command.call_args.args[0],
                         ["openssl", "x509", "-in", str(cert), "-noout", "-enddate"])
        for action in ("createSite", "editSite", "attach", "renew", "backup"):
            with self.assertRaises(panel.Problem):
                panel.handle(dict(action=action, name="shop.test", kind="site"))
        self.assertFalse(panel.BACKUPS.exists())
        self.run_command.assert_called_once()

    def test_external_installation_without_vhosts_never_executes_panel(self):
        self.write("panel/sbin/mgrctl", "fixture").chmod(0o755)
        panel.ENABLED.mkdir(parents=True)
        with patch.object(panel.shutil, "which", return_value="/usr/bin/tool"):
            for action in ("sites", "certificates"):
                result = panel.handle(dict(action=action))
                self.assertTrue(result["readOnly"])
                self.assertNotIn("isp", result)
                self.assertNotIn("owners", result)
            for action in ("createSite", "issue", "attach", "detach", "renew"):
                with self.assertRaisesRegex(panel.Problem, "только для чтения"):
                    panel.handle(dict(action=action, name="new.test"))
        self.run_command.assert_not_called()
        self.assertFalse(panel.WEB.exists())

    def test_certificate_links_follow_files_not_names(self):
        first = self.write("www/httpd-cert/one/shop.crt", "first")
        second = self.write("www/httpd-cert/two/shop.crt", "second")
        copy = self.write("www/httpd-cert/one/copy.crt", "first")
        for domain, path in [("first.test", first), ("second.test", second), ("copy.test", copy)]:
            self.write("etc/nginx/vhosts/team/" + domain + ".conf",
                       f"server {{ server_name {domain}; listen 443 ssl; ssl_certificate {path}; }}")

        def details(path):
            return dict(id=path.read_text(), domains=["shared.test"], starts=1, expires=100)

        with patch.object(panel, "certificate_info", side_effect=details):
            result = panel.handle(dict(action="certificates"))
        self.assertTrue(result["readOnly"])
        self.assertEqual({c["id"]: c["linkedSites"] for c in result["certificates"]},
                         {"first": ["copy.test", "first.test"], "second": ["second.test"]})
        self.assertNotIn(str(self.root), json.dumps(result))
        self.run_command.assert_not_called()

    def test_unmanaged_host_needs_no_panel_for_certificate_choices(self):
        panel.ENABLED.mkdir(parents=True)
        self.write("live/own.test/fullchain.pem", "certificate")
        self.write("live/own.test/cert.pem", "certificate")
        self.write("etc/nginx/sites-enabled/sb-own.test.conf",
                   panel.nginx_config("own.test", "", True, "own.test").decode())
        with patch.object(panel.shutil, "which", side_effect=lambda tool: tool in ("nginx", "openssl")), \
                patch.object(panel, "certificate_info", return_value=dict(
                    id="1" * 64, domains=["own.test"], starts=1, expires=100)):
            sites = panel.handle(dict(action="sites"))
            result = panel.handle(dict(action="certificates"))
        self.assertFalse(sites["readOnly"] or result["readOnly"])
        self.assertTrue(sites["sites"][0]["managed"])
        cert, = result["certificates"]
        self.assertEqual(cert["linkedSites"], ["own.test"])
        self.assertTrue(cert["selectable"])
        self.assertFalse(cert["renewable"])

    def test_match_version_by_endpoint_and_not_installed_versions(self):
        self.write("etc/php/8.5/fpm/pool.d/pool.d/site.d/a.conf", "[a]\nlisten = /var/www/php-fpm/$pool.sock")
        self.write("opt/php83/etc/php-fpm.d/user.d/b.conf", "[b]\nlisten = 127.0.0.1:9071 ; b")
        self.write("etc/nginx/conf.d/test.conf", """
            server { server_name a.test; location @php { fastcgi_pass unix:/var/www/php-fpm/a.sock; } }
            server { server_name b.test; location / { fastcgi_pass 127.0.0.1:9071; } }
            server { server_name c.test; root /srv/$host; fastcgi_pass unix:/run/unmapped.sock; }
            server { server_name d.test; fastcgi_pass unix:/run/php/php8.4-fpm.sock; }
        """)
        response = panel.site_inventory()
        self.assertFalse(response["readOnly"])
        self.assertEqual([site["mode"] for site in response["sites"]], ["8.5", "8.3", "", "8.4"])
        self.assertEqual(response["sites"][2]["path"], "")
        self.assertTrue(all(not site["tls"] for site in response["sites"]))
        self.run_command.assert_not_called()

    def test_variable_root_redirect_and_skipped_vhost(self):
        self.write("etc/nginx/vhosts/team/site.conf", """
            server { server_name www.site.test site.test; return 301 https://site.test; }
            server {
                server_name site.test;
                set $root_path "/var/www/team/data/www/site.test";
                root ${root_path}/public;
            }
        """)
        self.write("etc/nginx/vhosts/team/unknown.conf", "server { server_name $host; }")
        result = panel.site_inventory()
        self.assertEqual(result["skipped"], 1)
        site, = result["sites"]
        self.assertEqual(site["name"], "site.test")
        self.assertEqual(site["path"], "/var/www/team/data/www/site.test/public")
        self.assertEqual(site["aliases"], ["www.site.test"])

    def test_separate_roots_and_unavailable_ssl(self):
        self.write("etc/nginx/sites-enabled/one", """
            server { server_name app.test; root /var/www/public; listen 443 ssl; ssl_certificate /missing.crt; }
            server { server_name app.test; root /var/www/preview; }
        """)
        self.write("etc/nginx/sites-enabled/large", " " * 2_000_001)
        result = panel.site_inventory()
        self.assertEqual(result["skipped"], 1)
        preview, public = result["sites"]
        self.assertFalse(preview["tls"])
        self.assertTrue(public["tls"])
        self.assertNotIn("expires", public)
        self.run_command.assert_not_called()

    def test_ispmanager_apache_versions_merge_with_nginx(self):
        self.write("etc/apache2/mods-enabled/php8.3.load", "")
        versions = ["8.3"] * 3 + ["8.4"] * 2 + ["8.5"] * 3
        for i, version in enumerate(versions):
            domain = f"shop{i}.test"
            root = f"/var/www/team/data/www/{domain}"
            self.write(f"etc/nginx/vhosts/team/{domain}.conf", f"""
                server {{ listen 80; server_name {domain}; return 301 https://$host$request_uri; }}
                server {{ listen 443 ssl; server_name {domain} www.{domain}; root {root}; }}
            """)
            apache = "apache2" if version == "8.3" else "apache2-isp-php" + version.replace(".", "")
            self.write(f"etc/{apache}/vhosts/team/{domain}.conf", f"""
                <VirtualHost *:8080>
                    ServerName {domain}
                    DocumentRoot {root}/
                    SetHandler application/x-httpd-php
                </VirtualHost>
            """)
        result = panel.handle({"action": "sites"})
        self.assertTrue(result["readOnly"])
        self.assertEqual(result["skipped"], 0)
        self.assertEqual(len(result["sites"]), len(versions))
        for i, site in enumerate(result["sites"]):
            with self.subTest(domain=site["name"]):
                self.assertEqual(site["name"], f"shop{i}.test")
                self.assertEqual(site["engine"], "Nginx + Apache")
                self.assertEqual(site["mode"], versions[i])
                self.assertEqual(site["path"], f"/var/www/team/data/www/shop{i}.test")
                self.assertEqual(site["aliases"], [f"www.shop{i}.test"])
                self.assertTrue(site["tls"])
        self.run_command.assert_not_called()

    def test_ispmanager_apache_directory_names(self):
        for directory, domain in [("apache2-isp@php82", "a.test"), ("apache2-isp-php84", "b.test"),
                                  ("apache2-isp-php85.old", "ignore.test")]:
            self.write(f"etc/{directory}/conf/vhosts/user/{domain}.conf",
                       f"<VirtualHost *:80>\nServerName {domain}\n</VirtualHost>")
        result = panel.site_inventory()
        self.assertTrue(result["readOnly"])
        self.assertEqual([(s["name"], s["mode"]) for s in result["sites"]],
                         [("a.test", "8.2"), ("b.test", "8.4")])

    def test_certificate_inventory_is_read_only_and_deduplicates_by_leaf(self):
        self.write("panel/sbin/mgrctl", "").chmod(0o755)
        for ext in ("crt", "crtca", "ca", "key", "csr"):
            self.write("www/httpd-cert/mail/shop." + ext, "fixture")
        self.write("www/httpd-cert/user/old.crt", "expired")
        self.write("www/httpd-cert/user/unattached.crt", "unattached")
        self.write("www/httpd-cert/user/privkey.pem", "must not be read")
        self.write("www/httpd-cert/user/private-key-backup.pem", "must not be read")
        cert = self.write("archive/team/fullchain1.pem", "shared")
        (panel.CERTS / "team").mkdir(parents=True)
        (panel.CERTS / "team/fullchain.pem").symlink_to(cert)
        custom = self.write("custom/other.pem", "public")
        self.write("etc/nginx/sites-enabled/default", f"""
            server {{ server_name _; listen 443 ssl;
                ssl_certificate {custom};
                ssl_certificate_key /private/key.pem;
            }}
        """)
        self.write("etc/apache2/sites-enabled/shop.conf", f"""
            <VirtualHost *:443>
                ServerName shop.test
                SSLCertificateFile {panel.WEB}/httpd-cert/mail/shop.crt
            </VirtualHost>
        """)
        dates = {"old.crt": 2020, "shop.crt": 2030, "shop.crtca": 2030, "fullchain1.pem": 2030,
                 "other.pem": 2031, "unattached.crt": 2032}

        def openssl(args, **kwargs):
            self.assertEqual(args[:3], ["openssl", "x509", "-in"])
            self.assertIn("-noout", args)
            self.assertIn("-sha256", args)
            self.assertNotIn("-out", args)
            year = dates[Path(args[3]).name]
            digest = ":".join([f"{year % 100:02X}"] * 32)
            text = (f"notBefore=Jan  1 00:00:00 2019 GMT\nnotAfter=Jan  1 00:00:00 {year} GMT\n"
                    f"sha256 Fingerprint={digest}\nsubject=\n    CN=legacy.test\n")
            if year != 2032:
                text += "X509v3 Subject Alternative Name:\n    DNS:SHOP.test, DNS:*.shop.test, DNS:shop.test\n"
            return panel.subprocess.CompletedProcess(args, 0, stdout=text)

        self.run_command.side_effect = openssl
        with patch.object(panel, "lineage_certificate", side_effect=AssertionError), \
                patch.object(panel, "update_tls", side_effect=AssertionError):
            result = panel.handle({"action": "certificates"})
        self.assertTrue(result["readOnly"])
        self.assertEqual(result["skipped"], 0)
        certs = result["certificates"]
        self.assertEqual(len(certs), 4)
        self.assertEqual(len({cert["id"] for cert in certs}), 4)
        self.assertEqual([item["expires"] for item in certs], [1577836800, 1893456000, 1924992000, 1956528000])
        self.assertTrue(all(cert["starts"] == 1546300800 for cert in certs))
        self.assertEqual(certs[-1]["domains"], ["legacy.test"])
        self.assertTrue(all(cert["domains"] == ["*.shop.test", "shop.test"] for cert in certs[:-1]))
        self.assertNotIn(str(self.root), json.dumps(result))

    def test_certificate_inventory_reports_incomplete_results(self):
        self.write("www/httpd-cert/team/broken.crt", "broken")
        key = self.write("private/privkey1.pem", "not a certificate")
        (panel.WEB / "httpd-cert/team/linked.crt").symlink_to(key)
        self.run_command.return_value.returncode = 1
        result = panel.handle({"action": "certificates"})
        self.assertEqual(result["certificates"], [])
        self.assertEqual(result["skipped"], 2)
        self.run_command.assert_called_once()
        self.assertTrue(self.run_command.call_args.args[0][3].endswith("/broken.crt"))
        with patch.object(panel.shutil, "which", return_value=None):
            with self.assertRaisesRegex(panel.Problem, "OpenSSL"):
                panel.handle({"action": "certificates"})

    def test_apache_wrapper_and_module(self):
        self.write("etc/apache2/mods-enabled/php8.3.load", "")
        self.write("etc/apache2/conf/vhosts/owner/example.conf", """
            <VirtualHost *:80>
                ServerName first.test
                FCGIWrapper /var/www/php-bin-isp-php85/owner/php
            </VirtualHost>
            <VirtualHost *:443>
                ServerName second.test
                SSLEngine On
                SetHandler application/x-httpd-php
            </VirtualHost>
        """)
        first, second = panel.site_inventory()["sites"]
        self.assertEqual(first["mode"], "8.5")
        self.assertEqual(second["mode"], "8.3")
        self.assertTrue(second["tls"])

    def test_managed_site_and_alias_conflict(self):
        self.write("etc/nginx/sites-enabled/sb-app.test.conf",
                   panel.nginx_config("app.test", "8.3", True, "app.test").decode())
        self.write("etc/apache2/sites-enabled/blog.conf", """
            <VirtualHost *:80>
                ServerName blog.test
                ServerAlias www.blog.test
            </VirtualHost>
        """)
        response = panel.site_inventory()
        app, blog = response["sites"]
        self.assertTrue(app["managed"] and app["tls"])
        self.assertEqual(app["mode"], "8.3")
        self.assertEqual(blog["aliases"], ["www.blog.test"])
        with patch.object(panel, "check_web_stack"), patch.object(panel, "nginx_dump", return_value=""):
            with self.assertRaisesRegex(panel.Problem, "уже используется"):
                panel.handle(dict(action="createSite", name="www.blog.test"))


if __name__ == "__main__":
    unittest.main()
