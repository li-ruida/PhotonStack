"""Full-size mask recipes. Never paint into a source or stretch a weight map."""
from __future__ import annotations

from dataclasses import asdict, dataclass
import json
import math
import re

from journal import check_leaf, unique_keys
from project_files import FITS
from worker import query_complete


def _between(n, low, high):
    return type(n) in (float, int) and low <= n <= high


@dataclass(frozen=True)
class Stars:
    radius: int = 2
    largeRadius: int = 4
    layered: bool = True
    sigmaThreshold: float = 3
    minPeak: float = .02
    maxStars: int = 50000

    def __post_init__(self):
        if (type(self.layered) is not bool or type(self.radius) is not int or not 1 <= self.radius <= 32
                or type(self.largeRadius) is not int or not 1 <= self.largeRadius <= 64
                or type(self.maxStars) is not int or not 1 <= self.maxStars <= 2**31 - 1
                or not _between(self.sigmaThreshold, .1, 20) or not _between(self.minPeak, 0, 1)):
            raise ValueError("请检查星点半径、分层、检测阈值和星数上限。")

    def radii(self, size, preview=None):
        # Swift uses .rounded() (positive ties go up). Python round() ties to even.
        scale = max(1, *(a / b for a, b in zip(size, preview))) if preview else 1
        radius = min(32, math.floor(self.radius * scale + .5))
        return radius, max(radius, min(64, math.floor(self.largeRadius * scale + .5)))


@dataclass(frozen=True)
class Stroke:
    mode: str
    diameterFraction: float
    opacity: float
    points: tuple[tuple[float, float], ...]

    def __post_init__(self):
        if (self.mode not in ("reveal", "hide") or not _between(self.diameterFraction, .0001, 1)
                or not _between(self.opacity, 0, 1) or not self.points
                or any(not (_between(x, 0, 1) and _between(y, 0, 1)) for x, y in self.points)):
            raise ValueError("蒙版笔画的模式、笔径、不透明度或坐标无效。")

    def line(self):
        return " ".join((self.mode, str(self.diameterFraction), str(self.opacity),
                         *(str(n) for pair in self.points for n in pair)))


@dataclass(frozen=True)
class Plan:
    base: str
    stars: Stars | None = None
    strokes: tuple[Stroke, ...] = ()
    pixels: str | None = None  # Dimensions + SHA of the decoded mask at composition.

    def __post_init__(self):
        if (self.base not in ("stars", "file", "black", "white")
                or (self.base == "stars") != (self.stars is not None)
                or self.stars is not None and not isinstance(self.stars, Stars)
                or self.pixels is not None and not re.fullmatch(r"[1-9]\d*x[1-9]\d*:[0-9a-f]{64}", self.pixels)
                or len(self.strokes) > 65536 or sum(len(s.points) for s in self.strokes) > 1000000):
            raise ValueError("蒙版来源、像素摘要或笔画数无效。")

    def validate(self, has_file):
        if self.base == "file" and not has_file or self.base in ("black", "white") and has_file:
            raise ValueError("蒙版文件与所选底图不符。")

    def record(self):
        return dict(base=self.base, stars=asdict(self.stars) if self.stars else None, pixels=self.pixels,
                    strokes=[dict(mode=s.mode, diameterFraction=s.diameterFraction,
                                  opacity=s.opacity, points=s.points) for s in self.strokes])

    @classmethod
    def recorded(cls, row):
        if (not isinstance(row, dict) or row.keys() != {"base", "stars", "strokes", "pixels"}
                or not isinstance(row["pixels"], str) or not isinstance(row["strokes"], list)
                or row["stars"] is not None and row["stars"].keys() != Stars.__dataclass_fields__.keys()):
            raise ValueError("保存的蒙版记录不完整。")
        strokes = []
        for stroke in row["strokes"]:
            if not isinstance(stroke["points"], list) or not all(isinstance(p, list) for p in stroke["points"]):
                raise ValueError("蒙版笔画坐标无效。")
            strokes.append(Stroke(**dict(stroke, points=tuple(map(tuple, stroke["points"])))))
        stars = Stars(**row["stars"]) if row["stars"] is not None else None
        return cls(row["base"], stars, tuple(strokes), row["pixels"])


def native_stars(params):
    """Swift's star masks store generator controls and cumulative brush history."""
    try:
        args = {}
        for key in Stars.__dataclass_fields__:
            if key not in params:
                continue
            raw = params[key]
            if not isinstance(raw, str) or "_" in raw or not raw.isascii():
                raise ValueError
            if key == "layered":
                args[key] = {"true": True, "false": False}[raw]
            else:
                args[key] = float(raw) if key in ("sigmaThreshold", "minPeak") else int(raw)
        data = json.loads(params.get("brushStrokes", "[]"), object_pairs_hook=unique_keys)
        if not isinstance(data, list):
            raise ValueError
        strokes = []
        for item in data:
            if not isinstance(item["points"], list):
                raise ValueError
            points = tuple((p["x"], p["y"]) for p in item["points"])
            strokes.append(Stroke(item["mode"], item["diameterFraction"], item.get("opacity", 1), points))
        return Plan("stars", Stars(**args), tuple(strokes))
    except (KeyError, ValueError, TypeError, OverflowError) as error:
        raise ValueError("原生星点蒙版参数或笔画无效，无法按原图尺寸重放。") from error


def _size(worker, path, expected=None, fmt=None):
    info = worker.query("inspect", path, timeout=None)
    if (not isinstance(info, dict) or any(type(info.get(k)) is not int or info[k] <= 0 for k in ("width", "height"))
            or fmt and info.get("format") != fmt):
        raise ValueError("无法确认蒙版的图像格式或尺寸。")
    size = info["width"], info["height"]
    if expected and size != expected:
        raise ValueError("生成的蒙版与预期尺寸不一致。")
    return size


def _output(report, output):
    if report.get("output") != str(output) or check_leaf(output).st_nlink != 1 or not output.stat().st_size:
        raise ValueError("处理器未生成预期的独立蒙版文件。")


def _generate(worker, source, stars, radii, folder):
    # Preserve native display quantization before detection. Direct FITS
    # detection and arbitrary system ICC conversions give different stars.
    display = ["--fits-display-input"] if source.suffix.lower() in FITS else []
    mask = folder / "stars.tiff"
    report = query_complete(worker, "stars mask", "--input", source, "--output", mask, *display,
                    "--radius", str(radii[0]), "--large-radius", str(radii[1]),
                    "--sigma-threshold", str(stars.sigmaThreshold), "--min-peak", str(stars.minPeak),
                    "--max-stars", str(stars.maxStars), *(["--layered"] if stars.layered else []))
    _output(report, mask)
    if (report.get("valueDomain") != "display-mask"
            or any(type(report.get(k)) is not int for k in ("stars", "largeStars"))
            or not 0 <= report["largeStars"] <= report["stars"] <= stars.maxStars):
        raise ValueError("星点蒙版检测报告无效。")
    return mask


def render(worker, plan, source, mask, folder):
    """Use a native preview only to scale the radius. An ordinary painted file is already final."""
    plan.validate(mask is not None)
    if plan.base == "file" and not plan.strokes:
        return mask
    width, height = size = _size(worker, mask if plan.base == "file" else source)
    if plan.stars:
        preview = _size(worker, mask) if mask else None
        mask = _generate(worker, source, plan.stars, plan.stars.radii(size, preview), folder)
        _size(worker, mask, size, "TIFF")
        if not plan.strokes:
            return mask
    args = ["--input", mask] if mask else ["--base", plan.base, "--width", str(width), "--height", str(height)]
    if plan.strokes:
        strokes = folder / "strokes.txt"
        with strokes.open("x", encoding="ascii", newline="\n") as stream:
            stream.write("PHOTONSTACK_MASK_BRUSH 1\n")
            for stroke in plan.strokes:
                stream.write(stroke.line() + "\n")
        args.extend(("--strokes", strokes))
    output = folder / "brush.png"
    report = query_complete(worker, "mask-brush", *args, "--output", output)
    _output(report, output)
    if (report.get("bitsPerChannel") != 8 or (report.get("width"), report.get("height")) != size
            or report.get("strokes") != len(plan.strokes)
            or report.get("points") != sum(len(s.points) for s in plan.strokes)):
        raise ValueError("处理器报告的蒙版尺寸、位深或笔画数不符。")
    _size(worker, output, size, "PNG")
    return output
