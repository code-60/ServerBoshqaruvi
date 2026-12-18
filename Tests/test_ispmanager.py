"""Local API contract fixtures. No panel, remote host or public ACME requests."""
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

from ServerBoshqaruvi import Hosting as panel


class ISPManagerTests(unittest.TestCase):
    site = "<elem><name>shop.test</name><owner>team</owner><active>on</active><php_version>8.4</php_version></elem>"
    account = "<elem><name>team</name></elem>"
    denied = "<doc><error><msg>internal detail</msg></error></doc>"

    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.enterContext(patch.multiple(
            panel, ETC=root, OPT=root / "opt", MGRCTL=root / "mgrctl",
            ENABLED=root / "nginx/sites-enabled", WEB=root / "www",
            CERTS=root / "letsencrypt/live", BACKUPS=root / "backups",
        ))
        self.enterContext(patch.object(panel, "run", side_effect=self.api))
        self.enterContext(patch.object(panel.shutil, "which", side_effect=lambda name: name == "openssl"))
        # A file with X_OK even when the temporary directory is mounted noexec. run is mocked.
        panel.MGRCTL.symlink_to(sys.executable)
        self.config = root / "nginx/vhosts/team/shop.test.conf"
        self.config.parent.mkdir(parents=True)
        self.config.write_text("server { server_name shop.test www.shop.test *.cdn.shop.test; root /srv/shop; }")
        self.replies = {
            "webdomain": f"<doc>{self.site}</doc>",
            "user": (f"<doc>{self.account}<elem><name>other</name></elem><elem><name>root</name></elem>"
                     "<elem><name>inactive</name><disabled/></elem></doc>"),
            "sslcert": "<doc><elem><name>shop_le</name><owner>team</owner><type>Let's Encrypt</type></elem></doc>",
        }
        self.binding("ssl_not_used")
        self.changes = []
        self.confirmation = "<doc><ok/></doc>"
        self.cert = dict(id="a" * 64, domains=["shop.test"], starts=time.time() - 60, expires=time.time() + 3600)
        self.enterContext(patch.object(panel, "certificate_info", side_effect=lambda path: self.cert.copy()))
        self.certificate = panel.WEB / "httpd-cert/team/shop_le.crtca"
        self.certificate.parent.mkdir(parents=True)
        self.certificate.write_text("fixture")

    def api(self, args, *, check, timeout, stdin):
        self.assertEqual(args[:5], [str(panel.MGRCTL), "-m", "ispmgr", "-o", "xml"])
        self.assertFalse(check)
        self.assertEqual(stdin, subprocess.DEVNULL)
        function = args[5]
        params = dict(arg.split("=", 1) for arg in args[6:])
        if function not in self.replies or "sok" in params:
            self.changes.append((function, params))
            reply = self.confirmation
        else:
            self.assertEqual(params, {"elid": "shop.test"} if function == "site.edit" else {})
            reply = self.replies[function]
        return subprocess.CompletedProcess(args, 0, reply, "")

    def binding(self, name, owner="team", hsts="off"):
        self.replies["site.edit"] = (
            f"<doc><site_name>shop.test</site_name><site_owner>{owner}</site_owner>"
            f"<site_ssl_cert>{name}</site_ssl_cert><site_hsts>{hsts}</site_hsts></doc>"
        )

    def request(self, action, **params):
        values = dict(action=action, isp=True, name="shop.test", owner="team", previous="")
        if action in ("renew", "attach"):
            values["certificateID"] = self.cert["id"]
        if action == "attach":
            values["certificate"] = "shop_le"
        return panel.handle({**values, **params})

    def rejected(self, action, **params):
        with self.assertRaises(panel.Problem):
            self.request(action, **params)
        self.assertEqual(self.changes, [])

    def test_merge_inventory_and_users_without_websites(self):
        result = self.request("sites")
        self.assertTrue(result["isp"])
        self.assertFalse(result["readOnly"])
        self.assertEqual(result["owners"], ["other", "team"])
        site, = result["sites"]
        self.assertEqual((site["name"], site["path"], site["mode"]), ("shop.test", "/srv/shop", "8.4"))
        self.assertTrue(site["stateKnown"] and site["active"])
        self.replies["user"] = self.denied
        self.assertEqual(self.request("sites")["owners"], ["team"])
        self.assertEqual(self.changes, [])

    def test_api_errors_preserve_local_view_and_prevent_direct_changes(self):
        before = self.config.read_bytes()
        for failure in (self.denied, "malformed XML", "<unexpected/>"):
            with self.subTest(reply=failure):
                self.replies["webdomain"] = failure
                for action in ("sites", "certificates"):
                    result = self.request(action)
                    self.assertTrue(result["readOnly"])
                    self.assertNotIn("internal detail", result["warning"])
                    self.assertEqual(result["sites"][0]["path"], "/srv/shop")
                    if action == "certificates":
                        self.assertEqual(result["certificates"][0]["id"], self.cert["id"])
                self.rejected("editSite", active=False)
                self.rejected("createSite", isp=False, name="new.test")
                self.rejected("attach", isp=False)
        self.assertEqual(self.config.read_bytes(), before)

    def test_empty_certificate_and_owner_elements_are_not_flags(self):
        self.replies["webdomain"] = (
            "<doc><elem><name>shop.test</name><owner>team</owner><ssl_cert/></elem>"
            "<elem><name>other.test</name><owner/></elem></doc>"
        )
        result = self.request("sites")
        self.assertNotIn("on", result["owners"])
        site = next(site for site in result["sites"] if site["name"] == "shop.test")
        self.assertFalse(site["tls"])
        self.assertEqual(site["certificate"], "")
        self.assertEqual(self.changes, [])

    def test_create_first_site(self):
        self.config.unlink()
        self.replies["webdomain"] = "<doc/>"
        self.assertTrue(self.request("createSite")["message"])
        self.assertEqual(self.changes, [("site.edit", dict(
            site_name="shop.test", site_owner="team", site_home="www/shop.test", site_ssl_cert="ssl_not_used",
            site_php_mode="php_not_used", lp_db_source="db_not_use", sok="ok",
        ))])
        self.assertFalse(self.config.exists())

    def test_conflicting_names_unknown_and_ambiguous_owners(self):
        for name in ("SHOP.TEST", "www.shop.test", "media.cdn.shop.test"):
            self.rejected("createSite", name=name)
        for owner in ("missing", "root", "inactive", ""):
            self.rejected("createSite", name="new.test", owner=owner)
        self.rejected("editSite", owner="other", active=False)
        self.replies["webdomain"] = f"<doc>{self.site}{self.site}</doc>"
        self.rejected("editSite", active=False)

    def test_publish_and_suspend(self):
        self.rejected("editSite", active="off")
        self.request("editSite", active=False)
        self.replies["webdomain"] = self.replies["webdomain"].replace(">on<", ">off<")
        self.request("editSite", active=True)
        self.assertEqual(self.changes, [(f"webdomain.{fn}", {"elid": "shop.test"}) for fn in ("suspend", "resume")])

    def test_unconfirmed_changes_never_report_success_or_retry(self):
        for result in ("", "<doc/>", self.denied):
            with self.subTest(result=result):
                self.confirmation = result
                with self.assertRaises(panel.Problem) as error:
                    self.request("editSite", active=False)
                self.assertNotIn("internal detail", str(error.exception))
                self.assertEqual(isinstance(error.exception, panel.UnconfirmedChange), result != self.denied)
                self.assertEqual(len(self.changes), 1)
                self.changes.clear()

    def test_attach_requires_matching_domain_owner_dates_name_and_fingerprint(self):
        self.rejected("attach", certificateID="b" * 64)
        self.rejected("attach", certificate="another")
        for changes in (dict(domains=["*.shop.test"]), dict(starts=time.time() + 10), dict(expires=time.time() - 10)):
            with patch.dict(self.cert, changes):
                self.rejected("attach")
        with patch.dict(self.replies, sslcert=self.replies["sslcert"].replace("team", "other")):
            self.rejected("attach")
        self.binding("ssl_not_used", owner="other")
        self.rejected("attach")
        self.binding("ssl_not_used")
        self.request("attach")
        self.assertEqual(self.changes, [("site.edit", dict(
            elid="shop.test", site_name="shop.test", site_ssl_cert="shop_le", sok="ok",
        ))])

    def test_renew_and_detach_existing_certificate(self):
        self.config.write_text(f"server {{ server_name shop.test; ssl_certificate {self.certificate}; }}")
        self.binding("shop_le", hsts="on")
        result = self.request("certificates")
        self.assertEqual(result["sites"][0]["certificate"], "shop_le")
        cert, = result["certificates"]
        self.assertTrue(cert["selectable"] and cert["renewable"])
        self.rejected("detach", previous="shop_le")
        self.binding("shop_le")
        self.rejected("detach", previous="another")
        self.rejected("renew", previous="shop_le", certificateID="b" * 64)
        with patch.dict(self.replies, sslcert=self.replies["sslcert"].replace("Let's Encrypt", "manual")):
            self.rejected("renew", previous="shop_le")
        self.request("renew", previous="shop_le")
        self.request("detach", previous="shop_le")
        self.assertEqual(self.changes, [
            ("letsencrypt.check.update", dict(force_update="yes", cert_name="shop_le", user_name="team")),
            ("site.edit", dict(elid="shop.test", site_name="shop.test", site_ssl_cert="ssl_not_used",
                               site_redirect_http="off", sok="ok")),
        ])
        self.assertTrue(self.certificate.exists())

    def test_tls_binding_from_panel_when_nginx_has_no_certificate_path(self):
        self.config.write_text("server { server_name shop.test; listen 443 ssl; root /srv/shop; }")
        self.binding("shop_le")
        result = self.request("certificates")
        self.assertEqual(result["sites"][0]["certificate"], "shop_le")
        self.assertEqual(self.changes, [])
        self.request("renew", previous="shop_le")
        self.assertEqual(self.changes, [
            ("letsencrypt.check.update", dict(force_update="yes", cert_name="shop_le", user_name="team")),
        ])

    def test_stale_or_incomplete_panel_form_blocks_attachment(self):
        for form in (self.denied, "<doc><site_name>shop.test</site_name><site_owner>team</site_owner></doc>",
                     self.replies["site.edit"].replace("shop.test", "other.test"),
                     self.replies["site.edit"].replace("ssl_not_used", "old")):
            with self.subTest(form=form), patch.dict(self.replies, {"site.edit": form}):
                self.rejected("attach")

    def test_conflicting_webdomain_and_edit_form_block_changes(self):
        self.replies["webdomain"] = self.replies["webdomain"].replace(
            "</elem>", "<ssl_cert>configured</ssl_cert></elem>")
        self.binding("different")
        for previous in ("configured", "different"):
            self.rejected("attach", previous=previous)
            self.rejected("detach", previous=previous)

    def test_issue_requires_consent_and_no_existing_certificate(self):
        mail = "admin@shop.test"
        self.rejected("issue", terms=True, email=mail)
        with patch.dict(self.replies, sslcert="<doc/>"):
            self.rejected("issue", terms=True, email=mail)
        self.certificate.unlink()
        self.replies["sslcert"] = "<doc/>"
        self.rejected("issue", terms=False, email=mail)
        self.rejected("issue", terms=True, email="invalid")
        self.request("issue", terms=True, email=mail)
        (function, params), = self.changes
        self.assertEqual(function, "letsencrypt.generate")
        self.assertEqual((params["domain"], params["username"], params["email"]), ("shop.test", "team", mail))
        self.assertEqual((params["enable_cert"], params["skip_check_a_record"], params["sok"]), ("on", "off", "ok"))

    def test_issue_blocks_duplicate_panel_name_even_when_local_file_is_absent(self):
        self.certificate.unlink()
        self.replies["sslcert"] = self.replies["sslcert"].replace("shop_le", "shop.test_le")
        self.rejected("issue", terms=True, email="admin@shop.test")

    def test_issue_blocks_incomplete_inventory(self):
        with patch.object(panel, "certificate_info", side_effect=panel.Problem("invalid certificate")):
            self.rejected("issue", terms=True, email="admin@shop.test")

    def test_ssl_inventory_error_preserves_certificates_but_blocks_attach(self):
        self.replies["sslcert"] = self.denied
        result = self.request("certificates")
        self.assertTrue(result["readOnly"])
        self.assertFalse(result["certificates"][0]["selectable"])
        self.rejected("attach")
