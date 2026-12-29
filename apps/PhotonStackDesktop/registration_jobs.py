"""CLI batch registration with bounded command lines and verified per-frame reports."""
import json
import math
import os
from pathlib import Path
import tempfile
from unicodedata import normalize

from journal import check_leaf
from project_files import native, source_version

MODES = {"distortion": "畸变", "affine": "仿射", "similarity": "相似", "translation": "平移"}
FORMATS = ("fits", "tiff", "png")
# Leave room for flags, the executable, reference and destination paths.
ARG_BUDGET = 24000 if os.name == "nt" else 96000


def batches(paths, moving, reference):
    """One worker invocation normally. Isolate case/Unicode aliases on shared volumes."""
    def stem(path):
        return normalize("NFC", path.stem).casefold()

    current, names, used = [], {stem(reference)} if reference else set(), 0
    for i in moving:
        path = paths[i]
        name = stem(path)
        length = len(str(path).encode("utf-16-le")) // 2 + 4 if os.name == "nt" else len(os.fsencode(path)) + 10
        if (current and used + length > ARG_BUDGET) or name in names:
            yield current
            current, names, used = [], set(), 0
        current.append(i)
        names.add(name)
        used += length
    if current:
        yield current


def invoke(worker, args, on_step):
    """The CLI writes progress lines around one pretty-printed JSON report."""
    body = []
    with tempfile.TemporaryFile() as errors, worker.start(args, errors, progress=True) as process:
        try:
            for line in process.stdout:
                if line.startswith('{"type":"progress",'):
                    event = json.loads(line)
                    if "step" in event:
                        on_step(event["step"], event["stage"])
                else:
                    body.append(line)
            status = process.wait()
        finally:
            if process.poll() is None:
                process.kill()
        if not body or status not in (0, 1):
            errors.seek(0)
            text = errors.read(8192).decode("utf-8", errors="replace")
            try:
                text = json.loads(text)["message"]
            except (ValueError, KeyError, TypeError):
                pass
            raise RuntimeError(text or "配准引擎未返回报告。")
    report = json.loads("".join(body))
    # An exit status of one with a partial report is a completed batch with
    # individual failures. Keep the successful items and the actual errors.
    if report.get("type") != ("partial" if status else "complete"):
        raise ValueError("配准引擎返回状态与报告不符。")
    return report


def verified_items(report, expected, paths, ref, folder, prefix, mode, format_name):
    rows = report.get("items")
    if (report.get("command") != "register-batch" or report.get("fitsValues") != "scientific" or
            report.get("mode") != mode or
            report.get("outputFormat") != format_name or Path(report["outputDirectory"]) != folder or
            not isinstance(rows, list) or report.get("frames") != len(expected) or len(rows) != len(expected)):
        raise ValueError("配准报告与请求的输出目录、模式或帧数不符。")
    seen = set()
    for i, item in zip(expected, rows):
        output = Path(item["output"])
        if (Path(item["input"]) != paths[i] or item.get("reference") is not (i == ref) or
                type(item.get("ok")) is not bool or output.parent != folder or
                output.suffix != "." + format_name or not output.name.startswith(prefix) or output in seen):
            raise ValueError("配准报告中出现未请求的来源或输出。")
        seen.add(output)
        if item["ok"]:
            info = check_leaf(output)
            if not info.st_size or info.st_nlink != 1 or output.resolve(strict=True) != output:
                raise ValueError(f"配准文件无效    {output}")
    aligned = sum(item["ok"] for item in rows)
    if (report.get("alignedFrames") != aligned or report.get("failedFrames") != len(rows) - aligned
            or (report["type"] == "partial") != (aligned != len(rows))):
        raise ValueError("配准统计与逐帧报告不符。")
    return [dict(item, index=i) for item, i in zip(rows, expected)]


def run(worker, inputs, reference_index, selected, destination, mode="distortion", format_name="fits",
        include_reference=True, tolerance="3", minimum="3", on_progress=lambda event: None):
    ref = 0 if reference_index == -1 else reference_index
    if not 0 <= ref < len(inputs):
        raise ValueError("请先选择参考帧。")
    chosen = set(selected) - {ref}
    if not chosen or not chosen.issubset(range(len(inputs))):
        raise ValueError("请勾选至少一张待配准的亮场。")
    if mode not in MODES or format_name not in FORMATS:
        raise ValueError("配准模式或输出格式无效。")
    try:
        tolerance = float(tolerance)
        minimum = int(str(minimum))
        if not math.isfinite(tolerance) or tolerance <= 0 or not 1 <= minimum <= 1000:
            raise ValueError()
    except (ValueError, TypeError, OverflowError):
        raise ValueError("匹配容差必须为正数，最低匹配数须在 1 到 1000 之间。") from None

    moving = sorted(chosen)
    paths = {i: native(str(inputs[i])) for i in [ref, *moving]}
    # The worker skips inputs equivalent to its reference. Reject aliases up
    # front to keep the requested indices and progress in one-to-one order.
    reference = paths[ref]
    if not reference.is_file():
        raise ValueError(f"参考帧不存在，请重新选择或重连    {reference}")
    identity = {ref: source_version(reference)}
    for i in moving:
        if paths[i].is_file():
            if reference.samefile(paths[i]):
                raise ValueError(f"第 {i + 1} 张与参考帧是同一文件，请取消勾选。")
            try:
                identity[i] = source_version(paths[i])
            except OSError:
                # Let the worker report individual read failures. An unverified
                # input must still fail validation if it becomes readable later.
                continue

    destination = Path(destination)
    folder = destination.parent.resolve(strict=True) / destination.name
    folder.mkdir()  # Exclusive claim. Never pass a pre-existing directory to register-batch.
    total = len(moving) + int(include_reference)
    results = []
    groups = batches(paths, moving, reference if include_reference else None)
    for number, group in enumerate(groups, start=1):
        copy_ref = include_reference and number == 1
        expected = [ref, *group] if copy_ref else group
        prefix = f"aligned-{number:03d}-"
        args = ["register-batch", "--reference", reference, "--output-dir", folder, "--mode", mode,
                "--output-format", format_name, "--include-reference", "on" if copy_ref else "off",
                "--prefix", prefix, "--match-tolerance", str(tolerance), "--minimum-matches", str(minimum),
                # If the first moving stem aliases the reference, export the
                # reference alone. The worker skips it as a moving input.
                *(paths[i] for i in (group or [ref]))]

        def progress(step, stage):
            if 1 <= step <= len(expected):
                on_progress((expected[step - 1], len(results) + step, total, stage))

        report = invoke(worker, args, progress)
        results.extend(verified_items(report, expected, paths, ref, folder, prefix, mode, format_name))

    # All sub-batches must refer to the same reference and input generations.
    # A missing or unreadable moving frame can still be an ordinary partial failure.
    successful = {item["index"] for item in results if item["ok"]}
    for i in successful | {ref}:
        if i not in identity or identity[i] != source_version(paths[i]):
            raise ValueError(f"配准期间第 {i + 1} 张原片发生变化，请重新处理。")
    failed = sum(not item["ok"] for item in results)
    report = dict(type="partial" if failed else "complete", command="register-batch", mode=mode, fitsValues="scientific",
                  outputFormat=format_name, outputDirectory=str(folder), referenceIndex=ref, reference=str(reference),
                  matchTolerance=tolerance, minimumMatches=minimum, includeReference=include_reference,
                  frames=total, alignedFrames=total-failed, failedFrames=failed, items=results)
    with (folder / "registration.json").open("x", encoding="utf-8", newline="\n") as stream:
        json.dump(report, stream, ensure_ascii=False, allow_nan=False, indent=2)
    return report
