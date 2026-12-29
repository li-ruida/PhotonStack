"""Exercise coverage reporting and the unchanged crop rules with small, synthetic Float32 masters."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


cli = Path(sys.argv[1]).resolve()
width, height = 48, 32
step = 2 ** -24  # One Float32 step directly below 1.


def master_bytes(columns):
    cards = {"SIMPLE": "T", "BITPIX": -32, "NAXIS": 3, "NAXIS1": width, "NAXIS2": height, "NAXIS3": 4}
    header = "".join(f"{key:<8}= {value:>20}".ljust(80) for key, value in cards.items())
    color = b"".join(struct.pack(">f", 0.02 + (p % 53) * 0.0001) for p in range(width * height))
    alpha = struct.pack(f">{width}f", *columns) * height
    data = color * 3 + alpha
    return (header + "END").encode().ljust(2880) + data + bytes(-len(data) % 2880)


def finish(name, columns, *, threshold=1, inset=0, develop=False, error=""):
    master = root / f"{name}.fits"
    recipe = root / f"{name}.txt"
    output = root / name
    develop_flag = "on" if develop else "off"
    settings = ('PHOTONSTACK_DEEP_SKY_RECIPE 1\nbackground.model "none"\ndevelop.align-channels "off"\n'
                'denoise.h "0"\ndenoise.multiscale-luminance "0.5"\n'
                f'develop.enabled "{develop_flag}"\n'
                f'crop.coverage "{threshold}"\ncrop.inset "{inset}"\n')
    recipe.write_text(settings, encoding="utf-8")
    original = master_bytes(columns)
    master.write_bytes(original)
    process = subprocess.run([cli, "deep-sky", "--recipe", recipe, "--from-master", master,
                              "--compute-backend", "cpu", "--output-dir", output], capture_output=True, timeout=30)
    assert process.returncode == int(bool(error)), (process.stdout, process.stderr)
    report = json.loads(process.stdout.splitlines()[-1])
    assert report == json.loads((output / "report.json").read_bytes())
    assert report["errorCode"] == error and report["success"] == (not error)
    if error == "ArgumentInvalid":
        assert report["message"] == "Full coverage is required"
    assert master.read_bytes() == original
    coverage = report["coverageDiagnostics"]
    assert (coverage["width"], coverage["height"]) == (width, height)
    assert coverage["threshold"] == threshold
    assert coverage["minimumCoverage"] == min(columns)
    assert coverage["incompletePixels"] == height * sum(a < 1 for a in columns)
    assert coverage["roundedToFullPixels"] == height * columns.count(1 - step)
    assert coverage["belowThresholdPixels"] == height * sum(a < threshold and a != 1 - step for a in columns)
    return report["crop"], (coverage["candidateWidth"], coverage["candidateHeight"])


with tempfile.TemporaryDirectory(prefix="photonstack-coverage-") as temp:
    root = Path(temp)
    full = [1.] * width
    full_crop = dict(x=0, y=0, width=width, height=height)
    assert finish("full", full) == (full_crop, (width, height))

    # The existing working copy rounds only the adjacent value. The next
    # representable loss and the six-step loss seen in RAW renders stay real.
    near_unit = [1 - 6 * step, 1 - 2 * step, 1 - step] + full[3:]
    crop, candidate = finish("rounding", near_unit, inset=1)
    assert candidate == (width - 2, height)
    assert crop == dict(x=3, y=1, width=width - 4, height=height - 2)

    partial = [0., 0.25, 0.5] + full[3:]
    crop, candidate = finish("fractional", partial, threshold=0.5)
    assert candidate == (width - 2, height)
    assert crop == dict(x=2, y=0, width=width - 2, height=height)

    # A rejected crop and a later failure must both preserve diagnostics.
    crop, candidate = finish("narrow", full[:15] + [0.] * (width - 15), error="CoverageInsufficient")
    assert candidate == (15, height)
    assert crop == dict(x=0, y=0, width=0, height=0)
    assert finish("uncropped", near_unit, threshold=0, develop=True, error="ArgumentInvalid") == (
        full_crop, (width, height))

    # Failures before the stack has been loaded cannot report measurements.
    missing = subprocess.run([cli, "deep-sky", "--recipe", root / "full.txt",
                              "--from-master", root / "missing.fits", "--output-dir", root / "missing"],
                             capture_output=True, timeout=30)
    assert missing.returncode == 1
    report = json.loads(missing.stdout.splitlines()[-1])
    assert report["errorCode"] == "InputMissing" and "coverageDiagnostics" not in report
