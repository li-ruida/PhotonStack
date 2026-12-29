"""Exercise real batch registration, including exit-1 partial reports and optional Tk."""
import json
import math
import os
from pathlib import Path
import random
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from test_worker import Worker, digest
from project import Project
import registration_jobs as jobs

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import read, write

CLI = Path(sys.argv.pop(1)).resolve()
TK = "--tk" in sys.argv
if TK:
    sys.argv.remove("--tk")


def star_field(path, dx=0, dy=0):
    width, height = 160, 128
    rng = random.Random(42)
    pixels = [.01] * (width * height)
    for row in range(6):
        for column in range(8):
            x = 13 + column*19 + rng.randint(-3, 3) + dx
            y = 14 + row*19 + rng.randint(-3, 3) + dy
            flux = rng.uniform(.35, .9)
            for i in range(-4, 5):
                for j in range(-4, 5):
                    pixels[(y+j)*width+x+i] += flux * math.exp(-(i*i+j*j)/2)
    write(path, pixels, width, height)


class Registration(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.worker = Worker(CLI)

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="PhotonStack 配准 ")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        for name in ("A", "B"):
            (self.root / name).mkdir()
        self.inputs = [self.root / path for path in ("A/亮场 01.fit", "参考.fit", "B/亮场 01.fits", "无星.fit")]
        star_field(self.inputs[0], 3, -2)
        star_field(self.inputs[1])
        star_field(self.inputs[2], -2, 3)
        write(self.inputs[3], [.01] * (160*128), 160, 128)
        self.before = list(map(digest, self.inputs))

    def tearDown(self):
        self.assertEqual(self.before, list(map(digest, self.inputs)))

    def test_real_partial_batch_and_alignment(self):
        folder = self.root / "批量结果"
        events = []
        inputs = self.inputs + [self.root / "missing.fit"]
        report = jobs.run(self.worker, inputs, 1, range(5), folder, "translation", on_progress=events.append)
        self.assertEqual(report, json.loads((folder / "registration.json").read_bytes()))
        self.assertEqual((report["type"], report["alignedFrames"], report["failedFrames"]), ("partial", 3, 2))
        self.assertEqual([event[1] for event in events], [1, 2, 3, 4, 5])
        self.assertEqual([event[0] for event in events], [1, 0, 2, 3, 4])
        self.assertEqual([event[3] for event in events], ["reference", "aligned", "aligned", "align-failed", "read-failed"])
        items = report["items"]
        self.assertEqual([i["input"] for i in items], [str(inputs[i]) for i in (1, 0, 2, 3, 4)])
        self.assertEqual(len({i["output"] for i in items}), 5)
        self.assertTrue(all(i["errorCode"] and not Path(i["output"]).exists() for i in items[3:]))
        reference = read(self.inputs[1])[1][0]
        for item in items[1:3]:
            self.assertGreaterEqual(item["matches"], 40)
            planes = read(Path(item["output"]))[1]
            covered = [i for i, value in enumerate(planes[3]) if value == 1]
            self.assertGreater(len(covered), len(reference) * .9)
            self.assertLess(max(abs(reference[i] - planes[0][i]) for i in covered), 1e-6)

    def test_unreadable_moving_frame_does_not_abort_other_frames(self):
        unreadable = self.root / "不可读.fit"
        unreadable.write_bytes(b"not a FITS image")
        version = jobs.source_version

        def deny_one(path):
            if path == unreadable:
                raise PermissionError(path)
            return version(path)

        folder = self.root / "partial"
        with patch.object(jobs, "source_version", deny_one):
            report = jobs.run(self.worker, self.inputs + [unreadable], 1, {0, 4}, folder, "translation")
            with self.assertRaises(PermissionError):
                jobs.run(self.worker, [unreadable, self.inputs[0]], 0, {1}, self.root / "bad-ref")
        self.assertEqual(report["type"], "partial")
        self.assertEqual([(row["index"], row["ok"]) for row in report["items"]], [(1, True), (0, True), (4, False)])
        self.assertTrue(report["items"][-1]["errorCode"])
        self.assertEqual(json.loads((folder / "registration.json").read_bytes()), report)
        self.assertFalse((self.root / "bad-ref").exists())

    def test_missing_initial_version_cannot_validate_a_later_success(self):
        version = jobs.source_version
        denied = {self.inputs[0]}

        def deny_once(path):
            if path in denied:
                denied.remove(path)
                raise PermissionError(path)
            return version(path)

        folder = self.root / "reappeared"
        with patch.object(jobs, "source_version", deny_once), self.assertRaisesRegex(ValueError, "原片发生变化"):
            jobs.run(self.worker, self.inputs, 1, {0}, folder, "translation")
        self.assertFalse((folder / "registration.json").exists())

    def test_modes_formats_and_command_line_splitting(self):
        for mode, fmt in (("similarity", "png"), ("affine", "tiff"), ("distortion", "fits")):
            folder = self.root / fmt
            with patch.object(jobs, "ARG_BUDGET", 1):
                report = jobs.run(self.worker, self.inputs, -1, {1, 2}, folder, mode, fmt, False)
            self.assertEqual((report["type"], report["frames"]), ("complete", 2), report)
            self.assertEqual(report["reference"], str(self.inputs[0]))
            self.assertTrue(all(not i["reference"] and Path(i["output"]).suffix == "." + fmt for i in report["items"]))
            self.assertEqual(len(list(folder.glob("*." + fmt))), 2)

    def test_first_moving_stem_aliases_reference(self):
        folder = self.root / "names"
        ref, moving = self.root / "A/Frame.fit", self.root / "B/frame.fit"
        star_field(ref)
        star_field(moving, 3, -2)
        events = []
        report = jobs.run(self.worker, [ref, moving], 0, {1}, folder, "translation", on_progress=events.append)
        self.assertEqual([i[3] for i in events], ["reference", "aligned"])
        first, second = [Path(item["output"]) for item in report["items"]]
        self.assertFalse(first.samefile(second))
        self.assertEqual(read(first)[1][0], read(ref)[1][0])
        self.assertEqual(report["alignedFrames"], 2)

    def test_changed_reference_between_batches(self):
        replacement = self.root / "另一张参考.fit"
        star_field(replacement)
        inputs = [self.inputs[0], replacement, self.inputs[2]]
        folder = self.root / "stale"
        original = replacement.stat()

        def changed(event):
            if event[1] == 1:
                star_field(replacement, 1, 1)
                os.utime(replacement, ns=(original.st_atime_ns, original.st_mtime_ns))

        with patch.object(jobs, "ARG_BUDGET", 1), self.assertRaisesRegex(ValueError, "原片发生变化"):
            jobs.run(self.worker, inputs, 1, {0, 2}, folder, "translation", "fits", False, on_progress=changed)
        self.assertFalse((folder / "registration.json").exists())

    def test_reject_invalid_parameters_reference_or_destination(self):
        for options in ({"minimum": "0"}, {"tolerance": "nan"}, {"format_name": "raw"}, {"mode": "none"}):
            with self.assertRaises(ValueError):
                jobs.run(self.worker, self.inputs, 1, {0}, self.root / "invalid", **options)
        self.assertFalse((self.root / "invalid").exists())
        with self.assertRaises(ValueError):
            jobs.run(self.worker, self.inputs, 1, {1}, self.root / "empty")
        with self.assertRaises(FileExistsError):
            jobs.run(self.worker, self.inputs, 1, {0}, self.root)
        linked = self.root / "副本.fit"
        os.link(self.inputs[1], linked)
        with self.assertRaises(ValueError):
            jobs.run(self.worker, [self.inputs[1], linked], 0, {1}, self.root / "alias")
        broken = self.root / "损坏.fit"
        broken.write_bytes(b"truncated")
        with self.assertRaises(RuntimeError):
            jobs.run(self.worker, [broken, self.inputs[1]], 0, {1}, self.root / "bad")
        self.assertFalse((self.root / "bad/registration.json").exists())

    def test_output_outside_batch_cannot_be_published(self):
        folder = self.root / "reports"
        report = jobs.run(self.worker, self.inputs, 1, {0}, folder, "translation")
        report["items"][-1]["output"] = str(self.inputs[0])
        with self.assertRaises(ValueError):
            jobs.verified_items(report, [1, 0], self.inputs, 1, folder, "aligned-001-", "translation", "fits")

    @unittest.skipUnless(TK, "add --tk to exercise the window")
    def test_window(self):
        from tkinter import Tk, filedialog, messagebox
        from registration import open_registration

        parent = Tk()
        parent.withdraw()
        self.addCleanup(parent.destroy)
        project = Project(self.inputs)
        callbacks, errors = [], []
        parent.report_callback_exception = lambda _type, error, _trace: errors.append(error)

        def receive(path, label, companions):
            self.assertIs(threading.current_thread(), threading.main_thread())
            callbacks.append(path)
            project.add_result([path, *companions], label)

        window = open_registration(parent, self.worker, self.inputs, 1, receive)
        window.withdraw()

        def wait():
            deadline = time.monotonic() + 30
            while window.busy:
                parent.update()
                if errors:
                    raise errors[0]
                if time.monotonic() >= deadline:
                    raise TimeoutError(window.status.get())
                time.sleep(.01)
            self.assertTrue(window.mode.instate(["readonly", "!disabled"]))

        with patch.object(messagebox, "showerror") as failure, patch.object(messagebox, "showwarning") as warning:
            self.assertEqual(window.ref.current(), 1)
            window.clear()
            window.run()
            self.assertFalse(window.busy)
            window.table.selection_set("0")
            window.only()
            self.assertEqual(window.selected, {0})
            window.use_current()
            self.assertEqual(window.ref.current(), 0)
            window.table.selection_set("1")
            window.use_current()
            window.select_all()
            window.mode.set(jobs.MODES["translation"])
            with patch.object(filedialog, "askdirectory", return_value=str(self.root)):
                window.run()
            self.assertTrue(window.busy)
            self.assertTrue(window.ref.instate(["disabled"]))
            with patch.object(messagebox, "showinfo") as notice:
                window.close()
                self.assertTrue(notice.called and window.winfo_exists())
            wait()
            self.assertFalse(failure.called, failure.call_args)
            self.assertEqual(len(callbacks), 1)
            self.assertEqual(window.report["failedFrames"], 1)
            self.assertEqual(len(project.products), 4)
            self.assertEqual(window.table.set("3", "status"), "失败")
            self.assertTrue(window.image and window.preview_source == str(callbacks[0]))
            self.assertEqual(float(window.progress["value"]), 1)
            window.table.selection_set("3")
            parent.update()
            self.assertIn("RegistrationInsufficientStars", window.details.get())
            window.only()
            window.run()
            wait()
            self.assertTrue(warning.called)
            self.assertEqual(len(callbacks), 1)
            window.table.selection_set("2")
            window.only()
            window.include.set(False)
            window.format.set("TIFF")
            window.run()
            wait()
            self.assertFalse(failure.called, failure.call_args)
            self.assertEqual(len(callbacks), 2)
            self.assertNotEqual(callbacks[0].parent, callbacks[1].parent)
            self.assertEqual(callbacks[1].suffix, ".tiff")
            self.assertEqual(len(project.products), 6)
            package = self.root / "workspace.photonstack"
            project.save(package, self.worker.defaults)
            self.assertEqual(len(Project.open(package).products), 6)

            window.tolerance.set("nan")
            window.run()
            wait()
            self.assertIn("容差", failure.call_args.args[1])
            self.assertEqual(window.table.set("2", "status"), "未完成")
            self.assertEqual(len(callbacks), 2)

            def broken_poll(_finished):
                raise ValueError("进度更新失败")

            finished = []
            window.submit(lambda: "已完成", finished.append, on_poll=broken_poll)
            wait()
            self.assertIn("进度更新失败", failure.call_args.args[1])
            self.assertEqual(finished, ["已完成"])
            window.close()
            self.assertFalse(window.winfo_exists())


if __name__ == "__main__":
    unittest.main()
