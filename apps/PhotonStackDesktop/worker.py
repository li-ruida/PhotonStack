"""UI-independent client of the installed PhotonStack worker. No image math here."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading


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


class Worker:
    """One task at a time. Worker control applies only to a running deep-sky job."""
    def __init__(self, executable):
        self.executable = Path(executable).resolve(strict=True)
        self.lock = threading.Lock()
        self.process = None
        self.controlled = False
        self.capabilities = self.query("capabilities", "--json")
        self.schema = self.query("deep-sky", "schema")
        if (self.capabilities.get("version"), self.capabilities.get("taskVersion"),
                self.capabilities.get("deepSkyRecipeVersion"), self.schema.get("version")) != (1, 1, 1, 1):
            raise ValueError("Unsupported PhotonStack worker version.")
        self.defaults = {f["key"]: f["defaultValue"] for f in self.schema["fields"]}

    def start(self, args, errors, control=False):
        env = os.environ.copy()
        for key in ("PHOTONSTACK_RAW_REVIEW", "PHOTONSTACK_PROGRESS", "PHOTONSTACK_WORKER_CONTROL"):
            env.pop(key, None)
        if control:
            env["PHOTONSTACK_WORKER_CONTROL"] = "stdin-v1"
        return subprocess.Popen([self.executable, *args], env=env, stdin=subprocess.PIPE if control else subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=errors, encoding="utf-8", errors="strict",
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))

    def query(self, *args):
        with self.start(args, subprocess.PIPE) as process:
            try:
                text, errors = process.communicate(timeout=30)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
            if process.returncode:
                raise ValueError(errors or text)
            return json.loads(text)

    def inspect(self, path):
        return self.query("deep-sky", "--inspect-recipe", path)

    def export(self, path, values, inputs):
        # Validate before creating anything at the chosen destination. Preserve
        # the entered decimal strings, including precision beyond the UI labels.
        text = recipe_text(self.schema, values, inputs)
        with tempfile.TemporaryDirectory() as folder:
            recipe = Path(folder) / "recipe.txt"
            recipe.write_text(text, encoding="utf-8", newline="\n")
            self.inspect(recipe)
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
            recipe.write_text(recipe_text(self.schema, values, inputs), encoding="utf-8", newline="\n")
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
                        raise RuntimeError((report or {}).get("message") or detail or "No completion report.")
                    return report
                finally:
                    with self.lock:
                        self.process = None
                        self.controlled = False
                    if process.poll() is None:
                        process.kill()
