"""Drive the workspace menus and edit a scientific FITS through the real worker."""
from pathlib import Path
import runpy
import sys
import tempfile
import time
from tkinter import Tk, filedialog, messagebox
from unittest.mock import patch

from test_worker import Worker, digest
import edit_jobs
from project import Project

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import read, write


def main():
    desktop = Path(__file__).resolve().parents[2] / "apps/PhotonStackDesktop/PhotonStack.pyw"
    root = Tk()
    root.withdraw()
    app = runpy.run_path(str(desktop))["Workspace"](root, Worker(sys.argv[1]))
    docs = app.documents
    errors = []
    root.report_callback_exception = lambda _kind, error, _trace: errors.append(error)

    def wait(target):
        deadline = time.monotonic() + 45
        while True:
            root.update()
            if errors:
                raise errors[0]
            if not target.busy:
                return
            if time.monotonic() > deadline:
                raise TimeoutError(target.status.get())
            time.sleep(.01)

    def select(operation):
        tool.tools.current(list(edit_jobs.OPERATIONS).index(operation))
        tool.configure_fields()
        assert set(tool.values) == {f.key for f in edit_jobs.fields(operation)}

    def save(target):
        with patch.object(filedialog, "asksaveasfilename", return_value=str(target)):
            tool.apply.invoke()
            wait(tool)

    with tempfile.TemporaryDirectory(prefix="PhotonStack 单图 ") as directory, \
            patch.object(messagebox, "showerror", side_effect=lambda *a, **kw: errors.append(AssertionError(a))):
        folder = Path(directory).resolve()
        source = folder / "科学 FITS.fits"
        samples = [i * .125 - 2 for i in range(96 * 64)]
        write(source, samples, 96, 64)
        before = digest(source)
        docs.edit()
        tool = docs.tool
        with patch.object(filedialog, "askopenfilename", return_value=str(source)):
            tool.choose()
        with patch.object(messagebox, "showinfo") as blocked:
            assert not docs.can_replace() and blocked.called
        wait(tool)
        assert tool.image and tool.preview_source == source and tool.back.instate(["disabled"])
        for operation in edit_jobs.OPERATIONS:
            select(operation)
        select("crop")
        tool.values["width"].set("40")
        tool.values["height"].set("20")
        cropped = folder / "stars.fits"  # A user-specified name is not a star-layer bundle.
        save(cropped)
        assert read(cropped)[1][0] == tuple(samples[y * 96 + x] for y in range(20) for x in range(40))
        assert tool.image and tool.preview_source == cropped
        assert docs.project.data["artifacts"][0]["kind"] == "editedImage"
        tool.back.invoke()
        wait(tool)
        assert tool.preview_source == source
        tool.forward.invoke()
        wait(tool)
        assert tool.preview_source == cropped
        select("export")
        integer = folder / "显示副本.tiff"
        with patch.object(messagebox, "askyesno", return_value=False) as decision:
            save(integer)
            assert decision.call_count == 1 and not integer.exists() and len(docs.names) == 1
        with patch.object(messagebox, "askyesno", return_value=True) as decision:
            save(integer)
            assert decision.call_count == 1 and integer.is_file() and tool.preview_source == cropped
        select("fits-original")
        copy = folder / "未改写.fts"
        save(copy)
        assert digest(copy) == digest(cropped)
        tool.close()
        package = folder / "编辑.photonstack"
        with patch.object(filedialog, "asksaveasfilename", return_value=str(package)):
            docs.save()
            wait(app)
        restored = Project.open(package)
        assert sorted(digest(p.checked()) for p in restored.products.values()) == sorted(
            map(digest, [cropped, integer, copy]))
        parameters = [a["parameters"] for a in restored.data["artifacts"]]
        assert [p["singleImageOperation"] for p in parameters] == ["crop", "export", "fits-original"]
        assert parameters[0]["width"] == "40" and parameters[1]["bit-depth"] == "16"
        assert not restored.data["editGraph"]["operations"] and not restored.lights
        docs.project = restored
        docs.replay()
        tool = docs.tool
        assert len(tool.steps) == 1 and tool.values["width"].get() == "40"
        tool.toggle()
        assert tool.apply.instate(["disabled"])
        tool.toggle()
        tool.values["width"].set("27")
        saved = folder / "重放新分支.fits"
        save(saved)
        assert tool.image and tool.preview_source == saved
        assert len(tool.history.targets) == 2
        assert int(read(saved)[0]["NAXIS1"]) == 27 and int(read(cropped)[0]["NAXIS1"]) == 40
        assert tool.values["width"].get() == "27"
        tool.targets.current(0)
        tool.load()
        assert tool.values["width"].get() == "40"
        tool.close()
        app.load([source, cropped], {**app.worker.defaults, "registration.reference": "1"})
        docs.register()
        assert docs.tool.ref.current() == 1
        docs.tool.close()
        app.frames.selection_set("0")
        docs.edit()
        wait(docs.tool)
        assert docs.tool.preview_source == source
        docs.tool.close()
        assert digest(source) == before and not errors
    app.close()


if __name__ == "__main__":
    main()
