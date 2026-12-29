"""Single-image operations and export through the installed PhotonStack worker."""
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import sys
import tempfile

from journal import check_leaf
from project_files import hash_file, source_version, stamp

FITS = (".fits", ".fit", ".fts")
TIFF = (".tiff", ".tif")
JPEG = (".jpg", ".jpeg")
HEIF = (".heic", ".heif", ".hif")
LOSSY = JPEG + HEIF
FORMATS = {"tiff": TIFF, "png": (".png",), "jpeg": JPEG, "heif": HEIF, "fits": FITS}
DISPLAY = ("develop", "stretch", "auto-stretch")


@dataclass(frozen=True)
class Field:
    key: str
    label: str
    default: str
    choices: tuple[str, ...] = ()


@dataclass(frozen=True)
class Result:
    path: Path
    label: str
    summary: str
    report: dict
    values: dict[str, str]
    input_digest: str = ""
    output_digest: str = ""


class ApprovalRequired(ValueError):
    def __init__(self, report):
        self.report = report
        self.source_sha = report["sourceSHA"]
        r = report["range"]
        super().__init__(f"转为 {report['bitDepth']} 位整数后，{r['covered']} 个有效像素中有 {r['clipped']} 个超出范围，"
                         f"{r['nearBlack']} 个接近全黑，{r['nearWhite']} 个接近全白。"
                         "继续会丢失这些细节。可改用 FITS 原样导出，或先显影。")


_SWITCH = ("on", "off")
_ARCSINH = Field("arcsinh", "双曲正弦强度", "0")
_TOOLS = {
    "crop": ("矩形裁剪", (
        Field("x", "左侧起点（像素）", "0"), Field("y", "顶部起点（像素）", "0"),
        Field("width", "宽度（像素）", ""), Field("height", "高度（像素）", ""))),
    "crop-aspect": ("居中比例裁剪", (
        Field("aspect", "宽高比", "16:9"), Field("margin", "边距比例", "0"))),
    "curves": ("曲线", (
        Field("points", "控制点", "0:0,0.5:0.5,1:1"),
        Field("channel", "通道", "rgb", ("rgb", "red", "green", "blue", "luminance")),
        Field("preserve-gamut", "保护色域", "off", _SWITCH))),
    "auto-stretch": ("自动拉伸", (
        Field("target-background", "目标背景", "0.25"), Field("shadows-sigma", "暗部阈值 σ", "2.8"), _ARCSINH)),
    "stretch": ("手动拉伸", (
        Field("black", "黑场", "0"), Field("mid", "中间调", "0.5"), Field("white", "白场", "1"), _ARCSINH)),
    "develop": ("天文显影", (
        Field("stellar-balance", "恒星白平衡", "on", _SWITCH),
        Field("tone-curve", "色调曲线", "rational", ("rational", "asinh")),
        Field("brightness", "亮度", "1"), Field("background", "背景", "0.025"),
        Field("saturation", "饱和度", "1"), Field("star-exposure", "星点曝光倍率", "1"),
        Field("shadow-neutralization", "暗部中和", "0"),
        Field("color-transfer", "混色空间", "linear-light", ("linear-light", "legacy-code")),
        Field("tone-scale", "色调尺度", "0"), Field("white-point", "白点", "0"),
        Field("sky-percentile", "天空分位数", "0.5"),
        Field("star-color-cleanup", "恒星彩边抑制", "0"),
        Field("star-peak-threshold", "亮星衰减阈值", "0"),
        Field("red-gain", "红色增益", "1"), Field("blue-gain", "蓝色增益", "1"))),
    "local-contrast": ("局部对比度", (
        Field("amount", "强度", "0.25"), Field("radius", "半径（像素）", "8"),
        Field("protect-structure", "保护结构", "off", _SWITCH))),
    "denoise": ("降噪", (
        Field("amount", "强度", "0.4"), Field("chroma-amount", "色度降噪", "0.55"),
        Field("radius", "半径（像素）", "1"))),
    "sharpen": ("锐化", (Field("amount", "强度", "0.35"), Field("radius", "半径（像素）", "1"))),
    "deconvolve": ("反卷积", (
        Field("iterations", "迭代次数", "8"), Field("radius", "半径（像素）", "2"), Field("sigma", "σ", "1.2"))),
    "remove-green": ("去绿", (
        Field("amount", "强度", "0.65"), Field("background-limit", "背景上限", "0.32"),
        Field("green-threshold", "绿色阈值", "0.01"),
        Field("green-method", "方法", "background", ("background", "average-neutral")),
        Field("preserve-lightness", "保持明度", "off", _SWITCH))),
    "fits-original": ("FITS 原样导出", ()),
    "export": ("格式导出", (
        Field("fits-values", "FITS 数值模式", "scientific", ("scientific", "display")),
        Field("bit-depth", "整数位深", "auto", ("auto", "8", "16")),
        Field("color-space", "色彩空间", "srgb", ("srgb", "linear-srgb")),
        Field("quality", "有损编码质量", "0.92"))),
}
OPERATIONS = {key: name for key, (name, _) in _TOOLS.items()}


def fields(operation):
    if operation not in _TOOLS:
        raise ValueError("不支持的单图操作。")
    return _TOOLS[operation][1]


def extensions(operation, source, worker=None):
    """The first extension is the preferred output format."""
    if operation not in OPERATIONS:
        raise ValueError("不支持的单图操作。")
    if operation == "export":
        formats = FORMATS
    elif operation == "fits-original" or (operation not in DISPLAY and source and Path(source).suffix.lower() in FITS):
        formats = ("fits",)
    else:
        formats = ("tiff",)
    writable = worker.capabilities["imageWrite"] if worker is not None else ("fits", "tiff", "png", "jpeg")
    suffixes = tuple(s for fmt in formats if fmt in writable for s in FORMATS[fmt])
    if not suffixes:
        raise ValueError("当前引擎无法写入此操作所需的格式。")
    return suffixes


def options_for(operation, values):
    definitions = fields(operation)
    if not isinstance(values, dict) or values.keys() - {f.key for f in definitions}:
        raise ValueError("操作中含有未知参数。")
    result = {}
    for field in definitions:
        raw = values.get(field.key, field.default)
        if type(raw) not in (int, float, str) or (isinstance(raw, str) and any(c in raw for c in "\r\n\0")):
            raise ValueError(f"{field.label} 参数无效。")
        value = str(raw).strip()
        if not value and field.key in ("width", "height"):
            continue
        if field.choices:
            valid = value in field.choices
        elif field.key in ("x", "y", "width", "height", "radius", "iterations"):
            valid = value.isascii() and value.isdecimal()
        elif field.key in ("points", "aspect"):
            pairs = value.split(",") if field.key == "points" else [value]
            valid = all(pair.count(":") == 1 and all(_number(n) for n in pair.split(":")) for pair in pairs)
        else:
            valid = _number(value)
            if valid and field.key in ("quality", "green-threshold"):
                valid = 0 <= float(value) <= 1
        if not valid:
            raise ValueError(f"{field.label} 参数无效。")
        result[field.key] = value
    return result


def _number(text):
    try:
        return text.isascii() and "_" not in text and math.isfinite(float(text))
    except ValueError:
        return False


def _query(worker, command, *arguments):
    try:
        report = worker.query(*command.split(), *arguments, timeout=None)
    except ValueError as error:
        try:
            message = json.loads(str(error))["message"]
        except (ValueError, KeyError, TypeError):
            message = str(error)
        raise ValueError(message) from error
    if not isinstance(report, dict) or report.get("type") != "complete" or report.get("command") != command:
        raise ValueError("引擎未返回完整的处理报告。")
    return report


def _check_range(report, approved_sha, *, preflight):
    # Mirror FITSIntegerPreflight in the Swift client. Only the engine measures pixels.
    r = report.get("range")
    sha = report.get("sourceSHA")
    if (report.get("preflight", False) is not preflight or preflight and "output" in report
            or report.get("clippingApproved") is not (not preflight and approved_sha is not None)
            or report.get("fitsTransfer") != "direct" or report.get("fitsValues") != "scientific"
            or not isinstance(r, dict) or not isinstance(sha, str) or not re.fullmatch("[0-9a-fA-F]{64}", sha)
            or report.get("bitDepth") not in ("8", "16")):
        raise ValueError("FITS 预检报告无效。")
    counts = [r.get(k) for k in ("total", "covered", "partial", "clipped", "visible", "nearBlack", "nearWhite")]
    total, covered, partial, clipped, visible, black, white = counts
    if (any(type(n) is not int or n < 0 for n in counts) or not total or covered > total
            or max(partial, clipped, visible) > covered or black + white > visible
            or any(not isinstance(r.get(k), list) or len(r[k]) != 3 or
                   any(type(n) is not int or not 0 <= n <= clipped for n in r[k]) for k in ("below", "above"))
            or r.get("needsConfirmation") is not (clipped > 0 or not visible or max(black, white) >= 0.99 * visible)):
        raise ValueError("FITS 预检统计无效。")
    if not visible:
        raise ValueError("目标位深下没有可见像素，请更换位深或原样导出 FITS。")
    if approved_sha is not None and approved_sha != sha:
        raise ValueError("原片已变化，请重新确认导出范围。")
    if r["needsConfirmation"] and approved_sha is None:
        if not preflight:
            raise ValueError("引擎未在写出前确认截断。")
        raise ApprovalRequired(report)


def _export_options(options, fits_input, suffix):
    depth = options["bit-depth"]
    if suffix in FITS:
        if depth != "auto" or options["fits-values"] != "scientific":
            raise ValueError("浮点 FITS 导出需要科学数值模式和自动位深。")
        return {"fits-values": "scientific"} if fits_input else {}
    if depth == "auto":
        options["bit-depth"] = "16" if suffix in TIFF else "8"
    if suffix in LOSSY and depth == "16":
        raise ValueError("JPEG 和 HEIF 只支持 8 位导出。")
    if not fits_input:
        options.pop("fits-values")
    if suffix not in LOSSY:
        options.pop("quality")
    return options


def _check_linear(worker, source):
    # The ordinary edit writer emits linear Float32 FITS. In particular, it would
    # transform a display-encoded source even for an identity crop.
    info = worker.query("inspect", source, timeout=None)
    metadata = info.get("metadata") if isinstance(info, dict) else None
    profile = metadata.get("colorProfile") if isinstance(metadata, dict) else None
    if profile not in ("Linear", "Linear (assumed)", "LINEAR-SRGB"):
        raise ValueError(f"FITS 色彩空间为 {profile or '未知'}，直接处理可能改变数值。"
                         "请先导出 16 位 TIFF 显示图，或使用 FITS 原样导出。")


def _summary(operation, suffix, options, report):
    if operation == "fits-original":
        return "原始 FITS 已逐字节校验，保留全部 HDU 和文件头。"
    if operation == "export":
        expected = "32" if suffix in FITS else options["bit-depth"]
        colors = ("srgb", "linear-srgb") if suffix in FITS else (options["color-space"],)
        if report.get("bitDepth") != expected or report.get("colorSpace") not in colors:
            raise ValueError("实际输出位深或色彩空间与请求不符。")
        return f"{suffix[1:].upper()}    {expected} 位    {report['colorSpace']}"
    if suffix in FITS:
        if operation in ("curves", "remove-green") and report.get("valueDomain") != "scientific-display-bridge":
            raise ValueError("处理结果未保留原有科学数值范围。")
        if (operation in ("denoise", "sharpen", "deconvolve", "local-contrast")
                and report.get("clampOutput") is not False):
            raise ValueError("科学 FITS 输出不允许截断。")
        return "32 位浮点 FITS 处理副本，未保留 WCS 和 BUNIT 等原始文件头信息。"
    return "16 位 TIFF 显示图"


def publish(staged, output):
    # Match the engine's platform::renameExclusive. POSIX os.rename would overwrite.
    try:
        if os.name == "nt":
            os.rename(staged, output)
        elif sys.platform == "darwin":
            import ctypes
            rename = ctypes.CDLL(None, use_errno=True).renamex_np
            rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
            rename_excl = 0x00000004  # Darwin sys/stdio.h
            if rename(os.fsencode(staged), os.fsencode(output), rename_excl):
                code = ctypes.get_errno()
                raise OSError(code, os.strerror(code), output)
        else:
            os.link(staged, output)
    except FileExistsError as error:
        raise ValueError("目标已存在，请另选新文件名。") from error


def publish_verified(staged, output, parent, original_parent, inspected, versions):
    """Check the inspected generation, sources and destination before claiming a new name."""
    output_digest, generation = hash_file(staged)
    for path, version in versions:
        if source_version(path) != version:
            raise ValueError(f"处理期间原图发生变化，请重新选择    {path}")
    final = check_leaf(staged)
    if final.st_nlink != 1 or inspected != generation or stamp(final)[1] != generation:
        raise ValueError("发布前处理结果已变化。")
    if not os.path.samestat(original_parent, output.parent.stat()):
        raise ValueError("处理期间目标文件夹已更换。")
    publish(staged, parent / output.name)
    return output_digest


def submit(worker, source, output, operation, values, approved_sha=None, *, expected_version=None,
           record=False):
    """Render privately, then publish to a new name without replacing existing files."""
    options = options_for(operation, values)
    if not source or not Path(source).is_file():
        raise ValueError("请选择有效的原图。")
    source = Path(source).absolute()
    if not output or not Path(output).parent.is_dir() or os.path.lexists(output):
        raise ValueError("请在已有文件夹内指定一个未使用的新文件名。")
    output = Path(output).absolute()
    suffix = output.suffix.lower()
    if suffix not in extensions(operation, source, worker):
        raise ValueError("输出格式不适用于当前操作。")
    original = operation == "fits-original"
    fits_input = source.suffix.lower() in FITS
    if original and not fits_input:
        raise ValueError("原样导出需要 FITS 原片。")
    if operation == "export":
        options = _export_options(options, fits_input, suffix)
    scientific = suffix not in FITS and options.get("fits-values") == "scientific"
    if approved_sha is not None and not scientific:
        raise ValueError("只有科学 FITS 导出到整数格式时可确认截断。")
    command = {"auto-stretch": "stretch", "crop-aspect": "crop", "remove-green": "color remove-green",
               "fits-original": "convert", "export": "convert"}.get(operation, operation)
    args = ["--input", source]
    if original:
        args.append("--fits-original")
    if operation == "auto-stretch":
        args.append("--auto")
    for key, value in options.items():
        args.extend(("--" + key, value))

    before = source_version(source)
    if expected_version is not None and before != expected_version:
        raise ValueError("当前文件已变化，请重新选择。")
    input_digest = output_digest = ""
    if record:
        # Windows and coarse timestamps already carry a full content digest.
        input_digest = content_digest(source, before)
    if fits_input and operation not in ("fits-original", "export"):
        _check_linear(worker, source)
    # A newer worker measures the very pixels it writes. Older workers still
    # need a separate read-only preflight before either export or approval.
    checked = scientific and worker.capabilities.get("fitsCheckedExport") is True
    preflight = None
    if scientific and not checked:
        preflight = _query(worker, "convert", *args, "--preflight", suffix[1:])
        _check_range(preflight, approved_sha, preflight=True)
    if approved_sha is not None:
        args.extend(("--allow-clipping", approved_sha))
    elif checked:
        args.append("--preflight-or-export")
    with tempfile.TemporaryDirectory(dir=output.parent, prefix=".photonstack-edit-") as folder:
        staged = Path(folder) / ("image" + suffix)
        report = _query(worker, command, *args, "--output", staged)
        if scientific:
            paused = checked and approved_sha is None and report.get("preflight") is True
            if paused and (os.path.lexists(staged) or source_version(source) != before):
                raise ValueError("预检期间图像发生变化，请重新选择。")
            _check_range(report, approved_sha, preflight=paused)
        if report.get("output") != str(staged) or not check_leaf(staged).st_size:
            raise ValueError("引擎未写入预期文件。")
        if original and (report.get("fitsTransfer") != "original" or hash_file(staged)[0] != report.get("sourceSHA")):
            raise ValueError("FITS 原样导出校验失败。")
        if preflight and (report["sourceSHA"] != preflight["sourceSHA"] or report["range"] != preflight["range"]):
            raise ValueError("导出结果与预检不一致。")
        if source_version(source) != before:
            raise ValueError("处理期间原片发生变化，请重新打开。")
        summary = _summary(operation, suffix, options, report)
        if record:
            output_digest = hash_file(staged)[0]
        publish(staged, output)
    report["output"] = str(output)
    return Result(output, OPERATIONS[operation], summary, report, options, input_digest, output_digest)


def content_digest(path, version):
    if re.fullmatch("[a-f0-9]{64}", version[0]):
        return version[0]
    return hash_file(path.resolve(strict=True))[0]
