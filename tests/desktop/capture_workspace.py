"""Optional macOS visual QA of the portable desktop. No screen capture or user files."""
import ctypes
import math
import os
from pathlib import Path
import random
import runpy
import subprocess
import sys
import tempfile
import time
from tkinter import Tk, filedialog, messagebox
from unittest.mock import patch

from test_worker import Worker, digest
import edit_jobs

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "cli"))


def lights(folder, worker):
    """A deterministic RGB sky with a diffuse spiral and subpixel-sized stars."""
    with patch.object(sys, "argv", [__file__, str(worker.executable)]):
        from test_channels import write

    width, height = 480, 320
    stars = random.Random(304)
    pixels = [[], [], []]
    for y in range(height):
        for x in range(width):
            dx, dy = x - width / 2, y - height / 2
            u, v = dx - .55 * dy, (dy + .55 * dx) * 2.1
            r = math.hypot(u, v)
            arm = math.cos(2 * math.atan2(u, v) - 6 * math.log(1 + r / 44))
            disc = math.exp(-r / 72) * (.65 + .35 * arm)
            core = math.exp(-r / 22)
            for plane, a, b in zip(pixels, (.095, .14, .25), (.85, .57, .28)):
                plane.append(.009 + a * disc + b * core)
    for _ in range(530):
        x, y = stars.randrange(5, width - 5), stars.randrange(5, height - 5)
        flux = .02 + stars.random() ** 5
        for plane in pixels:
            color = stars.uniform(.55, 1)
            for j in range(-4, 5):
                for i in range(-4, 5):
                    plane[(y+j)*width+x+i] += flux * color * math.exp(-(i*i+j*j) / (1 + 3 * flux))
    paths = [folder / f"星系 {i+1:02d}.fits" for i in range(6)]
    for path in paths:
        samples = [x + stars.uniform(-.002, .002) for plane in pixels for x in plane]
        write(path, samples, width, height, {"NAXIS": 3, "NAXIS3": 3})
    return paths


def capture(root, worker, folder, out):
    desktop = HERE.parents[1] / "apps/PhotonStackDesktop/PhotonStack.pyw"
    library = folder / "snapshot.dylib"
    subprocess.run(["clang", "-dynamiclib", "-fobjc-arc", "-framework", "AppKit",
                    HERE / "capture_window.m", "-o", library], check=True)
    bridge = ctypes.CDLL(str(library))
    if not bridge.isolateWorkspace():
        raise RuntimeError("Could not isolate the test window")
    root.attributes("-alpha", 0)
    app = runpy.run_path(str(desktop))["Workspace"](root, worker)
    docs, errors = app.documents, []
    root.report_callback_exception = lambda _type, error, _trace: errors.append(error)

    def wait(target=app):
        deadline = time.monotonic() + 60
        while True:
            root.update()
            if errors:
                raise errors[0]
            if not target.busy:
                return
            if time.monotonic() > deadline:
                raise TimeoutError(target.status.get())
            time.sleep(.01)

    def snapshot(name, window=root):
        for _ in range(5):
            root.update()
            time.sleep(.02)
        path = out / name
        status = bridge.saveWindow(window.title().encode(), bytes(path))
        if status or path.stat().st_size < 10000:
            raise RuntimeError(f"Could not capture {name} ({status})")
        print(name, path.stat().st_size, digest(path).hex())

    paths = lights(folder, worker)
    original = list(map(digest, paths))
    settings = {**worker.defaults, "registration.mode": "none", "selection.apply": "off",
                "develop.enabled": "on", "develop.stellar-balance": "off"}
    app.load(paths, settings)
    app.backend.set("cpu")
    root.deiconify()
    wait()
    with patch.object(filedialog, "askdirectory", return_value=str(folder)):
        for action in ("analyze", "stack"):
            app.run(action)
            wait()
    assert app.report["analysisReused"] and app.report["selectedCount"] == len(paths)
    app.groups.current(list(app.groups["values"]).index("堆栈"))
    app.groups.event_generate("<<ComboboxSelected>>")
    app.frames.selection_set("2")
    app.thumbnail()
    wait()
    assert app.preview and app.preview_source == str(paths[2])
    snapshot("01-workspace.png")
    package = folder / "星系处理.photonstack"
    with patch.object(filedialog, "asksaveasfilename", return_value=str(package)):
        docs.save()
        wait()
    docs.read(package)
    wait()
    assert app.frames.selection() == ("2",) and len(app.records) == len(paths)
    docs.outputs.current(docs.names.index(Path(app.report["developed"]).as_posix()))
    docs.view()
    wait()
    docs.edit()
    editor = docs.tool
    editor.attributes("-alpha", 0)
    wait(editor)
    editor.tools.current(list(edit_jobs.OPERATIONS).index("curves"))
    editor.configure_fields()
    editor.values["points"].set("0:0,0.45:0.62,1:1")
    edited = folder / "曲线.tiff"
    with patch.object(filedialog, "asksaveasfilename", return_value=str(edited)):
        editor.save()
        wait(editor)
    editor.back.invoke()
    wait(editor)
    assert editor.preview_source != edited
    editor.forward.invoke()
    wait(editor)
    assert editor.image and editor.preview_source == edited
    snapshot("02-editor.png", editor)
    editor.close()
    docs.replay()
    replay = docs.tool
    replay.attributes("-alpha", 0)
    wait(replay)
    result = folder / "曲线重放.tiff"
    with patch.object(filedialog, "asksaveasfilename", return_value=str(result)):
        replay.save()
        wait(replay)
    assert replay.image and digest(edited) == digest(result)
    snapshot("03-replay.png", replay)
    replay.close()
    docs.save()
    wait()
    docs.read(package)
    wait()
    app.groups.current(list(app.groups["values"]).index("显影"))
    app.groups.event_generate("<<ComboboxSelected>>")
    docs.outputs.current(docs.names.index(result.as_posix()))
    docs.view()
    wait()
    assert len(docs.revisions) == 2 and digest(app.preview_source) == digest(edited)
    assert original == list(map(digest, paths))
    snapshot("04-reopened.png")
    print("6 originals verified, 2 revisions, replay SHA-256", digest(edited).hex())
    app.jobs.shutdown()


def main():
    if sys.platform != "darwin" or len(sys.argv) != 3:
        raise SystemExit("macOS: capture_workspace.py WORKER NEW_SCREENSHOT_DIRECTORY")
    out = Path(sys.argv[2]).resolve()
    out.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="PhotonStack-") as temp, \
            patch.dict(os.environ, {"HOME": temp, "TMPDIR": temp}), \
            patch.object(messagebox, "showerror", side_effect=AssertionError("unexpected error dialog")), \
            patch.object(messagebox, "askyesno", side_effect=AssertionError("unexpected confirmation")):
        root = Tk()
        root.withdraw()
        try:
            capture(root, Worker(sys.argv[1]), Path(temp).resolve(), out)
        finally:
            root.destroy()


if __name__ == "__main__":
    main()
