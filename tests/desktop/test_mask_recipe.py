"""Full-size star generation, painted layers and immutable composite receipts."""
from copy import deepcopy
from dataclasses import replace
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_worker import Worker, digest
import composite_jobs as jobs
from composite_jobs import Layer
from journal import new_id
from layer_sources import file_source, Resolver
import mask_recipe as masks
from mask_recipe import Plan, Stars, Stroke
from project import Project

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import CLI, read, write


class MaskRecipe(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="蒙版 画笔 ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        source = self.root / "原图.fits"
        values = [.04] * (96 * 64)
        for x, y in [(47, 48), (16, 12), (77, 13)]:
            values[96*y+x] = 1
        write(source, values, 96, 64)
        self.source = file_source(source)
        self.output = self.root / "新图.fits"
        self.before = digest(source)
        self.dot = Stroke("reveal", .25, 1, ((.25, .25),))

    def tearDown(self):
        self.assertEqual(digest(self.source.path), self.before)
        self.assertFalse(list(self.root.glob(".photonstack-composite-*")))

    def test_coverage_and_replay_after_relink(self):
        plan = Plan("black", strokes=(self.dot, Stroke("hide", .125, 1, ((.25, .25), (.75, .25)))))
        _, params = jobs.run(self.worker, [Layer(self.source, plan=plan)], self.output)
        _, planes = read(self.output)
        self.assertEqual([planes[3][96*y+24] for y in (0, 10, 16, 22, 48)], [0, 1, 0, 1, 0])
        self.assertNotIn(".photonstack-", params["compositeInputsV1"])
        project = Project([])
        project.add_result([self.output], "合成", parameters=params)
        package = self.root / "画笔工程.photonstack"
        project.save(package, self.worker.defaults)
        project = Project.open(package)
        folder = self.root / "异地"
        folder.mkdir()
        (folder / self.source.path.name).write_bytes(self.source.path.read_bytes())
        self.assertEqual(project.relink_folder(folder), 1)
        layers = jobs.previous(project, project.data["artifacts"][-1]["parameters"])
        self.assertEqual(layers[0].source.path.parent, folder)
        self.assertEqual(replace(layers[0].plan, pixels=None), plan)
        self.assertTrue(layers[0].plan.pixels.startswith("96x64:"))
        output = folder / "重放.fits"
        jobs.run(self.worker, layers, output)
        self.assertEqual(digest(self.output), digest(output))
        bad = replace(layers[0].plan, pixels="96x64:" + "0"*64)
        rejected = folder / "损坏.fits"
        with self.assertRaisesRegex(ValueError, "蒙版像素"):
            jobs.run(self.worker, [replace(layers[0], plan=bad)], rejected)
        self.assertFalse(rejected.exists())

    def test_generation_uses_full_size_scaled_radii_once(self):
        self.assertEqual(Stars(1, 3).radii((50, 30), (20, 16)), (3, 8))
        self.assertEqual(Stars(10, 4).radii((80, 20), (12, 12)), (32, 32))
        self.assertEqual(Stars(2, 4).radii((4192, 2860), (64, 64)), (32, 64))
        mask = self.root / "预览.fits"
        write(mask, [0] * (48*32), 48, 32)
        layer = Layer(self.source, mask=file_source(mask), plan=Plan("stars", Stars()))
        with patch.object(masks, "_generate", wraps=masks._generate) as build:
            _, params = jobs.run(self.worker, [layer, layer], self.output)
            self.assertEqual(build.call_count, 1)
            self.assertEqual(build.call_args.args[3], (4, 8))
        rows = jobs.composite_rows(params)
        self.assertEqual(rows[0], rows[1])
        self.assertTrue(rows[0]["plan"]["pixels"].startswith("96x64:"))
        _, planes = read(self.output)
        self.assertEqual(planes[3][48*96+47], 1)
        self.assertEqual(planes[3][0], 0)
        self.assertGreater(planes[3][48*96+47+7], 0)
        self.assertEqual(planes[3][48*96+47+9], 0)

    def test_native_operation_artifact_and_cumulative_brush(self):
        preview = self.root / "星点.tiff"
        self.worker.query("stars", "mask", "--input", self.source.path, "--output", preview)
        project = Project([self.source.path])
        project.add_result([preview], "星点", "mask")
        artifact = project.data["artifacts"][-1]
        artifact["parameters"] = dict(radius="3", brushStrokes=json.dumps([
            dict(mode="reveal", diameterFraction=.25, points=[dict(x=.25, y=.25)])]))
        op = dict(id=new_id(), kind="starMask", parameters=dict(output=str(preview), radius="2", minPeak="0.1"))
        project.data["editGraph"]["operations"].append(op)
        layer = dict(maskArtifactID=artifact["id"])
        package = self.root / "图层.photonstack"
        project.save(package, self.worker.defaults)
        preview.unlink()
        project = Project.open(package)
        mask, plan = Resolver(project).native_mask(layer)
        self.assertEqual(plan, Plan("stars", Stars(3, minPeak=.1), (self.dot,)))
        jobs.run(self.worker, [Layer(self.source, mask=mask, plan=plan)], self.output)
        self.assertEqual(read(self.output)[1][3][16*96+24], 1)
        ops = project.data["editGraph"]["operations"]
        ops.append(dict(op, id=new_id()))
        with self.assertRaisesRegex(ValueError, "多个"):
            Resolver(project).native_mask(layer)
        ops.clear()
        item = project.data["artifacts"][-1]
        item["operationKind"] = "starMask"
        self.assertEqual(Resolver(project).native_mask(layer)[1].stars, Stars(3))
        del item["operationKind"]
        item["parameters"]["source"] = "manualBrush"
        self.assertIsNone(Resolver(project).native_mask(layer)[1])

    def test_changed_reference_and_malformed_receipts_do_not_publish(self):
        file = self.root / "权重.fits"
        write(file, [.25]*48)
        layer = Layer(self.source, mask=file_source(file), plan=Plan("file", strokes=(self.dot,)))
        _, params = jobs.run(self.worker, [layer], self.output)
        original = jobs.composite_rows(params)
        for change in (dict(base="white"), dict(pixels=None), dict(stars={}), dict(strokes=[{}]),
                       dict(strokes=[dict(mode="reveal", diameterFraction=.1, opacity=1, points=[[0, True]])])):
            rows = deepcopy(original)
            rows[0]["plan"].update(change)
            with self.assertRaises(ValueError):
                jobs.composite_rows(dict(params, compositeInputsV1=json.dumps(rows)))
        replay = jobs.previous(Project([]), params)
        target = self.root / "重放.fits"
        write(file, [.5]*48)
        with self.assertRaisesRegex(ValueError, "摘要"):
            jobs.run(self.worker, replay, target)
        self.assertFalse(target.exists())
        for params in (dict(brushStrokes=""), dict(brushStrokes="[null]"), dict(layered="yes"),
                       dict(sigmaThreshold="nan"), dict(maxStars="-1"), dict(radius="1.5")):
            with self.assertRaises(ValueError):
                masks.native_stars(params)


if __name__ == "__main__":
    unittest.main()
