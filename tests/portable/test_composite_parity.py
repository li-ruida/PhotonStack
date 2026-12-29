"""Independent straight-alpha reference and shared display layer output digests."""
from hashlib import sha256
import math
from pathlib import Path
import struct
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import read, run, write


def f32(x):
    return struct.unpack(">f", struct.pack(">f", x))[0]


def rgba(path, samples, w=8, h=6):
    write(path, [channel for plane in zip(*samples) for channel in plane], w, h, {"NAXIS": 3, "NAXIS3": 4})


def main(folder):
    digest = sha256()
    base, front, mask = [folder / (name + ".fits") for name in ("base", "front", "mask")]
    colors = [(0., .75, .5, 1.), (.25, 1., .5, .5), (1., .125, 0., .25), (1., .5, 0., 0.)]
    pixels = [(a, b, m) for a in colors for b in colors for m in (.25, .5, 1.)]
    rgba(base, [a for a, _, _ in pixels])
    rgba(front, [b for _, b, _ in pixels])
    rgba(mask, [(1., m, 0., .5) for _, _, m in pixels])
    before = [p.read_bytes() for p in (base, front, mask)]

    def render(name, *args):
        dest = folder / (name + ".fits")
        report = run("layer-compose", "--output", dest, *args)
        assert report["domain"] == "display" and report["bitsPerChannel"] == 32
        assert report["layers"] == args.count("--layer") and (report["width"], report["height"]) == (8, 6)
        head, data = read(dest)
        assert head["PSCOLOR"] == "'SRGB-DISPLAY'" and head["BITPIX"] == "-32" and len(data) == 4
        digest.update(dest.read_bytes())
        return list(zip(*data))

    modes = {"normal": lambda b, s: s, "screen": lambda b, s: 1-(1-b)*(1-s),
             "multiply": lambda b, s: b*s, "lighten": max,
             "overlay": lambda b, s: 2*b*s if b <= .5 else 1-2*(1-b)*(1-s)}
    for mode, mix in modes.items():
        result = render(mode, "--layer", base, "--opacity", ".75", "--layer", front, "--blend", mode,
                        "--opacity", ".625", "--mask", mask, "--invert", "on", "--density", ".5")
        for i, (b, s, m) in enumerate(pixels):
            a, t = b[3] * .75, s[3] * .625 * (1 - m * .5 * .5)
            alpha = a + t - a*t
            expected = [f32(((1-a)*t*y + (1-t)*a*x + a*t*mix(x, y))/alpha) if alpha else 0
                        for x, y in zip(b[:3], s[:3])]
            assert result[i] == (*expected, alpha), (mode, i, result[i], expected, alpha)

    write(front, [1.] * 6, 3, 2)
    write(base, [0.] * 48)
    cropped = render("cropped", "--layer", base, "--layer", front)
    assert [p[0] for p in cropped] == [0.]*32 + ([1.]*3 + [0.]*5)*2
    write(mask, [0, 1], 2, 1)
    fitted = render("fitted", "--layer", base, "--mask", mask)
    assert [p[3] for p in fitted] == [0, 0, .125, .375, .625, .875, 1, 1] * 6
    feather = render("feather", "--layer", base, "--mask", mask, "--feather", ".1")
    weights = [math.exp(-.5*(k/.6)**2) for k in range(-4, 5)]
    for i, p in enumerate(feather):
        expected = sum(v*fitted[min(7, max(0, i%8+k-4))][3] for k, v in enumerate(weights)) / sum(weights)
        assert p[3] == f32(expected)

    write(base, [-5., 15., 35.] * 16)
    assert [p[0] for p in render("display", "--layer", base)] == [0., .5, 1.] * 16
    # A weight map is never normalized to make an invalid value fit.
    write(mask, [1.01] * 48)
    bad = folder / "bad.fits"
    for options in (("--opacity", "nan"), ("--opacity", "1.1"), ("--mask", mask), ("--density", "1"),
                    ("--blend", "add"), ("--blend", "normal", "--blend", "screen"),
                    ("--mask", base, "--feather", ".101"), ("--layer", bad)):
        run("layer-compose", "--output", bad, "--layer", base, *options, ok=False)
        assert not bad.exists()
    for invalid in ((0., float("nan"), 0., 1.), (.5, .5, .5, -.125), (1., 1., 1., float("inf"))):
        rgba(mask, [invalid] * 48)
        run("layer-compose", "--output", bad, "--layer", base, "--mask", mask, "--invert", "on", ok=False)
        assert not bad.exists()
    write(mask, [.25]*96, extra={"NAXIS": 3, "NAXIS3": 2})
    run("layer-compose", "--output", bad, "--layer", mask, ok=False)
    rgba(front, [(.25, 1., .75, 1.)]*48)
    original = front.read_bytes()
    run("layer-compose", "--output", front, "--layer", front, ok=False)
    assert front.read_bytes() == original and not list(folder.glob(".photonstack-output-*"))
    write(mask, [0.] * 48, extra={"BAYERPAT": "'RGGB'"})
    run("layer-compose", "--output", bad, "--layer", mask, ok=False)
    assert not bad.exists()
    for data in before:
        digest.update(data)
    print("composites=" + digest.hexdigest())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        main(Path(tmp))
