#!/usr/bin/env python3
"""Verify native sheet lifecycle evidence and build a browsable image index."""
import argparse
import hashlib
import html
import itertools
import json
from pathlib import Path
import struct
import sys

sys.dont_write_bytecode = True
from ui_sheet_matrix import SHEETS

COMPACT = {"new-project", "ser-import", "xisf-exchange", "spcc-narrowband", "workspace-export"}
REVIEW = {"deep-sky", "ghs", "background", "plate-solve", "spcc", "sky-annotation", "photometry",
          "calibration-library", "calibration-build", "calibration-job"}
SIZES = {"compact": ((560, 420), (560, 420)), "standard": ((880, 620), (800, 540)),
         "review": ((1180, 780), (980, 640))}


def dimensions(rect):
    return rect["width"], rect["height"]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def close(actual, expected):
    return all(abs(a - b) <= 1.5 for a, b in zip(actual, expected))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--language", choices=["zh", "en"])
    parser.add_argument("--appearance", choices=["dark", "light"])
    parser.add_argument("--sheet", action="append", choices=SHEETS, help="Audit only selected sheets; defaults to the complete inventory")
    args = parser.parse_args()
    root = args.directory.resolve()
    languages = [args.language] if args.language else ["zh", "en"]
    appearances = [args.appearance] if args.appearance else ["dark", "light"]
    selected_sheets = args.sheet or SHEETS
    expected = set(itertools.product(languages, appearances, selected_sheets))
    require(not list(root.glob("*.failure.json")), "Failed lifecycle evidence remains")
    provenance = json.loads((root / "build-provenance.json").read_text())
    require(provenance.get("binarySHA256") and provenance.get("linkedBuild"), "Missing build provenance")
    records = []
    cards = []
    observed = set()
    hashes = []
    for path in sorted(root.glob("*-sheet-*.json")):
        data = json.loads(path.read_text())
        if "phases" not in data:
            continue
        name = data["case"]
        language, appearance, _, tool = name.split("-", 3)
        tool = tool.removeprefix("sheet-")
        if language not in languages or appearance not in appearances or tool not in selected_sheets:
            continue
        key = language, appearance, tool
        require(key not in observed, f"Duplicate lifecycle: {key}")
        observed.add(key)
        require(tool in SHEETS, f"Unknown tool: {tool}")
        for flag in ["escapeDismissed", "reopenedEscapeDismissed", "resizeVerified", "sizeRestored"]:
            require(data.get(flag) is True, f"{name}: {flag} failed")
        require(data.get("dragEvidence", {}).get("method") == "CGEvent real bottom-right corner drag", f"{name}: no real drag evidence")
        phases = {phase["phase"]: phase for phase in data["phases"]}
        require(set(phases) == {"initial", "minimum", "resized", "reopened"}, f"{name}: incomplete phases")
        tier = "compact" if tool in COMPACT else "review" if tool in REVIEW else "standard"
        initial, minimum = SIZES[tier]
        require(close(dimensions(phases["initial"]["sheetContentPt"]), initial), f"{name}: wrong initial size")
        require(close(dimensions(phases["minimum"]["sheetContentPt"]), minimum), f"{name}: wrong minimum size")
        resized = dimensions(phases["resized"]["sheetContentPt"])
        require(all(a > b + 2 for a, b in zip(resized, minimum)), f"{name}: drag did not enlarge both axes")
        require(close(dimensions(phases["reopened"]["sheetContentPt"]), resized), f"{name}: actual dragged size not restored")
        for phase, evidence in phases.items():
            require(evidence["applicationActive"] and evidence["activeWindowIsKey"], f"{name}/{phase}: inactive capture")
            require(evidence["resizable"] is True, f"{name}/{phase}: not resizable")
            require(evidence["screenshotSurface"] == "attached-sheet", f"{name}/{phase}: wrong surface")
            require(evidence["loadedAppearance"] == ("light" if appearance == "light" else "darkroom"), f"{name}/{phase}: wrong setting")
            require(evidence["effectiveAppearance"] == ("NSAppearanceNameAqua" if appearance == "light" else "NSAppearanceNameDarkAqua"), f"{name}/{phase}: wrong native appearance")
            require(close(dimensions(evidence["sheetMinimumContentPt"]), minimum), f"{name}/{phase}: wrong native minimum")
            image_name = name + "-" + phase + ".png"
            png = (root / image_name).read_bytes()
            require(png[:8] == b"\x89PNG\r\n\x1a\n", f"{image_name}: invalid PNG")
            pixels = struct.unpack(">II", png[16:24])
            expected_pixels = tuple(round(x * evidence["backingScale"]) for x in dimensions(evidence["activeWindowPt"]))
            require(pixels == expected_pixels, f"{image_name}: pixels do not match native window")
            hashes.append({"file": image_name, "sha256": hashlib.sha256(png).hexdigest()})
            label = f"{tool} · {language} · {appearance} · {phase} · {dimensions(evidence['sheetContentPt'])} pt"
            attrs = f'data-tool="{tool}" data-language="{language}" data-appearance="{appearance}" data-phase="{phase}"'
            cards.append(f'<figure {attrs}><figcaption>{html.escape(label)} · <a href="{html.escape(name)}.json">Lifecycle evidence</a></figcaption><a href="{image_name}"><img loading="lazy" src="{image_name}" alt="{html.escape(label)}"></a></figure>')
        records.append({"case": name, "tier": tier, "initial": initial, "minimum": minimum, "draggedAndRestored": resized})
    require(observed == expected, f"Incomplete matrix; missing={sorted(expected-observed)}, extra={sorted(observed-expected)}")
    report = {"status": "PASS", "lifecycles": len(records), "captures": len(hashes), "buildProvenance": provenance,
              "cases": records, "imageHashes": hashes,
              "limits": ["Synthetic isolated UI fixtures; does not establish scientific accuracy or all external-tool success states.",
                         "Escape is checked in the fixture's idle state, not during every transaction.",
                         "Resize restoration uses actual native dimensions after real pointer dragging; screen delta need not equal content-size delta.",
                         "Same-process reopen does not independently prove restoration across application relaunch."]}
    (root / "sheet-audit.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
    page = '''<!doctype html><meta charset="utf-8"><title>PhotonStack · Sheet lifecycle evidence</title>
<style>body{background:#171719;color:#eee;font:14px system-ui;margin:24px}header{position:sticky;top:0;background:#202024;padding:12px;z-index:1}nav{display:flex;gap:16px}select{font:inherit}figure{margin:18px 0;padding:12px;background:#242428;border-radius:8px}img{display:block;max-width:100%;height:auto;margin-top:10px}a{color:#9cc8ff}[hidden]{display:none!important}</style>
<header><h1>PhotonStack · Sheet lifecycle evidence</h1><p>Real shipping views in an isolated QA host. Every case: open → exact minimum → real corner drag → Escape → reopen at actual recorded size → Escape.</p><nav><label>Tool <select data-key="tool"></select></label><label>Language <select data-key="language"></select></label><label>Appearance <select data-key="appearance"></select></label><label>Phase <select data-key="phase"></select></label><span id="count"></span></nav></header>
BODY<script>const cards=[...document.querySelectorAll('figure')],filters=[...document.querySelectorAll('select')];for(const f of filters){for(const v of ['',...new Set(cards.map(c=>c.dataset[f.dataset.key]))].sort())f.add(new Option(v||'All',v));if(f.dataset.key==='phase')f.value='minimum';}function update(){let count=0;for(const c of cards){c.hidden=filters.some(f=>f.value&&c.dataset[f.dataset.key]!==f.value);if(!c.hidden)count++;}document.getElementById('count').textContent=count+' captures';}filters.forEach(f=>f.addEventListener('change',update));update();</script>'''
    (root / "index.html").write_text(page.replace("BODY", "\n".join(cards)))
    print(json.dumps({"status": "PASS", "lifecycles": len(records), "captures": len(hashes)}))


if __name__ == "__main__":
    main()
