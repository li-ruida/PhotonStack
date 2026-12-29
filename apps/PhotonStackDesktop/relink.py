"""Recover external lights and mosaic panels without discovering new files."""
from copy import deepcopy
import json
import os
from pathlib import Path
import re

from journal import unique_keys
from project_files import asset_identity, hash_file, reference
from worker import quoted


def key(value):
    return asset_identity(value)


def _frames(folder):
    frames = folder.get("frames") if isinstance(folder, dict) else None
    if not isinstance(frames, list) or not all(isinstance(frame, str) for frame in frames):
        raise ValueError("拼接面板的原片清单无效。")
    return frames


def _selections(data):
    # Swift freezes folder membership in a JSON string inside the edit or
    # artifact parameters. A historical selection can differ from today's.
    for node in (*data.get("editGraph", {}).get("operations", []), *data.get("artifacts", [])):
        params = node.get("parameters", {})
        if "panelSources" in params:
            folders = json.loads(params["panelSources"], object_pairs_hook=unique_keys)
            if not isinstance(folders, dict):
                raise ValueError("工程拼接记录的原片清单无效。")
            yield params, folders


def mosaic_rows(params):
    rows = json.loads(params["mosaicInputsV1"], object_pairs_hook=unique_keys)
    if not isinstance(rows, list) or not rows or not all(
        isinstance(row, dict) and isinstance(row.get("path"), str)
        and isinstance(row.get("sha256"), str) and re.fullmatch("[0-9a-f]{64}", row["sha256"])
        for row in rows
    ):
        raise ValueError("拼接记录的面板路径或摘要无效。")
    return rows


def _mosaic_records(data):
    for item in data.get("artifacts", []):
        params = item.get("parameters", {})
        if "mosaicInputsV1" in params:
            yield params, mosaic_rows(params)


def composite_inputs(data):
    """External layer or mask inputs. Archived products have their own location and identity."""
    artifacts = data.get("artifacts", [])
    products = None
    for item in artifacts:
        params = item.get("parameters", {})
        if "compositeInputsV1" not in params:
            continue
        from composite_jobs import composite_rows
        if products is None:
            products = {reference(url).as_posix() for a in artifacts for url in a.get("outputURLs", [])}
        for row in composite_rows(params):
            for source in (row["source"], row["mask"]):
                if source and source["path"] not in products:
                    yield source


def panel_frames(data):
    for asset in data["assets"]:
        if asset.get("mosaicFolder") is not None:
            yield from _frames(asset["mosaicFolder"])
    for _, folders in _selections(data):
        for folder in folders.values():
            yield from _frames(folder)
    for _, rows in _mosaic_records(data):
        yield from (row["path"] for row in rows)


def evidence(data, report=None):
    # A newer measurement supersedes an older digest even if the newer
    # measurement omitted it. Match the native recoverySourceDigests rule.
    sources = {key(a["originalURL"]): a.get("recoverySHA256") for a in data["assets"]}
    # A path reused for different captures cannot identify a unique panel.
    historical = {}
    for _, rows in _mosaic_records(data):
        for row in rows:
            path = key(row["path"])
            if historical.setdefault(path, row["sha256"]) != row["sha256"]:
                historical[path] = None
    for source in composite_inputs(data):
        path, digest = key(source["path"]), source["sha256"]
        if historical.setdefault(path, digest) != digest:
            historical[path] = None
    for path, digest in historical.items():
        if not sources.get(path):
            sources[path] = digest
    for measurement in ((data.get("deepSkySettings") or {}).get("lastReport"), report):
        for frame in (measurement or {}).get("frames", []):
            sources[key(frame["input"])] = frame.get("sha256")
    return {path: digest.lower() for path, digest in sources.items()
            if digest and re.fullmatch(r"[0-9a-fA-F]{64}", digest)}


def folder_matches(lights, hashes, folder):
    root = Path(folder).resolve(strict=True)
    originals = [reference(a["originalURL"]) for a in lights]
    if not originals:
        return {}
    common = list(originals[0].parts[:-1])
    for original in originals[1:]:
        while common and tuple(common) != original.parts[:len(common)]:
            common.pop()
    matched, checked = {}, {}
    for original in originals:
        identity = key(str(original))
        expected = hashes.get(identity)
        if not expected:
            continue
        candidates = [root / original.name]
        if len(common) > 1:
            candidates.insert(0, root.joinpath(*original.parts[len(common):]))
        for path in candidates:
            if not path.resolve().is_relative_to(root) or not path.is_file() or path.is_symlink():
                continue
            if path not in checked:
                checked[path] = hash_file(path)[0]
            if checked[path] == expected:
                if identity != path.as_posix():
                    matched[identity] = path
                break
    return matched


def relocate(data, mapping, hashes, kinds):
    """Rebind exact references in one pass. Keep the old snapshot on any conflict."""
    state = deepcopy(data)
    replacements, occupied = {}, {}

    def relocate_frame(url):
        original = key(url)
        replacement = mapping.get(original)
        if replacement and replacement.suffix[1:].lower() not in kinds:
            raise ValueError(f"不支持的原片格式   {replacement.name}")
        target = replacement.as_uri() if replacement else url
        identity = os.path.normcase(replacement.as_posix() if replacement else original)
        if occupied.setdefault(identity, original) != original:
            raise ValueError("重连会把多个素材指向同一文件")
        return target

    for item in state["assets"]:
        old = reference(item["originalURL"])
        original = key(item["originalURL"])
        replacement = mapping.get(original)
        url = relocate_frame(item["originalURL"])
        if replacement:
            kind = kinds[replacement.suffix[1:].lower()]
            replacements.update({str(old): str(replacement), old.as_posix(): str(replacement),
                                 original: str(replacement),
                                 item["originalURL"]: replacement.as_uri()})
            item.update(originalURL=url, kind=kind)
            item.pop("metadata", None)
        if original in hashes:
            item["recoverySHA256"] = hashes[original]
        else:
            item.pop("recoverySHA256", None)
        if item.get("mosaicFolder") is not None:
            frames = _frames(item["mosaicFolder"])
            item["mosaicFolder"]["frames"] = list(map(relocate_frame, frames))

    for params, folders in _selections(state):
        changed = False
        for group in folders.values():
            frames = _frames(group)
            moved = list(map(relocate_frame, frames))
            if moved != frames:
                group["frames"] = moved
                changed = True
        if changed:
            params["panelSources"] = json.dumps(folders, ensure_ascii=False, separators=(",", ":"), allow_nan=False)

    # Only relocate a historical source if this is the same capture.
    # A project may have reused the same pathname for multiple revisions.
    for item in state.get("artifacts", []):
        params = item.get("parameters", {})
        if "compositeInputsV1" not in params:
            continue
        from composite_jobs import composite_rows
        rows = composite_rows(params)
        changed = False
        for row in rows:
            for source in (row["source"], row["mask"]):
                if not source:
                    continue
                old = key(source["path"])
                if old in mapping and hashes.get(old) == source["sha256"]:
                    source["path"] = mapping[old].as_posix()
                    if source["recipe"]:
                        source["recipe"]["source"] = source["path"]
                    changed = True
        if changed:
            params["compositeInputsV1"] = json.dumps(rows, ensure_ascii=False, separators=(",", ":"), allow_nan=False)

    for params, rows in _mosaic_records(state):
        changed = False
        for row in rows:
            old = key(row["path"])
            if old in mapping and hashes.get(old) == row["sha256"]:
                row["path"] = str(mapping[old])
                changed = True
        if changed:
            params["mosaicInputsV1"] = json.dumps(rows, ensure_ascii=False, separators=(",", ":"), allow_nan=False)

    by_input = {"input " + quoted(old): "input " + quoted(new)
                for old, new in replacements.items() if not old.startswith("file:")}

    def update(value):
        if value.startswith(("PHOTONSTACK_DEEP_SKY_RECIPE 1\n", "PHOTONSTACK_DEEP_SKY_RECIPE 1\r\n")):
            # Only light paths are remapped. Calibration sources remain explicit.
            return re.sub(r"^input [^\r\n]*", lambda m: by_input.get(m[0], m[0]), value, flags=re.MULTILINE)
        return replacements.get(value, value)

    settings = state.get("deepSkySettings") or {}
    settings.pop("lastReport", None)
    if "overrides" in settings:
        settings["overrides"] = {update(path): choice for path, choice in settings["overrides"].items()}
    nodes = [*state.get("layers", []), *state.get("editGraph", {}).get("operations", []),
             *state.get("artifacts", []), *state.get("batchQueue", []), state.get("workspaceState", {})]
    nodes.extend(frame for a in state.get("artifacts", []) for frame in a.get("frames", []))
    for node in nodes:
        for field in ("inputURL", "sourceURL", "previewURL", "outputURL"):
            if node.get(field):
                node[field] = update(node[field])
        for field in ("parameters", "metrics"):
            if node.get(field):
                node[field] = {k: update(v) for k, v in node[field].items()}
        if "outputURLs" in node:
            node["outputURLs"] = [update(url) for url in node["outputURLs"]]
    return state
