"""Full-size layer resolution, receipts and publication with the production worker."""
from dataclasses import replace
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_worker import Worker, digest
import composite_jobs as jobs
from composite_jobs import Layer
from edit_replay import Recipe, Step
import layer_sources
from layer_sources import file_source
from project import Project

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import read, write
CLI = Path(sys.argv.pop(1)).resolve()


class CompositeJobs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="PhotonStack 合成 ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.paths = [self.root / name for name in ("底 1.fits", "顶 2.fits", "蒙版.fit")]
        for path, value in zip(self.paths, (.25, .75, .25)):
            write(path, [value] * 48)
        self.back, self.front, self.mask = map(file_source, self.paths)
        self.before = list(map(digest, self.paths))
        self.output = self.root / "成片.fits"

    def tearDown(self):
        self.assertEqual(list(map(digest, self.paths)), self.before)
        self.assertFalse(list(self.root.glob(".photonstack-composite-*")))

    def test_folder_reconnects_external_layers_and_masks_without_adding_lights(self):
        project = Project([])
        _, params = jobs.run(self.worker, [Layer(self.back), Layer(self.front, "screen", .5, self.mask)], self.output)
        project.add_result([self.output], "图层合成", parameters=params)
        package = self.root / "工程.photonstack"
        project.save(package, self.worker.defaults)
        reopened = Project.open(package)
        target = self.root / "异地"
        target.mkdir()
        copied = [target / p.name for p in self.paths]
        for source, dest in zip(self.paths, copied):
            dest.write_bytes(source.read_bytes())
        copied[2].write_bytes(self.paths[1].read_bytes())
        self.assertEqual(reopened.relink_folder(target), 2)
        rows = jobs.previous(reopened, reopened.data["artifacts"][0]["parameters"])
        self.assertEqual(rows[1].mask.path, self.paths[2])
        copied[2].write_bytes(self.paths[2].read_bytes())
        self.assertEqual(reopened.relink_folder(target), 1)
        rows = jobs.previous(reopened, reopened.data["artifacts"][0]["parameters"])
        self.assertEqual([rows[0].source.path, rows[1].source.path, rows[1].mask.path], copied)
        self.assertEqual(reopened.inputs, [])
        result = target / "重放.fits"
        jobs.run(self.worker, rows, result)
        self.assertEqual(digest(self.output), digest(result))

    def test_blend_mask_weights_and_progress(self):
        for mode, blend in (("normal", .75), ("lighten", .75), ("screen", .8125),
                            ("multiply", .1875), ("overlay", .375)):
            layers = [Layer(self.back), Layer(self.front, mode, .5, self.mask, True, .5)]
            events = []
            output = self.root / (mode + ".fits")
            report, params = jobs.run(self.worker, layers, output, events.append)
            self.assertEqual([e["step"] for e in events if e["stage"] == "composite"], [1, 2])
            self.assertEqual(report["output"], str(output))
            self.assertEqual((report["width"], report["height"], report["bitsPerChannel"]), (8, 6, 32))
            self.assertEqual(report["domain"], "display")
            # Mask .25 inverted gives .75. Half density lifts it to .875;
            # half opacity then contributes .4375 of the blend.
            value = .25 + .4375 * (blend - .25)
            cards, planes = read(output)
            self.assertEqual(cards["PSCOLOR"], "'SRGB-DISPLAY'")
            self.assertEqual(planes, [(value,) * 48] * 3 + [(1,) * 48])
            self.assertEqual(jobs.composite_rows(params)[1]["mask"]["sha256"], self.before[2].hex())
            self.assertEqual(params["compositeOutputSHA256"], digest(output).hex())

    def test_png_feather_order_and_reused_input(self):
        path = self.root / "合成.png"
        layers = [Layer(self.front), Layer(self.back, "multiply", .4, self.back, False, .9, .1)]
        with patch.object(layer_sources, "resolve", wraps=layer_sources.resolve) as resolve:
            report, params = jobs.run(self.worker, layers, path)
        self.assertEqual(resolve.call_count, 2)
        self.assertEqual((report["layers"], report["bitsPerChannel"]), (2, 16))
        self.assertEqual(self.worker.query("inspect", path)["format"], "PNG")
        reference = self.root / "direct.png"
        self.worker.query("layer-compose", "--output", reference, "--layer", self.front.path, "--layer", self.back.path,
                          "--blend", "multiply", "--opacity", ".4", "--mask", self.back.path, "--density", ".9",
                          "--feather", ".1")
        self.assertEqual(digest(path), digest(reference))
        saved = jobs.previous(Project(), params)
        self.assertEqual([l.source.path for l in saved], [self.front.path, self.back.path])
        self.assertEqual(saved[1].feather, .1)
        self.assertEqual(saved[1].mask.digest, self.before[0].hex())
        bad = replace(self.back, digest="1"*64)
        with self.assertRaisesRegex(ValueError, "摘要"):
            jobs.run(self.worker, [Layer(self.back, mask=bad)], self.output)
        self.assertFalse(self.output.exists())

    def test_replay_validates_both_digests_and_keeps_logical_origin(self):
        step = Step("crop", dict(x="0", y="0", width="6", height="4"))
        source = replace(self.back, recipe=Recipe(self.back.logical_path, None, (step,)))
        layers = [Layer(source), Layer(source, "lighten", .8, source)]
        with patch.object(layer_sources, "resolve", wraps=layer_sources.resolve) as resolve:
            report, params = jobs.run(self.worker, layers, self.output)
        self.assertEqual((report["width"], report["height"]), (6, 4))
        self.assertEqual(resolve.call_count, 1)
        self.assertNotIn(".photonstack-", params["compositeInputsV1"])
        row = jobs.composite_rows(params)[0]["source"]
        self.assertEqual(row["path"], self.back.logical_path)
        self.assertEqual(row["sha256"], self.before[0].hex())
        self.assertNotEqual(row["sha256"], row["inputSHA256"])
        saved = jobs.previous(Project(), params)
        again = self.root / "再合成.fits"
        jobs.run(self.worker, saved, again)
        self.assertEqual(digest(self.output), digest(again))
        changed = replace(saved[1].mask, input_digest="0"*64)
        with self.assertRaisesRegex(ValueError, "摘要"):
            jobs.run(self.worker, [saved[0], replace(saved[1], mask=changed)], self.root / "错误.fits")

    def test_replay_root_digest_flows_to_composite_without_a_second_full_read(self):
        import project_files

        source = replace(self.back, recipe=Recipe(self.back.logical_path, None, (Step("crop", {}),)))
        # Select the fine timestamp branch deterministically, even on Windows.
        def version(path):
            return project_files.stamp(path.stat())

        with patch.object(jobs, "source_version", version), patch("edit_jobs.source_version", version), \
                patch("edit_replay.source_version", version), patch.object(project_files, "source_version", version), \
                patch.object(project_files, "hash_file", wraps=project_files.hash_file) as hashes:
            _, params = jobs.run(self.worker, [Layer(source)], self.output)
        row = jobs.composite_rows(params)[0]["source"]
        self.assertEqual(row["sha256"], self.before[0].hex())
        self.assertEqual(sum(c.args[0] == source.path for c in hashes.call_args_list), 1)

    def test_moved_package_resolves_product_and_protects_external_mask(self):
        master = self.root / "旧位置.fits"
        master.write_bytes(self.front.path.read_bytes())
        key = master.as_posix()
        project = Project()
        package = self.root / "初始.photonstack"
        project.add_result([master], "主图")
        project.save(package, self.worker.defaults)
        master.unlink()
        source = replace(file_source(project.products[key].checked()), logical_path=key)
        _, params = jobs.run(self.worker, [Layer(source, mask=self.mask)], self.output)
        self.assertNotIn("Products", params["compositeInputsV1"])
        project.add_result([self.output], "图层合成", parameters=params)
        project.save(package, self.worker.defaults)
        reopened = Project.open(package.rename(self.root / "移动后.photonstack"))
        self.assertEqual(len(reopened.products), 2)
        with self.assertRaises(ValueError):
            reopened.check_edit_target(self.mask.path)
        layers = jobs.previous(reopened, reopened.data["artifacts"][-1]["parameters"])
        self.assertEqual(layers[0].source.path, reopened.products[key].checked())
        self.assertEqual(layers[0].source.logical_path, key)
        rerun = self.root / "重放.fits"
        jobs.run(self.worker, layers, rerun)
        self.assertEqual(digest(self.output), digest(rerun))

    def test_swift_resave_rekeys_mask_without_changing_nested_record(self):
        project = Project()
        package = self.root / "原生再保存.photonstack"
        mask = self.root / "独立蒙版.fit"
        mask.write_bytes(self.mask.path.read_bytes())
        _, params = jobs.run(self.worker, [Layer(self.front, mask=file_source(mask))], self.output)
        project.add_result([mask], "蒙版", kind="mask")
        project.save(package, self.worker.defaults)
        product = project.products.pop(mask.as_posix())
        project.products[product.path.as_posix()] = product
        mask.unlink()
        layer, = jobs.previous(project, params)
        self.assertEqual(layer.mask.path, product.path)
        self.assertEqual(layer.mask.logical_path, mask.as_posix())
        replay = self.root / "再合成.fits"
        jobs.run(self.worker, [layer], replay)
        self.assertEqual(digest(replay), digest(self.output))
        project.products["copy"] = product
        with self.assertRaisesRegex(ValueError, "多份"):
            jobs.previous(project, params)
        mask.write_bytes(self.front.path.read_bytes())
        layer, = jobs.previous(project, params)
        self.assertEqual(layer.mask.path, mask)
        with self.assertRaisesRegex(ValueError, "摘要"):
            jobs.run(self.worker, [layer], self.root / "禁止.fits")

    def test_invalid_settings_do_not_launch_or_replace(self):
        bad = [dict(blend="unknown"), dict(opacity=-1), dict(opacity=True), dict(invert=True),
               dict(mask=self.mask, density=float("nan")), dict(mask=self.mask, feather=.101), dict(feather=.01)]
        alias = self.root / "alias.fits"
        os.link(self.mask.path, alias)
        logical = self.root / "离线.fits"
        source = replace(self.back, logical_path=logical.as_posix())
        with patch.object(self.worker, "start", side_effect=AssertionError("invalid request launched")):
            for style in bad:
                with self.subTest(style=style), self.assertRaises(ValueError):
                    jobs.run(self.worker, [Layer(self.back, **style)], self.output)
            for destination in (self.back.path, self.mask.path, alias, logical, self.root / "invalid.jpg"):
                with self.assertRaises(ValueError):
                    jobs.run(self.worker, [Layer(source, mask=self.mask)], destination)
            with self.assertRaises(ValueError):
                jobs.run(self.worker, [], self.output)
        self.assertFalse(self.output.exists())

    def test_malformed_receipt_and_invalid_mask(self):
        _, params = jobs.run(self.worker, [Layer(self.back)], self.output)
        rows = json.loads(params["compositeInputsV1"])
        for change in (dict(path="relative.fits"), dict(sha256=""), dict(inputSHA256="f"*64), dict(recipe={})):
            broken = dict(rows[0], source=dict(rows[0]["source"], **change))
            with self.assertRaises(ValueError):
                jobs.previous(Project(), dict(params, compositeInputsV1=json.dumps([broken])))
        mask = self.root / "无效蒙版.fits"
        write(mask, [-.01] * 48)
        invalid = self.root / "失败.fits"
        with self.assertRaisesRegex(ValueError, "mask"):
            jobs.run(self.worker, [Layer(self.back, mask=file_source(mask))], invalid)
        self.assertFalse(invalid.exists())

    def test_progress_failure_source_replacement_and_exclusive_publication(self):
        def fail(_):
            raise RuntimeError("cancel")

        with self.assertRaisesRegex(RuntimeError, "cancel"):
            jobs.run(self.worker, [Layer(self.back)], self.output, fail)
        self.assertFalse(self.output.exists())
        path = self.root / "可变.fits"
        path.write_bytes(self.mask.path.read_bytes())

        def change(event):
            if event["stage"] == "complete":
                path.write_bytes(self.front.path.read_bytes())

        with self.assertRaisesRegex(ValueError, "原图发生变化"):
            jobs.run(self.worker, [Layer(self.back, mask=file_source(path))], self.output, change)
        self.assertFalse(self.output.exists())

        def occupy(event):
            if event["stage"] == "complete":
                self.output.write_bytes(b"concurrent")

        with self.assertRaisesRegex(ValueError, "目标已存在"):
            jobs.run(self.worker, [Layer(self.back)], self.output, occupy)
        self.assertEqual(self.output.read_bytes(), b"concurrent")


if __name__ == "__main__":
    unittest.main()
