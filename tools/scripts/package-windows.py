#!/usr/bin/env python3
"""Stage the x64 UCRT worker and desktop. Run the extracted package on Windows."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parents[2]
DESKTOP = ROOT / "apps/PhotonStackDesktop/PhotonStack.pyw"
BUILD = ROOT / "build/worker"


def libraries(worker, prefix):
    """Resolve each PE dependency in the selected UCRT installation, never on PATH."""
    objdump = prefix / "bin/objdump.exe" if os.name == "nt" else "objdump"
    available = {f.name.lower(): f for f in (prefix / "bin").glob("*.dll")}
    pending, seen = [worker], set()
    while pending:
        binary = pending.pop()
        listing = subprocess.check_output([objdump, "-p", binary], env=dict(os.environ, LC_ALL="C"))
        if not re.search(rb"file format (coff|pei)-x86-64\b", listing):
            raise ValueError(f"Expected a Windows x64 executable or DLL: {binary}")
        for imported in re.findall(rb"^\s*DLL Name:\s*(\S+)", listing, re.M):
            name = imported.decode("ascii").lower()
            if name in seen or name.startswith(("api-ms-win-", "ext-ms-win-")):
                continue
            seen.add(name)
            if name in available:
                pending.append(available[name])
                yield available[name]
            elif os.name == "nt":
                if not (Path(os.environ["SystemRoot"]) / "System32" / name).is_file():
                    raise FileNotFoundError(f"Unresolved dependency: {name}")
            elif name not in {"advapi32.dll", "bcrypt.dll", "crypt32.dll", "kernel32.dll", "user32.dll",
                              "ws2_32.dll", "psapi.dll", "msvcrt.dll", "ucrtbase.dll"}:
                raise FileNotFoundError(f"Unresolved cross-build dependency: {name}")


def stage_worker(worker, prefix, app):
    shutil.copy2(worker, app / "photonstack.exe")
    shutil.copytree(ROOT / "resources/OpenNGC", app / "Resources/OpenNGC")
    shutil.copy2(ROOT / "LICENSE", app)
    shutil.copy2(ROOT / "VERSION", app)
    notices = app / "licenses"
    notices.mkdir()
    for source in (ROOT / "third_party").glob("*"):
        if source.name.startswith(("colour-demosaicing-", "pocketfft-", "lz4-", "zstd-")):
            shutil.copy2(source, notices)
    dlls = {f.relative_to(prefix.parent).as_posix(): f for f in libraries(worker, prefix)}
    inventory = {}
    for record in (prefix.parent / "var/lib/pacman/local").glob("mingw-w64-ucrt-x86_64-*/files"):
        files = set(record.read_text(encoding="utf-8").splitlines())
        owned = files.intersection(dlls)
        if not owned:
            continue
        for name in owned:
            dll = dlls.pop(name)
            shutil.copy2(dll, app)
            inventory[dll.name] = dict(package=record.parent.name, sha256=hashlib.sha256(dll.read_bytes()).hexdigest())
        for name in files:
            if name.startswith("ucrt64/share/licenses/") and not name.endswith("/"):
                dest = notices / name.removeprefix("ucrt64/share/licenses/")
                dest.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(prefix.parent / name, dest)
    if not inventory or dlls:
        raise RuntimeError(f"Missing MSYS2 package records for {sorted(dlls)}")
    (app / "runtime.json").write_bytes((json.dumps(inventory, indent=2, sort_keys=True) + "\n").encode())


def desktop_notices(app):
    from importlib.metadata import distribution
    notices = app / "licenses"
    python = Path(sys.base_prefix)
    shutil.copy2(python / "LICENSE.txt", notices / "Python.txt")
    for license_file in (python / "tcl").glob("*/license.terms"):
        shutil.copy2(license_file, notices / f"{license_file.parent.name}.txt")
    for file in distribution("pyinstaller").files:
        if file.name.lower().startswith(("copying", "license")):
            shutil.copy2(file.locate(), notices / f"PyInstaller-{file.name}")


def archive_app(app, archive):
    # Windows ZIP metadata records a local clock with two-second precision.
    # Normalize only opt-in builds, without changing files staged for testing.
    epoch = os.environ.get("SOURCE_DATE_EPOCH")
    stamp = time.gmtime(max(315532800, int(epoch)))[:6] if epoch is not None else None
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
        for path in sorted(app.rglob("*")):
            if not path.is_file():
                continue
            entry = zipfile.ZipInfo.from_file(path, path.relative_to(app.parent).as_posix())
            if stamp:
                entry.date_time = stamp
                entry.create_system = 0
                entry.external_attr = 0x20  # Windows archive bit
            entry.compress_type = zipfile.ZIP_DEFLATED
            with path.open("rb") as source, bundle.open(entry, "w") as dest:
                shutil.copyfileobj(source, dest)


def verify_worker(app, worker):
    inventory = json.loads((app / "runtime.json").read_bytes())
    if not inventory or set(inventory) != {p.name for p in app.glob("*.dll")}:
        raise RuntimeError("Packaged DLLs do not match runtime.json")
    for name, record in inventory.items():
        if hashlib.sha256((app / name).read_bytes()).hexdigest() != record["sha256"]:
            raise RuntimeError(f"Packaged DLL does not match the UCRT installation: {name}")
    if (app / "photonstack.exe").read_bytes() != worker.read_bytes():
        raise RuntimeError("Packaged worker does not match the selected build")


def smoke(app, frozen):
    # An unrelated working directory and a system-only PATH exercise relocation.
    with tempfile.TemporaryDirectory() as cwd:
        system = Path(os.environ["SystemRoot"])
        env = dict(os.environ, PATH=os.pathsep.join(map(str, [system / "System32", system])), PYTHONUTF8="1")
        cli = app / "photonstack.exe"
        checks = ["capabilities", "raw_worker", "deep_sky_analysis_cache", "coverage", "image_plugin", "sky_annotation"]
        if frozen:
            listing = subprocess.check_output([sys.executable, "-m", "PyInstaller.utils.cliutils.archive_viewer",
                                               "--recursive", "--brief", app / "PhotonStackDesktop.exe"],
                                              env=env, cwd=cwd, text=True, timeout=60)
            missing = {module.stem for module in DESKTOP.parent.glob("*.py")} - set(listing.split())
            if missing:
                raise RuntimeError(f"Missing frozen desktop modules: {sorted(missing)}")
            checks.append("plate_solve")  # The test creates a .exe solver with PyInstaller.
        tests = [f"cli/test_{name}.py" for name in checks]
        tests += ["portable/test_worker_parity.py", "desktop/test_project.py", "desktop/test_legacy.py",
                  "desktop/test_workspace.py", "desktop/test_layers.py", "desktop/test_edit_jobs.py",
                  "desktop/test_editor.py", "desktop/test_registration.py",
                  "desktop/test_native_edits.py", "desktop/test_edit_replay.py",
                  "desktop/test_mosaic_project.py", "desktop/test_mosaic_jobs.py", "desktop/test_mosaic_window.py",
                  "portable/test_composite_parity.py", "desktop/test_layer_sources.py",
                  "desktop/test_composite_jobs.py", "desktop/test_composite_window.py",
                  "portable/test_star_mask_parity.py", "portable/test_mask_brush.py", "desktop/test_mask_recipe.py"]
        for test in tests:
            extra = ["--tk"] if test in ("desktop/test_layers.py", "desktop/test_registration.py") else []
            subprocess.run([sys.executable, ROOT / "tests" / test, cli, *extra],
                           env=env, cwd=cwd, check=True, timeout=180)
        command = [app / "PhotonStackDesktop.exe"] if frozen else [sys.executable, app / DESKTOP.name]
        subprocess.run([*command, "--smoke-test"], env=env, cwd=cwd, check=True, timeout=60)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ucrt64", type=Path, default=Path("C:/msys64/ucrt64"))
    parser.add_argument("--worker", type=Path, default=BUILD / "apps/PhotonStackCLI/photonstack.exe")
    parser.add_argument("--source-desktop", action="store_true", help="Include the Python/Tk script without freezing it")
    parser.add_argument("--out-dir", type=Path, default=BUILD)
    args = parser.parse_args()
    frozen = not args.source_desktop
    if frozen and os.name != "nt":
        parser.error("Freezing requires Windows x64 Python with Tk and PyInstaller")
    out = args.out_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out) as work:
        temp = Path(work)
        app = temp / "PhotonStack"
        if frozen:
            env = os.environ.copy()
            if "SOURCE_DATE_EPOCH" in env:
                env["PYTHONHASHSEED"] = "1"
            subprocess.run([sys.executable, "-m", "PyInstaller", "--onedir", "--windowed", "--noupx",
                            "--name", "PhotonStackDesktop", "--distpath", temp, DESKTOP], env=env, cwd=temp, check=True)
            (temp / "PhotonStackDesktop").rename(app)
        else:
            app.mkdir()
            shutil.copy2(DESKTOP, app)
            for module in DESKTOP.parent.glob("*.py"):
                shutil.copy2(module, app)
        stage_worker(args.worker, args.ucrt64.resolve(), app)
        if frozen:
            desktop_notices(app)
        archive = temp / "bundle.zip"
        archive_app(app, archive)
        moved = temp / "星空 Test"
        shutil.unpack_archive(archive, moved)
        verify_worker(moved / app.name, args.worker)
        if os.name == "nt":
            smoke(moved / app.name, frozen)
        else:
            print("Cross-build only. Native Windows tests were not run.")
        package = out / ("PhotonStack-windows-x64.zip" if frozen else "PhotonStack-windows-x64-python.zip")
        os.replace(archive, package)
        print(package)


if __name__ == "__main__":
    main()
