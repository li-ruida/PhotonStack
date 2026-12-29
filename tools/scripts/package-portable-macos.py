#!/usr/bin/env python3
"""Bundle the portable Tk workspace with the worker from a local macOS build."""
import argparse
from importlib.metadata import distribution
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
DESKTOP = ROOT / "apps/PhotonStackDesktop/PhotonStack.pyw"
NAME = "PhotonStackPortable"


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native-app", type=Path, default=ROOT / "build/PhotonStack.app")
    parser.add_argument("--out-dir", type=Path, default=ROOT / "build")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("Run on macOS with Homebrew Python, Tk and PyInstaller")
    native = args.native_app.resolve(strict=True) / "Contents"
    resources = native / "Resources"
    worker = native / "MacOS/photonstack"
    output = args.out_dir.resolve()
    output.mkdir(parents=True, exist_ok=True)
    package = output / f"{NAME}-macOS-{platform.machine()}.zip"
    prefix = Path(subprocess.check_output(["brew", "--prefix"], text=True).strip())
    with tempfile.TemporaryDirectory(dir=output) as tmp:
        stage = Path(tmp)
        subprocess.run([sys.executable, "-m", "PyInstaller", "--onedir", "--windowed", "--noupx",
                        "--name", NAME, "--osx-bundle-identifier", "com.photonstack.portable",
                        "--icon", resources / "AppIcon.icns", DESKTOP], cwd=stage, check=True)
        app = stage / "dist" / f"{NAME}.app"
        target = app / "Contents/Resources"
        shutil.copy2(worker, app / "Contents/MacOS/photonstack")
        for name in ("OpenNGC", "Astrometry", "ThirdPartyNotices"):
            if (resources / name).is_dir():
                shutil.copytree(resources / name, target / name)
        shutil.copy2(resources / "build-info.json", target)
        shutil.copy2(ROOT / "LICENSE", target)
        (target / "ThirdPartyNotices").mkdir(exist_ok=True)
        notices(target / "ThirdPartyNotices", prefix)
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        archive = stage / "bundle.zip"
        subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
        moved = stage / "星空 Test"
        subprocess.run(["ditto", "-x", "-k", archive, moved], check=True)
        extracted = moved / app.name
        subprocess.run(["codesign", "--verify", "--deep", "--strict", extracted], check=True)
        subprocess.run([extracted / "Contents/MacOS" / NAME, "--smoke-test"], cwd=moved,
                       env=dict(os.environ, PATH="/usr/bin:/bin"), timeout=60, check=True)
        os.replace(archive, package)
    print(package)


if __name__ == "__main__":
    main()
