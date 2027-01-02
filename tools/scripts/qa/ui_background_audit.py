#!/usr/bin/env python3
"""Compare two background matrices. This does not certify keyboard focus or active colors."""
import argparse
import hashlib
import itertools
import json
from pathlib import Path
import struct


MARKERS = {
    "welcome": {"welcome.deep-sky", "journey.import-files"},
    "imported": {"sidebar.search", "workspace.current-image"},
    "review": {"review.search"},
    "basic": {"finish.tab.basic"},
    "advanced": {"ghs.open"},
    "tool": {"ghs.save", "ghs.compare"},
    "error": {"journey.error"},
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read_matrix(root):
    report = json.loads((root / "build-provenance.json").read_text())
    require(report.get("backgroundCapture") and report["cliSHA256"] and report["binarySHA256"],
            f"{root}: missing background capture provenance")
    require(not list(root.glob("*.failure.json")), f"{root}: failed capture")
    cases = {}
    for language, appearance, size, scene in itertools.product(
            ("zh", "en"), ("light", "dark"), ("1120x720", "1440x900"), MARKERS):
        name = "-".join((language, appearance, size, scene))
        data = json.loads((root / f"{name}.json").read_text())
        require(data["case"] == name and data["backgroundCapture"], f"{name}: wrong case or mode")
        require(data["loadedAppearance"] == ("light" if appearance == "light" else "darkroom"),
                f"{name}: appearance")
        dims = tuple(map(int, size.split("x")))
        for field in ("requestedWindowPt", "actualWindowPt"):
            require((data[field]["width"], data[field]["height"]) == dims, f"{name}: {field}")
        surface = "attached-sheet" if scene in ("review", "tool") else "main-window"
        require(data["screenshotSurface"] == surface, f"{name}: wrong surface")
        if scene in ("imported", "basic", "advanced", "review"):
            require(data["canvasViewports"], f"{name}: missing viewport")
        nodes = (root / f"{name}.ax.txt").read_text().splitlines()
        ids = {row.split(" | ")[0] for row in nodes if " | " in row} - {"", "-"}
        require(MARKERS[scene] <= ids, f"{name}: missing {MARKERS[scene] - ids}")
        png = (root / f"{name}.png").read_bytes()
        require(png.startswith(b"\x89PNG\r\n\x1a\n") and png.endswith(b'IEND\xaeB`\x82'), f"{name}: incomplete PNG")
        pixels = struct.unpack(">II", png[16:24])
        expected = tuple(round(data["activeWindowPt"][k] * data["backingScale"]) for k in ("width", "height"))
        require(pixels == expected, f"{name}: image size {pixels} != {expected}")
        # Viewport coordinates in points can differ below machine display precision.
        geometry = [(key, tuple(round(view[key][axis] * data["backingScale"])
                                for axis in ("x", "y", "width", "height")))
                    for view in data["canvasViewports"] for key in ("rectPt", "scrollFramePt", "imageSizePt")]
        cases[name] = (pixels, ids, geometry, hashlib.sha256(png).hexdigest())
    require(set(cases) == {p.stem for p in root.glob("*.png")}, f"{root}: unexpected PNGs")
    return cases


def compare(before, after):
    first, second = read_matrix(before), read_matrix(after)
    changed = []
    for name, (pixels, ids, geometry, digest) in first.items():
        other, controls, frame, updated = second[name]
        require(pixels == other and geometry == frame, f"{name}: window or canvas geometry changed")
        require(ids == controls, f"{name}: accessibility identifiers changed {ids ^ controls}")
        if digest != updated:
            changed.append(name)
    return dict(checked=len(first), samePNG=len(first) - len(changed), needsVisualReview=changed)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    print(json.dumps(compare(args.before, args.after), indent=2))
