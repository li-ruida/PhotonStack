"""Compare complete scientific mosaic pixels and coverage across desktop workers."""
from hashlib import sha256
import math
from pathlib import Path
import random
import sys
import struct
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import read, run, write


def f32(x):
    return struct.unpack(">f", struct.pack(">f", x))[0]


def field(path, index):
    rng = random.Random(85)
    points = []
    while len(points) < 105:
        x, y = rng.randint(5, 249), rng.randint(6, 110)
        if all((x-u)**2 + (y-v)**2 > 49 for u, v, _ in points):
            points.append((x, y, rng.randint(65, 300)))
    pixels = [-2.] * (160 * 118)
    for x, y, peak in points:
        x -= index * 96.375
        y += index * .25
        for v in range(max(0, int(y)-4), min(118, int(y)+5)):
            for u in range(max(0, int(x)-4), min(160, int(x)+5)):
                pixels[v*160+u] += peak * math.exp(-((u-x)**2+(v-y)**2)/2.25)
    write(path, pixels, 160, 118)


def check_projection(path):
    # Independent ray map, then round to the actual sampling grid. The linear
    # ramp allows cancellation in the pixel values and has a known finite edge.
    header, (red, green, blue, alpha) = read(path)
    assert (int(header["NAXIS1"]), int(header["NAXIS2"])) == (96, 88)
    assert red == green == blue
    for i, (color, mask) in enumerate(zip(red, alpha)):
        y, x = divmod(i, 96)
        theta = (x - 47.5) / (96 * .65)
        u = f32(47.5 + (96 * .65) * math.tan(theta))
        v = f32(43.5 + (y - 43.5) / math.cos(theta))
        if not (0 <= u <= 95 and 0 <= v <= 87):
            assert color == mask == 0
            continue
        tx, ty = u - int(u), v - int(v)
        weights = [f32(a * b) for b in (f32(1-ty), ty) for a in (f32(1-tx), tx)]
        samples = [3*(int(u)+dx)-2*(int(v)+dy) for dy in range(2) for dx in range(2)]
        assert mask == min(1, f32(sum(weights)))
        assert color == f32(sum(w*s for w, s in zip(weights, samples)) / sum(weights))


def main(root):
    inputs = [root / f"sky{i}.fits" for i in range(2)]
    digest = sha256()

    def stitch(name, alignment, blend, paths, *extra):
        target = root / (name + ".fits")
        report = run("mosaic", "--alignment", alignment, "--blend", blend, "--exposure-match", "off",
                     "--output", target, *extra, *paths)
        assert report["fitsValues"] == "scientific" and not report["fallbackPanels"]
        for p in [*paths, target]:
            digest.update(p.read_bytes())
        print(name, sha256(target.read_bytes()).hexdigest(), file=sys.stderr)
        return report

    for i, path in enumerate(inputs):
        field(path, i)
    result = stitch("affine", "auto", "average", inputs, "--overlap-pixels", "64")
    assert result["matches"] == 7 and result["placements"][1]["model"] == "affine"
    assert (result["width"], result["height"]) == (257, 119)
    for i, path in enumerate(inputs):
        samples = [(x + i*48)*.7 - y*.23 + i - 30 for y in range(88) for x in range(96)]
        write(path, samples, 96, 88)
    stitch("multiband", "manual", "multiband", inputs, "--overlap-pixels", "48")
    write(inputs[0], [3*x - 2*y for y in range(88) for x in range(96)], 96, 88)
    stitch("cylinder", "manual", "average", inputs[:1], "--projection", "cylindrical-precise")
    check_projection(root / "cylinder.fits")
    # Partial coverage from projection changes the pyramid weights. Testing
    # either operation alone misses contraction differences in the overlap.
    for i, path in enumerate(inputs):
        write(path, [-180+(1-i)*400+k/2048 for k in range(96*88)], 96, 88)
    result = stitch("projected-bands", "manual", "multiband", inputs,
                    "--overlap-pixels", "24", "--projection", "cylindrical-precise")
    assert (result["width"], result["height"]) == (168, 88)
    print("mosaics=" + digest.hexdigest())


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        main(Path(tmp))
