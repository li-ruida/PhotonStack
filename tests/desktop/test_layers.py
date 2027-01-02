"""Supply the installed CLI path. Add --tk to exercise the window as well."""
import json
import math
from pathlib import Path
import sys
import tempfile
import threading
import time
from unittest.mock import patch

from test_worker import Worker, digest
import layers_jobs as jobs

# Reuse the CLI tests' independent binary readers and image generators.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_channels import read, write
with patch.object(sys, "argv", [__file__, sys.argv[1]]):
    from test_star_layers import tiff


def fails(function, *args):
    try:
        function(*args)
    except ValueError as error:
        assert str(error)
        return
    raise AssertionError(f"Expected failure for {function.__name__}")


def linear(worker, root):
    source, removed = root / "线性母片.fit", root / "无星图.fits"
    values = [i * .25 - 32 for i in range(24 * 20)]
    values[0] = math.nan
    nebula = [v + 3 if i % 4 else v - 7 for i, v in enumerate(values)]
    for path, plane in ((source, values), (removed, nebula)):
        write(path, plane, 24, 20, {"BUNIT": "'mJy'", "PSCOLOR": "'Linear'"})
    before = [digest(source), digest(removed)]
    folder = root / "星点图层"
    layers = jobs.split(worker, folder, source, removed)
    assert layers.report["negativeSamples"] > 0 and layers.report["reconstructionError"] == 0
    assert {layers.path, *layers.companions} == set(folder.iterdir())
    assert sorted(p.name for p in layers.previews) == sorted(jobs.LAYER_PREVIEWS)
    assert jobs.linear_layers(folder)
    identity = jobs.render(worker, root / "中性", folder, {})
    assert identity.report["identity"] and digest(identity.path) == before[0]
    prior = digest(identity.path)
    fails(jobs.render, worker, identity.path.parent, folder, {"stars-ev": 1})
    assert digest(identity.path) == prior
    adjusted = jobs.render(worker, root / "提亮", folder, {"stars-ev": -1, "nebula-ev": 1})
    settings = jobs.load_settings(adjusted.path.parent / "recipe.json", True)
    assert "nebula-gamma" not in settings
    assert digest(jobs.render(worker, root / "再现", folder, settings).path) == digest(adjusted.path)
    session = root / "session.json"
    recipe = dict(version=1, starsEV=-1, nebulaEV=1, starsSaturation=1, nebulaSaturation=1, nebulaGamma=1)
    session.write_text(json.dumps(dict(version=1, recipe=recipe)), encoding="utf-8")
    assert jobs.load_settings(session, True) == settings
    header, planes = read(adjusted.path)
    assert header["BUNIT"].strip("' ") == "mJy" and math.isnan(planes[0][0]) and planes[3][0] == 0
    for i in range(1, len(values)):
        assert planes[0][i] == 2 * nebula[i] + .5 * (values[i] - nebula[i])
    for invalid in ({"nebula-gamma": 1.1}, {"stars-ev": "nan"}, {"nebula-saturation": "3.001"}):
        fails(jobs.render, worker, root / "错误参数", folder, invalid)
    assert not (root / "错误参数").exists()

    prepared = jobs.prepare(worker, root / "准备", source)
    # A pass-through prediction checks the unit conversion and mask, without requiring an external model.
    restored = jobs.split(worker, root / "还原", prepared.path.parent, prepared.path, True)
    _, planes = read(restored.path.parent / "starless.fits")
    assert math.isnan(planes[0][0]) and planes[3][0] == 0
    assert max(abs(a - b) for a, b in zip(planes[0][1:], values[1:])) <= 1e-5
    assert [digest(source), digest(removed)] == before
    with layers.path.open("ab") as out:
        out.write(b"changed")
    fails(jobs.render, worker, root / "损坏图层", folder, {})
    assert not (root / "损坏图层").exists()
    return source, removed


def display(worker, root):
    source, removed = root / "显影.tiff", root / "显影 无星.tif"
    pixels = [1000 + (i * 5317) % 62000 for i in range(16 * 12 * 3)]
    tiff(source, 16, 12, pixels)
    tiff(removed, 16, 12, [p + 600 if i % 6 == 0 else p // 2 for i, p in enumerate(pixels)])
    original = digest(source)
    assert jobs.prepare(worker, root / "准备显示", source).path.name == "input.tiff"
    folder = root / "显示图层"
    layers = jobs.split(worker, folder, source, removed)
    assert layers.report["negativeSamples"] and not jobs.linear_layers(folder)
    worker.query("convert", "--input", source, "--output", root / "基准.fits")
    reference = read(root / "基准.fits")[1]
    neutral = jobs.render(worker, root / "无调整", folder, {})
    actual = read(neutral.path)[1]
    assert max(abs(a - b) for i in range(3) for a, b in zip(reference[i], actual[i])) <= 8e-8
    gamma = jobs.render(worker, root / "曲线", folder, {"nebula-gamma": 2, "stars-ev": -1})
    stars, nebula = (read(folder / p)[1] for p in ("stars.fits", "starless.fits"))
    adjusted = read(gamma.path)[1]
    for c in range(3):
        for s, n, v in zip(stars[c], nebula[c], adjusted[c]):
            assert abs(.5 * s + math.sqrt(n) - v) <= 1.2e-7
    assert digest(source) == original
    fails(jobs.load_settings, gamma.path.parent / "recipe.json", True)
    fails(jobs.split, worker, root / "混用", source, root / "基准.fits")
    return source, removed


def channels(worker, root):
    values = {}
    for k, name in enumerate(("R", "G", "B", "L", "Ha", "OIII", "SII")):
        values[name] = [10 + (k + 1) * i * .125 for i in range(48)]
        write(root / (name + ".fits"), values[name])
    for preset, (names, expressions) in jobs.PRESETS.items():
        sources = {s: str(root / (s + ".fits")) for s in names}
        fails(jobs.compose, worker, root / preset, sources, expressions, False)
        result = jobs.compose(worker, root / preset, sources, expressions, True)
        _, planes = read(result.path)
        if preset == "LRGB":
            for i, target in enumerate(values["L"]):
                assert abs(sum(planes[c][i] * w for c, w in enumerate((.2126, .7152, .0722))) - target) < 1e-5
        else:
            assert planes[:3] == [tuple(values[s]) for s in expressions]
        verified = jobs.open_channels(worker, result.path.parent / "recipe.txt")
        replay = jobs.compose(worker, root / (preset + "-重放"), sources, expressions, True, verified)
        assert digest(replay.path) == digest(result.path)
        assert {result.path, *result.companions} == set(result.path.parent.iterdir())
    # Keep the verified source and digest, but give the recipe a different
    # spelling of its parent, as can happen with Windows short directory names.
    recipe = root / "HOO/recipe.txt"
    previous = jobs.open_channels(worker, recipe)
    original = next(s["path"] for s in previous["sources"] if s["name"] == "Ha")
    other_name = str(root / "HOO" / ".." / "Ha.fits")
    def quote(name):
        return json.dumps(name, ensure_ascii=False)

    saved = recipe.read_text(encoding="utf-8")
    assert quote(original) in saved
    recipe.write_text(saved.replace(quote(original), quote(other_name)), encoding="utf-8")
    sources = {k: str(root / (k + ".fits")) for k in ("Ha", "OIII")}
    expressions = jobs.PRESETS["HOO"][1]
    # A changed recipe still requires reopening, even if the image is unchanged.
    fails(jobs.compose, worker, root / "stale", sources, expressions, True, previous)
    verified = jobs.open_channels(worker, recipe)
    assert verified["sources"] != previous["sources"]
    replay = jobs.compose(worker, root / "alias", sources, expressions, True, verified)
    assert digest(replay.path) == digest(recipe.parent / "RGB.fits")
    copy = root / "copy.fits"
    copy.write_bytes(Path(sources["Ha"]).read_bytes())
    fails(jobs.compose, worker, root / "copy", dict(sources, Ha=str(copy)), expressions, True, verified)
    write(root / "SII.fits", [0] * 48)
    fails(jobs.open_channels, worker, root / "SHO/recipe.txt")


def window(worker, root, source, removed, display_source, display_removed):
    from tkinter import Tk, filedialog, messagebox
    from layers import open_layers

    errors, products = [], []
    parent = Tk()
    parent.withdraw()
    parent.report_callback_exception = lambda _, error, trace: errors.append(error)

    def receive(path, label, companions):
        assert threading.current_thread() == threading.main_thread()
        assert path.exists() and label and all(p.is_file() for p in companions)
        products.append(path)

    tool = open_layers(parent, worker, source, receive)
    tool.withdraw()
    tool.output.set(str(root))

    def wait(expect_error=False):
        deadline = time.monotonic() + 30
        while tool.busy:
            parent.update()
            if errors:
                raise errors[0]
            if time.monotonic() >= deadline:
                raise TimeoutError(tool.status.get())
            time.sleep(.01)
        assert error_dialog.called == expect_error, error_dialog.call_args
        error_dialog.reset_mock()
        if not expect_error:
            assert tool.image and tool.preview_source.is_file()

    try:
        with patch.object(messagebox, "showerror") as error_dialog:
            with patch.object(filedialog, "askopenfilename", return_value=str(removed)):
                tool.choose_starless()
            tool.split()
            with patch.object(messagebox, "showinfo") as alert:
                tool.close()
                assert alert.called and tool.winfo_exists()
            wait()
            assert tool.gamma.instate(["disabled"]) and products[-1].name == "stars.fits"
            tool.views.current(1)
            tool.show_preview()
            wait()
            assert tool.preview_source.name == "starless-preview.tiff"
            tool.render()
            wait()
            assert digest(products[-1]) == digest(source)
            first_layer = products[0]
            with patch.object(filedialog, "askopenfilename", return_value=str(display_source)):
                tool.choose_original()
            assert not tool.starless.get()
            tool.starless.set(str(display_removed))
            tool.split()
            wait()
            assert tool.gamma.instate(["!disabled"])
            tool.values["nebula-gamma"].set("1.5")
            tool.render()
            wait()
            assert tool.preview_source.name == "combined.tiff"
            count = len(products)
            tool.starless.set(str(removed))
            tool.split()
            wait(expect_error=True)
            assert len(products) == count

            tool.tabs.select(tool.channels)
            for name in ("Ha", "OIII"):
                with patch.object(filedialog, "askopenfilename", return_value=str(root / (name + ".fits"))):
                    tool.aligned.set(True)
                    tool.choose_master()
                    assert not tool.aligned.get()
            tool.aligned.set(True)
            tool.compose()
            wait()
            result = products[-1]
            assert result.name == "RGB.fits"
            with patch.object(filedialog, "askopenfilename", return_value=str(result.parent / "recipe.txt")):
                tool.open_channels()
                wait()
            assert tool.preset.instate(["disabled"])
            tool.expressions[1].set("0.5*Ha+0.5*OIII")
            tool.compose()
            wait()
            assert digest(products[-1]) != digest(result)
            tool.new_channels()
            assert tool.preset.instate(["!disabled"]) and not tool.aligned.get()
            tool.close()
            tool = open_layers(parent, worker, first_layer, receive)
            tool.withdraw()
            wait()
            assert tool.directory.get() == str(first_layer.parent)
            tool.close()
            assert not errors, errors
    finally:
        parent.destroy()


def main():
    worker = Worker(sys.argv[1])
    with tempfile.TemporaryDirectory(prefix="PhotonStack 星点 ") as temp:
        root = Path(temp)
        source, removed = linear(worker, root)
        display_source, display_removed = display(worker, root)
        channels(worker, root)
        if "--tk" in sys.argv:
            window(worker, root, source, removed, display_source, display_removed)


if __name__ == "__main__":
    main()
