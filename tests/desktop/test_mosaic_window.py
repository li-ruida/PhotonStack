"""Exercise panel identity, ordering, rendering and re-opening with the real Tk client."""
import json
from pathlib import Path
import runpy
import sys
import tempfile
import time
from tkinter import Tk, filedialog, messagebox
from unittest.mock import patch

from test_worker import Worker, digest
from project import Project

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import read, write


def main():
    desktop = Path(__file__).resolve().parents[2] / "apps/PhotonStackDesktop/PhotonStack.pyw"
    root = Tk()
    root.withdraw()
    worker = Worker(sys.argv[1])
    app = runpy.run_path(str(desktop))["Workspace"](root, worker)
    docs, errors = app.documents, []
    root.report_callback_exception = lambda _kind, error, _trace: errors.append(error)

    def wait():
        deadline = time.monotonic() + 60
        while True:
            root.update()
            if errors:
                raise errors[0]
            if not docs.tool.busy:
                return
            if time.monotonic() > deadline:
                raise TimeoutError(docs.tool.status.get())
            time.sleep(.01)

    with tempfile.TemporaryDirectory(prefix="星空拼接 ") as temp, \
            patch.object(messagebox, "showerror", side_effect=lambda *a, **kw: errors.append(AssertionError(a))), \
            patch.object(messagebox, "askyesno", return_value=False):
        folder = Path(temp).resolve()
        left, right, result = [folder / f"{name}.fits" for name in ("东", "西", "星图")]
        for p, offset in [(left, -7), (right, 12)]:
            write(p, [offset + i / 4096 for i in range(96*64)], 96, 64)
        before = list(map(digest, [left, right]))
        project = Project([left, right])
        a, b = project.data["assets"]
        a.update(role="mosaic", recoverySHA256=before[0].hex())
        b.update(recoverySHA256=before[1].hex())
        project.data.update(mosaicWorkflow=True, mosaicPanelOrder=[b["id"], a["id"]])
        docs.start(project, project.settings(worker.defaults), [])
        assert not app.inputs and "2 块面板" in app.status.get()
        docs.mosaic()
        tool = docs.tool
        assert [Path(p.path) for p in tool.panels] == [right, left]
        tool.move(1)
        assert [p.digest for p in tool.panels] == [h.hex() for h in before]
        linked = left.rename(folder / "移动后.fits")
        tool.table.selection_set("0")
        with patch.object(filedialog, "askopenfilename", return_value=str(linked)):
            tool.reconnect()
            wait()
        assert tool.panels[0].path == str(linked)
        assert project.mosaic_inputs == list(map(str, (right, linked)))
        tool.single()
        wait()
        assert tool.image and tool.preview_source == linked
        tool.fields["alignment"].set("手动")
        tool.fields["exposure-match"].set("关")
        tool.fields["blend"].set("平均")
        with patch.object(filedialog, "asksaveasfilename", return_value=str(result)):
            tool.apply.invoke()
            wait()
        assert tool.image and tool.preview_source == result
        assert "192 × 64" in tool.status.get() and len(tool.table.get_children()) == 2
        params = project.data["artifacts"][-1]["parameters"]
        assert params["mosaicOutputSHA256"] == digest(result).hex()
        assert [p["path"] for p in json.loads(params["mosaicInputsV1"])] == [str(linked), str(right)]
        assert params["alignment"] == "manual" and params["preview-width"] == "0"
        _, planes = read(result)
        for y in range(64):
            for x in range(192):
                expected = (-7 if x < 96 else 12) + (y*96+x%96) / 4096
                assert planes[0][y*192+x] == expected
        tool.remove()
        assert tool.apply.instate(["disabled"])
        tool.restore()
        assert tool.apply.instate(["!disabled"]) and Path(tool.panels[0].path) == right
        tool.fields["alignment"].set("自动")
        tool.previous()
        assert tool.fields["alignment"].get() == "手动" and Path(tool.panels[0].path) == linked
        assert [p.digest for p in tool.panels] == [h.hex() for h in before]
        tool.close()
        package = folder / "星图.photonstack"
        project.save(package, app.values_now())
        result.unlink()
        restored = Project.open(package)
        assert restored.mosaic_inputs == [str(right), str(linked)]
        assert restored.data["artifacts"][-1]["parameters"] == params
        assert digest(next(iter(restored.products.values())).checked()).hex() == params["mosaicOutputSHA256"]
        assert list(map(digest, [linked, right])) == before and not errors
    app.close()
    print("mosaic_window OK")


if __name__ == "__main__":
    main()
