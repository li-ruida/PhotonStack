#!/usr/bin/env python3
"""Exercise Phase 3 frame review controls using only the isolated native QA app."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys

sys.dont_write_bytecode = True
from ui_screenshot_matrix import record_build_provenance


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--language", choices=["en", "zh"], default="en")
    parser.add_argument("--appearance", choices=["light", "dark"], default="dark")
    parser.add_argument("--width", type=int, choices=[1120, 1440], default=1440)
    parser.add_argument("--minimum-sheet", action="store_true", help="Drag the actual review sheet to its native content minimum")
    args = parser.parse_args()
    app, output = args.app.resolve(), args.output.resolve()
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleIdentifier") != "dev.photonstack.qualityqa":
        parser.error("Refusing to launch a non-QA bundle")
    if output.exists() and any(output.iterdir()):
        parser.error("Use an empty output directory; stale checkpoints are not reusable")
    output.mkdir(parents=True, exist_ok=True)
    binary = app / "Contents/MacOS/PhotonStackQualityQA"
    record_build_provenance(binary, output, resume=False)
    root = Path(info["PhotonStackQADataRoot"])
    environment = dict(os.environ, CFFIXED_USER_HOME=str(root / "user"), TMPDIR=str(root / "tmp") + "/",
                       PHOTONSTACK_CALIBRATION_LIBRARY=str(root / "calibration-library"))
    for directory in [root / "user", root / "tmp"]:
        directory.mkdir(exist_ok=True, parents=True)
    helpers = []
    for script in ["ui_accessibility_prime", "ui_review_interactions"]:
        helper = root / script
        subprocess.run(["swiftc", "-module-cache-path", str(root / "module-cache"),
                        str(Path(__file__).with_name(script + ".swift")), "-o", str(helper)], check=True)
        helpers.append(helper)
    height = 720 if args.width == 1120 else 900
    name = f"{args.language}-{args.appearance}-{args.width}x{height}-review"
    base = output / name
    with (output / "driver.log").open("w") as log:
        process = subprocess.Popen([str(binary), "--qa-scene", "review", "--qa-language", args.language,
                                    "--qa-appearance", args.appearance, "--qa-width", str(args.width),
                                    "--qa-height", str(height), "--qa-compact-toolbar",
                                    "--qa-workspace-interactions", "--qa-output", str(output)],
                                   env=environment, stdout=log, stderr=log)
        try:
            subprocess.run([str(helpers[0]), str(process.pid), "review", str(base) + ".ready"],
                           check=True, timeout=75, stdout=log, stderr=log)
            driver = subprocess.run([str(helpers[1]), str(process.pid), str(base), args.language, "minimum" if args.minimum_sheet else "standard"],
                                    timeout=600, stdout=log, stderr=log)
            code = process.wait(timeout=20)
            if code or driver.returncode:
                raise RuntimeError(f"Frame review QA failed; inspect {output / 'driver.log'}")
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)
    summary = json.loads(Path(str(base) + ".interaction-summary.json").read_text())
    print(json.dumps({key: summary[key] for key in ["status", "passed", "failed", "skipped", "durationSeconds"]}))


if __name__ == "__main__":
    main()
