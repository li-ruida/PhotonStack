"""Compare complete preview commands including startup and PNG encoding."""
import argparse
import hashlib
import json
from pathlib import Path
from statistics import median
import subprocess
import tempfile
import time


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            result.update(block)
    return result.digest()


def compare(reference, candidate, images, widths, pairs):
    results = {}
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / "preview.png"
        for width in widths:
            timings = [[], []]
            for path in images:
                source = digest(path)
                expected = None
                for pair in range(pairs):
                    for index in ((1, 0) if pair % 2 else (0, 1)):
                        cmd = [(reference, candidate)[index], "preview", "--input", path,
                               "--width", str(width), "--output", output]
                        start = time.perf_counter()
                        report = subprocess.check_output(cmd)
                        timings[index].append(1000 * (time.perf_counter() - start))
                        evidence = (json.loads(report), hashlib.sha256(output.read_bytes()).digest())
                        if expected is not None and evidence != expected:
                            raise RuntimeError(f"Preview mismatch at width {width} for {path}")
                        expected = evidence
                        output.unlink()
                if digest(path) != source:
                    raise RuntimeError(f"Source changed during measurement: {path}")
            before, after = map(median, timings)
            results[width] = dict(beforeMs=before, afterMs=after, speedup=before / after, samplesMs=timings)
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("images", type=Path, nargs="+")
    parser.add_argument("--widths", type=int, nargs="+", default=[200, 480, 960, 1600])
    parser.add_argument("--pairs", type=int, default=4)
    args = parser.parse_args()
    if min(args.pairs, *args.widths) < 1:
        parser.error("positive widths and pair count required")
    print(json.dumps(compare(**vars(args)), indent=2))
