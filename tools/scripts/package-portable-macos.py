#!/usr/bin/env python3
"""Bundle the portable Tk workspace with the worker from a local macOS build."""
import argparse
from importlib.metadata import distribution
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
DESKTOP = ROOT / "apps/PhotonStackDesktop/PhotonStack.pyw"


def notices(folder, prefix):
    # Include the runtime notices shipped by the Homebrew build used for freezing.
    for package in ("python@" + platform.python_version_tuple()[0] + "." + platform.python_version_tuple()[1],
                    "tcl-tk", "openssl@3", "mpdecimal", "libtommath", "xz"):
        for item in (prefix / "opt" / package).glob("*"):
            if item.is_file() and item.name.lower().startswith(("copying", "copyright", "license")):
                shutil.copy2(item, folder / f"{package}-{item.name}")
    for item in distribution("pyinstaller").files:
        if item.name.lower().startswith(("copying", "license")):
            shutil.copy2(item.locate(), folder / f"PyInstaller-{item.name}")


def install_libraw(app, libraries, licenses):
    """Bundle an opt-in CMake worker whose LibRaw dependencies are already relocatable."""
    worker = app / "Contents/MacOS/photonstack"
    frameworks = app / "Contents/Frameworks"
    frameworks.mkdir(exist_ok=True)
    dependencies = sorted(libraries.glob("*.dylib"))
    if not any(p.name.startswith("libraw_r.") for p in dependencies):
        raise ValueError("The library directory must include the thread-safe LibRaw dylib")
    if not (licenses / "Third-Party-Notices.txt").is_file():
        raise ValueError("Supply the library notices and corresponding source distribution")
    for dylib in dependencies:
        shutil.copy2(dylib, frameworks / dylib.name)
        subprocess.run(["codesign", "--force", "--sign", "-", frameworks / dylib.name], check=True)
    links = subprocess.check_output(["otool", "-L", worker], text=True)
    if "@rpath/libraw_r." not in links:
        raise ValueError("Expected a PHOTONSTACK_APPLE_LIBRAW worker linked with relocatable LibRaw")
    subprocess.run(["install_name_tool", "-rpath", libraries.resolve(), "@executable_path/../Frameworks", worker],
                   check=True)
    subprocess.run(["codesign", "--force", "--sign", "-", worker], check=True)
    resources = app / "Contents/Resources"
    shutil.copytree(licenses, resources / "ThirdPartyNotices/LibRaw")
    info = resources / "build-info.json"
    record = json.loads(info.read_text())
    record["rawDecoder"] = "LibRaw"
    info.write_text(json.dumps(record, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native-app", type=Path, default=ROOT / "build/PhotonStack.app")
    parser.add_argument("--out-dir", type=Path, default=ROOT / "build")
    parser.add_argument("--libraw-worker", type=Path, help="Optional worker built with PHOTONSTACK_APPLE_LIBRAW")
    parser.add_argument("--libraw-libraries", type=Path, help="Dedicated directory with relocatable runtime dylibs")
    parser.add_argument("--libraw-notices", type=Path, help="Corresponding licenses, notices and sources")
    args = parser.parse_args()
    raw = (args.libraw_worker, args.libraw_libraries, args.libraw_notices)
    if any(raw) and not all(raw):
        parser.error("The LibRaw worker, runtime library directory and notices must be supplied together")
    name = "PhotonStackPortableLibRaw" if all(raw) else "PhotonStackPortable"
    identifier = "com.photonstack.portable" + (".libraw" if all(raw) else "")
    if sys.platform != "darwin":
        parser.error("Run on macOS with Homebrew Python, Tk and PyInstaller")
    native = args.native_app.resolve(strict=True) / "Contents"
    resources = native / "Resources"
    worker = args.libraw_worker or native / "MacOS/photonstack"
    if args.libraw_worker:
        def version(binary):
            # Separate CMake configurations can have distinct build times.
            lines = subprocess.check_output([binary, "--version"], text=True).splitlines()
            return [line for line in lines if not line.startswith("Build ")]

        if version(worker) != version(native / "MacOS/photonstack"):
            raise ValueError("The optional worker and native app must be from the same version")
    output = args.out_dir.resolve()
    output.mkdir(parents=True, exist_ok=True)
    package = output / f"{name}-macOS-{platform.machine()}.zip"
    prefix = Path(subprocess.check_output(["brew", "--prefix"], text=True).strip())
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        subprocess.run([sys.executable, "-m", "PyInstaller", "--onedir", "--windowed", "--noupx",
                        "--name", name, "--osx-bundle-identifier", identifier,
                        "--icon", resources / "AppIcon.icns", DESKTOP], cwd=stage, check=True)
        app = stage / "dist" / f"{name}.app"
        target = app / "Contents/Resources"
        shutil.copy2(worker, app / "Contents/MacOS/photonstack")
        for entry in ("OpenNGC", "Astrometry", "ThirdPartyNotices"):
            if (resources / entry).is_dir():
                shutil.copytree(resources / entry, target / entry)
        shutil.copy2(resources / "build-info.json", target)
        shutil.copy2(ROOT / "LICENSE", target)
        (target / "ThirdPartyNotices").mkdir(exist_ok=True)
        notices(target / "ThirdPartyNotices", prefix)
        if args.libraw_worker:
            install_libraw(app, args.libraw_libraries, args.libraw_notices)
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        archive = stage / "bundle.zip"
        subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
        moved = stage / "星空 Test"
        subprocess.run(["ditto", "-x", "-k", archive, moved], check=True)
        extracted = moved / app.name
        subprocess.run(["codesign", "--verify", "--deep", "--strict", extracted], check=True)
        subprocess.run([extracted / "Contents/MacOS" / name, "--smoke-test"], cwd=moved,
                       env=dict(os.environ, PATH="/usr/bin:/bin"), timeout=60, check=True)
        os.replace(archive, package)
    print(package)


if __name__ == "__main__":
    main()
