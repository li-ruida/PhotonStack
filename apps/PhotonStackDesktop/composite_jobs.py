"""Resolve full-size layers, composite in the worker, and retain a verifiable recipe."""
from __future__ import annotations

from dataclasses import asdict, dataclass, replace
import json
import os
from pathlib import Path
import re
import tempfile
from unicodedata import normalize

from edit_jobs import options_for
from edit_replay import Recipe, Step
from journal import check_leaf, unique_keys
import layer_sources
import mask_recipe
from layer_sources import Source
from project_files import (asset_identity, content_digest, local_path, native, publish_verified, reference,
                           source_version, stamp)
from worker import invoke_streamed


@dataclass(frozen=True)
class Layer:
    source: Source
    blend: str = "normal"
    opacity: float = 1
    mask: Source | None = None
    invert: bool = False
    density: float = 1
    feather: float = 0
    plan: mask_recipe.Plan | None = None


def _style(layer):
    if layer.blend not in ("normal", "screen", "multiply", "overlay", "lighten"):
        raise ValueError("不支持的图层混合模式。")
    if type(layer.invert) is not bool or any(type(v) not in (float, int) or not 0 <= v <= limit for v, limit in
                                           ((layer.opacity, 1), (layer.density, 1), (layer.feather, .1))):
        raise ValueError("图层不透明度和蒙版浓度应在 0 到 1 之间，羽化应在 0 到 0.1 之间。")
    if layer.plan is not None:
        layer.plan.validate(layer.mask is not None)
    elif layer.mask is None and (layer.invert or layer.density != 1 or layer.feather != 0):
        raise ValueError("设置反相、浓度或羽化前，请先选择蒙版。")
    return dict(blend=layer.blend, opacity=layer.opacity, invert=layer.invert, density=layer.density, feather=layer.feather)


def _key(path):
    return reference(str(path)).as_posix()


def _recipe(row):
    data = row["recipe"]
    if data is None:
        if row["sha256"] != row["inputSHA256"]:
            raise ValueError("直接使用的原图与合成输入摘要不一致。")
        return None
    if (not isinstance(data, dict) or data.keys() != {"source", "digest", "anchor", "steps"}
            or data["source"] != row["path"] or data["digest"] != row["sha256"]
            or not isinstance(data["anchor"], str) or not isinstance(data["steps"], list)):
        raise ValueError("图层重放记录与原图不一致。")
    if not all(isinstance(s, dict) and s.keys() == {"operation", "values", "enabled", "native"} for s in data["steps"]):
        raise ValueError("图层重放步骤字段不完整。")
    steps = tuple(Step(**step) for step in data["steps"])
    if not any(s.enabled for s in steps) or any(options_for(s.operation, s.values) != s.values for s in steps):
        raise ValueError("图层重放记录的步骤参数不完整。")
    return Recipe(data["source"], data["digest"], steps, data["anchor"])


def composite_rows(params):
    """Decode only logical names. Parsing an imported project must never open a file."""
    try:
        if not re.fullmatch("[a-f0-9]{64}", params["compositeOutputSHA256"]):
            raise ValueError("图层成片摘要无效。")
        rows = json.loads(params["compositeInputsV1"], object_pairs_hook=unique_keys)
        if not isinstance(rows, list) or not rows:
            raise ValueError("图层合成记录为空。")
        for row in rows:
            if not isinstance(row, dict) or row.keys() - {"plan"} != {"source", "mask", "blend", "opacity", "invert", "density", "feather"}:
                raise ValueError("图层合成记录字段不完整。")
            plan = mask_recipe.Plan.recorded(row["plan"]) if "plan" in row else None
            _style(Layer(**dict(row, plan=plan)))
            for key in ("source", "mask"):
                source = row[key]
                if key == "mask" and source is None:
                    continue
                if (not isinstance(source, dict) or source.keys() != {"path", "sha256", "inputSHA256", "recipe"}
                        or _key(source["path"]) != source["path"]
                        or not all(re.fullmatch("[a-f0-9]{64}", source[k]) for k in ("sha256", "inputSHA256"))):
                    raise ValueError("图层来源或摘要无效。")
                _recipe(source)
        return rows
    except (TypeError, KeyError, AttributeError) as error:
        raise ValueError("图层合成记录无效。") from error


def previous(project, params):
    """Use the current product location, retaining the original graph key and both digests."""
    def restore(row):
        key = row["path"]
        product = project.products.get(key)
        if product is None:
            # A subsequent Swift save can re-key a product to its archive
            # URL without rewriting nested JSON. Never bypass a changed
            # original, or infer a replacement from a file name alone.
            original = local_path(key)
            if original is None or not os.path.lexists(original):
                name = reference(key).name
                matches = [p for p in project.products.values() if p.entry and p.path.name == name
                           and p.entry["digest"] == row["sha256"]]
                if len(matches) > 1:
                    raise ValueError(f"合成记录匹配多份同名归档，无法确认来源    {name}")
                if matches:
                    product = matches[0]
        source = layer_sources.file_source(product.checked() if product else native(key))
        recipe = _recipe(row)
        return replace(source, label=source.label + ("  ·  全尺寸重放" if recipe else ""), logical_path=key,
                       digest=row["sha256"], input_digest=row["inputSHA256"], recipe=recipe)

    return [Layer(**dict(row, source=restore(row["source"]), mask=restore(row["mask"]) if row["mask"] else None,
                         plan=mask_recipe.Plan.recorded(row["plan"]) if "plan" in row else None))
            for row in composite_rows(params)]


def _name(path):
    return normalize("NFC", asset_identity(str(path))).casefold()


def _verify(worker, report, staged, count):
    fits = staged.suffix == ".fits"
    bits = 32 if fits else 16
    if (not isinstance(report, dict) or report.get("type") != "complete" or report.get("command") != "layer-compose"
            or report.get("output") != str(staged) or report.get("layers") != count
            or report.get("domain") != "display" or report.get("bitsPerChannel") != bits
            or any(type(report.get(k)) is not int or report[k] <= 0 for k in ("width", "height"))):
        raise ValueError("图层合成报告与请求的图层数、输出或显示位深不符。")
    leaf = check_leaf(staged)
    if leaf.st_nlink != 1 or leaf.st_size < 12:
        raise ValueError("合成结果无效或与其他文件共享。")
    info = worker.query("inspect", staged, timeout=None)
    if (not isinstance(info, dict) or info.get("format") != ("FITS" if fits else "PNG") or info.get("channels") != 4
            or any(info.get(k) != report[k] for k in ("width", "height", "bitsPerChannel"))):
        raise ValueError("图层合成文件与报告的尺寸或位深不符。")
    if fits:
        if (info.get("metadata", {}).get("colorProfile") != "SRGB-DISPLAY" or leaf.st_size % 2880
                or leaf.st_size < 2880 + 16 * info["width"] * info["height"]):
            raise ValueError("合成结果不是完整的显示域 FITS。")
    else:
        with staged.open("rb") as stream:
            stream.seek(-12, os.SEEK_END)
            if stream.read() != b"\0\0\0\0IEND\xaeB`\x82":
                raise ValueError("合成 PNG 文件不完整。")
    return stamp(leaf)[1]


def run(worker, layers, destination, on_progress=lambda event: None, *, on_mask=None):
    layers = list(layers)
    if not layers:
        raise ValueError("请先添加至少一个可见图层。")
    rows = [_style(layer) for layer in layers]
    output = native(str(destination))
    suffix = output.suffix.lower()
    if suffix not in (".png", ".fits") or not output.parent.is_dir() or os.path.lexists(output):
        raise ValueError("请在已有文件夹内指定未占用的新 .png 或 .fits 文件名。")
    target = _name(output)
    parent = output.parent.resolve(strict=True)
    original_parent = parent.stat()
    cache, versions = {}, {}

    def resolve(source):
        if not isinstance(source, Source) or not source.path.is_absolute():
            raise ValueError("请指定有效的图层或蒙版来源。")
        logical = _key(source.logical_path)
        if target in (_name(source.path), _name(logical)):
            raise ValueError("合成输出不能与原图或蒙版同名。")
        recipe = source.recipe
        if recipe and not any(step.enabled for step in recipe.steps):
            raise ValueError("图层重放记录中没有已启用的步骤。")
        steps = [dict(asdict(s), values=options_for(s.operation, s.values)) for s in recipe.steps] if recipe else []
        key = (source.path, json.dumps(steps, sort_keys=True, allow_nan=False))
        if key not in cache:
            if source.path not in versions:
                versions[source.path] = source_version(source.path)
            work = folder / str(len(cache))
            work.mkdir()
            path, actual = layer_sources.resolve(source, worker, work, version=versions[source.path])
            root = actual
            if recipe:
                if path.parent != work or check_leaf(path).st_nlink != 1:
                    raise ValueError("重放结果不在指定的临时目录内。")
                versions[path] = source_version(path)
                if content_digest(path, versions[path]) != actual:
                    raise ValueError("重放结果已变化。")
                root = content_digest(source.path, versions[source.path])
            cache[key] = path, root, actual
        path, root, actual = cache[key]
        if (source.digest is not None and source.digest != root
                or source.input_digest is not None and source.input_digest != actual):
            raise ValueError("图层或蒙版的内容与合成记录摘要不符。")
        record = None
        if recipe:
            if _key(recipe.source) != logical or recipe.digest is not None and recipe.digest != root:
                raise ValueError("图层重放来源与原图不符。")
            record = dict(source=logical, digest=root, steps=steps, anchor=recipe.anchor)
        return path, dict(path=logical, sha256=root, inputSHA256=actual, recipe=record)

    with tempfile.TemporaryDirectory(dir=parent, prefix=".photonstack-composite-") as temp:
        folder = Path(temp)
        staged = folder / ("composite" + suffix)
        args = ["layer-compose", "--output", staged]
        generated = {}
        for layer, row in zip(layers, rows):
            path, row["source"] = resolve(layer.source)
            args.extend(("--layer", path, "--blend", layer.blend, "--opacity", str(layer.opacity)))
            mask = row["mask"] = None
            if layer.mask is not None:
                mask, row["mask"] = resolve(layer.mask)
            if layer.plan is not None:
                plan = replace(layer.plan, pixels=None)
                key = (path if plan.base != "file" else None, mask, plan)
                if key not in generated:
                    work = folder / f"mask-{len(generated)}"
                    work.mkdir()
                    rendered = mask_recipe.render(worker, plan, path, mask, work)
                    if rendered != mask:
                        versions[rendered] = source_version(rendered)
                    generated[key] = rendered
                mask = generated[key]
                args.append("--mask-digest")
            if mask is not None:
                if on_mask:
                    on_mask(path, mask)
                args.extend(("--mask", mask, "--invert", "on" if layer.invert else "off",
                             "--density", str(layer.density), "--feather", str(layer.feather)))
        report = invoke_streamed(worker, args, on_progress)
        inspected = _verify(worker, report, staged, len(layers))
        planned = [(layer.plan, row) for layer, row in zip(layers, rows) if layer.plan]
        digests = report.get("maskDigests", [])
        if not isinstance(digests, list) or len(digests) != len(planned):
            raise ValueError("生成的蒙版数量与像素摘要不一致。")
        for (plan, row), digest in zip(planned, digests):
            if not isinstance(digest, str) or plan.pixels is not None and digest != plan.pixels:
                raise ValueError("蒙版像素与预览或保存记录不一致，已停止合成。")
            row["plan"] = replace(plan, pixels=digest).record()
        params = {"compositeInputsV1": json.dumps(rows, ensure_ascii=False, separators=(",", ":"), allow_nan=False)}
        params["compositeOutputSHA256"] = publish_verified(staged, output, parent, original_parent, inspected,
                                                          versions.items())
    report["output"] = str(output)
    return report, params
