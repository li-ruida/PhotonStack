#!/usr/bin/env python3
"""Build an offline index of native QA captures; never changes image files."""
import argparse
import html
import json
from pathlib import Path


def dimensions(rect):
    if not rect:
        return "—"
    return f"{rect['width']:.0f} × {rect['height']:.0f} pt"


def inventory(root, directory):
    records = {}
    for png in sorted((root / directory).glob("*.png")):
        sidecar = png.with_suffix(".json")
        if not sidecar.exists() or png.with_suffix(".failure.json").exists():
            continue
        data = json.loads(sidecar.read_text())
        records[data["case"]] = data
    return records


def card(directory, name, data):
    if not data:
        return '<div class="missing">No capture</div>'
    path = html.escape(f"{directory}/{name}", quote=True)
    canvas = ", ".join(dimensions(item["rectPt"]) for item in data.get("canvasViewports", [])) or "—"
    detail = (f"Parent {dimensions(data['actualWindowPt'])} · "
              f"Active {dimensions(data['activeWindowPt'])} · Canvas {canvas}")
    evidence = data.get("effectiveAppearance", "")
    if data.get("accessibilitySimulation", "none") != "none":
        evidence += " · SwiftUI " + json.dumps(data.get("accessibilityEnvironment", {}))
    if data.get("escapeDismissed"):
        evidence += " · Native Escape dismissed sheet"
    if name.endswith("sidebar-selection"):
        evidence += " · AX selection + DownArrow → " + data.get("selectedAsset", "")
    return (f'<figure><figcaption><strong>{html.escape(directory)}</strong> · '
            f'<a href="{path}.png">Original PNG</a> · <a href="{path}.json">Metadata</a></figcaption>'
            f'<a href="{path}.png"><img loading="lazy" src="{path}.png" alt="{html.escape(name)}"></a>'
            f'<p>{html.escape(detail)}</p><small>{html.escape(data.get("screenshotSurface", ""))} · '
            f'{html.escape(evidence)}</small></figure>')


def section(name, records):
    language, appearance, size, scene = name.split("-", 3)
    attrs = {"language": language, "appearance": appearance, "size": size, "scene": scene}
    attributes = " ".join(f'data-{key}="{html.escape(value, quote=True)}"' for key, value in attrs.items())
    return (f'<section {attributes}><h2>{html.escape(name)}</h2><div class="pair">' +
            "".join(card(directory, name, data) for directory, data in records) + '</div></section>')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path, help="Directory containing before/after and supplemental captures")
    args = parser.parse_args()
    root = args.root.resolve()
    groups = {name: inventory(root, name) for name in ["before", "after", "accessibility", "curves", "interaction"]}
    names = sorted(set(groups["before"]) | set(groups["after"]))
    body = [section(name, [(phase, groups[phase].get(name)) for phase in ["before", "after"]]) for name in names]
    for group in ["accessibility", "curves", "interaction"]:
        body.extend(section(name, [(group, data)]) for name, data in groups[group].items())
    counts = " · ".join(f"{name}: {len(records)}" for name, records in groups.items())
    page = '''<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>PhotonStack · STAGE native UI evidence</title>
<style>
*{box-sizing:border-box}body{font:14px system-ui,sans-serif;margin:0;background:#171719;color:#e5e5e7}
header{padding:24px;position:sticky;top:0;background:#202024ee;backdrop-filter:blur(12px);z-index:1}
h1{margin:0 0 8px;font-size:22px}p{margin:8px 0}nav{display:flex;gap:14px;flex-wrap:wrap;margin-top:16px}
select{font:inherit;padding:5px;background:#303035;color:inherit;border:1px solid #777;border-radius:4px}
main{padding:0 24px 40px}h2{font-size:16px;margin:22px 0 10px}.pair{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:18px}
figure{margin:0;padding:12px;background:#242428;border:1px solid #45454b;border-radius:8px}
figure:only-child{grid-column:1/-1;max-width:1440px}figcaption{margin-bottom:10px}img{display:block;width:100%;height:auto}
a{color:#9cc8ff}small{color:#bdbdc5;overflow-wrap:anywhere}.missing{padding:20px}[hidden]{display:none!important}
@media(max-width:900px){.pair{grid-template-columns:1fr}header{position:static}}
</style><header><h1>PhotonStack · Obsidian Darkroom v2 · STAGE</h1>
<p>COUNTS</p><p>Native isolated QA captures. Click an image for its original PNG; metadata dimensions are points.</p>
<p>Parent and active sheet sizes are recorded separately. Compare the actual parent sizes before interpreting canvas-area changes; sheet defaults can differ between phases.</p>
<p>Accessibility captures simulate NSWorkspace values within the QA process only. Fixtures are synthetic display evidence, not scientific image-quality validation.</p>
<nav><label>Language <select data-filter="language"></select></label><label>Appearance <select data-filter="appearance"></select></label>
<label>Requested size <select data-filter="size"></select></label><label>Scene <select data-filter="scene"></select></label><span id="count"></span></nav></header><main>BODY</main>
<script>
const sections=[...document.querySelectorAll('section')], filters=[...document.querySelectorAll('select')];
for(const select of filters){const key=select.dataset.filter;for(const value of ['',...new Set(sections.map(s=>s.dataset[key]))].sort()){select.add(new Option(value||'All',value));}}
function update(){let count=0;for(const section of sections){section.hidden=filters.some(f=>f.value&&section.dataset[f.dataset.filter]!==f.value);if(!section.hidden)count++;}document.getElementById('count').textContent=count+' cases';}
for(const filter of filters)filter.addEventListener('change',update);update();
</script></html>'''
    destination = root / "index.html"
    destination.write_text(page.replace("STAGE", html.escape(root.name.removeprefix("ui-redesign-").replace("phase", "Phase "))).replace("COUNTS", html.escape(counts)).replace("BODY", "\n".join(body)))
    print(destination)
    print(counts)


if __name__ == "__main__":
    main()
