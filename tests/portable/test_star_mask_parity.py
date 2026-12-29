"""Compare 16-bit mask samples, independent of TIFF strip layout and ICC metadata."""
from hashlib import sha256
from pathlib import Path
import json
import struct
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import run, write
from test_spectral_calibration import tiff16


def check(root):
    w, h = 192, 144
    samples = w * h
    digest = sha256()
    source = root / "points.fits"
    plane = [0.] * samples
    plane[72 * w + 96] = 1.
    write(source, plane, w, h)

    def mask(path, *options, stars=1, large=1):
        out = root / "mask.tiff"
        out.unlink(missing_ok=True)
        result = run("stars", "mask", "--input", path, "--output", out, *options)
        assert result["valueDomain"] == "display-mask"
        assert (result["stars"], result["largeStars"]) == (stars, large), result
        width, height, channels, data = tiff16(out)
        assert (width, height, channels) == (w, h, 4)
        gray = data[::4]
        assert gray == data[1::4] == data[2::4] and min(data[3::4]) == 65535
        digest.update(struct.pack(f">{samples + 2}H", stars, large, *gray))
        return gray

    def reject(path, code, *options):
        out = root / "rejected.tiff"
        error = run("stars", "mask", "--input", path, "--output", out, *options, ok=False)
        assert json.loads(error)["code"] == code and not out.exists(), error

    for radius in (32, 33, 64):
        gray = mask(source, "--layered", "--radius", 2, "--large-radius", radius)
        center = 72 * w + 96
        assert gray[center] == 65535 and gray[center + radius + 1] == 0
        assert abs(gray[center + radius] - .35 * 65535 / (radius + 1)) <= 1
        assert sum(x > 0 for x in gray) == sum(
            x*x + y*y <= radius*radius for x in range(-radius, radius + 1)
            for y in range(-radius, radius + 1))
    assert sum(x > 0 for x in mask(source, "--large-radius", 64, large=0)) == 13
    reject(source, "ArgumentInvalid", "--layered", "--large-radius", 65)
    reject(source, "ArgumentInvalid", "--radius", 33)

    # Swift converts a FITS layer into a linear TIFF before star detection.
    # The test covers a peak straddling the two platforms' ICC rounding.
    rgb = [[0.] * samples for _ in range(3)]
    alpha = [1.] * samples
    for x, v in enumerate((.0195, .0205, .0495, .0505, .3, .7, .75, .76, .8, .82, .85, .97, .99, 1.)):
        for channel in rgb:
            channel[(32 + x // 7 * 62) * w + 16 + x % 7 * 26] = v
    alpha[24] = 0.
    rgba = root / "rgba.fits"
    cards = {"NAXIS": 3, "NAXIS3": 4}
    write(rgba, sum(rgb, []) + alpha, w, h, cards)
    swift = ["--radius", 2, "--large-radius", 4, "--layered", "--sigma-threshold", 3, "--max-stars", 50000]
    display = "--fits-display-input"
    mask(rgba, *swift, "--min-peak", .02, stars=12, large=2)
    mask(rgba, *swift, display, "--min-peak", .02, stars=14, large=2)
    for delta, count in ((-.1, 9), (.03, 8)):
        mask(rgba, *swift, display, "--min-peak", (55987 + delta) / 65535, stars=count, large=2)
    mask(rgba, *swift, display, "--min-peak", 1, stars=1)

    for i, (value, coverage) in enumerate(((1., 0.), (1., 1 / 65535), (.5, .25), (float("nan"), 1.))):
        at = 62 * w + 10 + i * 24
        rgb[0][at], rgb[1][at], rgb[2][at], alpha[at] = value / 2, value, value / 4, coverage
    write(rgba, sum(rgb, []) + alpha, w, h, cards)
    gray = mask(rgba, *swift, display, "--min-peak", .02, stars=15, large=3)
    assert [gray[62*w+10+i*24] for i in range(4)] == [0, 0, 65535, 0]
    reject(root / "mask.tiff", "ArgumentInvalid", display)
    write(rgba, sum(rgb, []) + alpha, w, h, {**cards, "PSCOLOR": "'SRGB-DISPLAY'"})
    reject(rgba, "ImageEncodingInvalid", display)
    return digest.hexdigest()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        print("star_masks=" + check(Path(directory)))
