"""MIG-02B rehearsal. Every path and observation belongs to a disposable local fixture.

The active symlink selects a complete set of test configurations and ownership
records. It models one cutover, not an operation available on a hosting server.
"""
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from ServerBoshqaruvi import Hosting as panel


class MigrationTests(unittest.TestCase):
    names = [f"shop{i}.test" for i in range(8)]
    pilot = names[0]
    offline = names[-1]
    now = ssl.cert_time_to_seconds("Jan  1 00:00:00 2030 GMT")

    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.source = self.root / "original"
        self.candidate = self.root / "candidate"
        self.active = self.root / "active"
        self.web = self.root / "www"
        self.certs = self.web / "httpd-cert/team"
        self.certs.mkdir(parents=True)
        self.enterContext(patch.multiple(
            panel, WEB=self.web, OPT=self.root / "opt", PANEL_DIR=self.root / "panel",
            CERTS=self.root / "live", BACKUPS=self.root / "backups",
        ))
        panel.PANEL_DIR.mkdir()
        self.enterContext(patch.object(panel.shutil, "which", side_effect=lambda name: name == "openssl"))
        self.enterContext(patch.object(panel, "run", side_effect=self.openssl))
        self.dns = set()
        self.sni = {}
        self.php = {}
        self.write("apache2/mods-enabled/php8.3.load", "# fixture")
        for i, name in enumerate(self.names):
            version = ("8.3", "8.3", "8.3", "8.4", "8.4", "8.5", "8.5", "8.5")[i]
            apache = "apache2" if version == "8.3" else "apache2-isp-php" + version.replace(".", "")
            root = self.web / name
            root.mkdir()
            (root / "index.php").write_text(f'<?php echo "{name}", PHP_VERSION;')
            cert = self.certs / f"{name}.crtca"
            cert.write_text(f"{name} www.{name}\nserial-{i}")
            if i in (5, 6):
                (self.certs / f"extra-{name}.crt").write_text(f"{name} www.{name}\nextra-{i}")
            self.write(f"nginx/vhosts/team/{name}.conf", f"""
                server {{
                    listen 443 ssl;
                    server_name {name} www.{name};
                    root {root};
                    ssl_certificate {cert};
                    location / {{ proxy_pass http://127.0.0.1:8080; }}
                }}
            """)
            self.write(f"{apache}/vhosts/team/{name}.conf", f"""
                <VirtualHost 127.0.0.1:8080>
                    ServerName {name}
                    ServerAlias www.{name}
                    DocumentRoot {root}
                    SetHandler application/x-httpd-php
                </VirtualHost>
            """)
            self.php[name] = version
            for host in (name, f"www.{name}"):
                self.sni[host] = panel.digest(cert)
                if name != self.offline:
                    self.dns.add(host)
        self.owners = dict(sites={n: ["external"] for n in self.names},
                           renewals={panel.digest(p): ["external"] for p in self.certs.iterdir()})
        (self.source / "owners.json").write_text(json.dumps(self.owners))
        self.switch(self.source)

    def write(self, relative, text):
        path = self.source / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def openssl(self, args, **kwargs):
        # Preserve the application's date, SAN, fingerprint and path parsing.
        # Only openssl's text output is simulated. No private keys or commands.
        self.assertEqual(args[:3], ["openssl", "x509", "-in"])
        path = Path(args[3])
        self.assertEqual(path.parent, self.certs)
        end = "notAfter=Jan  1 00:00:00 2031 GMT\n"
        text = end
        if "-fingerprint" in args:
            digest = bytes.fromhex(panel.digest(path)).hex(":")
            names = ", ".join("DNS:" + n for n in path.read_text().splitlines()[0].split())
            text += (f"notBefore=Jan  1 00:00:00 2029 GMT\nsha256 Fingerprint={digest}\n"
                     f"X509v3 Subject Alternative Name:\n    {names}\n")
        return subprocess.CompletedProcess(args, 0, text, "")

    def inventory(self, tree):
        with patch.multiple(panel, ETC=tree, ENABLED=tree / "nginx/sites-enabled"):
            sites = panel.handle({"action": "sites"})
            tls = panel.handle({"action": "certificates"})
            self.assertTrue(sites["readOnly"] and tls["readOnly"])
            self.assertTrue(all(not site["managed"] for site in sites["sites"]))
            panel.require(not sites["skipped"] and not tls["skipped"], "incomplete inventory")
            return sites["sites"], tls["certificates"]

    def ready(self, tree, owner="external", name=pilot):
        sites, certs = self.inventory(tree)
        matches = [site for site in sites if site["name"] == name]
        panel.require(name != self.offline and len(matches) == 1, "excluded or ambiguous site")
        site = matches[0]
        hosts = {name, "www." + name}
        panel.require(site["aliases"] == ["www." + name] and hosts <= self.dns, "aliases or DNS")
        root = self.web / name
        panel.require(site["path"] == str(root) and root.is_dir() and root.resolve() == root, "document root")
        for other in sites:
            if other is site:
                continue
            for alias in [other["name"], *other["aliases"]]:
                panel.require(alias not in hosts and not (
                    alias.startswith("*.") and any(h.endswith(alias[1:]) for h in hosts)), "name conflict")
            panel.require(site["path"] != other["path"], "shared root")
        panel.require(site["engine"] == "Nginx + Apache" and site["mode"]
                      and site["mode"] == self.php.get(name), "backend or PHP")
        candidates = [c for c in certs if hosts.intersection(c["domains"]) or name in c["linkedSites"]]
        panel.require(site["tls"] and len(candidates) == 1, "ambiguous certificate")
        cert = candidates[0]
        panel.require(cert["linkedSites"] == [name] and hosts <= set(cert["domains"])
                      and cert["starts"] <= self.now < cert["expires"]
                      and all(self.sni.get(host) == cert["id"] for host in hosts), "TLS binding or validity")
        owners = json.loads((tree / "owners.json").read_text())
        panel.require(owners["sites"].get(name) == [owner]
                      and owners["renewals"].get(cert["id"]) == [owner], "unknown or competing owner")
        return cert["id"]

    def snapshot(self, tree):
        # Mutable site data is not part of a configuration rollback.
        files = {p.relative_to(tree): panel.digest(p) for p in tree.rglob("*") if p.is_file()}
        files.update({p.relative_to(self.web): panel.digest(p) for p in self.certs.iterdir()})
        return files

    def switch(self, tree):
        pointer = self.root / "next"
        pointer.symlink_to(tree, target_is_directory=True)
        os.replace(pointer, self.active)

    def prepare(self):
        self.before = self.snapshot(self.active)
        fingerprint = self.ready(self.active)
        shutil.copytree(self.active, self.candidate)
        owners = json.loads((self.candidate / "owners.json").read_text())
        owners["sites"][self.pilot] = ["app"]
        owners["renewals"][fingerprint] = ["app"]
        (self.candidate / "owners.json").write_text(json.dumps(owners))
        for engine in ("nginx", "apache2"):
            path = self.candidate / engine / f"vhosts/team/{self.pilot}.conf"
            path.write_bytes(b"# test owner: app\n" + path.read_bytes())
        self.assertEqual(self.ready(self.candidate, "app"), fingerprint)
        self.prepared = self.snapshot(self.candidate)

    def rehearse(self, probe):
        panel.require(self.active.resolve() == self.source and self.snapshot(self.active) == self.before
                      and self.snapshot(self.candidate) == self.prepared, "stale snapshot")
        self.ready(self.active)
        self.switch(self.candidate)
        try:
            self.ready(self.active, "app")
            probe()
        except Exception:
            panel.require(self.active.resolve() == self.candidate and self.snapshot(self.active) == self.prepared
                          and self.snapshot(self.source) == self.before, "rollback conflict")
            self.switch(self.source)
            self.ready(self.active)
            self.assertEqual(self.snapshot(self.active), self.before)
            raise

    def test_only_pilot_and_its_renewal_change_owners(self):
        sites, certs = self.inventory(self.active)
        self.assertEqual([s["name"] for s in sites], self.names)
        self.assertEqual([s["mode"] for s in sites], list(self.php.values()))
        self.assertEqual(len(certs), 10)
        self.assertEqual(sum(not cert["linkedSites"] for cert in certs), 2)
        self.assertEqual(len(self.dns), 14)
        self.prepare()
        self.rehearse(lambda: None)
        self.assertEqual(self.active.resolve(), self.candidate)
        self.assertEqual(self.inventory(self.active), (sites, certs))
        after = self.snapshot(self.active)
        self.assertEqual(after.keys(), self.before.keys())
        self.assertEqual({str(p) for p in after if after[p] != self.before[p]}, {
            "owners.json", "nginx/vhosts/team/shop0.test.conf", "apache2/vhosts/team/shop0.test.conf"})
        owners = json.loads((self.active / "owners.json").read_text())
        self.owners["sites"][self.pilot] = ["app"]
        self.owners["renewals"][self.sni[self.pilot]] = ["app"]
        self.assertEqual(owners, self.owners)
        self.assertEqual(self.snapshot(self.source), self.before)

    def test_rehearsal_never_enables_product_writes(self):
        self.prepare()
        self.rehearse(lambda: None)
        with patch.multiple(panel, ETC=self.active, ENABLED=self.active / "nginx/sites-enabled"):
            for action in ("createSite", "editSite", "attach", "detach", "renew", "issue", "backup"):
                with self.subTest(action=action), self.assertRaises(panel.Problem):
                    panel.handle(dict(action=action, name=self.pilot, kind="site"))
        self.assertEqual(self.snapshot(self.active), self.prepared)
        self.assertFalse(panel.BACKUPS.exists())

    def test_failed_probe_restores_files_and_renewal_without_reverting_site_data(self):
        self.prepare()
        page = self.web / self.pilot / "index.php"

        def fail():
            self.assertEqual(self.active.resolve(), self.candidate)
            self.assertEqual(self.snapshot(self.active), self.prepared)
            page.write_text("concurrent edit")
            raise panel.Problem("probe failed")

        with self.assertRaisesRegex(panel.Problem, "probe failed"):
            self.rehearse(fail)
        self.assertEqual(self.active.resolve(), self.source)
        self.assertEqual(self.snapshot(self.active), self.before)
        self.assertEqual(page.read_text(), "concurrent edit")

    def test_changed_source_or_prepared_copy_stops_before_cutover(self):
        self.prepare()
        for tree in (self.source, self.candidate):
            path = tree / "nginx/vhosts/team/shop0.test.conf"
            old = path.read_bytes()
            path.write_bytes(old + b"# manual edit")
            with self.assertRaisesRegex(panel.Problem, "stale snapshot"):
                self.rehearse(self.fail)
            self.assertEqual(self.active.resolve(), self.source)
            self.assertEqual(path.read_bytes(), old + b"# manual edit")
            path.write_bytes(old)

    def test_damaged_rollback_copy_stops_without_overwriting_active_tree(self):
        self.prepare()

        def fail():
            (self.source / "owners.json").write_text("damaged")
            raise panel.Problem("probe failed")

        with self.assertRaisesRegex(panel.Problem, "rollback conflict"):
            self.rehearse(fail)
        self.assertEqual(self.active.resolve(), self.candidate)
        self.assertEqual(self.snapshot(self.active), self.prepared)

    def test_incomplete_inventory_alias_conflicts_and_duplicate_roots(self):
        for name, root, reason in (
            ("", "", "incomplete inventory"),
            ("www.shop0.test", "/other", "name conflict"),
            ("*.shop0.test", "/other", "name conflict"),
            (self.pilot, "/other", "ambiguous site"),
            ("other.test", self.web / self.pilot, "shared root"),
        ):
            with self.subTest(name=name):
                self.write("nginx/vhosts/team/conflict.conf", f"server {{ server_name {name}; root {root}; }}")
                with self.assertRaisesRegex(panel.Problem, reason):
                    self.prepare()
                self.assertFalse(self.candidate.exists())

    def test_excluded_site_duplicate_certificates_and_unknown_runtime(self):
        with self.assertRaisesRegex(panel.Problem, "excluded"):
            self.ready(self.active, name=self.offline)
        for name in self.names[5:7]:
            with self.assertRaisesRegex(panel.Problem, "ambiguous certificate"):
                self.ready(self.active, name=name)
        with patch.dict(self.php, {self.pilot: None}):
            with self.assertRaisesRegex(panel.Problem, "backend"):
                self.prepare()
        self.dns.remove("www." + self.pilot)
        with self.assertRaisesRegex(panel.Problem, "DNS"):
            self.prepare()
        self.assertFalse(self.candidate.exists())

    def test_wrong_sni_expired_certificate_unknown_or_double_renewal(self):
        with patch.dict(self.sni, {"www." + self.pilot: self.sni[self.names[1]]}):
            with self.assertRaisesRegex(panel.Problem, "TLS binding"):
                self.prepare()
        with patch.object(self, "now", ssl.cert_time_to_seconds("Jan  1 00:00:00 2031 GMT")):
            with self.assertRaisesRegex(panel.Problem, "validity"):
                self.prepare()
        for agents in ([], ["external", "app"]):
            self.owners["renewals"][self.sni[self.pilot]] = agents
            (self.source / "owners.json").write_text(json.dumps(self.owners))
            with self.assertRaisesRegex(panel.Problem, "competing owner"):
                self.prepare()
        self.assertFalse(self.candidate.exists())

    def test_shared_certificate_and_missing_alias_in_san(self):
        cert = self.certs / "shop0.test.crtca"
        neighbor = self.certs / "shop1.test.crtca"
        original = neighbor.read_bytes()
        neighbor.write_bytes(cert.read_bytes())
        with self.assertRaisesRegex(panel.Problem, "TLS binding"):
            self.prepare()
        neighbor.write_bytes(original)
        cert.write_text("shop0.test\nmissing-alias")
        for host in (self.pilot, "www." + self.pilot):
            self.sni[host] = panel.digest(cert)
        with self.assertRaisesRegex(panel.Problem, "TLS binding"):
            self.prepare()
        self.assertFalse(self.candidate.exists())
