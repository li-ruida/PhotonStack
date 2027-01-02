"""Full-resolution replay with the actual worker and an append-only project journal."""
from copy import deepcopy
from dataclasses import replace
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_worker import Worker, digest
import edit_jobs as jobs
import edit_replay as replay
from project import Project

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import write
CLI = Path(sys.argv.pop(1)).resolve()


class Replay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="PhotonStack 重放 ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.source = self.root / "线性.fit"
        samples = [((i*67+97) % 4033)/4096 for i in range(96*64*3)]
        write(self.source, samples, 96, 64, {"NAXIS": 3, "NAXIS3": 3})
        self.original = self.source.read_bytes()
        self.project = Project([self.source])
        self.graph = self.project.data["editGraph"]["operations"]
        self.package = self.root / "编辑.photonstack"
        self.destination = self.root / "重放.fits"

    def tearDown(self):
        self.assertEqual(self.source.read_bytes(), self.original)
        self.assertFalse(list(self.root.glob(".photonstack-replay-*")))

    def record(self, source, name, op, **options):
        path = self.root / name
        r = jobs.submit(self.worker, source, path, op, options, record=True)
        p = dict(singleImageOperation=op, editInput=str(source),
                 editInputSHA256=r.input_digest, editOutputSHA256=r.output_digest, **r.values)
        self.project.add_result([path], r.label, parameters=p)
        return path

    def last(self):
        history = replay.History(self.project)
        return history.plan(history.targets[-1][1])

    def test_branch_after_archive_move_and_relink(self):
        first = self.record(self.source, "裁切.fits", "crop", x="1", y="3", width="80", height="50")
        self.project.save(self.package, self.worker.defaults)
        self.project = Project.open(self.package)
        archived = self.project.products[first.as_posix()].checked()
        first.unlink()
        second = self.record(archived, "降噪.fits", "denoise", amount=".35")
        expected = digest(second)
        self.project.save(self.package, self.worker.defaults)
        second.unlink()
        self.package = self.package.rename(self.root / "移动后.photonstack")
        self.project = Project.open(self.package)
        alias = self.root / "同一原片.fit"
        alias.write_bytes(self.original)
        self.project.relink(0, alias)
        recipe = self.last()
        self.assertEqual([s.operation for s in recipe.steps], ["crop", "denoise"])
        self.assertEqual(recipe.source, alias.as_posix())
        params = replay.render(self.worker, recipe, alias, self.destination)
        self.assertEqual(digest(self.destination), expected)
        self.assertEqual(params["editOutputSHA256"], expected.hex())
        self.project.add_result([self.destination], "重放", parameters=params)
        self.project.save(self.package, self.worker.defaults)
        self.project = Project.open(self.package)
        self.assertEqual(recipe, self.last())
        self.assertEqual(len(Project.open(self.package, 1).products), 1)

    def test_native_dependencies_ignore_other_branches_and_preserve_disabled(self):
        self.graph.extend([
            dict(kind="stretch", parameters={"input": str(self.source), "output": "D:/tmp/A.png",
                                             "targetBackground": "0.24"}),
            dict(kind="photoAdjust", parameters={"input": "/other/input.tif", "output": "D:/tmp/B.png"}),
            dict(kind="sharpen", isEnabled=False, parameters={"input": "D:\\tmp\\A.png",
                                                             "amount": "0.33", "radius": "2"}),
            dict(kind="curves", parameters={"points": "0:0,0.4:0.5,1:1", "channel": "rgb"}),
        ])
        original = deepcopy(self.project.data)
        recipe = self.last()
        self.assertEqual([s.enabled for s in recipe.steps], [True, False, True])
        self.assertEqual([s.operation for s in recipe.steps], ["auto-stretch", "sharpen", "curves"])
        self.worker.query("stretch", "--input", self.source, "--auto", "--target-background", "0.24",
                          "--output", self.root / "display.tiff")
        self.worker.query("curves", "--input", self.root / "display.tiff", "--points", "0:0,0.4:0.5,1:1",
                          "--channel", "rgb", "--output", self.root / "expected.tiff")
        target = self.root / "final.tiff"
        replay.render(self.worker, recipe, self.source, target)
        self.assertEqual(target.read_bytes(), (self.root / "expected.tiff").read_bytes())
        self.assertEqual(self.project.data, original)
        self.graph[1]["parameters"]["output"] = "D:/tmp/A.png"
        with self.assertRaisesRegex(ValueError, "多个"):
            self.last()
        self.assertEqual(replay.History(self.project).plan(0).steps[0].operation, "auto-stretch")

    def test_one_inspection_enforces_both_native_fits_requirements(self):
        step = replay.Step("crop-aspect", {}, native=True)
        for name, channels, profile, reason in (("mono", 1, "LINEAR-SRGB", "RGB"),
                                                ("display", 3, "SRGB-DISPLAY", "色彩空间"),
                                                ("linear", 3, "LINEAR-SRGB", None)):
            source = self.root / (name + ".fit")
            extra = {"NAXIS": 3, "NAXIS3": 3} if channels == 3 else {}
            write(source, [.25] * (96 * 64 * channels), 96, 64, {**extra, "PSCOLOR": f"'{profile}'"})
            recipe = replay.Recipe(str(source), digest(source).hex(), (step,))
            with patch.object(self.worker, "query", wraps=self.worker.query) as query:
                if reason:
                    with self.assertRaisesRegex(ValueError, reason):
                        replay.render(self.worker, recipe, source, self.destination)
                    self.assertFalse(self.destination.exists())
                else:
                    replay.render(self.worker, recipe, source, self.destination)
            self.assertEqual([c.args[0] for c in query.call_args_list], ["inspect"] if reason else ["inspect", "crop"])

    def test_older_composite_version_is_rechecked_before_replay(self):
        path = self.root / "另一批.fit"
        path.write_bytes(self.original)
        # Simulate Windows, where the supplied version includes the content hash.
        version = replay.hash_file(path)
        path.write_bytes(self.original[:-1] + b"z")
        recipe = replay.Recipe(str(path), version[0], (replay.Step("crop-aspect", {}),))
        with patch.object(self.worker, "query", side_effect=AssertionError("stale input decoded")), \
                self.assertRaisesRegex(ValueError, "变化"):
            replay.render(self.worker, recipe, path, self.destination, expected_version=version)
        self.assertFalse(self.destination.exists())

    def test_native_rejects_unsupported_data_and_scientific_domain_switch(self):
        p = {"input": str(self.source), "amount": "0.2", "radius": "2"}
        self.graph.append(dict(kind="sharpen", parameters=p))
        with self.assertRaisesRegex(ValueError, "科学"):
            replay.render(self.worker, self.last(), self.source, self.root / "bad.tiff")
        self.graph.append(dict(kind="photoAdjust", parameters={}))
        with self.assertRaises(ValueError):
            self.last()
        self.graph[:] = [dict(kind="denoise", parameters={"amount": ".3"})]
        with self.assertRaises(ValueError):
            self.last()
        self.assertFalse((self.root / "bad.tiff").exists())

    def test_disabled_decode_never_joins_the_previous_asset(self):
        other = self.root / "另一张.fit"
        other.write_bytes(self.original)
        self.project = Project([other, self.source])
        light = self.project.lights[1]
        light["recoverySHA256"] = "2"*64
        self.project.data["deepSkySettings"] = {"lastReport": {
            "frames": [{"input": str(self.source), "sha256": digest(self.source).hex()}]}}
        nodes = self.project.data["editGraph"]["operations"]
        nodes.extend([
            dict(kind="sharpen", parameters={"input": str(other), "amount": ".5", "radius": "3"}),
            dict(kind="rawDecode", isEnabled=False, parameters={"assetID": light["id"], "output": "/proxy.png"}),
            dict(kind="preview", parameters={"input": "/proxy.png"}),
            dict(kind="histogram"),
            dict(kind="stretch", parameters={"targetBackground": "0.24"}),
        ])
        recipe = self.last()
        self.assertEqual([s.operation for s in recipe.steps], ["auto-stretch"])
        self.assertEqual(recipe.source, self.source.as_posix())
        self.assertEqual(recipe.digest, digest(self.source).hex())
        nodes[1]["parameters"]["assetID"] = "invalid"
        with self.assertRaises(ValueError):
            self.last()

    def test_changed_root_parent_and_concurrent_destination(self):
        before = self.source.stat()
        path = self.record(self.source, "裁切.fits", "crop-aspect")
        self.record(path, "降噪.fits", "denoise")
        recipe = self.last()
        try:
            self.source.write_bytes(self.original[:-1] + b"z")
            os.utime(self.source, ns=(before.st_atime_ns, before.st_mtime_ns))
            with self.assertRaisesRegex(ValueError, "摘要"):
                replay.render(self.worker, recipe, self.source, self.destination)
        finally:
            self.source.write_bytes(self.original)
        self.assertFalse(self.destination.exists())
        self.project.data["artifacts"][0]["parameters"]["editOutputSHA256"] = "0"*64
        with self.assertRaisesRegex(ValueError, "上一步"):
            self.last()

        def claim(i, *_):
            if i == 2:
                self.destination.write_bytes(b"concurrent")

        with self.assertRaisesRegex(ValueError, "存在"):
            replay.render(self.worker, recipe, self.source, self.destination, progress=claim)
        self.assertEqual(self.destination.read_bytes(), b"concurrent")

    def test_abort_before_publication_and_invalid_options(self):
        path = self.record(self.source, "去绿.fits", "remove-green")
        self.record(path, "裁切.fits", "crop-aspect")
        recipe = self.last()
        seen = []
        result = replay.render(self.worker, recipe, self.source, self.destination,
                               progress=lambda *data: seen.append(data), cancelled=lambda: bool(seen))
        self.assertIsNone(result)
        self.assertEqual(len(seen), 1)
        self.assertFalse(self.destination.exists())
        with self.assertRaisesRegex(ValueError, "未知"):
            replay.Step("curves", {"output": str(self.source)})
        with self.assertRaises(ValueError):
            replay.Step("export", {})
        disabled = replace(recipe, steps=tuple(replace(s, enabled=False) for s in recipe.steps))
        with self.assertRaises(ValueError):
            replay.render(self.worker, disabled, self.source, self.destination)
        self.assertFalse(self.destination.exists())

    def test_loop_in_saved_steps_cannot_execute(self):
        path = self.record(self.source, "过滤.fits", "denoise")
        p = self.project.data["artifacts"][0]["parameters"]
        p["editInput"] = str(path)
        p["editInputSHA256"] = p["editOutputSHA256"]
        with self.assertRaisesRegex(ValueError, "循环"):
            self.last()
        p["editStepsV1"] = json.dumps([dict(operation="export", values={}, enabled=True, native=False)])
        with self.assertRaisesRegex(ValueError, "导出"):
            self.last()

    def test_offline_names_are_reserved_even_when_output_no_longer_exists(self):
        offline = self.root / "离线.fit"
        self.project = Project([self.source, offline])
        path = self.record(self.source, "旧结果.fits", "sharpen")
        self.project.save(self.package, self.worker.defaults)
        path.unlink()
        self.project = Project.open(self.package)
        for name in [offline, path]:
            with self.assertRaises(ValueError):
                self.project.check_edit_target(name)
            self.assertFalse(name.exists())
        self.project.check_edit_target(self.destination)

    def test_ambiguous_archived_stack_must_not_be_used_as_the_root(self):
        path = self.root / "主片.fits"
        path.write_bytes(self.original)
        self.project.add_result([path], "主片", "stackMaster")
        self.project.save(self.package, self.worker.defaults)
        self.project = Project.open(self.package)
        nodes = self.project.data["editGraph"]["operations"]
        nodes.extend([dict(kind="stack", parameters={"output": str(path)}),
                      dict(kind="stretch", parameters={"targetBackground": "0.32"})])
        self.assertTrue(self.last().anchor)
        nodes.append(dict(kind="stack", parameters={"output": str(path)}))
        with self.assertRaisesRegex(ValueError, "唯一"):
            replay.History(self.project).plan(1)

    def test_missing_recorded_setting_must_not_be_guessed(self):
        self.record(self.source, "显影.tiff", "develop", **{"color-transfer": "legacy-code", "stellar-balance": "off"})
        del self.project.data["artifacts"][0]["parameters"]["color-transfer"]
        with self.assertRaisesRegex(ValueError, "不完整"):
            self.last()


if __name__ == "__main__":
    unittest.main()
