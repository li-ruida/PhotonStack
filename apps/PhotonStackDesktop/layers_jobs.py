"""Star-layer and mono-master operations for the shared CLI. No image math or Tk."""
from dataclasses import dataclass
import json
from pathlib import Path

from project_files import FITS, TIFF

ADJUSTMENTS = {
    # CLI option, recipe field, label, minimum, maximum, default
    "stars-ev": ("starsEV", "星点曝光 EV", -8, 4, 0),
    "stars-saturation": ("starsSaturation", "星点饱和度", 0, 3, 1),
    "nebula-ev": ("nebulaEV", "星云曝光 EV", -4, 4, 0),
    "nebula-saturation": ("nebulaSaturation", "星云饱和度", 0, 3, 1),
    "nebula-gamma": ("nebulaGamma", "星云 Gamma", .25, 4, 1),
}
PRESETS = {
    "HOO": (("Ha", "OIII"), ("Ha", "OIII", "OIII")),
    "SHO": (("SII", "Ha", "OIII"), ("SII", "Ha", "OIII")),
    "RGB": (("R", "G", "B"), ("R", "G", "B")),
    "LRGB": (("L", "R", "G", "B"), tuple(f"L*{c}/(0.2126*R+0.7152*G+0.0722*B)" for c in "RGB")),
}
LAYER_PREVIEWS = ("stars-preview.tiff", "starless-preview.tiff")


@dataclass(frozen=True)
class Result:
    path: Path
    companions: tuple[Path, ...]
    previews: tuple[Path, ...]
    label: str
    summary: str
    report: dict


def _result(folder, names, views, label, summary, report):
    # Publish only the worker's known products, never the source files or arbitrary siblings.
    files = [folder / name for name in names]
    for path in files:
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"处理结果缺失或无效    {path}")
    return Result(files[0], tuple(files[1:]), tuple(folder / v for v in views), label, summary, report)


def _query(worker, *args):
    try:
        # Full-size jobs include hashing and encoding. Do not apply the metadata timeout.
        report = worker.query(*args, timeout=None)
    except ValueError as error:
        try:
            message = json.loads(str(error))["message"]
        except (KeyError, TypeError, ValueError):
            message = str(error)
        raise ValueError(message) from error
    command = "star-layers" if args[0] == "star-layers" else "channel-compose"
    if report.get("type") != "complete" or report.get("command") != command:
        raise ValueError("引擎未返回完整的处理报告。")
    return report


def _image(path, name, formats=FITS):
    if not path or not Path(path).is_file() or Path(path).suffix.lower() not in formats:
        raise ValueError(f"请选择{name}文件（{' / '.join(formats)}）。")
    return Path(path).absolute()


def prepare(worker, folder, source):
    source = _image(source, "原图", FITS + TIFF)
    linear = source.suffix.lower() in FITS
    report = _query(worker, "star-layers", "linear-prepare" if linear else "prepare",
                    "--input", source, "--output-dir", folder)
    names = ("input.fits", "preparation.txt", "original.fits") if linear else ("input.tiff",)
    return _result(folder, names, names[:1], "去星工具输入",
                   f"将 {names[0]} 交给外部去星工具，另存无星图后在此导入。", report)


def split(worker, folder, source, starless, restore=False):
    if restore:
        if not source or not (Path(source) / "preparation.txt").is_file():
            raise ValueError("请选择含 preparation.txt 的线性准备目录。")
        mode, option, linear = "linear-restore", "--prepared", True
    else:
        source = _image(source, "原图", FITS + TIFF)
        linear = source.suffix.lower() in FITS
        mode, option = ("linear-split" if linear else "split"), "--input"
    removed = _image(starless, "与原图相同类型的无星图", FITS if linear else TIFF)
    report = _query(worker, "star-layers", mode, option, source, "--starless", removed, "--output-dir", folder)
    files = ("stars.fits", "starless.fits", "layers.txt", *LAYER_PREVIEWS)
    if linear:
        files += ("original.fits", "provenance.txt")
    summary = f"负残差 {report['negativeSamples']} 个样本    最大重建误差 {report['reconstructionError']:.5g}"
    if linear:
        summary += f"    无效像素 {report['maskedPixels']}"
    return _result(folder, files, LAYER_PREVIEWS, "星点分层", summary, report)


def linear_layers(directory):
    if not directory or not (Path(directory) / "layers.txt").is_file():
        raise ValueError("请选择包含 layers.txt 的星点分层目录。")
    with (Path(directory) / "layers.txt").open("rb") as stream:
        prefix = stream.read(64).replace(b"\r\n", b"\n")
    if prefix.startswith(b"PhotonStack-StarLayers-2\nlinear\n"):
        return True
    if prefix.startswith(b"PhotonStack-StarLayers-1\n"):
        return False
    raise ValueError("无法识别图层版本，请打开 PhotonStack 星点分层目录。")


def adjustments(values, linear):
    result = {}
    for key, (_, label, low, high, default) in ADJUSTMENTS.items():
        try:
            number = float(values.get(key, default))
        except (ValueError, TypeError, OverflowError):
            number = float("nan")
        if not low <= number <= high:
            raise ValueError(f"{label} 需在 {low} 到 {high} 之间。")
        if linear and key == "nebula-gamma":
            if number != 1:
                raise ValueError("线性 FITS 不支持 Gamma，请在重组后调整。")
        else:
            result[key] = str(number)
    return result


def load_settings(path, linear):
    """Read either a worker recipe.json or a native app session.json, without following render paths."""
    with Path(path).open("rb") as stream:
        raw = stream.read(65536)
    if len(raw) >= 65536:
        raise ValueError("图层配方过大。")
    data = json.loads(raw)
    if not isinstance(data, dict) or data.get("version") not in (1, 2):
        raise ValueError("图层配方版本无效。")
    recipe = data.get("recipe", data)
    if not isinstance(recipe, dict) or recipe.get("version") not in (1, 2):
        raise ValueError("无法读取图层参数。")
    if "recipe" not in data and (recipe.get("domain") == "linear") != linear:
        raise ValueError("配方和所选图层的类型不一致。")
    values = {}
    for key, (field, *_) in ADJUSTMENTS.items():
        if key == "nebula-gamma" and linear and field not in recipe:
            continue
        if type(recipe.get(field)) not in (int, float):
            raise ValueError(f"图层配方参数无效    {field}")
        values[key] = recipe[field]
    return adjustments(values, linear)


def render(worker, folder, directory, values):
    linear = linear_layers(directory)
    args = ["star-layers", "linear-render" if linear else "render", "--layers", directory, "--output-dir", folder]
    for option, value in adjustments(values, linear).items():
        args.extend(("--" + option, value))
    report = _query(worker, *args)
    if linear:
        summary = "中性重组，逐字节复制原片。" if report["identity"] else "线性 Float32 重组，TIFF 仅用于预览。"
    else:
        summary = f"显示范围外样本    低于黑点 {report['belowBlackSamples']}    高于白点 {report['aboveWhiteSamples']}"
    views = ("combined.tiff", *LAYER_PREVIEWS)
    return _result(folder, ("combined.fits", "recipe.json", *views), views, "图层重组", summary, report)


def open_channels(worker, recipe):
    report = _query(worker, "channel-inspect", "--recipe", recipe)
    if not report["aligned"] or report["outputs"] != ["RGB.fits", "validity.fits"]:
        raise ValueError("合色配方与引擎不兼容。")
    return report


def compose(worker, folder, sources, expressions, aligned, previous=None):
    if not aligned:
        raise ValueError("请先确认所有单色母片已经校准并配准到相同网格。")
    if not 1 <= len(sources) <= 16 or len(expressions) != 3 or not all(v.strip() for v in expressions):
        raise ValueError("需要 1 至 16 张单色母片和三条通道表达式。")
    if previous:
        recipe = Path(previous["directory"]) / "recipe.txt"
        verified = open_channels(worker, recipe)
        # The worker verifies the saved digests. Resolve both spellings here:
        # Windows may expand a short directory name only on the Python side.
        selected = {name: Path(path).resolve(strict=True) for name, path in sources.items()}
        recorded = {s["name"]: Path(s["path"]).resolve(strict=True) for s in verified["sources"]}
        if verified["sources"] != previous["sources"] or selected != recorded:
            raise ValueError("已打开配方的来源发生变化，请重新打开或新建配方。")
        args = ["channel-replay", "--recipe", recipe]
    else:
        args = ["channel-compose", "--aligned"]
        for name, path in sources.items():
            args.extend(("--input", f"{name}={_image(path, name + ' 单色母片')}"))
    for name, value in zip(("red", "green", "blue"), expressions):
        args.extend(("--" + name, value))
    report = _query(worker, *args, "--output-dir", folder)
    summary = f"无效像素 {report['invalidPixels']}    " + ("已保留 WCS" if report["wcsPreserved"] else "无共同 WCS")
    return _result(folder, ("RGB.fits", "validity.fits", "recipe.txt"), ("RGB.fits", "validity.fits"),
                   "单色母片合色", summary, report)
