"""Trace one project branch. Keep the native graph intact when saving a new rendition."""
from __future__ import annotations
from dataclasses import asdict, dataclass
import json
import os
from pathlib import Path
import re
import tempfile

import edit_jobs as jobs
import relink
from journal import unique_keys
from native_edits import translate
from project_files import DEVELOPED_IMAGES, asset_identity, content_digest, hash_file, local_path, publish, reference, source_version


@dataclass(frozen=True)
class Step:
    operation: str
    values: dict[str, str]
    enabled: bool = True
    native: bool = False

    def __post_init__(self):
        if type(self.enabled) is not bool or type(self.native) is not bool:
            raise ValueError("步骤开关无效。")
        if self.operation in ("export", "fits-original"):
            raise ValueError("不能将导出副本作为编辑步骤。")
        jobs.options_for(self.operation, self.values)


@dataclass(frozen=True)
class Recipe:
    source: str
    digest: str | None
    steps: tuple[Step, ...]
    anchor: str = ""


def _key(path):
    return reference(path).as_posix()


def _digest(value):
    if not isinstance(value, str) or not re.fullmatch("[0-9a-fA-F]{64}", value):
        raise ValueError("编辑记录的文件摘要无效。")
    return value.lower()


def _portable_steps(params):
    if "editStepsV1" in params:
        rows = json.loads(params["editStepsV1"], object_pairs_hook=unique_keys)
        if not isinstance(rows, list) or not rows or not all(
                isinstance(row, dict) and row.keys() == {"operation", "values", "enabled", "native"} for row in rows):
            raise ValueError("工程的编辑记录不完整。")
        steps = [Step(**row) for row in rows]
        for step in steps:
            if jobs.options_for(step.operation, step.values) != step.values:
                raise ValueError("重放步骤缺少已记录的参数。")
        return steps
    op = params["singleImageOperation"]
    metadata = {"singleImageOperation", "editInput", "editInputSHA256", "editOutputSHA256"}
    values = {key: value for key, value in params.items() if key not in metadata}
    if jobs.options_for(op, values) != values:
        raise ValueError("单图操作记录的参数不完整。")
    return [Step(op, values)]


def _advances_image(kind, params):
    # ProjectReplayPlanner.isFullResolutionExportOperation. Non-pixel nodes
    # remain part of the dependency chain, even when omitted from the UI.
    if kind in ("preview", "calibrate", "starDetect", "starMask", "inspect", "histogram",
                "artifactDetect", "cloudDetect", "export"):
        return False
    return (kind, params.get("mode")) not in (("artifactRemove", "cleanSequence"), ("meteorRestore", "extract"))


class History:
    """Only earlier producers can be dependencies. Ambiguity is local to a branch."""

    def __init__(self, project, *, evidence=None):
        self.project = project
        # A short-lived layer resolver can pin one evidence table for the
        # batch. Long-lived editors must still re-read it after a relink.
        self._evidence = evidence
        self.targets = []
        self.nodes = project.data.get("editGraph", {}).get("operations", [])
        self.parents = []
        self._assets = {asset_identity(a["originalURL"]): a["originalURL"]
                        for a in project.data["assets"]} if self.nodes else {}
        self.producers = {}
        for i, node in enumerate(self.nodes):
            p = node.get("parameters") or {}
            if not isinstance(p, dict):
                p = {}
            kind = node["kind"]
            parent = i - 1 if i else None
            if (kind == "rawDecode" and "assetID" in p) or (kind == "stretch" and p.get("mode") == "fits-review-v1"):
                parent = None
            elif "input" in p:
                try:
                    parent = self.producers.get(asset_identity(p["input"]))
                except ValueError:
                    parent = None
            self.parents.append(parent)
            if p.get("output"):
                try:
                    key = asset_identity(p["output"])
                    self.producers[key] = -1 if key in self.producers else i
                except ValueError:
                    pass  # Relative legacy paths never become implicit file inputs.
            if _advances_image(kind, p):
                name = kind + ("" if node.get("isEnabled", True) else "  ·  已停用")
                self.targets.append((f"原生编辑   {i+1}    {name}", i))

        self.edits = {}
        self.by_output = {}
        for item in project.data.get("artifacts", []):
            p = item.get("parameters", {})
            if "editInputSHA256" not in p or not (p.get("singleImageOperation") or "editStepsV1" in p):
                continue
            self.edits[item["id"]] = p
            path, = item["outputURLs"]
            key = _key(path)
            self.by_output[key] = None if key in self.by_output else item["id"]
            self.targets.append((f'{item["name"]}    ·    {reference(path).name}', item["id"]))

    def _root(self, path, pieces, *, stack=False):
        location = asset_identity(path)
        key = _key(path)
        product = self.project.products.get(key)
        if product and location in self._assets:
            raise ValueError("该位置同时有原片和工程产物，无法确认编辑来源。")
        if product and product.entry:
            if self.producers.get(location) == -1 or (not stack and location in self.producers):
                raise ValueError("无法唯一确认这份归档产物对应的原生步骤。")
            return Recipe(key, _digest(product.entry["digest"]), tuple(reversed(pieces)),
                          "从已归档的堆栈结果开始" if stack else "")
        if stack:
            raise ValueError("缺少已验证的堆栈结果，请先重新堆栈并保存版本。")
        if location in self._assets:
            evidence = self._evidence if self._evidence is not None else relink.evidence(self.project.data)
            digest = evidence.get(location)
            return Recipe(_key(self._assets[location]), digest, tuple(reversed(pieces)))
        raise ValueError("该原生分支的输入不在工程素材或归档中。")

    def plan(self, target):
        if isinstance(target, int):
            return self._native(target)
        parts = []
        seen = set()
        while True:
            if target in seen:
                raise ValueError("编辑记录存在循环。")
            seen.add(target)
            p = self.edits[target]
            parts.append(_portable_steps(p))
            key = _key(p["editInput"])
            expected = _digest(p["editInputSHA256"])
            if key not in self.by_output:
                break
            target = self.by_output[key]
            if target is None:
                raise ValueError("多个步骤对应同一产物，无法确定编辑来源。")
            if _digest(self.edits[target]["editOutputSHA256"]) != expected:
                raise ValueError("步骤输入与上一步的处理结果不一致。")
        return Recipe(key, expected, tuple(step for part in reversed(parts) for step in part))

    def _native(self, target):
        pieces = []
        while True:
            node = self.nodes[target]
            p, kind = node.get("parameters", {}), node["kind"]
            if not isinstance(p, dict) or not all(isinstance(v, str) for v in p.values()):
                raise ValueError("原生步骤的参数格式无效。")
            enabled = node.get("isEnabled", True)
            if type(enabled) is not bool:
                raise ValueError("原生编辑开关无效。")
            if enabled and kind == "stack":
                # A stack is a multi-input operation, never a single-frame filter.
                # Use only a verified, actually archived product as the new root.
                state = self.project.data.get("workspaceState", {})
                if not p.get("output") or state.get("editGraphNeedsReplay"):
                    raise ValueError("缺少已验证的堆栈结果，请先重新堆栈并保存版本。")
                return self._root(p["output"], pieces, stack=True)
            if _advances_image(kind, p):
                try:
                    operation, options = translate(kind, p)
                except ValueError:
                    if enabled:
                        raise
                else:
                    pieces.append(Step(operation, options, enabled, native=True))
            parent = self.parents[target]
            if parent == -1:
                raise ValueError("多个原生步骤写入同一路径，无法确认编辑来源。")
            if parent is None:
                path = p.get("input")
                if kind == "rawDecode" and "assetID" in p:
                    path = next((a["originalURL"] for a in self.project.data["assets"]
                                 if a["id"].lower() == p["assetID"].lower()), None)
                if not path:
                    raise ValueError("没有明确记录此分支的原图，不能根据当前选中项推断。")
                return self._root(path, pieces)
            target = parent

    def resolve(self, recipe):
        product = self.project.products.get(recipe.source)
        return product.path if product else local_path(recipe.source)


def extension(worker, steps, source):
    suffix = Path(source).suffix.lower()
    for step in steps:
        if not step.enabled:
            continue
        if step.native and suffix in jobs.FITS and step.operation not in ("auto-stretch", "develop", "crop-aspect"):
            raise ValueError("该原生步骤会把科学数据转为显示图。请先显影或拉伸。")
        if step.native and suffix not in DEVELOPED_IMAGES:
            raise ValueError("此分支依赖原生 RAW 解码设置。请先生成并确认显示图。")
        suffix = jobs.extensions(step.operation, "input" + suffix, worker)[0]
    if not any(s.enabled for s in steps):
        raise ValueError("请至少启用一个处理步骤。")
    return suffix


def render(worker, recipe, source, destination, *, progress=lambda i, n, name: None, cancelled=lambda: False,
           expected_version=None):
    """Render privately and publish only a complete new image. Never execute stored paths as options."""
    source = Path(source).absolute()
    destination = Path(destination).absolute()
    suffix = extension(worker, recipe.steps, source)
    if destination.suffix.lower() != suffix or os.path.lexists(destination):
        raise ValueError(f"请选择未使用的 {suffix} 文件名。")
    # A composite has already pinned this input. The first step checks
    # that exact version again before decoding, and so does publication.
    version = source_version(source) if expected_version is None else expected_version
    digest = content_digest(source, version)
    if recipe.digest and digest != recipe.digest:
        raise ValueError("原片与记录的内容摘要不符。请重连原片或明确选择另一张图套用。")
    active = [step for step in recipe.steps if step.enabled]
    # The first FITS step checks both the linear profile and native RGB
    # requirement against a single worker inspection of that same input.
    require_rgb = any(step.native for step in active)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".photonstack-replay-") as folder:
        current = source
        for i, step in enumerate(active, 1):
            if cancelled():
                return None
            progress(i, len(active), jobs.OPERATIONS[step.operation])
            ext = jobs.extensions(step.operation, current, worker)[0]
            path = Path(folder) / f"step-{i}{ext}"
            jobs.submit(worker, current, path, step.operation, step.values,
                        expected_version=version if i == 1 else None, require_rgb=i == 1 and require_rgb)
            if i > 1:
                current.unlink()
            current = path
        output_digest = hash_file(current)[0]
        if version != source_version(source):
            raise ValueError("处理期间原片已更改，未发布结果。")
        if cancelled():
            return None
        saved = [dict(asdict(step), values=jobs.options_for(step.operation, step.values)) for step in recipe.steps]
        params = dict(editInput=recipe.source, editInputSHA256=digest, editOutputSHA256=output_digest,
                      editStepsV1=json.dumps(saved, ensure_ascii=False,
                                             allow_nan=False, separators=(",", ":")))
        publish(current, destination)
        return params
