"""Run the shared mosaic engine and publish one verified scientific FITS product."""
import json
import math
import os
from pathlib import Path
import re
import tempfile
from unicodedata import normalize

from edit_jobs import FITS, content_digest, publish
from journal import check_leaf
from project_files import asset_identity, hash_file, native, source_version, stamp


_CHOICES = {
    "alignment": ("manual", "auto", "wcs"),
    "projection": ("planar", "cylindrical", "cylindrical-precise"),
    "layout": ("horizontal", "grid"),
    "blend": ("average", "feather", "multiband"),
    "background-match": ("constant", "adaptive"),
    "exposure-match": ("on", "off"),
    "seam-diagnostics": ("on", "off"),
}
_MINIMUM = {"overlap-pixels": 0, "columns": 1, "preview-width": 0, "alignment-width": 1}


def _arguments(options):
    # Unknown options become positional image paths in the CLI. Keep --output private.
    args = []
    for key, value in options.items():
        if not isinstance(value, str):
            raise ValueError(f"拼接参数 {key} 需要文本值。")
        if key in _MINIMUM:
            if not re.fullmatch("[0-9]+", value) or not _MINIMUM[key] <= int(value) <= 0xffffffff:
                raise ValueError(f"拼接参数 {key} 需要不小于 {_MINIMUM[key]} 的有效整数。")
        elif value not in _CHOICES.get(key, ()):
            raise ValueError(f"拼接参数或取值无效    {key}")
        args.extend(("--" + key, value))
    return args


def _invoke(worker, args, on_progress):
    # Progress events bracket a pretty-printed completion report, including
    # large seam grids. Keep stderr separate so neither stream blocks the other.
    body = []
    with tempfile.TemporaryFile() as errors, worker.start(args, errors, progress=True) as process:
        try:
            for line in process.stdout:
                if line.startswith('{"type":"progress",'):
                    on_progress(json.loads(line))
                else:
                    body.append(line)
            status = process.wait()
        finally:
            if process.poll() is None:
                process.kill()
        if status or not body:
            errors.seek(0)
            detail = errors.read(8192).decode("utf-8", errors="replace")
            try:
                detail = json.loads(detail)["message"]
            except (ValueError, KeyError, TypeError):
                pass
            raise ValueError(detail or "拼接引擎未返回完整报告。")
    return json.loads("".join(body))


def _finite(value):
    return type(value) in (int, float) and math.isfinite(value)


def _placement(row, index, alignment):
    models = ("manual", "translation", "similarity", "affine") if alignment == "auto" else (alignment,)
    return (isinstance(row, dict) and row.get("index") == index and row.get("model") in models
            and type(row.get("fallback")) is bool and type(row.get("matches")) is int and row["matches"] >= 0
            and _finite(row.get("x")) and _finite(row.get("y")))


def _verify(worker, report, paths, staged, options):
    if (not isinstance(report, dict) or report.get("type") != "complete" or report.get("command") != "mosaic"
            or report.get("fitsValues") != "scientific" or report.get("output") != str(staged)
            or report.get("frames") != len(paths) or report.get("blend") != options.get("blend", "feather")
            or type(report.get("matches")) is not int or report["matches"] < 0
            or report.get("wcsP95Pixels") is not None and not _finite(report["wcsP95Pixels"])
            or any(type(report.get(k)) is not int or report[k] <= 0 for k in ("width", "height"))):
        raise ValueError("拼接报告与请求的帧数、尺寸、融合方式或输出不符。")
    alignment = options.get("alignment")
    if alignment is None:
        alignment = "auto" if len(paths) >= 2 and all(p.suffix.lower() in FITS for p in paths) else "manual"
    rows = report.get("placements")
    if (not isinstance(rows, list) or len(rows) != len(paths)
            or any(not _placement(row, i, alignment) for i, row in enumerate(rows))
            or report.get("fallbackPanels") != sum(row["fallback"] for row in rows)
            or report.get("autoAligned") is not (alignment == "auto")
            or alignment != "auto" and any(row.get("model") != alignment for row in rows)):
        raise ValueError("拼接报告中的逐图定位与请求不符。")
    seams = report.get("seams")
    if options.get("seam-diagnostics") != "off":
        # Auto-alignment measures seams before the optional final downsample.
        # The diagnostic grid can therefore be larger than the preview.
        preview = int(options.get("preview-width", "0")) > 0
        if (not isinstance(seams, dict) or seams.get("inputs") != list(map(str, paths))
                or seams.get("preview") is not preview or not isinstance(seams.get("pairs"), list)
                or (not preview or alignment != "auto") and any(seams.get(k) != report[k] for k in ("width", "height"))):
            raise ValueError("接缝诊断与拼接图像不符。")
    elif seams is not None:
        raise ValueError("引擎未按要求关闭接缝诊断。")

    leaf = check_leaf(staged)
    if leaf.st_nlink != 1 or not leaf.st_size:
        raise ValueError("拼接输出为空或与其他文件共享。")
    # The engine's inspect command reads the header only. A complete FITS
    # file must also contain at least one header block and all pixel planes.
    info = worker.query("inspect", staged, timeout=None)
    if (not isinstance(info, dict) or info.get("format") != "FITS" or info.get("bitsPerChannel") != 32
            or info.get("channels") not in (1, 3, 4) or any(info.get(k) != report[k] for k in ("width", "height"))
            or leaf.st_size % 2880 or leaf.st_size < 2880 + 4 * info["channels"] * info["width"] * info["height"]):
        raise ValueError("拼接输出不是与报告一致的完整 32 位 FITS。")
    return stamp(leaf)[1]


def run(worker, inputs, destination, options, on_progress=lambda event: None, *, expected=None):
    """Keep panel order, options and source identities together for the project journal."""
    paths = [native(str(value)) for value in inputs]
    if not paths:
        raise ValueError("请先添加拼接图像。")
    if expected is None:
        expected = [None] * len(paths)
    if (len(expected) != len(paths) or any(value is not None and (
            not isinstance(value, str) or not re.fullmatch("[0-9a-fA-F]{64}", value)) for value in expected)):
        raise ValueError("拼接图像与来源校验值不匹配。")
    output = native(str(destination))
    if output.suffix.lower() != ".fits" or not output.parent.is_dir() or os.path.lexists(output):
        raise ValueError("请在已有文件夹内指定未占用的新 .fits 文件名。")
    # Pin the staging directory to its actual volume. If an alias changes
    # mid-job we can still remove the private files at the original location.
    parent = output.parent.resolve(strict=True)
    original_parent = parent.stat()
    target_name = normalize("NFC", asset_identity(str(output))).casefold()
    options = dict(options)
    args = _arguments(options)
    versions, panels = [], []
    for path, wanted in zip(paths, expected):
        if not path.is_file():
            raise ValueError(f"拼接图像不存在，请重新选择或重连    {path}")
        if normalize("NFC", asset_identity(str(path))).casefold() == target_name:
            raise ValueError("拼接输出与原图同名，请另选文件名。")
        version = source_version(path)
        digest = content_digest(path, version)
        if wanted is not None and digest != wanted.lower():
            raise ValueError(f"拼接图像内容已变化，请重新选择    {path}")
        versions.append(version)
        panels.append(dict(path=str(path), sha256=digest))

    with tempfile.TemporaryDirectory(dir=parent, prefix=".photonstack-mosaic-") as folder:
        staged = Path(folder) / "mosaic.fits"
        report = _invoke(worker, ["mosaic", "--output", staged, *args, *paths], on_progress)
        inspected = _verify(worker, report, paths, staged, options)
        output_digest, generation = hash_file(staged)
        for path, version in zip(paths, versions):
            if source_version(path) != version:
                raise ValueError(f"拼接期间原图发生变化，请重新选择    {path}")
        final = check_leaf(staged)
        if final.st_nlink != 1 or inspected != generation or stamp(final)[1] != generation:
            raise ValueError("发布前拼接结果已变化。")
        if not os.path.samestat(original_parent, output.parent.stat()):
            raise ValueError("拼接期间目标文件夹已更换。")
        publish(staged, parent / output.name)
    report["output"] = str(output)
    params = dict(options, mosaicInputsV1=json.dumps(panels, ensure_ascii=False, separators=(",", ":")),
                  mosaicOutputSHA256=output_digest)
    return report, params
