"""Translate a single Swift EditOperation for full-resolution replay.

The caller resolves graph edges, bypasses and image domains. No recorded path
or arbitrary parameter is forwarded to the worker.
"""
from decimal import Decimal, InvalidOperation
import math
import re

import edit_jobs

# Ranges follow EditOperationDefinition.swift. Missing settings inherited from
# the Swift workspace cannot be recovered from an edit graph. Only supply
# defaults that Workspace+Replay.swift defines independently of that workspace.
_STANDARD = {
    "denoise": ("denoise", {"amount": (0, 1), "chromaAmount": (0, 1), "radius": (1, 8)}),
    "sharpen": ("sharpen", {"amount": (0, 1), "radius": (1, 8)}),
    "localContrast": ("local-contrast", {"amount": (0, 1), "radius": (1, 64)}),
    "deconvolve": ("deconvolve", {"iterations": (1, 32, "8"), "radius": (1, 8, "2"), "sigma": (.5, 3.5, "1.2")}),
}
# AstroDevelopSettings.init(operationParameters:) has historical defaults that
# differ from both the CLI and a newly created Swift editing session.
_ASTRO = {
    "brightness": (.3, 4, "1.5"), "background": (.01, .12, "0.035"), "skyPercentile": (.05, .5, "0.5"),
    "saturation": (0, 1.5, "0.7"), "shadowNeutralization": (0, 1, "0"), "starColorCleanup": (0, 1, "0"),
    "starExposure": (.1, 1, "0.5"), "starPeakThreshold": (0, 1, "0"), "toneScale": (0, 1e9, "0"),
    "whitePoint": (0, 1e9, "0"), "redGain": (.6, 1.4, "1"), "blueGain": (.6, 1.4, "1"),
}


def _number(text, key, low, high):
    if key in ("radius", "iterations", "previewWidth"):
        if not re.fullmatch(r"[+]?[0-9]{1,10}", text) or not low <= int(text) <= high:
            raise ValueError(f"原生参数 {key} 应为 {low} 到 {high} 的整数。")
        return str(int(text))
    if not re.fullmatch(r"[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?", text):
        raise ValueError(f"原生参数 {key} 不是有效的数字。")
    value = float(text)
    if not math.isfinite(value) or not low <= value <= high:
        raise ValueError(f"原生参数 {key} 超出可用范围。")
    result = repr(value).removesuffix(".0")
    if key in ("aspect", "margin"):
        # Swift passes crop operands verbatim to std::stof. Avoid a second
        # rounding through Double when the recorded decimal has more digits.
        try:
            if Decimal(text) != Decimal(result):
                raise ValueError(f"裁剪参数 {key} 无法无损转换。")
        except InvalidOperation as error:
            raise ValueError(f"裁剪参数 {key} 无效。") from error
    return result


def _numbers(params, rules):
    result = {}
    for key, (low, high, *default) in rules.items():
        if key not in params and not default:
            raise ValueError(f"原生步骤缺少 {key}，无法还原当时的工作区参数。")
        value = params.pop(key, *default)
        option = re.sub(r"[A-Z]", lambda m: "-" + m[0].lower(), key)
        result[option] = _number(value, key, low, high)
    return result


def _choice(params, key, choices, default):
    value = params.pop(key, default)
    if value not in choices:
        raise ValueError(f"无法识别原生参数 {key}。")
    return value


def _switch(params, key, default):
    # These settings use Swift Bool.init(String), not CLI switch aliases.
    return _choice(params, key, ("true", "false"), default) == "true"


def _crop(params):
    parts = params.pop("aspect", "").split(":")
    if len(parts) != 2:
        raise ValueError("原生裁剪缺少有效的宽高比。")
    aspect = [_number(n, "aspect", 2**-126, (2 - 2**-23) * 2**127) for n in parts]
    return {"aspect": ":".join(aspect), "margin": _number(params.pop("margin", "0"), "margin", 0, .45)}


def _curves(params):
    # Recorded display curves include UI metadata and decoder settings even
    # when the input is already a raster. The caller excludes RAW inputs.
    for key in ("black", "midInput", "midOutput", "white"):
        if key in params:
            _number(params.pop(key), key, 0, 1)
    for key, limits in {"rawTemperature": (2000, 50000), "rawTint": (-150, 150),
                        "rawExposureBias": (-2, 2), "rawBlackValue": (0, 1), "previewWidth": (1, 2**32-1)}.items():
        if key in params:
            _number(params.pop(key), key, *limits)
    _choice(params, "rawWhiteBalance", ("camera", "auto", "daylight", "manual"), "camera")
    _choice(params, "rawBlackLevel", ("camera", "auto", "manual"), "camera")
    _choice(params, "rawDemosaic", ("fast", "balanced", "high"), "high")
    _switch(params, "rawLinear", "false")
    params.pop("preset", None)
    points = []
    previous = -1.
    for pair in params.pop("points", "").split(","):
        parts = pair.split(":")
        if len(parts) != 2:
            raise ValueError("原生曲线缺少完整的控制点，不能从预设名称推断。")
        x, y = (_number(n, "points", 0, 1) for n in parts)
        # Swift sorts nearly equal inputs by ephemeral control-point UUID.
        if float(x) - previous < 1e-6:
            raise ValueError("曲线控制点横坐标必须严格递增且不能过近。")
        previous = float(x)
        points.append(f"{x}:{y}")
    if len(points) < 2:
        raise ValueError("曲线至少需要两个控制点。")
    return {"points": ",".join(points), "channel": params.pop("channel", "rgb"), "preserve-gamut": "off"}


def _green(params):
    values = _numbers(params, {"amount": (0, 1, "0.65"), "backgroundLimit": (0, 1, "0.32")})
    if float(values["background-limit"]) <= 0:
        raise ValueError("去绿的背景上限必须大于零。")
    if "greenMethod" in params:
        values["green-method"] = params.pop("greenMethod")
        values["green-threshold"] = _number(params.pop("greenThreshold", "0.01"), "greenThreshold", 0, 1)
        values["preserve-lightness"] = "on" if _switch(params, "preserveLightness", "false") else "off"
    else:
        values.update({"green-method": "background", "green-threshold": "0.01", "preserve-lightness": "off"})
    return values


def translate(kind: str, params: dict[str, str]) -> tuple[str, dict[str, str]]:
    """Return an edit_jobs operation and validated string options, or refuse an ambiguous replay."""
    if (not isinstance(kind, str) or not isinstance(params, dict)
            or any(not isinstance(k, str) or not isinstance(v, str) or any(c in v for c in "\r\n\0")
                   for k, v in params.items())):
        raise ValueError("原生编辑步骤需要字符串参数。")
    p = {k: v for k, v in params.items() if k not in ("input", "output", "previewOutput")}
    mode = p.pop("mode", None)
    if kind == "stretch" and mode == "astro-v1":
        operation, values = "develop", _numbers(p, _ASTRO)
        values["color-transfer"] = "linear-light" if _switch(p, "linearDisplayColor", "false") else "legacy-code"
        values["stellar-balance"] = "on" if _switch(p, "stellarBalance", "true") else "off"
        values["tone-curve"] = p.pop("toneCurve", "rational")
    elif kind == "colorNeutralize" and mode == "removeGreen":
        operation, values = "remove-green", _green(p)
    elif mode is not None:
        raise ValueError(f"无法精确重放原生步骤 {kind} 的 {mode} 模式。")
    elif kind in _STANDARD:
        operation, rules = _STANDARD[kind]
        values = _numbers(p, rules)
        if kind == "localContrast":
            values["protect-structure"] = "off"
    elif kind == "stretch":
        operation = "auto-stretch"
        values = _numbers(p, {"targetBackground": (.05, .65)})
        values.update({"shadows-sigma": "2.8", "arcsinh": "0"})
    elif kind == "crop":
        operation, values = "crop-aspect", _crop(p)
    elif kind == "curves":
        operation, values = "curves", _curves(p)
    else:
        raise ValueError(f"暂不支持精确重放原生步骤 {kind}。")
    if p:
        raise ValueError(f"原生步骤 {kind} 含有未识别的参数 {', '.join(sorted(p))}。")
    # Reject implicit edits such as trimming enum names or inserting defaults
    # for new worker options not yet reviewed for native replay.
    if edit_jobs.options_for(operation, values) != values:
        raise ValueError(f"原生步骤 {kind} 的选项无法完整还原。")
    return operation, values
