"""Compare registered RGB frames, rejection maps and background correction on both CPU workers."""
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import CLI, read, write
from test_spectral_calibration import tiff16


def light(path, frame):
    # Subpixel offsets vary with position. Use integers for the stellar profiles
    # so platform-dependent exp() rounding cannot change the source FITS.
    width, height = 256, 192
    pixels = []
    for c in range(3):
        plane = [600 + (x * x + y * 10) // 700 + c * 17 + frame + (x * y + frame * x + 3 * y + c) % 13
                 for y in range(height) for x in range(width)]
        for i in range(48):
            x = 12 + 32 * (i % 8) + (i * 19) % 9
            y = 12 + 32 * (i // 8) + (i * 13) % 9
            for dy in range(-5, 6):
                for dx in range(-5, 6):
                    u = 256 * dx - 67 * frame + y * frame // 5
                    v = 256 * dy + 33 * frame - x * frame // 5
                    weight = max(0, 16 * 256**2 - u * u - v * v)
                    plane[(y + dy) * width + x + dx] += (2500 + (i * 941 + c * 127) % 8000) * weight**3 // 2**60
        pixels.extend(plane)
    write(path, pixels, width, height, {"NAXIS": 3, "NAXIS3": 3})


def check(folder):
    inputs = [folder / f"frame{i}.fits" for i in range(8)]
    for index, path in enumerate(inputs):
        light(path, index)
    recipe = folder / "job.txt"
    recipe.write_text('''PHOTONSTACK_DEEP_SKY_RECIPE 1
registration.mode "similarity"
registration.reference "0"
registration.interpolation "bicubic"
registration.minimum-matches "8"
stack.method "winsorized"
stack.normalize-background "on"
stack.rejection-maps "on"
stack.sigma-low "2"
stack.sigma-high "2"
selection.apply "off"
background.model "polynomial-grid"
background.polynomial-columns "12"
background.polynomial-rows "10"
background.grid-columns "6"
background.grid-rows "5"
develop.enabled "on"
''' + ''.join(f'input "{p.name}"\n' for p in inputs))
    result = folder / "result"
    subprocess.run([CLI, "deep-sky", "--recipe", recipe.name, "--compute-backend", "cpu",
                    "--output-dir", result.name], cwd=folder, check=True, stdout=subprocess.DEVNULL)
    report = json.loads((result / "report.json").read_bytes())
    assert report["success"] and report["selectedCount"] == len(inputs)
    assert report["referenceIndex"] == 0
    digest = sha256()
    for item in ["stack-linear.fits", "rejection-low.fits", "rejection-high.fits", "stack-background.fits"]:
        path = result / item
        data = path.read_bytes()
        print(item, sha256(data).hexdigest(), file=sys.stderr)
        if item.startswith("rejection"):
            assert any(max(channel) > 0 for channel in read(path)[1][:3])
        digest.update(data)
    width, height, channels, values = tiff16(result / "developed.tiff")
    assert channels == 4 and width == report["crop"]["width"] and height == report["crop"]["height"]
    digest.update(struct.pack(f">{len(values)}H", *values))
    print("workflow=" + digest.hexdigest())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="PhotonStack CPU ") as directory:
        check(Path(directory))
