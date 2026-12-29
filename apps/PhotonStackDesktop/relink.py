"""Recover external lights using recorded content identities, without directory scans."""
from copy import deepcopy
import os
from pathlib import Path
import re

from project_files import asset_identity, hash_file, reference
from worker import quoted


def key(value):
    return asset_identity(value)


def evidence(data, report=None):
    # A newer measurement supersedes an older digest even if the newer
    # measurement omitted it. Match the native recoverySourceDigests rule.
    sources = {key(a["originalURL"]): a.get("recoverySHA256") for a in data["assets"]}
    if not report:
        report = (data.get("deepSkySettings") or {}).get("lastReport") or {}
    for frame in report.get("frames", []):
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
    replacements, occupied = {}, set()
    for item in state["assets"]:
        old = reference(item["originalURL"])
        original = key(item["originalURL"])
        replacement = mapping.get(original)
        if replacement:
            kind = kinds.get(replacement.suffix[1:].lower())
            if not kind:
                raise ValueError(f"不支持的原片格式   {replacement.name}")
            replacements.update({str(old): str(replacement), old.as_posix(): str(replacement),
                                 original: str(replacement),
                                 item["originalURL"]: replacement.as_uri()})
            item.update(originalURL=replacement.as_uri(), kind=kind)
            item.pop("metadata", None)
        if original in hashes:
            item["recoverySHA256"] = hashes[original]
        else:
            item.pop("recoverySHA256", None)
        identity = os.path.normcase(key(item["originalURL"]))
        if identity in occupied:
            raise ValueError("重连会把多个素材指向同一文件")
        occupied.add(identity)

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
