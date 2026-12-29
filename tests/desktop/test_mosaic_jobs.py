"""Exercise the desktop mosaic job against the production worker without Tk."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

from test_worker import Worker, digest
from project import Project
import mosaic_jobs as jobs

CLI = Path(sys.argv.pop(1)).resolve()
with patch.object(sys, "argv", [__file__, str(CLI)]):
    from test_registration import read, star_field, write
with patch.object(sys, "argv", [__file__, str(CLI)]):
    import test_wcs_mosaic as wcs

MANUAL = {"alignment": "manual", "blend": "average", "exposure-match": "off", "overlap-pixels": "48",
          "preview-width": "00"}


class MosaicJobs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="PhotonStack 拼接 ")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.inputs = [str(self.root / name) for name in ("左 1.fits", "右 2.fits")]
        for i, path in enumerate(self.inputs):
            wcs.write(Path(path), wcs.fixture(i), i)
        self.before = [digest(p).hex() for p in self.inputs]
        self.output = self.root / "全景 3.fits"

    def tearDown(self):
        self.assertEqual(self.before, [digest(p).hex() for p in self.inputs])
        self.assertFalse(list(self.root.glob(".photonstack-mosaic-*")))

    def test_manual_science_values_progress_and_history(self):
        events = []
        report, params = jobs.run(self.worker, self.inputs, self.output, MANUAL, events.append,
                                  expected=[None, self.before[1].upper()])
        self.assertEqual(report["output"], str(self.output))
        self.assertEqual((report["width"], report["height"]), (144, 88))
        self.assertFalse(report["seams"]["preview"])
        pair = report["seams"]["pairs"][0]
        self.assertEqual(pair["summary"]["before"]["medianDifference"], [856] * 3)
        self.assertEqual((events[0]["stage"], events[-1]["stage"]), ("start", "complete"))
        self.assertTrue(all(e["type"] == "progress" and e["command"] == "mosaic" for e in events))
        self.assertTrue(any(e.get("step") == 2 and e["total"] == 2 for e in events))
        # The right panel starts 48 pixels later and its entire ramp is 856
        # units brighter at corresponding sky positions. Average just the overlap.
        plane = tuple(3*x - 2*y + (0 if x < 48 else 428 if x < 96 else 856)
                      for y in range(88) for x in range(144))
        cards, values = wcs.load(self.output)
        self.assertEqual(cards["BITPIX"], "-32")
        self.assertEqual(values, plane * 3 + (1,) * len(plane))
        self.assertTrue(MANUAL.items() <= params.items())
        self.assertTrue(all(isinstance(v, str) for v in params.values()))
        self.assertEqual(json.loads(params["mosaicInputsV1"]),
                         [dict(path=p, sha256=h) for p, h in zip(self.inputs, self.before)])
        self.assertEqual(params["mosaicOutputSHA256"], digest(self.output).hex())
        project = Project(self.inputs)
        project.add_result([self.output], "手动拼接", parameters=params)
        package = self.root / "工程.photonstack"
        project.save(package, self.worker.defaults)
        reopened = Project.open(package)
        self.assertEqual(reopened.data["artifacts"][-1]["parameters"], params)
        products = list(reopened.products.values())
        self.assertEqual(len(products), 1)
        self.assertEqual(digest(products[0].checked()), digest(self.output))

    def test_wcs_preserves_sky_and_partial_coverage(self):
        # Reuse the CLI's independent Astropy/WCSLIB projection across RA zero.
        for preview, (w, h, cx, cy, samples) in wcs.GOLDEN.items():
            output = self.root / f"星图 {preview}.fits"
            options = {"alignment": "wcs", "blend": "average", "exposure-match": "off", "preview-width": str(preview)}
            report, _ = jobs.run(self.worker, self.inputs, output, options, expected=self.before)
            self.assertEqual((report["width"], report["height"]), (w, h))
            self.assertEqual([p["model"] for p in report["placements"]], ["wcs", "wcs"])
            self.assertIs(report["seams"]["preview"], bool(preview))
            cards, values = wcs.load(output)
            self.assertEqual(cards["CTYPE1"], "'RA---TAN'")
            self.assertAlmostEqual(float(cards["CRPIX1"]), cx)
            self.assertAlmostEqual(float(cards["CRPIX2"]), cy)
            for x, y, value, alpha in samples:
                self.assertAlmostEqual(values[y*w+x], value, delta=.0005)
                self.assertAlmostEqual(values[3*w*h+y*w+x], alpha, delta=.00002)

    def test_auto_preview_retains_full_alignment_grid(self):
        sky = self.root / "星野.fits"
        star_field(sky)
        plane = read(sky)[1][0]
        panels = [self.root / name for name in ("a.fits", "b.fit")]
        for offset, panel in zip((0, 40), panels):
            write(panel, [plane[y*160+x+offset] for y in range(128) for x in range(120)], 120, 128)
        # Omitting alignment exercises the worker's FITS-specific auto default.
        report, _ = jobs.run(self.worker, panels, self.output, {"preview-width": "60", "overlap-pixels": "80"})
        self.assertTrue(report["autoAligned"])
        self.assertEqual(report["fallbackPanels"], 0)
        self.assertAlmostEqual(report["placements"][1]["x"] - report["placements"][0]["x"], 20, delta=.25)
        self.assertTrue(report["seams"]["preview"])
        self.assertGreater(report["seams"]["width"], report["width"])

    def test_all_options_match_worker(self):
        options = {"alignment": "manual", "layout": "grid", "columns": "1", "projection": "cylindrical",
                   "overlap-pixels": "8", "alignment-width": "33", "preview-width": "48", "blend": "multiband",
                   "background-match": "constant", "exposure-match": "on", "seam-diagnostics": "off"}
        report, params = jobs.run(self.worker, self.inputs, self.output, options)
        self.assertTrue(options.items() <= params.items())
        self.assertIsNone(report["seams"])
        direct = self.root / "direct.fits"
        args = [arg for key, value in options.items() for arg in ("--" + key, value)]
        baseline = self.worker.query("mosaic", "--output", direct, *args, *self.inputs)
        self.assertEqual(dict(baseline, output=str(self.output)), report)
        self.assertEqual(digest(direct), digest(self.output))

    def test_unverified_alignment_fails_without_silent_fallback(self):
        for options in ({}, {"alignment": "auto"}, {"alignment": "wcs", "projection": "cylindrical"}):
            with self.subTest(options=options), self.assertRaisesRegex(ValueError, "stars|tangent-plane"):
                jobs.run(self.worker, self.inputs, self.output, options)
            self.assertFalse(self.output.exists())
        report, _ = jobs.run(self.worker, self.inputs, self.output, MANUAL)
        self.assertFalse(report["autoAligned"])

    def test_preflight_rejects_bad_arguments_and_aliases(self):
        other = self.root / "已存在.fits"
        other.write_bytes(b"existing")
        alias = self.root / "别名.fits"
        os.link(self.inputs[0], alias)
        with patch.object(self.worker, "start", side_effect=AssertionError("must fail before launch")):
            for destination in (self.inputs[0], self.inputs[0].replace(".fits", ".FITS"), alias, other,
                                self.root / "a.png", self.root / "missing/a.fits"):
                with self.subTest(destination=destination), self.assertRaises(ValueError):
                    jobs.run(self.worker, self.inputs, destination, MANUAL)
            for inputs in ([], ["relative.fits"], [self.root / "absent.fits"]):
                with self.assertRaises(ValueError):
                    jobs.run(self.worker, inputs, self.output, MANUAL)
            for expected in ([], ["0"*64, None], [None, ""], [1, None], list(reversed(self.before))):
                with self.assertRaises(ValueError):
                    jobs.run(self.worker, self.inputs, self.output, MANUAL, expected=expected)
            for options in ({"output": self.inputs[0]}, {"blend": "unknown"}, {"columns": 1}, {"columns": "0"},
                            {"preview-width": "-1"}, {"alignment-width": "0"}, {"overlap-pixels": "4294967296"}):
                with self.subTest(options=options), self.assertRaises(ValueError):
                    jobs.run(self.worker, self.inputs, self.output, options)
        self.assertFalse(self.output.exists())
        self.assertEqual(other.read_bytes(), b"existing")

    def test_modified_panel_and_publication_race(self):
        panel = self.root / "副本.fits"
        panel.write_bytes(Path(self.inputs[0]).read_bytes())

        def replace_panel(event):
            if event["stage"] == "complete":
                panel.write_bytes(Path(self.inputs[1]).read_bytes())

        with self.assertRaisesRegex(ValueError, "原图发生变化"):
            jobs.run(self.worker, [panel, self.inputs[1]], self.output, MANUAL, replace_panel)
        self.assertFalse(self.output.exists())

        def occupy_target(event):
            if event["stage"] == "complete":
                self.output.write_bytes(b"concurrent writer")

        with self.assertRaisesRegex(ValueError, "目标已存在"):
            jobs.run(self.worker, self.inputs, self.output, MANUAL, occupy_target)
        self.assertEqual(self.output.read_bytes(), b"concurrent writer")

    def test_redirected_destination_cleans_actual_directory(self):
        target, other, alias = [self.root / p for p in ("target", "other", "link")]
        target.mkdir()
        other.mkdir()
        try:
            alias.symlink_to(target, target_is_directory=True)
        except OSError as error:
            self.skipTest(f"Directory symlinks unavailable: {error}")

        def redirect(event):
            if event["stage"] == "complete":
                alias.unlink()
                alias.symlink_to(other, target_is_directory=True)

        with self.assertRaisesRegex(ValueError, "文件夹已更换"):
            jobs.run(self.worker, self.inputs, alias / self.output.name, MANUAL, redirect)
        self.assertFalse(list(target.iterdir()))
        self.assertFalse(list(other.iterdir()))

    def test_callback_failure_and_invalid_worker_results(self):
        def failure(_):
            raise RuntimeError("interrupted")

        with self.assertRaisesRegex(RuntimeError, "interrupted"):
            jobs.run(self.worker, self.inputs, self.output, MANUAL, failure)
        original = jobs.invoke_streamed
        for defect in ("wrong-name", "wrong-order", "invalid-position", "truncated", "linked"):
            def altered(*args):
                report = original(*args)
                staged = Path(report["output"])
                if defect == "wrong-name":
                    report["output"] = self.inputs[0]
                elif defect == "wrong-order":
                    report["seams"]["inputs"].reverse()
                elif defect == "invalid-position":
                    report["placements"][0]["x"] = float("nan")
                elif defect == "truncated":
                    staged.write_bytes(staged.read_bytes()[:2880])
                else:
                    staged.unlink()
                    os.link(self.inputs[0], staged)
                return report

            with self.subTest(defect=defect), patch.object(jobs, "invoke_streamed", altered), self.assertRaises(ValueError):
                jobs.run(self.worker, self.inputs, self.output, MANUAL)
            self.assertFalse(self.output.exists())

    def test_staged_product_replaced_after_inspection(self):
        inspect = self.worker.query

        def replace(command, staged, **kwargs):
            info = inspect(command, staged, **kwargs)
            self.assertEqual(command, "inspect")
            staged.unlink()
            staged.write_bytes(Path(self.inputs[0]).read_bytes())
            return info

        with patch.object(self.worker, "query", replace), self.assertRaisesRegex(ValueError, "结果已变化"):
            jobs.run(self.worker, self.inputs, self.output, MANUAL)
        self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
