#!/usr/bin/env python3
"""Audit a phase's screenshot matrix against explicit native geometry expectations."""
import argparse
import hashlib
import itertools
import json
from pathlib import Path
import struct
import sys

sys.dont_write_bytecode = True
from ui_screenshot_index import inventory


def size(rect):
    return round(rect["width"], 4), round(rect["height"], 4)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("--phase", choices=["1", "2", "3a", "3b", "3c"], default="1")
    args = parser.parse_args()
    root = args.root.resolve()
    groups = {group: inventory(root, group) for group in ["before", "after", "accessibility", "curves", "interaction"]}
    scenes = ["welcome", "imported", "review", "basic", "advanced", "tool", "error"]
    expected = {"-".join(parts) for parts in itertools.product(["zh", "en"], ["dark", "light"], ["1120x720", "1440x900"], scenes)}
    for phase in ["before", "after"]:
        require(set(groups[phase]) == expected, f"{phase}: incomplete or unexpected matrix")
    for group, count in [("accessibility", 3), ("curves", 2), ("interaction", 3)]:
        require(len(groups[group]) == count, f"{group}: expected {count} captures")
    builds = {}
    for group in ["after", "accessibility", "curves", "interaction"]:
        provenance = root / group / "build-provenance.json"
        require(provenance.exists(), f"{group}: missing build provenance")
        builds[group] = json.loads(provenance.read_text())
        require(builds[group].get("binarySHA256") and builds[group].get("linkedBuild"),
                f"{group}: incomplete build provenance")
    require(len({build["binarySHA256"] for build in builds.values()}) == 1,
            "Updated captures mix different QA binaries")
    checked = []
    for group, cases in groups.items():
        require(not list((root / group).glob("*.failure.json")), f"{group}: failed capture evidence remains")
        for name, data in cases.items():
            png = root / group / f"{name}.png"
            content = png.read_bytes()
            require(content[:8] == b'\x89PNG\r\n\x1a\n', f"{png}: invalid PNG")
            pixels = struct.unpack(">II", content[16:24])
            wanted_pixels = tuple(round(value * data["backingScale"]) for value in size(data["activeWindowPt"]))
            require(pixels == wanted_pixels, f"{name}: PNG pixels {pixels} != active window {wanted_pixels}")
            requested = size(data["requestedWindowPt"])
            expected_parent = (1120, 772) if args.phase == "1" and group == "before" and requested == (1120, 720) else requested
            require(size(data["actualWindowPt"]) == expected_parent, f"{name}: unexpected parent dimensions")
            if group != "before":
                require(data.get("applicationActive") is True and data.get("activeWindowIsKey") is True,
                        f"{name}: capture was not the active key window")
                require(size(data["windowMinimumPt"]) == (1120, 720), f"{name}: incorrect native minimum")
                appearance = "light" if "-light-" in name else "darkroom"
                require(data["loadedAppearance"] == appearance, f"{name}: settings appearance did not load")
            expected_appearance = "NSAppearanceNameAqua" if "-light-" in name else "NSAppearanceNameDarkAqua"
            if data.get("accessibilitySimulation") == "increased-contrast":
                expected_appearance = "NSAppearanceNameAccessibilityDarkAqua"
            require(data["effectiveAppearance"] == expected_appearance, f"{name}: incorrect effective NSAppearance")
            scene = name.split("-", 3)[3]
            if data.get("accessibilitySimulation", "none") != "none":
                scene = scene.removesuffix("-" + data["accessibilitySimulation"])
            if scene in ["review", "tool"]:
                require(data["screenshotSurface"] == "attached-sheet", f"{name}: expected native sheet")
                sheet_size = ((1180, 820) if scene == "review" else (1100, 780))
                if (args.phase == "2" and group != "before") or args.phase.startswith("3"):
                    sheet_size = (1180, 780)  # Both migrated tools use the review tier.
                require(size(data["activeWindowPt"]) == sheet_size, f"{name}: wrong sheet dimensions")
            else:
                require(data["screenshotSurface"] == "main-window", f"{name}: expected main window")
            if group == "accessibility":
                key = {"increased-contrast": "increasedContrast", "reduced-transparency": "reduceTransparency", "reduced-motion": "reduceMotion"}[data["accessibilitySimulation"]]
                environment = data["accessibilityEnvironment"]
                require(environment[key] and sum(environment.values()) == 1, f"{name}: unexpected actual SwiftUI environment")
            if group == "interaction":
                if scene == "sidebar-selection":
                    require(data["selectedAsset"].endswith("0003.png"), f"{name}: native keyboard selection failed")
                else:
                    require(data.get("escapeDismissed") is True, f"{name}: Escape did not dismiss sheet")
            checked.append({"group": group, "case": name, "pixels": pixels, "sha256": hashlib.sha256(content).hexdigest()})
        if group != "before":
            (root / group / "matrix.json").write_text(json.dumps(list(cases.values()), indent=2, ensure_ascii=False) + "\n")
    canvas = []
    for language, appearance, requested in itertools.product(["zh", "en"], ["dark", "light"], ["1120x720", "1440x900"]):
        name = f"{language}-{appearance}-{requested}-basic"
        row = {"case": name}
        for phase in ["before", "after"]:
            data = groups[phase][name]
            row[phase] = {"parentPt": size(data["actualWindowPt"]), "canvasPt": size(data["canvasViewports"][0]["rectPt"])}
        row["comparableParentSize"] = row["before"]["parentPt"] == row["after"]["parentPt"]
        canvas.append(row)
    report = {"status": "PASS", "counts": {name: len(cases) for name, cases in groups.items()},
              "buildProvenance": builds,
              "canvasComparisons": canvas, "captures": checked,
              "limitations": ["Synthetic fixtures verify UI presentation, not scientific quality.",
                              "Accessibility values are simulated only in the QA process; all three actual SwiftUI environment readings are asserted.",
                              "Phase 1 baseline's 1120x720 request was clamped to 1120x772; Phase 2 uses the completed Phase 1 captures as its baseline.",
                              "The review and GHS images capture their larger native sheets; requested dimensions describe their parent main window.",
                              "NSView snapshots cover the repository's default GUI build. Modern glass-linked native builds require compositor capture instead."]}
    (root / "audit.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps({"status": report["status"], "counts": report["counts"], "verifiedCaptures": len(checked)}))


if __name__ == "__main__":
    main()
