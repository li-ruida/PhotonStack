"""Run directly, optionally with a worker path to compare replayed and native CLI calls."""
from pathlib import Path
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "apps/PhotonStackDesktop"))
import edit_jobs
from native_edits import translate

# Recorded edges identify dependencies, never output destinations for replay.
EDGES = {"input": "/old/source.tiff", "output": "/old/proxy.png", "previewOutput": "D:/旧图.png"}
CURVE = dict(black="0.0", midInput="0.5", midOutput="0.6", white="1", preset="custom:高光",
             points="0.0:0.0,0.5:6e-1,1.0:1.0", channel="luminance", previewWidth="1600",
             rawLinear="true", rawDemosaic="balanced", rawExposureBias="-1.5", rawWhiteBalance="daylight",
             rawBlackLevel="camera", rawBlackValue="0.0", rawTemperature="5500", rawTint="-1")
GREEN = dict(mode="removeGreen", greenMethod="average-neutral", greenThreshold="0", amount="0.6",
             preserveLightness="true", backgroundLimit="0.32")


def check(kind, parameters, name, expected):
    saved = {**EDGES, **parameters}
    operation, values = translate(kind, saved)
    assert saved == {**EDGES, **parameters}
    assert operation == name and values == expected, (operation, values, expected)
    assert {f.key for f in edit_jobs.fields(name)} == values.keys()


def translation():
    check("crop", {"aspect": "16:9", "margin": "0.20"}, "crop-aspect", {"aspect": "16:9", "margin": "0.2"})
    check("stretch", {"targetBackground": "0.250"}, "auto-stretch",
          {"target-background": "0.25", "arcsinh": "0", "shadows-sigma": "2.8"})
    check("curves", CURVE, "curves", {"points": "0:0,0.5:0.6,1:1", "channel": "luminance", "preserve-gamut": "off"})
    check("localContrast", {"radius": "03", "amount": "1"}, "local-contrast",
          {"amount": "1", "radius": "3", "protect-structure": "off"})
    check("denoise", dict(amount=".4", chromaAmount=".55", radius="1"), "denoise",
          {"amount": "0.4", "chroma-amount": "0.55", "radius": "1"})
    check("sharpen", dict(amount="0.350", radius="1"), "sharpen", {"amount": "0.35", "radius": "1"})
    check("deconvolve", {}, "deconvolve", {"radius": "2", "iterations": "8", "sigma": "1.2"})
    check("colorNeutralize", {"mode": "removeGreen"}, "remove-green",
          {"amount": "0.65", "background-limit": "0.32", "green-method": "background",
           "green-threshold": "0.01", "preserve-lightness": "off"})
    check("colorNeutralize", GREEN, "remove-green",
          {"amount": "0.6", "background-limit": "0.32", "green-method": "average-neutral",
           "green-threshold": "0", "preserve-lightness": "on"})
    legacy = {"color-transfer": "legacy-code", "tone-curve": "rational", "tone-scale": "0", "white-point": "0",
              "stellar-balance": "on", "brightness": "1.5", "background": "0.035", "sky-percentile": "0.5",
              "saturation": "0.7", "red-gain": "1", "blue-gain": "1", "star-color-cleanup": "0",
              "star-exposure": "0.5", "star-peak-threshold": "0", "shadow-neutralization": "0"}
    check("stretch", dict(mode="astro-v1"), "develop", legacy)
    check("stretch", dict(mode="astro-v1", toneCurve="asinh", linearDisplayColor="true", starExposure="1.0",
                          shadowNeutralization="0.8", starColorCleanup="0.8", blueGain="1.1"), "develop",
          {**legacy, "tone-curve": "asinh", "color-transfer": "linear-light", "blue-gain": "1.1",
           "star-exposure": "1", "shadow-neutralization": "0.8", "star-color-cleanup": "0.8"})


def unsafe():
    for kind, p in [
        ("rawDecode", {}), ("calibrate", {}), ("photoAdjust", {}), ("stack", {}), ("export", {}),
        ("crop", {"x": "0", "width": "10"}), ("crop", dict(aspect="4:0")), ("crop", dict(aspect="1:1", margin=".46")),
        ("crop", dict(aspect="1:1", margin="0.125000007450580596923828124")),
        ("curves", dict(midInput=".5", midOutput=".6")), ("curves", dict(points="0:0,.5:.5,.5:.6")),
        ("curves", dict(points="0:0,.2:.2,.1:.33")), ("curves", dict(points="0:0,1:1", channel="cmyk")),
        ("curves", dict(points="0:0, 1:1")), ("curves", dict(points="0:0,1:1", channel=" red")),
        ("curves", dict(points="0:0,.5:.3,.5000001:.6,1:1")),
        ("curves", dict(points="0:0,\n1:1")), ("curves", dict(points="0:0,1:nan")),
        ("stretch", {}), ("stretch", dict(mode="fits-review-v1", targetBackground=".25")),
        ("stretch", dict(mode="astro-v1", linearDisplayColor="on")), ("stretch", dict(mode="astro-v1", brightness="0")),
        ("stretch", dict(mode="astro-v1", brightness=" 1.2")),
        ("stretch", dict(mode="astro-v1", toneCurve="log")), ("stretch", dict(targetBackground="0.01")),
        ("denoise", dict(amount="0.5", radius="1")), ("denoise", dict(mode="display-grid-v1", amount="1")),
        ("sharpen", dict(amount="inf", radius="8")), ("sharpen", dict(amount="0", radius="1.0")),
        ("sharpen", dict(amount=.4, radius="1")), ("localContrast", dict(mode="continuum-v1", amount="0.25", radius="8")),
        ("deconvolve", dict(iterations="33")), ("deconvolve", dict(sigma="0.45")),
        ("colorNeutralize", {}), ("colorNeutralize", dict(mode="removeGreen", backgroundLimit="0")),
        ("colorNeutralize", dict(mode="removeGreen", preserveLightness="true")),
        ("colorNeutralize", {**GREEN, "greenMethod": "unknown"}),
        ("deconvolve", {"--output": "/overwrite"}), ("deconvolve", {"symlink": "false"}),
    ]:
        try:
            translate(kind, p)
        except ValueError as error:
            assert str(error)
        else:
            raise AssertionError((kind, p))


def compare_cli(executable):
    from worker import Worker
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
    with patch.object(sys, "argv", [__file__, executable]):
        from test_channels import write, read
    worker = Worker(executable)
    with tempfile.TemporaryDirectory(prefix="PhotonStack 原生重放 ") as folder:
        root = Path(folder)
        src = root / "原图.fit"
        # Include negative values and varying green excess, so color transforms
        # cannot match merely because the input was monochrome.
        ramp = [i / 16 - 8 for i in range(96 * 64)]
        write(src, ramp + [v * (1.5 if i % 3 else 0.8) for i, v in enumerate(ramp)]
              + [v * 0.6 for v in ramp], 96, 64, {"NAXIS": 3, "NAXIS3": 3})
        before = src.read_bytes()

        def compare(source, kind, params, native):
            op, values = translate(kind, params)
            ext = edit_jobs.extensions(op, source, worker)[0]
            actual, expected = root / (op + ext), root / ("swift-" + op + ext)
            edit_jobs.submit(worker, source, actual, op, values)
            worker.query(*native.split(), "--input", source, "--output", expected)
            # Compare samples rather than encoder metadata. Floating FITS crops
            # are checked directly, display TIFFs through the same decoder.
            def pixels(path):
                if ext in edit_jobs.FITS:
                    return read(path)
                decoded = path.with_suffix(".fits")
                worker.query("convert", "--input", path, "--output", decoded)
                return read(decoded)
            assert pixels(actual) == pixels(expected), kind
            return actual

        compare(src, "crop", dict(aspect="3:2", margin="0.2"), "crop --aspect 3:2 --margin 0.2")
        compare(src, "stretch", dict(targetBackground=".25"), "stretch --auto --target-background 0.25")
        image = compare(src, "stretch", dict(mode="astro-v1", stellarBalance="false"),
                        "develop --color-transfer legacy-code --stellar-balance off --brightness 1.5 "
                        "--tone-curve rational --tone-scale 0 --white-point 0 --background 0.035 --sky-percentile 0.5 "
                        "--star-color-cleanup 0 --star-exposure 0.5 --star-peak-threshold 0 --saturation 0.7 "
                        "--shadow-neutralization 0 --red-gain 1 --blue-gain 1")
        compare(image, "curves", CURVE, "curves --channel luminance --points 0:0,0.5:0.6,1:1 "
                "--raw-white-balance daylight --raw-temperature 5500 --raw-tint -1 --raw-exposure-bias -1.5 "
                "--raw-black-level camera --raw-black-value 0 --raw-demosaic balanced --raw-linear on")
        compare(image, "colorNeutralize", GREEN, "color remove-green --amount 0.6 --green-method average-neutral "
                "--background-limit .32 --green-threshold 0 --preserve-lightness on")
        compare(image, "localContrast", dict(amount=".3", radius="4"), "local-contrast --amount 0.3 --radius 4")
        compare(image, "denoise", dict(amount=".1", chromaAmount=".3", radius="1"),
                "denoise --amount .1 --chroma-amount .3 --radius 1")
        compare(image, "sharpen", dict(amount=".25", radius="1"), "sharpen --amount .25 --radius 1")
        compare(image, "deconvolve", {}, "deconvolve --iterations 8 --radius 2 --sigma 1.2")
        assert src.read_bytes() == before


if __name__ == "__main__":
    translation()
    unsafe()
    if len(sys.argv) > 1:
        compare_cli(sys.argv[1])
