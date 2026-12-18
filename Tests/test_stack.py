"""STACK-01. No network, subprocesses, external servers, real accounts or package installations."""
import hashlib
from io import BytesIO
from pathlib import Path
from types import SimpleNamespace
import stat
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import zipfile

from ServerBoshqaruvi import Hosting as hosting
from ServerBoshqaruvi.Operations import runner, stack


class StackTests(unittest.TestCase):
    name = "studio.example.test"

    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.root = root
        self.enterContext(patch.multiple(
            hosting, ETC=root, ENABLED=root / "nginx/sites-enabled", WEB=root / "www",
            CERTS=root / "letsencrypt/live", PANEL_DIR=root / "panel", OPT=root / "opt"))
        self.enterContext(patch.multiple(stack, LSWS=root / "lsws", APACHE=root / "apache2/sites-enabled",
                                         PHP=root / "php"))
        self.enterContext(patch.object(stack, "hosting", hosting, create=True))
        self.enterContext(patch.object(stack, "_supported", return_value=True))
        self.enterContext(patch.object(stack, "_listening", return_value=set()))
        self.enterContext(patch.object(stack, "_containers", return_value={}))
        self.enterContext(patch.object(stack.shutil, "which", return_value="/test/tool"))
        self.enterContext(patch.object(hosting, "check_web_stack"))
        self.enterContext(patch.object(hosting, "php_modes", return_value=["8.3", "8.4", "8.5"]))
        self.enterContext(patch.object(hosting, "nginx_dump", side_effect=self.nginx_dump))
        self.control = self.enterContext(patch.object(hosting, "control"))
        self.run = self.enterContext(patch.object(stack, "_run"))
        self.enterContext(patch.object(stack.subprocess, "run", side_effect=AssertionError("unexpected process")))
        self.enterContext(patch.object(stack.urllib.request, "build_opener",
                                       side_effect=AssertionError("unexpected network")))
        hosting.ENABLED.mkdir(parents=True)
        stack.APACHE.mkdir(parents=True)
        self.folder = hosting.document_root(self.name)
        self.config = hosting.config_path(self.name)

    def nginx_dump(self):
        return "".join(f"# configuration file {p}:\n{p.read_text()}\n" for p in hosting.ENABLED.iterdir())

    def create(self, cms=""):
        self.folder.mkdir(parents=True)
        self.config.write_bytes(hosting.nginx_config(self.name, "8.3", True, "", cms=cms))

    def test_existing_sites_panels_and_busy_ports_block_web_engine_install(self):
        available = set(stack.ENGINES)
        self.assertEqual(set(stack._plans({}, available)), available)
        with patch.object(stack, "_listening", return_value={443}):
            self.assertEqual(stack._plans({}, available), {})
        self.assertEqual(stack._plans({"apache2": "2.4"}, available), {})
        self.config.touch()
        self.assertEqual(stack._plans({}, available), {})
        hosting.PANEL_DIR.mkdir()
        with patch.object(stack, "_packages", return_value=({}, {"python3-venv"})):
            self.assertEqual(stack.inventory()["actions"], [])
            self.assertRaises(ValueError, stack.perform, "install", {"package": "python3-venv"})
        self.run.assert_not_called()

    def test_multi_php_packages_and_runtime_conflicts(self):
        installed = {"php8.3-fpm": "8.3", "docker-ce": "27"}
        candidates = {"php8.3-gd", "php8.3-mysql", "php8.4-fpm", "php8.4-cli", "php8.4-gd",
                      "python3-venv", "nodejs", "perl", "docker.io", "docker-compose-v2"}
        candidates.update("php8.3-" + name for name in ("cli", *stack.CMS_MODULES))
        plans = stack._plans(installed, candidates)
        self.assertEqual(plans["php8.4-fpm"], ["php8.4-fpm", "php8.4-cli"])
        self.assertIn("php8.3-gd", plans)
        self.assertIn("CMS PHP 8.3", plans)
        self.assertNotIn("php8.4-gd", plans)
        self.assertNotIn("docker.io", plans)
        self.assertNotIn("docker-compose-v2", plans)
        self.assertTrue({"python3-venv", "nodejs", "perl"} <= plans.keys())

    def test_install_requires_allowlist_and_clean_simulation(self):
        with patch.object(stack, "_packages", return_value=({"perl": "5"}, {"nodejs"})):
            self.assertRaises(ValueError, stack._install, "nodejs --allow-unauthenticated")
            self.run.assert_not_called()
            for change in ("Remv nginx", "Inst perl [5]", "Inst apache2", "Inst libapache2-mod-php8.3"):
                self.run.return_value = "Inst nodejs\n" + change
                self.assertRaises(ValueError, stack._install, "nodejs")
                self.assertIn("--simulate", self.run.call_args.args[0])
            self.run.return_value = "Inst nodejs (18.0)"
            with patch.object(stack, "_installed", return_value={"nodejs": "18.0"}):
                self.assertIn("nodejs", stack._install("nodejs"))
            args = self.run.call_args.args[0]
            self.assertIn("--no-remove", args)
            self.assertIn("--no-upgrade", args)
            self.assertIn("-y", args)

    def test_docker_rechecks_exact_container_and_verifies_result(self):
        key = "website · " + "ab" * 32
        with patch.object(stack, "_containers", side_effect=[{key: "running"}, {key: "exited"}]):
            stack.perform("stop", {"container": key})
        self.run.assert_called_once_with(["docker", "--host=unix:///var/run/docker.sock", "stop", "ab" * 32], 90)
        self.assertRaises(ValueError, stack._container, "start", "website")
        self.assertRaises(ValueError, stack._container, "rm", key)

    def test_domain_rejects_duplicates_and_untrusted_inputs(self):
        self.create()
        for name in (self.name, "www.other.example.test", "bad:80", "bad.example.org/..", "*.example.test"):
            self.assertRaises(ValueError, stack._new_domain, "nginx", name, False)
        self.run.assert_not_called()

    def test_apache_reload_failure_preserves_additional_files(self):
        def reload(*args):
            (self.folder / "late.txt").write_text("keep")
            raise ValueError("reload failed")
        with patch.object(stack, "_installed", return_value={"apache2": "2.4"}), \
                patch.object(stack, "_reload", side_effect=[ValueError("reload failed"), None]):
            self.run.return_value = ""
            self.assertRaises(ValueError, stack._new_domain, "apache2", self.name, True)
            self.assertFalse(self.folder.parent.exists())
        with patch.object(stack, "_installed", return_value={"apache2": "2.4"}), \
                patch.object(stack, "_reload", side_effect=reload):
            self.assertRaises(ValueError, stack._new_domain, "apache2", self.name, True)
            self.assertEqual((self.folder / "late.txt").read_text(), "keep")
            self.assertFalse(any(stack.APACHE.iterdir()))

    def test_openlitespeed_only_owns_its_listener_block(self):
        start = "listener Default {\n address *:8088\n map Example *\n}\n"
        first = stack._ols_main(start, self.name, True)
        second = stack._ols_main(first, "shop.example.test", False)
        self.assertTrue(second.startswith(start))
        self.assertEqual(second.count("listener ServerBoshqaruvi {"), 1)
        self.assertIn("map sb-studio.example.test studio.example.test,www.studio.example.test", second)
        self.assertRaises(ValueError, stack._ols_main, second, self.name, False)
        for bad in ("address *:80\n", "include conf/sites/*.conf\n", second + "extra\n"):
            self.assertRaises(ValueError, stack._ols_main, bad, "other.example.test", False)

    def test_openlitespeed_only_accepts_known_uid_fallback(self):
        warning = ("2026-01-02 03:04:05.000000 [WARN] [43] [config:server:vhosts:vhost:Example] "
                   "Uid of /usr/local/lsws/Example/html/ is 0, smaller than minimum requirement 11, use server uid!")
        result = SimpleNamespace(returncode=1, stdout="", stderr=warning)
        with patch.object(stack.subprocess, "run", return_value=result):
            stack._test_server("openlitespeed")
            for issue in ("", warning + "\n[ERROR] invalid configuration", warning.replace("Example", "External")):
                result.stderr = issue
                self.assertRaises(ValueError, stack._test_server, "openlitespeed")

    def test_static_verification_uses_loopback_and_compares_actual_content(self):
        response = SimpleNamespace(status=200, read=lambda size: b"another site")
        with patch.object(stack.http.client, "HTTPConnection") as connect, patch.object(stack.time, "sleep"):
            connect.return_value.getresponse.return_value = response
            self.assertRaises(ValueError, stack._verify_static, self.name, b"expected")
            response.read = lambda size: b"expected"
            stack._verify_static(self.name, b"expected")
            connect.assert_called_with("127.0.0.1", 80, timeout=1)
            connect.return_value.request.assert_called_with("GET", "/", headers={"Host": self.name})

    def test_cms_archive_must_be_authenticated_and_contained(self):
        target = self.root / "extract"
        target.mkdir()
        with patch.object(stack, "_download", return_value=b"bad zip"):
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                stack._extract("Drupal", target)
        for name in ("../outside", "/tmp/other", "symlink", "index.php"):
            info = zipfile.ZipInfo(name)
            if name == "symlink":
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
            source = BytesIO()
            with zipfile.ZipFile(source, "w") as archive:
                archive.writestr(info, "contents")
            content = source.getvalue()
            release = ("https://example.test/", hashlib.sha256(content).hexdigest(), "")
            with patch.dict(stack.RELEASES, {"Drupal": release}), patch.object(stack, "_download", return_value=content):
                if name == "index.php":
                    stack._extract("Drupal", target)
                    self.assertEqual((target / name).read_text(), "contents")
                else:
                    self.assertRaises(ValueError, stack._extract, "Drupal", target)
                    self.assertFalse(any(target.iterdir()))

    def test_cms_cli_receives_secrets_only_on_stdin_as_web_user(self):
        temporary = self.root / "staging"
        stage = temporary / "Joomla"
        stage.mkdir(parents=True)
        params = dict(db="sbtest", dbpass="database-test-only", password="administrator-test-only")
        account = SimpleNamespace(pw_uid=33, pw_gid=33)
        with patch.object(stack.os, "chown"), patch.object(stack.subprocess, "run",
                                                          return_value=SimpleNamespace(returncode=1)) as run:
            with self.assertRaises(ValueError) as error:
                stack._initialize("Joomla", "8.3", stage, account, params)
            args = run.call_args.args[0]
            opts = run.call_args.kwargs
            self.assertEqual((opts["user"], opts["group"], opts["extra_groups"]), (33, 33, []))
            for secret in ("database-test-only", "administrator-test-only"):
                self.assertNotIn(secret, str(error.exception) + str(args) + str(opts["env"]))
                self.assertIn(secret.encode(), opts["input"])
            self.assertEqual(stat.S_IMODE(temporary.stat().st_mode), 0o700)

    def test_cms_site_survives_tls_pause_www_and_rejects_incompatible_modes(self):
        self.create("WordPress")
        fingerprint = "32" * 32
        cert = hosting.CERTS / self.name
        cert.mkdir(parents=True)
        (cert / "privkey.pem").touch()
        with patch.object(hosting, "lineage_certificate", return_value=dict(id=fingerprint, starts=0, expires=10**11)), \
                patch.object(hosting, "check_certificate_names"):
            hosting.update_tls(dict(action="attach", name=self.name, certificate=self.name, certificateID=fingerprint))
            self.assertIn("listen 443 ssl", self.config.read_text())
            self.assertIn("/index.php?$query_string", self.config.read_text())
            hosting.configure_site(dict(action="editSite", name=self.name, active=False))
            self.assertIn("return 503", self.config.read_text())
            hosting.update_tls(dict(action="detach", name=self.name, previous=self.name))
            hosting.configure_site(dict(action="editSite", name=self.name, active=True, www=True))
        self.assertEqual(hosting.managed_site(self.name)["cms"], "WordPress")
        original = self.config.read_bytes()
        for mode in ("", "8.5", "8.4"):
            with self.assertRaises(hosting.Problem):
                hosting.configure_site(dict(action="editSite", name=self.name, mode=mode))
            self.assertEqual(self.config.read_bytes(), original)
        modules = stack.PHP / "8.4/fpm/conf.d"
        modules.mkdir(parents=True)
        for ext in ("mysqli", "pdo_mysql", "dom", "gd", "intl", "mbstring", "curl", "xml", "zip"):
            (modules / f"20-{ext}.ini").touch()
        hosting.configure_site(dict(action="editSite", name=self.name, mode="8.4"))
        self.assertEqual(hosting.managed_site(self.name)["mode"], "8.4")
        self.assertEqual(hosting.managed_site(self.name)["cms"], "WordPress")

    def fixtures(self):
        self.create()
        self.enterContext(patch.object(stack, "_owned_directory", side_effect=lambda p: p.is_dir() and not p.is_symlink()))
        self.enterContext(patch.object(stack, "_eligible",
                                       side_effect=lambda site, *_: stack._pristine(self.folder, self.name)))
        self.enterContext(patch.object(stack, "_extract"))
        self.enterContext(patch.object(stack.os, "chown"))
        self.enterContext(patch.object(stack.pwd, "getpwnam", return_value=SimpleNamespace(pw_uid=33, pw_gid=33)))
        self.enterContext(patch.object(stack.shutil, "disk_usage", return_value=SimpleNamespace(free=10**10)))
        self.create_db = self.enterContext(patch.object(hosting, "create_database"))
        self.grant = self.enterContext(patch.object(hosting, "grant_access"))
        self.sql = self.enterContext(patch.object(hosting, "sql"))
        self.init = self.enterContext(patch.object(stack, "_initialize"))
        self.params = dict(cms="Joomla", name=self.name, admin="siteowner", email="hello@example.test",
                           password="test-only-value-123")

    def test_cms_does_not_overwrite_files_or_trust_arbitrary_input(self):
        self.fixtures()
        for bad in (dict(cms="unknown"), dict(admin="name'"), dict(email="bad\nmail"), dict(name="../host"),
                    dict(password="short")):
            self.assertRaises(ValueError, stack._cms, dict(self.params, **bad))
        (self.folder / "index.html").write_text("custom content")
        self.assertRaises(ValueError, stack._cms, self.params)
        self.assertEqual((self.folder / "index.html").read_text(), "custom content")
        self.create_db.assert_not_called()

    def test_cms_rolls_back_only_resources_created_by_this_attempt(self):
        self.fixtures()
        self.create_db.side_effect = hosting.Problem("conflict")
        self.assertRaises(hosting.Problem, stack._cms, self.params)
        self.sql.assert_not_called()
        self.create_db.side_effect = None
        self.grant.side_effect = hosting.Problem("user exists")
        self.assertRaises(hosting.Problem, stack._cms, self.params)
        self.sql.assert_called_once_with("DROP DATABASE " + hosting.identifier(self.create_db.call_args.args[0]))
        self.sql.reset_mock()
        self.grant.side_effect = None
        self.init.side_effect = ValueError("installer stopped")
        self.assertRaises(ValueError, stack._cms, self.params)
        db = self.create_db.call_args.args[0]
        self.assertEqual([args.args[0] for args in self.sql.call_args_list],
                         [f"DROP USER '{db}'@'localhost'", "DROP DATABASE " + hosting.identifier(db)])
        self.assertEqual(list(self.folder.parent.iterdir()), [self.folder])
        self.assertEqual(hosting.managed_site(self.name)["cms"], "")

    def test_late_arrival_preserved_and_no_config_left_after_failed_swap(self):
        self.fixtures()
        old = self.config.read_bytes()
        def late(*args):
            (self.folder / "late.txt").write_text("keep")
        self.control.side_effect = late
        self.assertRaises(ValueError, stack._cms, self.params)
        self.assertEqual((self.folder / "late.txt").read_text(), "keep")
        self.assertEqual(self.config.read_bytes(), old)
        self.assertEqual(self.sql.call_count, 2)

    def test_cms_success_through_dispatch_keeps_secrets_out_of_response(self):
        self.fixtures()
        self.init.side_effect = lambda cms, mode, stage, user, params: (stage / "index.php").write_text("ok")
        with patch.object(stack, "_packages", return_value=({"nginx": "1.24"}, set())):
            inv = runner.dispatch(hosting, stack, "", {})
            fields = next(a["fields"] for a in inv["actions"] if a["id"] == "cms")
            self.assertEqual(next(f["kind"] for f in fields if f["key"] == "password"), "secret")
        with patch.object(stack, "_installed", return_value={"nginx": "1.24"}):
            card = runner.dispatch(hosting, stack, "", {"view": "cms"})
            self.assertEqual(card["actions"], [a for a in inv["actions"] if a["id"] == "cms"])
            self.assertRaises(ValueError, runner.dispatch, hosting, stack, "cms", dict(self.params, url="arbitrary"))
            result = runner.dispatch(hosting, stack, "cms", self.params)
        self.assertNotIn(self.params["password"], result["message"])
        self.assertEqual(hosting.managed_site(self.name)["cms"], "Joomla")
        self.assertEqual((self.folder / "index.php").read_text(), "ok")
        self.sql.assert_not_called()

    def test_site_card_avoids_package_catalogue_and_rechecks_domain_at_submission(self):
        self.fixtures()
        with patch.object(stack, "_installed", return_value={"nginx": "1.24"}), \
                patch.object(stack, "_packages", side_effect=AssertionError("unexpected APT lookup")):
            card = runner.dispatch(hosting, stack, "", {"view": "cms"})
            self.assertEqual([a["id"] for a in card["actions"]], ["cms"])
            self.assertEqual(card["actions"][0]["fields"][0]["options"], [self.name])
            stack._containers.assert_not_called()
            with patch.object(hosting, "sites_read_only", return_value=True):
                self.assertFalse(runner.dispatch(hosting, stack, "", {"view": "cms"})["actions"])
                self.assertRaises(ValueError, runner.dispatch, hosting, stack, "cms", self.params)
            (self.folder / "index.html").write_text("new content")
            self.assertFalse(runner.dispatch(hosting, stack, "", {"view": "cms"})["actions"])
            self.assertRaises(ValueError, runner.dispatch, hosting, stack, "cms", self.params)
        self.create_db.assert_not_called()


if __name__ == "__main__":
    unittest.main()
