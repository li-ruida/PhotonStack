"""Exercise the Tk layer workflow, verified inputs and project round trips."""
from copy import deepcopy
import json
from pathlib import Path
import runpy
import sys
import tempfile
import time
from tkinter import Tk, filedialog, messagebox
from unittest.mock import patch

from test_worker import Worker, digest
from journal import new_id
from relink import evidence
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

    with tempfile.TemporaryDirectory(prefix="星空合成 ") as temp, \
            patch.object(messagebox, "showerror", side_effect=lambda *a, **kw: errors.append(AssertionError(a))), \
            patch.object(messagebox, "askyesno", return_value=True):
        folder = Path(temp).resolve()
        base, front, mask, result = [folder / (name + ".fits") for name in ("主片", "星点", "蒙版", "显示图")]
        paths = (base, front, mask)
        for p, v in zip(paths, (.25, .75, .5)):
            write(p, [v] * (96 * 64), 96, 64)
        originals = list(map(digest, paths))
        project = Project([base, front])
        for asset, identity in zip(project.lights, originals):
            asset["recoverySHA256"] = identity.hex()
            project.data["layers"].append(dict(id=new_id(), kind="baseImage", name=asset["originalURL"].split("/")[-1],
                                               inputURL=asset["originalURL"], parameters={"assetID": asset["id"]}))
        project.data["layers"][-1].update(blendMode="multiply", isVisible=False, maskArtifactID=new_id())
        native = deepcopy(project.data["layers"])
        docs.start(project, project.settings(worker.defaults), [])
        docs.composite()
        tool = docs.tool
        assert tool.table.get_children() == ("1", "0")
        tool.table.selection_set("1")
        wait()
        assert tool.fields["mode"].get() == "正片叠底" and not tool.fields["visible"].get()
        tool.fields["visible"].set(True)
        try:
            tool.run(True)
        except ValueError:
            pass
        else:
            raise AssertionError("An unavailable mask was ignored")
        with patch.object(filedialog, "askopenfilename", return_value=str(mask)):
            tool.replace_source(True)
        tool.fields["opacity"].set(".5")
        tool.fields["mode"].set("滤色")
        tool.move(1)
        assert tool.rows[0].source.path == front and tool.rows[0].mask.path == mask
        tool.move(-1)
        tool.run(True)
        wait()
        assert tool.image and not project.data["artifacts"]
        assert tool.rows[1].mask.digest == originals[2].hex()
        write(mask, [.25] * (96*64), 96, 64)
        changed = folder / "已更换.fits"
        with patch.object(filedialog, "asksaveasfilename", return_value=str(changed)):
            tool.run()
            with patch.object(messagebox, "showerror") as conflict:
                wait()
                assert conflict.called and not changed.exists() and not project.data["artifacts"]
        write(mask, [.5] * (96*64), 96, 64)
        tool.fields["invert"].set(True)
        assert not tool.image
        with patch.object(filedialog, "asksaveasfilename", return_value=str(result)):
            tool.save.invoke()
            wait()
        assert tool.image and tool.preview_source == result
        assert "96 × 64" in tool.status.get() and project.data["layers"] == native
        head, planes = read(result)
        assert head["PSCOLOR"] == "'SRGB-DISPLAY'"
        assert set(planes[0]) == {.390625} and set(planes[-1]) == {1}
        params = project.data["artifacts"][-1]["parameters"]
        assert params["compositeOutputSHA256"] == digest(result).hex()
        assert json.loads(params["compositeInputsV1"])[1]["mask"]["sha256"] == originals[2].hex()
        assert evidence(project.data)[mask.as_posix()] == originals[2].hex()
        tool.remove()
        tool.previous()
        assert len(tool.rows) == 2 and tool.rows[1].invert and tool.rows[1].mask.path == mask
        tool.close()
        package = folder / "图层工程.photonstack"
        project.save(package, app.values_now())
        result.unlink()
        restored = Project.open(package)
        assert restored.data["layers"] == native and restored.data["artifacts"][-1]["parameters"] == params
        assert digest(next(iter(restored.products.values())).checked()).hex() == params["compositeOutputSHA256"]
        assert list(map(digest, paths)) == originals and not errors
        moved = base.rename(folder / "移动后.fits")
        restored.relink(0, moved)
        docs.start(restored, restored.settings(worker.defaults), [])
        docs.composite()
        docs.tool.previous()
        assert docs.tool.rows[0].source.path == moved
        with patch.object(filedialog, "asksaveasfilename", return_value=str(folder / "重放.fits")):
            docs.tool.run()
            wait()
        assert digest(folder / "重放.fits").hex() == params["compositeOutputSHA256"]
        docs.tool.close()
        app.close()
    print("composite_window OK")


if __name__ == "__main__":
    main()
