"""Compare complete preview commands including startup and PNG encoding."""
import argparse
import hashlib
import json
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile
import time


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            result.update(block)
    return result.digest()


def compare(reference, candidate, images, widths, pairs, peak_rss=False):
    if peak_rss and sys.platform != "darwin":
        raise ValueError("--peak-rss uses macOS /usr/bin/time -l in bytes")
    results = {}
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / "preview.png"
        for width in widths:
            timings, peaks = [[], []], [[], []]
            stats = Path(folder) / "memory.txt"
            for path in images:
                source = digest(path)
                expected = None
                for pair in range(pairs):
                    for index in ((1, 0) if pair % 2 else (0, 1)):
                        cmd = [(reference, candidate)[index], "preview", "--input", path,
                               "--width", str(width), "--output", output]
                        if peak_rss:
                            cmd = ["/usr/bin/time", "-l", "-o", stats, *cmd]
                        start = time.perf_counter()
                        report = subprocess.check_output(cmd)
                        timings[index].append(1000 * (time.perf_counter() - start))
                        if peak_rss:
                            peak, = [int(line.split()[0]) for line in stats.read_text().splitlines()
                                     if line.endswith("maximum resident set size")]
                            peaks[index].append(peak)
                            stats.unlink()
                        evidence = (json.loads(report), hashlib.sha256(output.read_bytes()).digest())
                        if expected is not None and evidence != expected:
                            raise RuntimeError(f"Preview mismatch at width {width} for {path}")
                        expected = evidence
                        output.unlink()
                if digest(path) != source:
                    raise RuntimeError(f"Source changed during measurement: {path}")
            before, after = map(median, timings)
            results[width] = dict(beforeMs=before, afterMs=after, speedup=before / after, samplesMs=timings)
            if peak_rss:
                results[width].update(beforePeakBytes=median(peaks[0]), afterPeakBytes=median(peaks[1]),
                                      samplesPeakBytes=peaks)
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("images", type=Path, nargs="+")
    parser.add_argument("--widths", type=int, nargs="+", default=[200, 480, 960, 1600])
    parser.add_argument("--pairs", type=int, default=4)
    parser.add_argument("--peak-rss", action="store_true",
                        help="Measure each process with macOS time -l, including wrapper cost on both sides")
    args = parser.parse_args()
    if min(args.pairs, *args.widths) < 1:
        parser.error("positive widths and pair count required")
    print(json.dumps(compare(**vars(args)), indent=2))
