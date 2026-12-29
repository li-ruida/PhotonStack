#!/usr/bin/env python3
"""Check the macOS engine's evaluated build lists and dependency direction."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
ENGINE = ROOT / "engine"
# Existing codec, hardware and file adapters. Do not allow these SDKs to leak
# through a new public header or into unrelated processing code.
ADAPTERS = {
    "src/AppleRawDecoder.mm": {"CoreImage", "Foundation", "Metal"},
    "src/MetalCompute.mm": {"Foundation", "Metal", "sys", "unistd.h"},
    "src/BackgroundRBF.cpp": {"Accelerate"},
}
PLATFORM = set().union(*ADAPTERS.values()) | {"mach-o", "CommonCrypto", "openssl", "bcrypt.h", "sddl.h", "CoreFoundation", "CoreGraphics", "ImageIO", "mach", "linux", "windows.h", "psapi.h", "AppKit", "Darwin", "png.h", "jpeglib.h", "tiffio.h", "lcms2.h", "libraw"}
INCLUDE = re.compile(r'^\s*#\s*(?:include|import)\s*[<"]([^>"]+)', re.M)
ALLOWED = {
    "PhotonStorage": set(), "PhotonGraph": set(), "PhotonStackEngineBridge": {"PhotonWorkflow"},
    "PhotonWorkflow": set(),
    "PhotonStackAppCore": {"PhotonStorage", "PhotonGraph", "PhotonWorkflow"},
    "PhotonStackProcessing": {"PhotonStackAppCore", "PhotonStackEngineBridge"},
    "PhotonStackUI": {"PhotonStackProcessing", "PhotonStackAppCore"},
}


def check(manifest):
    errors = []
    package = json.loads(subprocess.check_output(["swift", "package", "dump-package"], cwd=ROOT))
    targets = {t["name"]: t for t in package["targets"]}
    for name, allowed in ALLOWED.items():
        for dep in targets[name]["dependencies"]:
            target = next(iter(dep.values()))[0]
            if target not in allowed:
                errors.append(f"unexpected SwiftPM dependency {name} -> {target}")

    files = [p for base in ("src", "include", "bridge") for p in (ENGINE / base).rglob("*")
             if p.suffix in {".cpp", ".mm", ".cc", ".c", ".h", ".hpp"} and "vendor" not in p.parts]
    disk = {p.relative_to(ENGINE).as_posix() for p in files if p.suffix not in {".h", ".hpp"}}
    # Compare actual compilation units, even for SwiftPM directory entries.
    plan = json.loads(subprocess.check_output(["swift", "package", "describe", "--type", "json"], cwd=ROOT))
    bridge = next(t for t in plan["targets"] if t["name"] == "PhotonStackEngineBridge")
    for build, sources in [("CMake", manifest.read_text().splitlines()),
                           ("SwiftPM", bridge["sources"])]:
        names = Counter((ENGINE / s).resolve().relative_to(ENGINE).as_posix() for s in sources)
        for name in sorted(disk | names.keys()):
            if names[name] != int(name in disk):
                errors.append(f"{build}: {name} (listed {names[name]} times, on disk: {name in disk})")

    for path in files:
        name = path.relative_to(ENGINE).as_posix()
        for header in INCLUDE.findall(path.read_text()):
            parts = Path(header).parts
            sdk = parts[0]
            if parts[-1] == "PhotonStackBridge.h" and name not in {"src/PhotonStackBridge.cpp", "bridge/include/PhotonStackEngineBridge.h"}:
                errors.append(f"{name}: processing must not depend on the C adapter")
            if {"apps", "packages", "tests"} & set(parts) or sdk in {"SwiftUI", "QtCore", "QtWidgets"}:
                errors.append(f"{name}: engine cannot depend on {header}")
            if parts[-1] in {"AppleRawDecoder.hpp", "MetalCompute.hpp"} and "Platform" not in path.parts and name not in ADAPTERS:
                errors.append(f"{name}: access native kernels through a platform adapter")
            if sdk in PLATFORM and "Platform" not in path.parts and sdk not in ADAPTERS.get(name, set()):
                errors.append(f"{name}: put {header} behind a platform adapter")
    for folder in ("PhotonStackAppCore", "PhotonStorage"):
        for path in (ROOT / "packages" / folder / "Sources").glob("Project*.swift"):
            if re.search(r"^import (Darwin|Glibc|CryptoKit|WinSDK)$", path.read_text(), re.M):
                errors.append(f"{path.name}: keep OS and digest imports in storage adapters")
    # Workflow policy must compile standalone, without the engine or a UI SDK.
    core = ROOT / "core"
    for path in core.rglob("*"):
        if path.suffix not in {".cpp", ".h", ".hpp"}:
            continue
        for header in INCLUDE.findall(path.read_text()):
            if Path(header).parts[0] in PLATFORM | {"SwiftUI", "QtCore", "QtWidgets", "photonstack", "engine",
                                                     "apps", "tests", "packages", ".."}:
                errors.append(f"{path.relative_to(ROOT)}: unexpected workflow dependency {header}")
    if errors:
        raise SystemExit("\n".join(errors))
    print(f"Engine boundaries OK. {len(disk)} production sources match CMake and SwiftPM.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path, help="engine/engine-sources-<config>.txt in the CMake build")
    check(parser.parse_args().manifest)
