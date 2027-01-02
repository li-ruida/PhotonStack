"""Resolve native layers to full-size inputs without trusting cached preview URLs."""
from __future__ import annotations

from dataclasses import dataclass
from functools import cached_property
from pathlib import Path
import re

import edit_replay
import mask_recipe
import relink
from journal import check_leaf, identifier
from project_files import DEVELOPED_IMAGES, asset_identity, content_digest, hash_file, native, reference


@dataclass(frozen=True)
class Source:
    label: str
    path: Path                   # Physical root, possibly inside the current package.
    logical_path: str            # Stable root key, even after moving the package.
    digest: str | None = None    # Expected root digest when the project recorded one.
    recipe: edit_replay.Recipe | None = None
    input_digest: str | None = None  # Saved composite input, after any replay.


def _source(path, key, digest=None, recipe=None):
    if path is None:
        raise ValueError("图层原图位于其他平台，请先重新链接。")
    if path.suffix.lower() not in DEVELOPED_IMAGES:
        raise ValueError("请使用已解码的 FITS、TIFF、PNG、JPEG 或 HEIF 图像。")
    if digest is not None and (not isinstance(digest, str) or not re.fullmatch("[0-9a-fA-F]{64}", digest)):
        raise ValueError("图层原图的内容摘要无效。")
    label = path.name
    if recipe and any(s.enabled for s in recipe.steps):
        label += "  ·  全尺寸重放"
    else:
        recipe = None
    return Source(label, path, key, digest.lower() if digest else None, recipe)


def file_source(path) -> Source:
    """An explicit choice, never inferred from a workspace's last selected item."""
    path = native(str(path))
    return _source(path, path.as_posix())


def _archive(project, item, url):
    key = reference(url).as_posix()
    product = project.products.get(key)
    if product is None or not product.entry:
        raise ValueError("缺少已校验的图层产物，请先保存工程版本或手动选择全尺寸图像。")
    digest = product.entry["digest"]
    params = item.get("parameters", {})
    if any(k in params and params[k] != digest
           for k in ("editOutputSHA256", "mosaicOutputSHA256", "compositeOutputSHA256")):
        raise ValueError("图层产物与归档摘要不一致。")
    return _source(product.path, key, digest)


def _index(pairs):
    """Keep duplicate keys ambiguous, independently of the project table order."""
    result = {}
    for key, value in pairs:
        result[key] = None if key in result else value
    return result


class Resolver:
    """Share metadata indexes only within one synchronous read of a project."""

    def __init__(self, project):
        self.project = project
        self.data = project.data
        self._ids = {}

    @cached_property
    def evidence(self):
        return relink.evidence(self.data)

    @cached_property
    def history(self):
        return edit_replay.History(self.project, evidence=self.evidence)

    @cached_property
    def _targets(self):
        return {i for _, i in self.history.targets}

    @cached_property
    def _assets_by_path(self):
        return _index((asset_identity(a["originalURL"]), a) for a in self.data["assets"])

    @cached_property
    def _layers_by_path(self):
        return _index((asset_identity(l["inputURL"]), l) for l in self.data.get("layers", [])
                      if l["kind"] != "mask" and l.get("inputURL"))

    def _item(self, table, key, name):
        try:
            if table not in self._ids:
                rows = self.history.nodes if table == "operations" else self.data.get(table, [])
                self._ids[table] = _index((identifier(row["id"]), (i, row)) for i, row in enumerate(rows))
            found = self._ids[table].get(identifier(key))
        except (TypeError, AttributeError, ValueError) as error:
            raise ValueError(f"图层关联的{name}标识无效。") from error
        if found is None:
            raise ValueError(f"无法唯一确定图层关联的{name}。")
        return found

    def _artifact(self, key, *, mask=False):
        _, item = self._item("artifacts", key, "蒙版" if mask else "产物")
        params = item.get("parameters", {})
        outputs = item.get("outputURLs", [])
        if not outputs or (mask and len(outputs) != 1):
            raise ValueError("图层产物没有明确的主图。")
        if mask:
            if item["kind"] != "mask":
                raise ValueError("指定的产物不是蒙版。")
        elif item["kind"] not in ("stackMaster", "editedImage", "starLayer", "meteorLayer"):
            raise ValueError("不能用序列的代表帧或蒙版代替图层原图。")
        preview = params.get("previewPath", "").strip()
        if (preview and asset_identity(preview) != asset_identity(outputs[0])
                or params.get("preview-width", "0") != "0"):
            raise ValueError("产物的预览与主图不同，请明确选择全尺寸图像。")
        return item, outputs[0]

    def _operation(self, layer):
        """Mirror ProjectReplayPlanner.editOperation(for:) but reject conflicting pins."""
        params = layer.get("parameters", {})
        url = layer.get("inputURL")
        history = self.history
        index = history.producers.get(asset_identity(url)) if url else None
        if index == -1:
            raise ValueError("多个编辑步骤指向同一图层，无法确认来源。")
        if "operationID" in params:
            by_id, _ = self._item("operations", params["operationID"], "编辑步骤")
            if index is not None and by_id != index:
                raise ValueError("图层与编辑步骤的输出不一致。")
            index = by_id
        if index is None:
            if params.get("source") == "operation" or "sourceLayerID" in params:
                raise ValueError("图层缺少明确的编辑步骤。")
            return None
        if params.get("source") == "asset":
            raise ValueError("图层路径同时指向原片和编辑结果。")
        node = history.nodes[index]
        if params.get("source") == "artifact":
            item, output = self._artifact(layer.get("sourceArtifactID"))
            if (not url or asset_identity(output) != asset_identity(url)
                    or item.get("operationKind", node["kind"]) != node["kind"]):
                raise ValueError("图层关联的产物与编辑步骤不一致。")
        op = node.get("parameters", {})
        if url and not any(op.get(k) and asset_identity(op[k]) == asset_identity(url)
                           for k in ("output", "previewOutput")):
            raise ValueError("图层与编辑步骤的输出不一致。")
        if params.get("operation", node["kind"]) != node["kind"]:
            raise ValueError("图层记录的编辑类型不一致。")
        return index

    def _plan(self, layer, index):
        # Swift layer export follows sourceLayerID, not the previous operation.
        # Accept History's plan only when the recorded paths prove the same edges.
        target = index
        history = self.history
        if index not in self._targets:
            raise ValueError("预览或辅助步骤不能作为全尺寸图层。")
        while index is not None:
            node = history.nodes[index]
            if node["kind"] == "stack" and node.get("isEnabled", True):
                break  # History requires an immutable, unambiguous stack product.
            path = node.get("parameters", {}).get("input")
            if not path:
                raise ValueError("图层步骤没有明确的输入，不能按操作顺序猜测。")
            parent = history.parents[index]
            if parent == -1:
                raise ValueError("多个编辑步骤写入同一路径，无法确认图层来源。")
            source_id = layer.get("parameters", {}).get("sourceLayerID")
            if source_id is not None:
                _, layer = self._item("layers", source_id, "上游图层")
            else:
                layer = self._layers_by_path.get(asset_identity(path), {})
                if layer is None:
                    raise ValueError("多张图层共享上游路径，请明确选择原图。")
            if layer:
                if (layer["kind"] == "mask" or not layer.get("inputURL")
                        or asset_identity(layer["inputURL"]) != asset_identity(path)
                        or self._operation(layer) != parent):
                    raise ValueError("上游图层与编辑记录不一致。")
                if parent is None:
                    self._direct(layer)
            elif parent is None and reference(path).as_posix() in self.project.products:
                raise ValueError("编辑来源只记录了归档路径，无法确认它是全尺寸图像。")
            index = parent
        recipe = history.plan(target)
        return _source(history.resolve(recipe), recipe.source, recipe.digest, recipe)

    def _direct(self, layer):
        params = layer.get("parameters", {})
        url = layer.get("inputURL")
        origin = params.get("source")
        if origin == "artifact" or layer.get("sourceArtifactID"):
            item, output = self._artifact(layer.get("sourceArtifactID"))
            if (params.get("assetID") or origin == "asset"
                    or url and asset_identity(output) != asset_identity(url)
                    or params.get("artifactKind", item["kind"]) != item["kind"]):
                raise ValueError("图层与产物记录不一致。")
            if item.get("operationKind") and (item["kind"], item["operationKind"]) != ("stackMaster", "stack"):
                raise ValueError("无法确认该产物是否为全尺寸图像，请手动选择。")
            return _archive(self.project, item, output)
        if params.get("assetID"):
            _, asset = self._item("assets", params["assetID"], "原片")
            if url and asset_identity(url) != asset_identity(asset["originalURL"]):
                raise ValueError("图层与原片路径不一致，请确认来源。")
        else:
            asset = self._assets_by_path.get(asset_identity(url)) if url else None
            if origin == "asset" or asset is None:
                raise ValueError("无法确认图层原图，不能直接使用预览，请手动选择全尺寸图像。")
        url = asset["originalURL"]
        key = reference(url).as_posix()
        if key in self.project.products:
            raise ValueError("图层路径同时指向原片和产物。")
        digest = self.evidence.get(asset_identity(url))
        return _source(native(url), key, digest)

    def native_mask(self, layer):
        """Resolve a weight map or the verified reference size for a star generator."""
        try:
            if self.project.data is not self.data:
                raise ValueError("工程已更改，请重新载入图层。")
            item, url = self._artifact(layer["maskArtifactID"], mask=True)
            index = self.history.producers.get(asset_identity(url))
            if index == -1:
                raise ValueError("多个步骤写入同一蒙版，无法确认星点参数。")
            node = self.history.nodes[index] if index is not None else None
            if (node and node["kind"] != "starMask" or item.get("operationKind") not in (None, "starMask")):
                raise ValueError("无法确认该蒙版的生成方式，请手动选择蒙版。")
            source = _archive(self.project, item, url)
            params = item.get("parameters", {})
            if node or item.get("operationKind") == "starMask":
                defaults = node.get("parameters", {}) if node else {}
                return source, mask_recipe.native_stars({**defaults, **params})
            # Ordinary manually-painted masks already contain their strokes.
            # Only a regenerated star mask needs the cumulative history.
            if "brushStrokes" in params and params.get("source") != "manualBrush":
                raise ValueError("无法确认蒙版是否已包含笔画，请手动选择。")
            return source, None
        except (TypeError, KeyError, AttributeError, IndexError, OSError, RuntimeError) as error:
            raise ValueError("蒙版来源不完整，无法确认原始尺寸。") from error

    def native_source(self, layer, mask=False) -> Source:
        """Read only graph metadata. All image hashing and replay are deferred to resolve."""
        try:
            if self.project.data is not self.data:
                raise ValueError("工程已更改，请重新载入图层。")
            if mask:
                source, plan = self.native_mask(layer)
                if plan:
                    raise ValueError("不能把步骤生成的蒙版预览当作全尺寸蒙版，请手动选择。")
                return source
            if layer["kind"] == "mask":
                raise ValueError("独立蒙版不能作为可见图层。")
            index = self._operation(layer)
            if index is None:
                return self._direct(layer)
            return self._plan(layer, index)
        except (TypeError, KeyError, AttributeError, IndexError, OSError, RuntimeError) as error:
            raise ValueError("工程图层来源不完整，无法确认全尺寸图像。") from error


def native_source(project, layer, *, mask=False) -> Source:
    return Resolver(project).native_source(layer, mask=mask)


def resolve(source: Source, worker, folder, *, version=None, with_origin=False) -> tuple[Path, str] | tuple[Path, str, str]:
    """Return the full-size input and its SHA-256, optionally including the verified root SHA-256."""
    try:
        if source.recipe:
            suffix = edit_replay.extension(worker, source.recipe.steps, source.path)
            output = Path(folder).absolute() / ("render" + suffix)
            recorded = edit_replay.render(worker, source.recipe, source.path, output, expected_version=version)
            result = output, recorded["editOutputSHA256"]
            return (*result, recorded["editInputSHA256"]) if with_origin else result
        # source_version already hashes the file on Windows and Linux. Keep
        # the regular-file check even when that digest can be reused.
        if version is not None:
            check_leaf(source.path)
            digest = content_digest(source.path, version)
        else:
            digest = hash_file(source.path)[0]
        if source.digest and source.digest != digest:
            raise ValueError(f"图层文件与工程记录的摘要不一致   {source.path.name}")
        return (source.path, digest, digest) if with_origin else (source.path, digest)
    except OSError as error:
        raise ValueError(f"无法读取图层原图或写入重放结果   {source.path.name}") from error
