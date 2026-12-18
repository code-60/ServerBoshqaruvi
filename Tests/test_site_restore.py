"""Synthetic site archives only. No SSH, chown to another user or system directories."""
import io
import json
import os
from pathlib import Path
import tarfile
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from ServerBoshqaruvi import Hosting as panel


can_extract = unittest.skipUnless(hasattr(tarfile, "data_filter"), "tarfile.data_filter is required")


class SiteRestoreTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.source = root / "public"
        self.store = root / "backups"
        self.store.mkdir(mode=0o700)
        self.enterContext(patch.object(panel, "BACKUPS", self.store))
        if os.geteuid() != 0:
            self.enterContext(patch.object(panel, "backup_store"))  # Production storage requires root.
        self.enterContext(patch.object(panel, "site_source", return_value=str(self.source)))
        self.enterContext(patch.object(panel, "sites_read_only", return_value=False))
        folder = self.source / "данные"
        folder.mkdir(parents=True)
        file = folder / "example.bin"
        file.write_bytes(b"\x00example\xff")
        for item, mode in [(self.source, 0o750), (folder, 0o751), (file, 0o640)]:
            item.chmod(mode)
            os.utime(item, ns=(100, 1780000000987654321))
        self.backup()
        self.key = self.inventory()["name"]
        self.archive = self.store / self.key / "site.tar.gz"

    def backup(self):
        return panel.handle(dict(action="backup", kind="site", name="example.test"))

    def inventory(self):
        item, = panel.handle(dict(action="backups"))["backups"]
        return item

    def invoke(self, action):
        return panel.handle(dict(action=action, name=self.key))

    def rehash(self, legacy=False):
        manifest = self.archive.parent / "manifest.json"
        record = json.loads(manifest.read_text())
        record["digest"] = panel.digest(self.archive)
        if legacy:
            del record["siteVersion"]
        manifest.write_text(json.dumps(record))

    def rewrite(self, **changes):
        with tarfile.open(self.archive) as original:
            members = original.getmembers()
        with tarfile.open(self.archive, "w:gz") as updated:
            for item in members:
                if item.isfile():
                    item.pax_headers.pop("path", None)
                    for key, value in changes.items():
                        setattr(item, key, value)
                    updated.addfile(item, io.BytesIO(b"\x00example\xff") if item.isfile() else None)
                else:
                    updated.addfile(item)
        self.rehash()  # Exercise member validation independently of the outer checksum.

    def rejected(self, reason):
        for action in ("verify", "restore"):
            with self.assertRaisesRegex(panel.Problem, reason):
                self.invoke(action)
        self.assertEqual(list(self.store.glob("restore-*")), [])

    @can_extract
    def test_metadata_contents_and_local_account_mapping(self):
        self.assertTrue(self.inventory()["metadata"])
        self.rewrite(uid=1234567, gid=2345678)  # Numeric archive IDs cannot override account names.
        self.assertIn("SHA-256", self.invoke("verify")["message"])
        self.assertEqual(list(self.store.iterdir()), [self.archive.parent])
        dest = Path(self.invoke("restore")["folder"])
        self.assertEqual(dest.parent, self.store)
        self.assertNotEqual(dest, self.source)

        def snapshot(root):
            result = {}
            for path in [root, *root.rglob("*")]:
                st = path.stat()
                result[path.relative_to(root)] = (st.st_uid, st.st_gid, st.st_mode, st.st_mtime_ns,
                                                  path.read_bytes() if path.is_file() else None)
            return result

        self.assertEqual(snapshot(dest), snapshot(self.source))

    def test_unknown_user_or_group(self):
        original = self.archive.read_bytes()
        for field in ("uname", "gname"):
            with self.subTest(field=field):
                self.archive.write_bytes(original)
                self.rewrite(**{field: "sb-nonexistent-account-76bc95"})
                self.rejected("владелец или группа")

    def test_truncated_archive(self):
        self.archive.write_bytes(self.archive.read_bytes()[:-8])
        self.rejected("Контрольная сумма")

    def test_wrong_member_digest(self):
        with tarfile.open(self.archive) as archive:
            info = dict(archive.getmembers()[-1].pax_headers)
        self.rewrite(pax_headers={**info, "SB.sha256": "0" * 64})
        self.rejected("Контрольная сумма файла")

    def test_missing_time(self):
        self.rewrite(pax_headers={})
        self.rejected("время изменения")

    def test_dangerous_mode(self):
        self.rewrite(mode=0o4755)
        self.rejected("права")

    def test_path_outside_directory(self):
        self.rewrite(name="../outside")
        self.rejected("пределы каталога")
        self.assertFalse((self.store / "outside").exists())

    def test_missing_version_cannot_disable_metadata_checks(self):
        self.rehash(legacy=True)
        self.rejected("Версия копии")

    def test_no_unfiltered_fallback(self):
        with patch.object(tarfile, "data_filter", None, create=True), self.assertRaisesRegex(panel.Problem, "обновите Python"):
            self.invoke("restore")
        self.assertEqual(list(self.store.iterdir()), [self.archive.parent])

    def test_link_in_archive(self):
        self.rewrite(type=tarfile.SYMTYPE, linkname="../outside", size=0)
        self.rejected("структура")

    def test_link_in_source_aborts_before_publication(self):
        (self.source / "alias").symlink_to(self.source / "данные")
        with self.assertRaises(panel.Problem):
            self.backup()
        self.assertEqual(list(self.store.iterdir()), [self.archive.parent])

    @can_extract
    def test_failed_attribute_application_cleans_destination(self):
        with patch.object(panel.os, "chown", side_effect=PermissionError), self.assertRaises(panel.Problem):
            self.invoke("restore")
        self.assertEqual(list(self.store.iterdir()), [self.archive.parent])

    def test_legacy_copy_discloses_limit_and_requires_data_filter(self):
        with tarfile.open(self.archive, "w:gz") as archive:
            archive.add(self.source, arcname=".")
        self.rehash(legacy=True)
        self.assertFalse(self.inventory()["metadata"])
        self.assertIn("Старая копия", self.invoke("verify")["message"])
        if not hasattr(tarfile, "data_filter"):
            with self.assertRaisesRegex(panel.Problem, "обновите Python"):
                self.invoke("restore")
            return
        result = self.invoke("restore")
        self.assertIn("Старая копия", result["message"])
        self.assertEqual((Path(result["folder"]) / "данные/example.bin").read_bytes(), b"\x00example\xff")
