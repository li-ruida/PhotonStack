"""Run all macOS/Windows image checks and print one GitHub Actions output."""
import json
from pathlib import Path
import re
import subprocess
import sys


SUITES = {
    "fits": "worker_parity",
    "workflow": "workflow_parity",
    "edits": "edit_parity",
    "mosaics": "mosaic_parity",
    "composites": "composite_parity",
    "brushes": "mask_brush",
    "star_masks": "star_mask_parity",
}


def collect(worker):
    results = {}
    for key, suite in SUITES.items():
        script = Path(__file__).with_name(f"test_{suite}.py")
        line = subprocess.check_output([sys.executable, "-B", script, worker], text=True).strip()
        if not re.fullmatch(key + "=[0-9a-f]{64}", line):
            raise ValueError(f"{script.name} returned an invalid digest: {line!r}")
        results[key] = line.split("=")[1]
    return results


if __name__ == "__main__":
    print("results=" + json.dumps(collect(Path(sys.argv[1]).resolve(strict=True)), sort_keys=True))
