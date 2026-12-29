"""Compare complete linear FITS outputs against exact, independent RGB reductions.

Usage: python3 tests/portable/test_worker_parity.py path/to/photonstack[.exe]
Print a combined digest on stdout and individual file digests on stderr.
"""
from hashlib import sha256
from pathlib import Path
from statistics import median
import struct
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cli"))
from test_channels import read, run, write


def f32(value):
    return struct.unpack(">f", struct.pack(">f", value))[0]


def record(path, digest):
    content = path.read_bytes()
    print(path.name, sha256(content).hexdigest(), file=sys.stderr)
    digest.update(content)


def winsorized(samples):
    center = median(samples)
    mad = median(abs(x - center) for x in samples)
    sigma = f32(mad * f32(1.4826))
    # For these quarter-unit samples, double holds 3*sigma and both sums
    # exactly. A separate binary32 rounding of the product changes 459 values.
    low, high = f32(center - 3 * sigma), f32(center + 3 * sigma)
    return sum(min(high, max(low, x)) for x in samples) / len(samples)


def check_sigma(root, digest):
    # One outlier among nine identical samples is exactly three population
    # standard deviations from the mean. Negate green to check the upper bound.
    a, b = f32(0.00277714198), f32(0.144304574)
    inputs = []
    for index, value in enumerate([a] + [b] * 9):
        path = root / f"sigma {index}.fits"
        write(path, [value] * 48 + [-value] * 48 + [2.0] * 48, extra={"NAXIS": 3, "NAXIS3": 3})
        inputs.append(path)
        digest.update(path.read_bytes())
    for limit, expected in [(3, f32((a + 9 * b) / 10)), (2, b)]:
        path = root / f"sigma-{limit}.fits"
        run("stack", "--method", "sigma", "--sigma-low", limit, "--sigma-high", limit, "--output", path, *inputs)
        _, planes = read(path)
        assert planes == [(v,) * 48 for v in (expected, -expected, 2.0, 1.0)], f"{limit}-sigma boundary"
        record(path, digest)


def main():
    width, height = 67, 53
    pixels = width * height
    # Eight frames of signed quarter units keep sums, means and medians exactly
    # representable in binary32. The three channels have distinct samples.
    frames = [[((i * 23 + j * 43) % 997 - 301) / 4 + 2 * j for i in range(3 * pixels)]
              for j in range(8)]
    methods = {"average": lambda xs: sum(xs) / len(xs), "median": median,
               "minimum": min, "maximum": max, "winsorized": winsorized}
    with tempfile.TemporaryDirectory(prefix="PhotonStack 星野 ") as folder:
        root = Path(folder)
        inputs = [root / f"light {n}.fits" for n in range(len(frames))]
        for path, samples in zip(inputs, frames):
            write(path, samples, width, height, {"NAXIS": 3, "NAXIS3": 3})
        before = [path.read_bytes() for path in inputs]
        digest = sha256(b"".join(before))
        print("inputs", digest.hexdigest(), file=sys.stderr)
        for method, reduce_samples in methods.items():
            path = root / f"{method}.fits"
            options = ["--sigma-low", "3", "--sigma-high", "3"] if method == "winsorized" else []
            run("stack", "--method", method, *options, "--output", path, *inputs)
            header, planes = read(path)
            assert [int(header[k]) for k in ("BITPIX", "NAXIS", "NAXIS1", "NAXIS2", "NAXIS3")] == [
                -32, 3, width, height, 4]
            assert float(header["BSCALE"]) == 1 and float(header["BZERO"]) == 0
            expected = [reduce_samples(xs) for xs in zip(*frames)] + [1.0] * pixels
            values = [v for plane in planes for v in plane]
            errors = sum(a != f32(b) for a, b in zip(values, expected))
            if errors:
                raise AssertionError(f"{method} changed {errors} linear RGBA samples")
            record(path, digest)
        assert [path.read_bytes() for path in inputs] == before
        check_sigma(root, digest)
        print(f"fits={digest.hexdigest()}")


if __name__ == "__main__":
    main()
