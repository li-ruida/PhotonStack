"""Exercise the actual Tk event loop and worker without interactive dialogs."""
from pathlib import Path
import runpy
import sys
import tempfile
import time
from tkinter import Tk, filedialog, messagebox
from unittest.mock import patch

from test_worker import Worker, digest, light


def main():
    desktop = Path(__file__).resolve().parents[2] / "apps/PhotonStackDesktop/PhotonStack.pyw"
    workspace = runpy.run_path(str(desktop))["Workspace"]
    root = Tk()
    root.withdraw()
    app = workspace(root, Worker(sys.argv[1]))
    errors = []
    root.report_callback_exception = lambda _type, error, _trace: errors.append(error)

    def wait():
        deadline = time.monotonic() + 30
        while True:
            root.update()
            if errors:
                raise errors[0]
            if not app.busy:
                break
            if time.monotonic() > deadline:
                raise TimeoutError(app.status.get())
            time.sleep(.01)
        assert app.groups.instate(["readonly", "!disabled"])

    with tempfile.TemporaryDirectory(prefix="PhotonStack 工作台 ") as temp:
        paths = [Path(temp) / f"亮场 {i}.fit" for i in range(6)]
        for i, path in enumerate(paths):
            light(path, i)
        before = list(map(digest, paths))
        values = {**app.worker.defaults, "registration.mode": "none", "selection.measure-stars": "off",
                  "selection.apply": "off", "selection.sample-side": "32", "develop.enabled": "on", "develop.stellar-balance": "off"}
        app.load(list(map(str, paths)), values)
        for i in range(len(app.groups["values"])):
            app.groups.current(i)
            app.groups.event_generate("<<ComboboxSelected>>")
            root.update()
        assert values == app.values_now()
        app.thumbnail()
        assert app.groups.instate(["disabled"])
        wait()
        assert app.preview and app.preview_source == str(paths[0])
        app.frames.selection_set("2")
        root.update()
        assert not app.preview
        app.thumbnail()
        app.frames.selection_set("1")
        wait()
        assert not app.preview

        with patch.object(filedialog, "askdirectory", return_value=temp), patch.object(messagebox, "showwarning"):
            for action in ("preflight", "analyze", "stack"):
                app.run(action)
                wait()
            assert app.report["analysisReused"] and app.report["selectedCount"] == len(paths)
            with patch.object(filedialog, "askopenfilename", return_value=app.report["master"]):
                app.run("finish")
                wait()
        assert list(Path(temp).glob("PhotonStack-finish-*/developed.tiff"))
        assert list(map(digest, paths)) == before
        app.close()


if __name__ == "__main__":
    main()
