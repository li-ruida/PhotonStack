"""Migrate only explicitly referenced local products, leaving project.json untouched."""
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_worker import Worker, digest, light
import layers_jobs
from project import Project
from worker import quoted

CLI = Path(sys.argv.pop(1)).resolve()


class LegacyProjects(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.old = self.root / "旧工程"
        self.old.mkdir()
        self.manifest = self.old / "project.json"
        self.package = self.root / "新版.photonstack"
        self.inputs = [self.old / f"亮场 {i}.fit" for i in range(6)]
        for i, item in enumerate(self.inputs):
            light(item, i)
        self.before = list(map(digest, self.inputs))
        self.project = Project(self.inputs)

    def tearDown(self):
        self.assertEqual(self.before, list(map(digest, self.inputs)))
        if hasattr(self, "manifest_digest"):
            self.assertEqual(self.manifest_digest, digest(self.manifest))

    def reopen(self):
        self.manifest.write_text(json.dumps(self.project.data, ensure_ascii=False), encoding="utf-8")
        self.manifest_digest = digest(self.manifest)
        return Project.open(self.old)

    def test_save_as_preserves_replay_after_original_products_are_gone(self):
        values = dict(self.worker.defaults, **{"registration.mode": "none", "selection.measure-stars": "off",
                      "selection.apply": "off", "selection.sample-side": "32", "develop.enabled": "on",
                      "develop.stellar-balance": "off"})
        run = self.old / "run"
        report = self.worker.run("stack", values, self.inputs, run, "cpu", lambda _: None)
        self.project.add_run(report, run)
        self.project.data["deepSkySettings"] = dict(version=1, values=values, overrides={}, lastReport=report)
        layers = layers_jobs.split(self.worker, self.old / "split", report["master"], report["master"])
        self.project.add_result([layers.path, *layers.companions], layers.label)
        master = digest(report["master"])
        expected = {key: digest(p.path) for key, p in self.project.products.items()}
        reopened = self.reopen()
        self.assertEqual(reopened.legacy_warnings, [])
        self.assertEqual(reopened.products.keys(), expected.keys())
        reopened.save(self.package, values)
        shutil.rmtree(run)
        shutil.rmtree(layers.path.parent)
        restored = Project.open(self.package)
        self.assertEqual(restored.legacy_warnings, [])
        self.assertEqual({k: digest(p.checked()) for k, p in restored.products.items()}, expected)
        folder = restored.products[layers.path.as_posix()].path.parent
        self.assertEqual(digest(layers_jobs.render(self.worker, self.root / "neutral", folder, {}).path), master)

    def test_only_named_outputs_and_no_exposures_or_extra_files(self):
        public = self.old / "public.fit"
        extra = self.old / "private.fit"
        foreign = self.root / "elsewhere.fit"
        dark = self.old / "dark.fit"
        for i, path in enumerate((public, extra, foreign, dark)):
            light(path, i + 10)
        self.project.data["workspaceState"] = dict(previewURL=public.as_uri())
        self.project.data["deepSkySettings"] = dict(version=1, values={"calibration.darks": quoted(str(dark))},
                                                     overrides={})
        self.project.add_result([self.inputs[0], dark, foreign], "来源")
        outputs = self.project.data["artifacts"][0]["outputURLs"]
        fake = self.old / "private.tiff"
        fake.write_bytes(b"Private data with an image extension")
        outputs.extend([fake.as_uri(), (self.old / "missing.fits").as_uri(), "file:///Z:/External/frame.fit"])
        with patch.object(Path, "open", autospec=True, side_effect=Path.open) as opened:
            legacy = self.reopen()
        attempted = {call.args[0] for call in opened.call_args_list}
        self.assertTrue({foreign, dark, extra, self.inputs[0]}.isdisjoint(attempted))
        self.assertEqual(set(legacy.products), {public.as_posix()})
        self.assertEqual(len(legacy.legacy_warnings), 4)
        legacy.save(self.package, legacy.settings(self.worker.defaults))
        self.assertEqual(set(Project.open(self.package).products), {public.as_posix()})

    def test_hard_link_to_light_is_never_collected(self):
        linked = self.old / "result.fits"
        try:
            os.link(self.inputs[0], linked)
        except OSError as error:
            self.skipTest(str(error))
        self.project.add_result([linked], "复制")
        project = self.reopen()
        self.assertFalse(project.products)
        self.assertTrue(project.legacy_warnings)

    def test_linked_directory_rejected_both_on_open_and_before_save(self):
        folder = self.old / "products"
        folder.mkdir()
        item = folder / "combined.fits"
        light(item, 14)
        self.project.add_result([item], "重组")
        loaded = self.reopen()
        self.assertEqual(len(loaded.products), 1)
        moved = self.root / "external"
        folder.rename(moved)
        try:
            folder.symlink_to(moved, target_is_directory=True)
        except OSError as error:
            self.skipTest(str(error))
        blocked = self.reopen()
        self.assertFalse(blocked.products)
        self.assertTrue(blocked.legacy_warnings)
        with self.assertRaises(ValueError):
            loaded.save(self.package, self.worker.defaults)
        self.assertFalse((self.package / "project.sqlite").exists())

    def test_recorded_hash_is_not_replaced_by_changed_image(self):
        master = self.old / "stack-linear.fits"
        light(master, 18)
        self.project.data["deepSkySettings"] = dict(version=1, values={}, overrides={},
            lastReport=dict(master=str(master), masterSHA256=digest(master).hex()))
        self.project.add_result([master], "已有主片")
        light(master, 19)
        loaded = self.reopen()
        self.assertFalse(loaded.products)
        self.assertTrue(loaded.legacy_warnings)

    @unittest.skipUnless(sys.platform == "darwin", "macOS system path aliases")
    def test_duplicate_system_alias_cannot_replace_a_product_or_bypass_its_digest(self):
        if not self.old.is_relative_to("/private/var") and not self.old.is_relative_to("/private/tmp"):
            self.skipTest("Temporary directory has no system alias")
        master = self.old / "stack-linear.fits"
        light(master, 44)
        self.project.add_result([master], "主片")
        alias = str(master).removeprefix("/private")
        self.project.data["deepSkySettings"] = dict(version=1, values={}, overrides={},
            lastReport=dict(master=alias, masterSHA256=digest(master).hex()))
        project = self.reopen()
        self.assertEqual(len(project.products), 1)
        project.save(self.package, self.worker.defaults)
        self.assertEqual(len(Project.open(self.package).products), 1)
        light(master, 45)
        self.assertFalse(self.reopen().products)


if __name__ == "__main__":
    unittest.main()
