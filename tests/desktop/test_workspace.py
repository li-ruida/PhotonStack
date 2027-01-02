"""Exercise the actual Tk event loop and worker without interactive dialogs."""
from concurrent.futures import Future
from pathlib import Path
import runpy
from statistics import median
import sys
import tempfile
import time
from tkinter import Tk, filedialog, messagebox
from unittest.mock import patch

from test_worker import Worker, digest, light
from tool_window import LatestProgress, watch_task


def benchmark_marks(app, directory):
    """Optional A/B of a single edit with and without rebuilding the entire Tk table."""
    app.load([directory / f"frame-{i}.fit" for i in range(5000)], app.worker.defaults)
    app.root.update()
    app.frames.selection_set("1431")
    for rebuild in (True, False, False, True):
        elapsed = []
        for i in range(11):
            start = time.perf_counter()
            app.decide("reject" if i % 2 else "keep")
            if rebuild:
                app.refresh(keep=True)
            app.root.update_idletasks()
            elapsed.append(1000 * (time.perf_counter() - start))
            assert app.frames.set("1431", "manual") == ("排除" if i % 2 else "保留")
        print("full refresh" if rebuild else "changed rows", f"{median(elapsed[1:]):.3f} ms")
    app.values["selection.overrides"].set("")


def task_lifecycle():
    class Timer:
        def after(self, delay, callback):
            self.delay, self.poll = delay, callback

    timer = Timer()
    future, progress, next_progress = Future(), LatestProgress(), LatestProgress()
    outcomes = []

    def broken_poll(_):
        assert progress.take() == 9999
        assert progress.take() is None
        raise RuntimeError("display failed")

    for i in range(10000):
        progress.put(i)
    watch_task(timer, future, outcomes.append, broken_poll, preview=True)
    assert timer.delay < 50
    timer.poll()
    assert not outcomes
    future.set_result(True)
    progress.put("last event of old job")
    timer.poll()
    assert len(outcomes) == 1 and str(outcomes[0]) == "display failed"
    assert next_progress.take() is None
    next_progress.put("final")
    watch_task(timer, future, outcomes.append, lambda done: outcomes.append((done, next_progress.take())))
    timer.poll()
    assert outcomes[1:] == [(True, "final"), None]


def main():
    task_lifecycle()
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
        temp = str(Path(temp).resolve())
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
        try:
            app.load([paths[0], paths[0]], app.worker.defaults)
            raise AssertionError("duplicate input accepted")
        except ValueError:
            assert values == app.values_now() and app.inputs == list(map(str, paths))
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
        with patch.object(app.worker, "thumbnail", side_effect=ValueError("preview failed")):
            app.thumbnail()
            app.frames.selection_set("2")
            wait()
            assert "已切换亮场" in app.status.get() and not app.preview
            app.thumbnail()
            try:
                wait()
                raise AssertionError("current preview failure was swallowed")
            except ValueError as error:
                assert str(error) == "preview failed" and not app.busy
                assert errors.pop() is error
        app.frames.selection_set("1")
        with patch.object(app.frames, "delete", side_effect=AssertionError("rebuilt frame list")):
            app.decide("reject")
            app.decide("reference")
            assert app.frames.set("1", "manual") == "★ 排除"
            app.values["registration.reference"].set("2")
            assert app.frames.set("2", "manual") == "★ 自动"
            app.values["registration.reference"].set("-1")
            assert app.frames.set("2", "manual") == "自动"
        assert app.frames.set("1", "manual") == "排除"
        app.decide("auto")
        assert app.values_now() == values

        with patch.object(filedialog, "askdirectory", return_value=temp), patch.object(messagebox, "showwarning"):
            app.load([*paths, Path(temp) / "missing.fit"], values)
            app.run("preflight")
            wait()
            assert "无法估算" in app.status.get()
            app.load(paths, values)
            for action in ("preflight", "analyze", "stack"):
                app.run(action)
                wait()
            assert app.report["analysisReused"] and app.report["selectedCount"] == len(paths)
            with patch.object(filedialog, "askopenfilename", return_value=app.report["master"]):
                app.run("finish")
                wait()
        assert list(Path(temp).glob("PhotonStack-finish-*/developed.tiff"))
        package = Path(temp) / "星云.photonstack"
        with patch.object(filedialog, "asksaveasfilename", return_value=str(package)):
            app.documents.save()
            wait()
        assert len(app.documents.revisions) == 1
        assert len(app.documents.names) >= 5
        app.documents.outputs.current(0)
        app.documents.view()
        wait()
        assert app.preview and "Products" in app.preview_source
        app.frames.selection_set("3")
        app.decide("keep")
        app.documents.save()
        wait()
        assert len(app.documents.revisions) == 2
        app.documents.versions.current(1)
        app.documents.restore()
        wait()
        assert not app.values["selection.overrides"].get()
        with patch.object(app, "refresh", wraps=app.refresh) as refresh:
            app.documents.read(package)
            wait()
            assert refresh.call_count == 1
        assert app.frames.selection() == ("3",)
        assert len(app.records) == len(paths)
        assert app.values["selection.overrides"].get().split(",")[3] == "keep"
        assert list(map(digest, paths)) == before
        if "--benchmark" in sys.argv:
            benchmark_marks(app, Path(temp))
        app.close()


if __name__ == "__main__":
    main()
