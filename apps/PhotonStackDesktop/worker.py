"""UI-independent client of the installed PhotonStack worker. No image math here."""
from collections import OrderedDict
from concurrent.futures import Future
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

from project_files import HASH_SOURCE_VERSIONS, source_version, stamp


def bundled_worker():
    folder = Path(sys.executable if getattr(sys, "frozen", False) else __file__).resolve().parent
    return folder / ("photonstack.exe" if os.name == "nt" else "photonstack")


def quoted(value):
    if any(c in value for c in "\0\r\n"):
        raise ValueError("Recipe values must be single lines.")
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def recipe_text(schema, values, paths):
    keys = [field["key"] for field in schema["fields"]]
    if values.keys() != set(keys):
        raise ValueError("The worker and editor have different recipe fields.")
    lines = [f'PHOTONSTACK_DEEP_SKY_RECIPE {schema["version"]}']
    lines.extend(f"{key} {quoted(values[key])}" for key in keys)
    lines.extend("input " + quoted(str(path)) for path in paths)
    return "\n".join(lines) + "\n"


def coverage_note(report):
    info = report.get("coverageDiagnostics")
    if not info or info["incompletePixels"] == info["roundedToFullPixels"]:
        return ""
    minimum = info.get("minimumCoverage")
    text = f"原画幅 {info['width']} × {info['height']}，最低覆盖率 {minimum if minimum is not None else '未知'}"
    if info["belowThresholdPixels"]:
        text += (f"，{info['belowThresholdPixels']} 个像素低于阈值 {info['threshold']}。"
                 f"可用矩形 {info['candidateWidth']} × {info['candidateHeight']}（内缩前）")
    return text


def query_complete(worker, command, *arguments):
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


def invoke_streamed(worker, args, on_progress):
    """Stream CLI events around one JSON report. Keep stderr separate to avoid deadlocks."""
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
            raise ValueError(detail or "引擎未返回完整报告。")
    return json.loads("".join(body))


class RunFailure(RuntimeError):
    def __init__(self, report, detail):
        self.report = report
        message = report.get("message") or detail or "No completion report."
        super().__init__("\n".join(filter(None, (message, coverage_note(report)))))


class Worker:
    """One task at a time. Worker control applies only to a running deep-sky job."""
    def __init__(self, executable):
        self.executable = Path(executable).resolve(strict=True)
        self.lock = threading.Lock()
        self.process = None
        self.controlled = False
        self.thumbnails = OrderedDict()
        self.pending_thumbnails = {}
        self.capabilities = self.query("capabilities", "--json")
        self.schema = self.query("deep-sky", "schema")
        if (self.capabilities.get("version"), self.capabilities.get("taskVersion"),
                self.capabilities.get("deepSkyRecipeVersion"), self.schema.get("version")) != (1, 1, 1, 1):
            raise ValueError("Unsupported PhotonStack worker version.")
        self.defaults = {f["key"]: f["defaultValue"] for f in self.schema["fields"]}

    def start(self, args, errors, control=False, progress=False):
        env = os.environ.copy()
        for key in ("PHOTONSTACK_RAW_REVIEW", "PHOTONSTACK_PROGRESS", "PHOTONSTACK_WORKER_CONTROL"):
            env.pop(key, None)
        if progress:
            env["PHOTONSTACK_PROGRESS"] = "1"
        if control:
            env["PHOTONSTACK_WORKER_CONTROL"] = "stdin-v1"
        return subprocess.Popen([self.executable, *args], env=env, stdin=subprocess.PIPE if control else subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=errors, encoding="utf-8", errors="strict",
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))

    def query(self, *args, timeout=30):
        with self.start(args, subprocess.PIPE) as process:
            try:
                text, errors = process.communicate(timeout=timeout)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
            if process.returncode:
                raise ValueError(errors or text)
            return json.loads(text)

    def thumbnail(self, source, width, height, *, with_version=False):
        # Keep only display PNGs. Recheck the file generation even on undo.
        # Edited images, exports and scientific data never use this cache.
        source = Path(source).absolute()
        info = source.stat()
        # Avoid a full hash for large browsing previews on Windows and Linux.
        # Editing needs a verified version regardless of size.
        cacheable = with_version or not HASH_SOURCE_VERSIONS or info.st_size <= 4 << 20
        version = source_version(source, info) if cacheable else stamp(info)
        if not cacheable:
            return self._read_thumbnail(source, width, height, version, cacheable=False)
        data = self._cached_thumbnail(source, width, height, version)
        return (data, version) if with_version else data

    def _cached_thumbnail(self, source, width, height, version):
        key = (str(source), version, width, height)
        with self.lock:
            if key in self.thumbnails:
                self.thumbnails.move_to_end(key)
                return self.thumbnails[key]
            pending = self.pending_thumbnails.get(key)
            if pending is None:
                future = self.pending_thumbnails[key] = Future()
        # Never hold the process-control lock across a wait, file read or CLI call.
        if pending is not None:
            data = pending.result()
            if source_version(source) != version:
                raise ValueError("预览期间图像已更改，请重新打开。")
            return data
        try:
            data = self._read_thumbnail(source, width, height, version, cacheable=True)
            if len(data) <= 2 << 20:
                with self.lock:
                    self.thumbnails[key] = data
                    if len(self.thumbnails) > 8:
                        self.thumbnails.popitem(last=False)
        except BaseException as error:
            future.set_exception(error)
            raise
        else:
            future.set_result(data)
            return data
        finally:
            with self.lock:
                del self.pending_thumbnails[key]

    def _read_thumbnail(self, source, width, height, version, *, cacheable):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "preview.png"
            if self.capabilities.get("previewFitHeight"):
                bounds = ("--width", str(width), "--fit-height", str(height))
            else:
                info = self.query("inspect", source)
                size = max(1, min(width, height * info["width"] // info["height"], info["width"]))
                bounds = ("--width", str(size))
            self.query("preview", "--input", source, *bounds, "--output", path)
            data = path.read_bytes()
        if (source_version(source) if cacheable else stamp(source.stat())) != version:
            raise ValueError("预览期间图像已更改，请重新打开。")
        return data

    def inspect(self, path):
        return self.query("deep-sky", "--inspect-recipe", path)

    def validate(self, values, inputs):
        # Validate before creating anything at the chosen destination. Preserve
        # the entered decimal strings, including precision beyond the UI labels.
        text = recipe_text(self.schema, values, inputs)
        with tempfile.TemporaryDirectory() as folder:
            recipe = Path(folder) / "recipe.txt"
            recipe.write_bytes(text.encode("utf-8"))
            self.inspect(recipe)
        return text

    def export(self, path, values, inputs):
        text = self.validate(values, inputs)
        with Path(path).open("x", encoding="utf-8", newline="\n") as out:
            out.write(text)

    def control(self, pause):
        with self.lock:
            if self.controlled and self.process and self.process.poll() is None:
                try:
                    self.process.stdin.write("P" if pause else "R")
                    self.process.stdin.flush()
                    return True
                except OSError:
                    return False
        return False

    def run(self, action, values, inputs, destination, backend, on_progress, cache=None, master=None):
        if action not in ("preflight", "analyze", "stack", "finish"):
            raise ValueError("Unknown processing action")
        if backend not in ["auto", *self.capabilities["compiledBackends"]]:
            raise ValueError("Unsupported backend")
        if action == "finish" and not master:
            raise ValueError("Select a linear master.")
        if not inputs and action != "finish":
            raise ValueError("Select light frames.")
        with tempfile.TemporaryDirectory() as folder, tempfile.TemporaryFile() as errors:
            recipe = Path(folder) / "recipe.txt"
            recipe.write_bytes(recipe_text(self.schema, values, inputs).encode("utf-8"))
            args = ["deep-sky", "--recipe", recipe, "--output-dir", destination, "--compute-backend", backend]
            if action == "preflight":
                args.append("--preflight")
            elif action == "analyze":
                args.append("--analyze-only")
            elif action == "finish":
                args.extend(["--from-master", master])
            elif cache:
                args.extend(["--analysis-cache", cache])
            control = action != "preflight" and self.capabilities["workerControl"] == "stdin-v1"
            with self.lock:
                if self.process:
                    raise RuntimeError("Processing is already active.")
                self.process = process = self.start(args, errors, control)
                self.controlled = control
            with process:
                try:
                    report = None
                    for line in process.stdout:
                        event = json.loads(line)
                        if event["type"] == "progress":
                            on_progress(event)
                        else:
                            report = event
                    if process.wait() or not report or report["type"] != "complete":
                        errors.seek(0)
                        detail = errors.read(8192).decode("utf-8", errors="replace")
                        raise RunFailure(report or {}, detail)
                    return report
                finally:
                    with self.lock:
                        self.process = None
                        self.controlled = False
                    if process.poll() is None:
                        process.kill()
