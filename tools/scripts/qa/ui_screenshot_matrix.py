#!/usr/bin/env python3
"""Capture the real isolated QA app in 56 reproducible UI configurations.

Stage with tools/scripts/run-macos-quality-qa.sh --stage-only first. This script
only launches that separate bundle, never the production PhotonStack app.
"""
import argparse
import hashlib
import itertools
import json
import os
from pathlib import Path
import plistlib
import subprocess


def executable_digest(binary):
    digest = hashlib.sha256()
    with binary.open("rb") as executable:
        for chunk in iter(lambda: executable.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def record_build_provenance(binary, output, *, resume, background=False):
    binary_sha256 = executable_digest(binary)
    cli_sha256 = executable_digest(binary.with_name("photonstack"))
    provenance_path = output / "build-provenance.json"
    has_captures = any(output.glob("*.png"))
    if provenance_path.exists():
        previous = json.loads(provenance_path.read_text())
        if (resume or has_captures) and (previous.get("binarySHA256") != binary_sha256 or
                                        previous.get("cliSHA256") != cli_sha256 or
                                        previous.get("backgroundCapture", False) != background):
            raise ValueError("QA binary, CLI or capture mode differs from this output's build provenance; use a fresh output directory")
    elif has_captures:
        raise ValueError("Existing PNGs have no build provenance; use a fresh output directory")
    linked_build = subprocess.run(
        ["xcrun", "vtool", "-show-build", str(binary)],
        check=True, capture_output=True, text=True,
    ).stdout
    provenance = {
        "backgroundCapture": background,
        "binaryPath": str(binary),
        "binarySHA256": binary_sha256,
        "cliSHA256": cli_sha256,
        "linkedBuild": linked_build,
    }
    pending = output / "build-provenance.json.tmp"
    pending.write_text(json.dumps(provenance, indent=2) + "\n")
    pending.replace(provenance_path)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--scene", choices=["welcome", "imported", "review", "basic", "advanced", "tool", "error", "curves", "sidebar-selection"])
    parser.add_argument("--language", choices=["zh", "en"])
    parser.add_argument("--appearance", choices=["dark", "light"])
    parser.add_argument("--size", choices=["1120x720", "1440x900"])
    parser.add_argument("--background-capture", action="store_true",
                        help="Capture the QA view without requiring active-window status. Layout evidence only.")
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--workflow", choices=["deep-sky", "mosaic"], default="deep-sky")
    parser.add_argument("--updated-chrome", action="store_true", help="Match Phase 1 production unifiedCompact toolbar")
    parser.add_argument("--accessibility", choices=["increased-contrast", "reduced-transparency", "reduced-motion"], help="QA process-local framework simulation; never changes system settings")
    parser.add_argument("--verify-dismissal", action="store_true", help="Send Escape to a ready native tool/review sheet after capture")
    parser.add_argument("--native-diagnostics", action="store_true", help="Record QA native control layout and title color for rendering triage")
    parser.add_argument("--verify-fits-curve", action="store_true", help="Verify native FITS curve display and reset in the curves scene")
    args = parser.parse_args()
    if args.background_capture and (args.verify_dismissal or args.scene == "sidebar-selection"):
        parser.error("Keyboard assertions require a foreground capture")
    if args.verify_dismissal and args.scene not in ["tool", "review"]:
        parser.error("--verify-dismissal requires --scene tool or --scene review")
    if args.verify_fits_curve and args.scene != "curves":
        parser.error("--verify-fits-curve requires --scene curves")
    app = args.app.resolve()
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info.get("CFBundleIdentifier") != "dev.photonstack.qualityqa":
        parser.error("Refusing to launch a non-QA bundle")
    binary = app / "Contents/MacOS/PhotonStackQualityQA"
    root = Path(info["PhotonStackQADataRoot"])
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    try:
        record_build_provenance(binary, output, resume=args.resume, background=args.background_capture)
    except ValueError as error:
        parser.error(str(error))
    environment = dict(os.environ)
    user = root / "user"
    temporary = root / "tmp"
    user.mkdir(exist_ok=True, parents=True)
    temporary.mkdir(exist_ok=True, parents=True)
    environment.update(CFFIXED_USER_HOME=str(user), TMPDIR=str(temporary) + "/",
                       PHOTONSTACK_CALIBRATION_LIBRARY=str(root / "calibration-library"))
    helper = root / "ui-accessibility-prime"
    subprocess.run(["swiftc", "-module-cache-path", str(root / "module-cache"),
                    str(Path(__file__).with_name("ui_accessibility_prime.swift")), "-o", str(helper)], check=True)
    cases = itertools.product([args.language] if args.language else ["zh", "en"],
                              [args.appearance] if args.appearance else ["dark", "light"],
                              [args.size] if args.size else ["1120x720", "1440x900"],
                              [args.scene] if args.scene else ["welcome", "imported", "review", "basic", "advanced", "tool", "error"])
    for language, appearance, size, scene in cases:
        name = f"{language}-{appearance}-{size}-{scene}"
        if args.accessibility:
            name += "-" + args.accessibility
        if args.verify_fits_curve:
            name += "-fits-curve"
        if args.workflow == "mosaic":
            name += "-mosaic"
        report = output / f"{name}.json"
        screenshot = output / f"{name}.png"
        if not (args.resume and report.exists() and screenshot.exists()):
            ready = output / f"{name}.ready"
            ready.unlink(missing_ok=True)
            for suffix in ["captured", "dismissed"]:
                (output / f"{name}.{suffix}").unlink(missing_ok=True)
            width, height = size.split("x")
            with (output / f"{name}.log").open("w") as log:
                process = subprocess.Popen([str(binary), "--qa-scene", scene, "--qa-language", language,
                                "--qa-appearance", appearance, "--qa-width", width, "--qa-height", height,
                                "--qa-output", str(output)] + (["--qa-compact-toolbar"] if args.updated_chrome else [])
                                + (["--qa-background-capture"] if args.background_capture else [])
                                + (["--qa-accessibility", args.accessibility] if args.accessibility else [])
                                + (["--qa-verify-dismissal"] if args.verify_dismissal else [])
                                + (["--qa-native-diagnostics"] if args.native_diagnostics else [])
                                + (["--qa-verify-fits-curve"] if args.verify_fits_curve else [])
                                + (["--qa-workflow", "mosaic"] if args.workflow == "mosaic" else []), env=environment, stdout=log, stderr=log)
                try:
                    subprocess.run([str(helper), str(process.pid), scene, str(ready)]
                                   + (["--background-capture"] if args.background_capture else [])
                                   + (["--verify-dismissal"] if args.verify_dismissal else []), check=True, timeout=75, stdout=log, stderr=log)
                    if process.wait(timeout=90) != 0:
                        raise RuntimeError(f"QA process failed: {name}")
                finally:
                    if process.poll() is None:
                        process.terminate()
                        process.wait(timeout=10)
        if not report.exists() or not screenshot.exists():
            raise RuntimeError(f"Capture failed: {name}; inspect its .failure.json/.log/.ax.txt")
        if json.loads(report.read_text()).get("backgroundCapture", False) != args.background_capture:
            raise RuntimeError(f"Capture mode mismatch: {name}")
        (output / f"{name}.failure.json").unlink(missing_ok=True)
        print(name, flush=True)
    # Subset refreshes must preserve the complete directory inventory. A case is
    # valid only when both its native capture and successful sidecar are present.
    reports = []
    for screenshot in sorted(output.glob("*.png")):
        report = screenshot.with_suffix(".json")
        if report.exists() and not screenshot.with_suffix(".failure.json").exists():
            reports.append(json.loads(report.read_text()))
    (output / "matrix.json").write_text(json.dumps(reports, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
