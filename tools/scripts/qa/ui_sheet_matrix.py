#!/usr/bin/env python3
"""Exercise all registered real ToolSheetShell views in the isolated instrumented QA bundle.

Each case records initial, minimum, resized and reopened captures. Input comes
from a separate AX/real mouse-event process; the app verifies native sheet geometry and Escape.
No production app/settings, network downloads, save panels or scientific-quality
claims are involved. Library/calibration fixtures are generated under QA data.
"""
import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import plistlib
import subprocess

from ui_screenshot_matrix import record_build_provenance

SHEETS = [
    "new-project", "workflow-library", "deep-sky", "result-comparison", "mask-brush", "mosaic-seams",
    "background-protection", "ghs", "background", "plate-solve", "spcc", "sky-annotation", "photometry",
    "spcc-library", "spcc-narrowband", "gaia-catalog", "ser-import", "xisf-exchange", "calibration-library",
    "calibration-import", "calibration-build", "calibration-construction", "calibration-review",
    "calibration-declaration", "calibration-quality", "calibration-job", "calibration-stack", "calibration-batch", "workspace-export",
]
SIGNALS = [".ready", ".minimum-request.json", ".minimum-resized", ".resize-request.json", ".resized",
           ".minimum-evidence.json", ".resize-evidence.json", ".captured", ".dismissed", ".reopen-request", ".reopened", ".reopened-captured", ".final-dismissed"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--sheet", choices=SHEETS, action="append", help="Repeat to choose a subset; default all registered")
    parser.add_argument("--language", choices=["zh", "en"])
    parser.add_argument("--appearance", choices=["dark", "light"])
    parser.add_argument("--size", choices=["1120x720", "1440x900"], default="1440x900", help="Parent window; every sheet also exercises its exact shell minimum")
    parser.add_argument("--resume", action="store_true")
    args = parser.parse_args()
    app = args.app.resolve()
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "dev.photonstack.qualityqa":
        parser.error("Refusing a non-QA bundle")
    root = Path(info["PhotonStackQADataRoot"])
    if not root.is_absolute() or root == Path("/"):
        parser.error("QA data directory must be explicit and isolated")
    output = args.output.resolve(); output.mkdir(parents=True, exist_ok=True)
    binary = app / "Contents/MacOS/PhotonStackQualityQA"
    record_build_provenance(binary, output, resume=args.resume)
    driver_files = [Path(__file__), Path(__file__).with_name("ui_sheet_lifecycle.swift")]
    driver_provenance = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in driver_files}
    driver_path = output / "sheet-driver-provenance.json"
    if driver_path.exists() and json.loads(driver_path.read_text()) != driver_provenance and any(output.glob("*.png")):
        parser.error("Sheet driver differs from this output's provenance; use a fresh output directory")
    driver_path.write_text(json.dumps(driver_provenance, indent=2) + "\n")
    environment = dict(os.environ)
    for name in ["user", "tmp"]:
        (root / name).mkdir(parents=True, exist_ok=True)
    environment.update(CFFIXED_USER_HOME=str(root / "user"), TMPDIR=str(root / "tmp") + "/",
                       PHOTONSTACK_CALIBRATION_LIBRARY=str(root / "calibration-library"),
                       PHOTONSTACK_SPECTRAL_LIBRARY=str(root / "spectral-library"))
    helper = root / "ui-sheet-lifecycle"
    subprocess.run(["swiftc", "-module-cache-path", str(root / "module-cache"),
                    str(Path(__file__).with_name("ui_sheet_lifecycle.swift")), "-o", str(helper)], check=True)
    cases = itertools.product([args.language] if args.language else ["zh", "en"],
                              [args.appearance] if args.appearance else ["dark", "light"], args.sheet or SHEETS)
    for language, appearance, sheet in cases:
        name = f"{language}-{appearance}-{args.size}-sheet-{sheet}"
        report = output / (name + ".json")
        phases = [output / (name + "-" + phase + ".png") for phase in ["initial", "minimum", "resized", "reopened"]]
        complete = report.exists() and all(path.exists() for path in phases)
        if args.resume and complete:
            result = json.loads(report.read_text())
            if not all(result.get(key) is True for key in ["escapeDismissed", "reopenedEscapeDismissed", "resizeVerified", "sizeRestored"]):
                raise RuntimeError(f"Incomplete lifecycle evidence: {name}")
        else:
            for suffix in SIGNALS + [".failure.json"]:
                (output / (name + suffix)).unlink(missing_ok=True)
            width, height = args.size.split("x")
            with (output / (name + ".log")).open("w") as log:
                process = subprocess.Popen([str(binary), "-ApplePersistenceIgnoreState", "YES", "--qa-sheet", sheet, "--qa-language", language,
                    "--qa-appearance", appearance, "--qa-width", width, "--qa-height", height,
                    "--qa-output", str(output)], env=environment, stdout=log, stderr=log)
                try:
                    subprocess.run([str(helper), str(process.pid), sheet, str(output / name)],
                                   check=True, timeout=240, stdout=log, stderr=log)
                    if process.wait(timeout=20) != 0:
                        raise RuntimeError(f"QA process failed: {name}")
                finally:
                    if process.poll() is None:
                        process.terminate(); process.wait(timeout=10)
            if not report.exists() or not all(path.exists() for path in phases):
                raise RuntimeError(f"Missing lifecycle captures: {name}")
        print(name, flush=True)
    reports = [json.loads(path.read_text()) for path in sorted(output.glob("*-sheet-*.json"))
               if not path.name.endswith((".failure.json", "-request.json")) and "phases" in json.loads(path.read_text())]
    (output / "sheet-matrix.json").write_text(json.dumps(reports, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
