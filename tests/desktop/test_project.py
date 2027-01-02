"""Native project compatibility, corruption handling and immutable revisions."""
from pathlib import Path
import hashlib
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from test_worker import Worker, digest, light
import journal
from project import Project, paths_in_list
from project_files import asset_identity, content_digest, hash_file, native, reference, stamp
from worker import quoted

CLI = Path(sys.argv.pop(1)).resolve()


class Projects(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.package = self.root / "深空.photonstack"
        self.sources = [self.root / f"亮场 {i}.fit" for i in range(6)]
        for i, file in enumerate(self.sources):
            light(file, i)
        self.originals = list(map(digest, self.sources))
        self.project = Project(self.sources)
        self.settings = {**self.worker.defaults, "selection.overrides": "keep,reject,auto,auto,auto,auto",
                         "develop.saturation": "0.8123456789012345"}

    def tearDown(self):
        self.assertEqual(self.originals, list(map(digest, self.sources)))

    def test_revisions_and_conflicts(self):
        project = self.project
        project.data["custom"] = {"future": ["x", 1.125, 12345678901234567890]}
        project.save(self.package, self.settings)
        conflict = Project.open(self.package)
        self.assertEqual(self.settings, conflict.settings(self.worker.defaults))
        other = dict(self.settings)
        other["registration.reference"] = "3"
        project.save(self.package, other)
        with self.assertRaises(ValueError):
            conflict.save(self.package, self.settings)
        old = Project.open(self.package, 1)
        self.assertEqual(old.data["custom"], project.data["custom"])
        self.assertEqual(old.settings(self.worker.defaults), self.settings)
        old.save(self.package, self.settings)
        self.assertEqual(Project.open(self.package, 2).settings(self.worker.defaults), other)
        self.assertEqual([r[0] for r in journal.history(self.package)], [3, 2, 1])
        with self.assertRaises(ValueError):
            Project.open(self.package, 4)
        with self.assertRaises(FileExistsError):
            Project(self.sources).save(self.package, self.settings)

    def test_archive_move_and_corruption(self):
        a, b = self.root / "星点图.fits", self.root / "layers.txt"
        light(a, 13)
        b.write_bytes(b"recipe")
        expected = digest(a)
        self.project.add_result([a, b], "Stars")
        self.project.save(self.package, self.settings)
        a.unlink()
        b.unlink()
        moved = self.root / "新位置.photonstack"
        self.package.rename(moved)
        loaded = Project.open(moved)
        archived = loaded.products[a.as_posix()].checked()
        self.assertEqual(archived.parent, loaded.products[b.as_posix()].path.parent)
        self.assertEqual(digest(archived), expected)
        with patch("project_files.hash_file", wraps=hash_file) as reads:
            loaded.save(moved, self.settings)
            expected_reads = sum(os.name == "nt" or sys.platform.startswith("linux")
                                 or p.path.stat().st_ctime_ns % 1_000_000 == 0 for p in loaded.products.values())
            self.assertEqual(reads.call_count, expected_reads)
        self.assertEqual(len(list((moved / "Products").iterdir())), 1)
        duplicate = self.root / "副本.photonstack"
        loaded.save(duplicate, self.settings)
        archived.write_bytes(b"damaged")
        with self.assertRaises(ValueError):
            Project.open(moved)
        self.assertEqual(digest(Project.open(duplicate).products[a.as_posix()].path), expected)

    def test_archive_reuse_with_indistinguishable_metadata(self):
        source = self.root / "同刻度.fits"
        light(source, 17)
        self.project.add_result([source], "Stars")
        self.project.save(self.package, self.settings)
        archived = self.project.products[source.as_posix()].path
        original = archived.read_bytes()
        info = archived.stat()
        for always_hash, offset in ((False, 0), (True, 1)):
            with self.subTest(always_hash=always_hash):
                # Hold the inode and all timestamps fixed across a same-size rewrite.
                frozen = SimpleNamespace(st_ino=info.st_ino, st_dev=info.st_dev, st_size=info.st_size,
                                         st_ctime_ns=1_798_889_701_632_000_000 + offset, st_mtime_ns=info.st_mtime_ns)
                with patch("project_files.HASH_SOURCE_VERSIONS", always_hash), \
                        patch("project_files.check_leaf", return_value=frozen):
                    loaded = Project.open(self.package)
                    with patch("project_files.hash_file", wraps=hash_file) as reads:
                        loaded.save(self.package, self.settings)
                        self.assertEqual(reads.call_count, 1)
                    before = journal.history(self.package)
                    light(archived, 18)
                    self.assertEqual(archived.stat().st_size, info.st_size)
                    with self.assertRaisesRegex(ValueError, "归档"):
                        loaded.save(self.package, self.settings)
                    self.assertEqual(journal.history(self.package), before)
                    archived.write_bytes(original)
        self.assertEqual(Project.open(self.package).snapshot.revision, 3)

    def test_overrides_follow_paths_and_do_not_reappear_after_clearing(self):
        self.project.save(self.package, self.settings)
        project = Project.open(self.package)
        saved = project.data["deepSkySettings"]
        self.assertNotIn("selection.overrides", saved["values"])
        saved["values"]["selection.overrides"] = self.settings["selection.overrides"]
        project.data["assets"].reverse()
        self.assertEqual(project.settings(self.worker.defaults)["selection.overrides"],
                         "auto,auto,auto,auto,reject,keep")
        saved["overrides"].clear()
        self.assertEqual(project.settings(self.worker.defaults)["selection.overrides"], "")

    def test_unmarked_settings_skip_identity_walk_but_save_still_validates_assets(self):
        defaults = self.worker.defaults
        with patch("project.asset_identity", wraps=asset_identity) as resolve:
            self.assertEqual(self.project.settings(defaults), defaults)
            resolve.assert_not_called()
            self.project.save(self.package, defaults)
            self.assertEqual(resolve.call_count, len(self.sources))
        self.assertEqual(Project.open(self.package).settings(defaults), defaults)
        self.project.data["assets"][1]["originalURL"] = self.sources[0].as_uri()
        with self.assertRaisesRegex(ValueError, "重复"):
            self.project.save(self.package, defaults)

    def test_digest_must_match_the_observed_generation(self):
        path = self.root / "已替换.fits"
        light(path, 1)
        version = stamp(path.stat())
        self.assertEqual(content_digest(path, version), digest(path).hex())
        path.write_bytes(b"replacement")
        with self.assertRaisesRegex(ValueError, "发生变化"):
            content_digest(path, version)

    def test_tampered_database_rejected(self):
        self.project.save(self.package, self.settings)
        db = sqlite3.connect(self.package / journal.DATABASE)
        try:
            db.execute("UPDATE revisions SET document=zeroblob(30)")
            db.commit()
            with self.assertRaises(ValueError):
                Project.open(self.package)
            with self.assertRaises(ValueError):
                self.project.save(self.package, self.settings)
            self.assertEqual(db.execute("SELECT count(*) FROM revisions").fetchone(), (1,))
        finally:
            db.close()

    def test_relink_and_legacy_defaults(self):
        data = self.project.data
        data["assets"][0].update(originalURL="file:///C:/Camera/M%2031.fit",
                                 recoverySHA256=self.originals[0].hex())
        data["deepSkySettings"] = dict(version=1, values={}, overrides={"C:\\Camera\\M 31.fit": "reject"})
        legacy = self.root / "project.json"
        legacy.write_text(json.dumps(data), encoding="utf-8")
        before = digest(legacy)
        project = Project.open(self.root)
        with self.assertRaises(ValueError):
            project.relink(0, legacy)
        same = data["assets"][0]["id"]
        project.relink(0, self.sources[0])
        self.assertEqual(project.lights[0]["id"], same)
        values = project.settings(self.worker.defaults)
        self.assertEqual(values["stack.method"], "sigma")
        self.assertEqual(values["stack.median-mad"], "on")
        self.assertEqual(values["develop.color-transfer"], "legacy-code")
        self.assertTrue(values["selection.overrides"].startswith("reject,"))
        project.save(self.package, values)
        self.assertEqual(digest(legacy), before)

    def test_invalid_paths_and_links(self):
        for source in ("file:relative", "C:foo", "../x", "/a/../b", "/a/./b", "C:/a/./b",
                       "file://server/share/../x", "/a/%00/../b"):
            with self.assertRaises(ValueError):
                reference(source)
        self.assertEqual(reference("file://Host/Share/abc%20xyz.fit").as_posix(), "//host/Share/abc xyz.fit")
        self.assertEqual(reference("c:/Ab/C.fit").as_posix(), "C:/Ab/C.fit")
        with self.assertRaises(ValueError):
            native("/Volumes/a.fit" if os.name == "nt" else "C:/a.fit")
        self.project.save(self.package, self.settings)
        alias = self.root / "alias"
        alias.mkdir()
        try:
            (alias / journal.DATABASE).symlink_to(self.package / journal.DATABASE)
        except OSError:
            return  # Windows can require Developer Mode.
        with self.assertRaises(ValueError):
            Project.open(alias)

    def test_assets_and_failure_rollback(self):
        dark = self.root / "暗 场.fit"
        light(dark, 77)
        self.settings["calibration.darks"] = quoted(str(dark))
        self.project.save(self.package, self.settings)
        self.assertEqual(list(paths_in_list(self.settings["calibration.darks"])), [str(dark)])
        self.assertEqual(Project.open(self.package).data["assets"][-1]["role"], "dark")
        record = ("asset", self.project.lights[0]["id"], "x")
        with self.assertRaises(sqlite3.IntegrityError):
            journal.append(self.package, self.project.snapshot.latest, self.project.data, {}, [record, record])
        self.assertEqual(len(journal.history(self.package)), 1)
        self.project.data["assets"].append(self.project.data["assets"][0])
        with self.assertRaises(ValueError):
            self.project.save(self.package, self.settings)

    def test_invalid_archive_path(self):
        self.project.save(self.package, self.settings)
        stored = {"C:/x.fit": dict(folder="../", digest=hashlib.sha256(b"").hexdigest(), generation="")}
        journal.append(self.package, self.project.snapshot.latest, self.project.data, stored, [])
        with self.assertRaises(ValueError):
            Project.open(self.package)

    def test_aliases_keep_original_url_and_share_the_native_identity(self):
        alias = self.root / "别名"
        try:
            alias.symlink_to(self.root, target_is_directory=True)
        except OSError:
            self.skipTest("directory symlinks unavailable")
        first = self.project.lights[0]
        first["originalURL"] = (alias / self.sources[0].name).as_uri()
        dark = self.root / "dark.fit"
        light(dark, 111)
        self.settings["calibration.darks"] = quoted(str(alias / dark.name))
        self.project.save(self.package, self.settings)
        project = Project.open(self.package)
        self.assertEqual(project.lights[0]["originalURL"], first["originalURL"])
        self.assertEqual(project.settings(self.worker.defaults), self.settings)
        self.assertIn(self.sources[0].as_posix(), project.data["deepSkySettings"]["overrides"])
        project.save(self.package, self.settings)
        self.assertEqual(len(project.data["assets"]), len(self.sources) + 1)

    def test_foreign_master_is_preserved_as_an_explicit_reference(self):
        path = "/Volumes/Cal/D.fit" if os.name == "nt" else r"D:\Library\D.fit"
        self.settings["calibration.darks"] = quoted(path)
        self.project.save(self.package, self.settings)
        loaded = Project.open(self.package)
        self.assertEqual(len(loaded.data["assets"]), len(self.sources))
        self.assertEqual(loaded.settings(self.worker.defaults), self.settings)

    def test_directory_relink_requires_matching_bytes_and_retains_order(self):
        data = self.project.data
        frames = []
        for i, item in enumerate(data["assets"]):
            old = f"C:/camera/frame-{i}.fit"
            item["originalURL"] = "file:///" + old
            frames.append({"input": old, "sha256": self.originals[i].hex()})
        data["deepSkySettings"] = dict(version=1, values={}, overrides={"C:/camera/frame-1.fit": "keep"},
                                       lastReport={"frames": frames})
        recipe = 'PHOTONSTACK_DEEP_SKY_RECIPE 1\ninput "C:/camera/frame-1.fit"\n'
        data["editGraph"]["operations"] = [dict(id=journal.new_id(), kind="stack", parameters={"recipe": recipe})]
        ids = [a["id"] for a in self.project.lights]
        for i in range(5):
            (self.root / f"frame-{i}.fit").write_bytes(self.sources[i].read_bytes())
        mismatch = self.root / "frame-5.fit"
        mismatch.write_bytes(b"different bytes")
        self.assertEqual(self.project.relink_folder(self.root), 5)
        self.assertEqual([a["id"] for a in self.project.lights], ids)
        settings = self.project.data["deepSkySettings"]
        self.assertNotIn("lastReport", settings)
        self.assertEqual(settings["overrides"][str(self.root / "frame-1.fit")], "keep")
        rewritten = self.project.data["editGraph"]["operations"][0]["parameters"]["recipe"]
        self.assertIn(quoted(str(self.root / "frame-1.fit")), rewritten)
        with self.assertRaises(ValueError):
            self.project.relink(5, mismatch)
        mismatch.write_bytes(self.sources[5].read_bytes())
        self.assertEqual(self.project.relink_folder(self.root), 1)
        self.assertEqual(self.project.inputs[5], str(mismatch))


if __name__ == "__main__":
    unittest.main()
