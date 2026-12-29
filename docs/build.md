# Build and Packaging

The macOS app and the Windows desktop run the same C++ engine and CLI.
The Windows build uses MSYS2 UCRT64 and the macOS app uses SwiftPM and Xcode.

For source-content provenance the engine uses CommonCrypto on Apple systems,
Windows CNG on Windows and OpenSSL Crypto on Linux. The Linux portable build
requires the OpenSSL development package (for example `libssl-dev` on Ubuntu).

## Requirements

Install the following on macOS:

- Xcode with the macOS SDK
- Homebrew
- CMake 3.25 or later for presets (3.20 for manual configuration)

`clang-format` is required only when running the formatting helper.

Install repository-managed dependencies with:

```bash
brew bundle
```

## Standard Build

Preferred build flow:

```bash
cmake --preset debug
cmake --build --preset debug
ctest --preset debug
```

Equivalent helper scripts:

```bash
tools/scripts/build.sh debug
tools/scripts/test.sh debug
```

Run the macOS Swift tests with the isolated runner. Some workspace tests save recent projects and settings through the default Application Support directory.

```bash
tools/scripts/test-swift.sh
tools/scripts/test-swift.sh --filter savedProjectRestoresSelectedAssetAndPreviewBranchForExport
```

The runner creates a private temporary Foundation home and build directory, and macOS blocks writes from the test processes to your real home directory. Set `PHOTONSTACK_TEST_CLI` to the absolute path of a built CLI to enable the CLI integration tests. To reuse build products across runs, set `PHOTONSTACK_TEST_SCRATCH_PATH` to a private directory outside your home, such as one created with `mktemp -d /private/tmp/PhotonStackSwiftBuild.XXXXXXXX`.

## Linux and Windows CPU worker

Build the full C++ engine and CLI in a separate tree. Use the standard Mac
build above for the desktop app and Apple imaging frameworks. The CPU
worker uses host libraries and requires their shared libraries at runtime.

On Debian or Ubuntu with a C++20 compiler, install the development packages.

```bash
sudo apt-get install build-essential cmake ninja-build python3 libssl-dev libxml2-dev zlib1g-dev libpng-dev libjpeg-dev libtiff-dev liblcms2-dev libraw-dev liblz4-dev libzstd-dev
```

On Windows 10 version 1903 or newer, use an x64 MSYS2 UCRT64 shell and a
filesystem with ACL support. Keep the UCRT64 bin directory on PATH for
both building and testing. The worker manifest selects UTF-8 for filenames.

```bash
pacman -S --needed mingw-w64-ucrt-x86_64-{gcc,cmake,ninja,python,openssl,libxml2,zlib,libpng,libjpeg-turbo,libtiff,lcms2,libraw,lz4,zstd}
```

Run these commands from the repository root on either host.

```bash
cmake --preset worker
cmake --build --preset worker --parallel 4
ctest --preset worker
build/worker/apps/PhotonStackCLI/photonstack capabilities --json
```

The preset builds the production CLI, imaging, raster, preview and execution
plan tests. The CLI tests exercise synthetic DNG conversion, XISF exchange, capability
reporting and analysis-cache replay under Unicode paths. CPU workers accept
`stdin-v1` pause/resume requests on a pipe. See [image backend limits](architecture.md#image-backends).

## Portable deep-sky desktop

Use Python 3.12 with Tk to run the shared desktop against a local worker.
On macOS, after the debug build above, run

```bash
python3.12 apps/PhotonStackDesktop/PhotonStack.pyw --worker build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_workspace.py build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_layers.py build/debug/apps/PhotonStackCLI/photonstack --tk
python3.12 tests/desktop/test_editor.py build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_registration.py build/debug/apps/PhotonStackCLI/photonstack --tk
python3.12 tests/desktop/test_native_edits.py build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_edit_replay.py build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_mosaic_project.py build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_mosaic_jobs.py build/debug/apps/PhotonStackCLI/photonstack
python3.12 tests/desktop/test_mosaic_window.py build/debug/apps/PhotonStackCLI/photonstack
```

The first command starts the desktop. Add `--smoke-test` for discovery
and widget creation only. The second exercises the Tk event loop with
temporary FITS inputs and no interactive dialogs. The third checks layer
reconstruction, channel composition and the layer tools window. The other
tests exercise editing, export approval, registration, native parameter
translation, branch replay, panel recovery and stitching.

The desktop supports light and calibration files, thumbnail
review, recipe exchange, preflight, analysis, stacking and processing from
a linear master. Review parameters before running a recipe from another
computer. Reselect files if the paths changed. Selecting a new light list
clears its previous reference, per-frame weights and selection overrides.
The worker verifies cached analysis before reuse. Each processing run writes
to a new directory. Preflight creates no outputs.

Open a `.photonstack` directory to browse versions and verified products.
Saving creates a new version. Recover a folder of lights by matching recorded
SHA-256 digests, or select a replacement file individually. Check calibration
locations separately. Opening an old `project.json` directory leaves it intact.
Save a new project to import eligible local outputs. External files and
unverified products may still require the original directory.

Use **处理工具 → 面板拼接** to review the ordered panels of a project or
select individual panel masters. A folder containing multiple exposures
needs a stacked master first. Check alignment and overlap, then select
an unused FITS name. Preview width 0 produces a full-size result. A positive
width requests a preview. **上次拼接** restores the last portable panel list
and settings. Temporary panel order changes leave the native order intact.
Use **圆柱双精度** when exchanging cylindrical results between hosts.

Open **处理工具** to edit a single image, register a selection of lights,
or work with star layers and channels. An edit can start from a selected
light, the current preview or a separate file. Choose an unused name for
each step. Use **FITS 原样导出** to preserve all HDUs and headers. Ordinary
FITS editing writes a Float32 derivative and can lose WCS and BUNIT. Integer
export of scientific values checks clipping against the current source digest.
Stretch and develop produce a 16-bit display TIFF.

Use **处理工具 → 编辑历史与重放** to choose a recorded branch, edit its
parameters, move or disable steps and render a new file. Save a version
to keep the new branch. The tool renders full-resolution image steps only.
It does not composite project layers. A verified archived stack can be
the starting image. Missing source digests require confirmation. Use
**套用到另一张** to deliberately change the starting image. Exports and
old portable artifacts without source identities remain available as files.

Use **处理工具 → 图层合成** to edit a copy of the visible layer stack.
**星点与画笔** creates star masks and paints on a file, a star mask, or a
black or white canvas. Preview before applying. **上次合成** restores
the recorded layers and checks the regenerated mask pixels. Save the project
to retain that recipe. Layer composites are display images.

The shared brush and Core Graphics rasterize edges differently. To carry
the original mask pixels across systems, use **图层蒙版 → 导出图层蒙版**
in the SwiftUI layer row and **选择蒙版** in the shared workspace. The
file contains the weight map before inversion, density and feathering.
Apply these parameters once. Use a new file name for the exported mask.

Batch registration starts with the chosen reference, the analysis reference
or the first light. Check the reference before starting. FITS is the default.
Each run keeps individual successes and errors in `registration.json` in a
new folder. Inspect fallback matches before using the aligned images.

The layers window accepts a source and its starless counterpart or prepares
input for an external star remover. It supports linear FITS and display TIFF
workflows, neutral reconstruction, channel recipes and HOO, SHO, RGB and LRGB
presets. The macOS SwiftUI app retains its full native editing interface,
including photo adjustments and graph operations outside the portable
adapter. Other engine
operations remain available through the [CLI](cli.md).

### Portable macOS ZIP

To run the same Tk workspace as on Windows, use a local build of the
native app as the source of the worker, catalogs and notices. With Homebrew
Python 3.12 and matching Tk installed, run from the repository root

```bash
python3.12 -m venv build/desktop-python
build/desktop-python/bin/python -m pip install 'pyinstaller>=6.12,<7'
build/desktop-python/bin/python tools/scripts/package-portable-macos.py --native-app build/PhotonStack.app
```

The script creates a separate ad hoc signed `PhotonStackPortable` ZIP in
`build/`. It extracts the bundle in a temporary directory, checks its
signature and starts it with a system-only PATH. The native app stays intact.
This local test package has not been notarized.

### Windows desktop ZIP

After building the worker above, open PowerShell in the project directory.
Use an x64 Python 3.12 installation with Tk. Replace the UCRT64 path if needed.

```powershell
py -3.12 -m venv build\worker\packaging
build\worker\packaging\Scripts\python.exe -m pip install "pyinstaller>=6.12,<7"
build\worker\packaging\Scripts\python.exe tools\scripts\package-windows.py --ucrt64 C:\msys64\ucrt64
```

Extract `build/worker/PhotonStack-windows-x64.zip` and open
`PhotonStack/PhotonStackDesktop.exe`. Keep the folder intact. The worker
`photonstack.exe`, image libraries and `Resources/OpenNGC` travel with the
desktop. The target system does not need MSYS2 or a Python installation.
`--source-desktop` instead packages the Python scripts for machines with Python
and Tk. This variant starts from `PhotonStack.pyw`.

The packager walks the worker's DLL imports recursively with UCRT64 objdump.
It records package versions and SHA-256 digests in `runtime.json` and collects
available license files. On Windows it extracts the ZIP under a Unicode path,
runs from a separate directory with only system folders on PATH, checks the
CLI including RAW conversion, stack replay, plugin execution and the bundled
catalog, and launches the desktop smoke test. The frozen build also exercises
a synthetic plate solver. A cross-build with `--source-desktop` only checks
packaging. Run the Windows CI job for native coverage.

On Windows, a plugin or local solver must name an absolute executable
`.exe` path. Pass the script path to its interpreter as a separate plugin
argument. The launcher supplies literal arguments and runs the child with a
timeout inside a Windows job. Local plate solving requires a separately
installed solve-field compatible executable and index files. If symlinks are
unavailable, allow temporary disk space for copies of the selected indices.

### Image library distribution

CMake looks for installed packages. The source tree and macOS bundle do
not embed the new codecs. The Linux verification environment used
[libpng 1.6.39](https://github.com/pnggroup/libpng/blob/v1.6.39/LICENSE),
[libjpeg-turbo 2.1.5](https://github.com/libjpeg-turbo/libjpeg-turbo/blob/2.1.5/LICENSE.md),
[LibTIFF 4.5.0](https://raw.githubusercontent.com/libsdl-org/libtiff/v4.5.0/LICENSE.md),
[Little CMS 2.14](https://github.com/mm2/Little-CMS/blob/lcms2.14/COPYING)
and [LibRaw 0.20.2](https://www.libraw.org/about). The Windows cross-build
used UCRT64 packages at 1.6.59, 3.2.2, 4.7.2, 2.20 and 0.22.3 respectively.
These are test versions. Use maintained system packages.

This software is based in part on the work of the Independent JPEG Group.
Before distributing DLLs or shared objects, record their exact builds,
transitive dependencies, required notices and corresponding sources.
The ZIP is for local validation. Before publishing a binary, also review the
Python, Tcl/Tk and PyInstaller notices, choose the applicable LibRaw license
(LGPL 2.1 or CDDL 1.0) and meet all redistribution requirements.

## Portable engine checks

Use a separate build directory to compile the portable subset with a C++20
toolchain on macOS, Windows or Linux. This mode builds the production worker
pool, resource sampling, tile I/O, packed frame storage, exclusive publication,
task policy, source digests, workflow rules and the FITS/CPU imaging path.
It omits the desktop app, CLI, external image codecs and Apple compute backends.
The imaging test covers a Unicode path, file replacement while hashing,
exclusive creation, exact Float32 FITS round trips and the complete sRGB
display buffer. The portable build on Mac also disables ImageIO and Metal.
On Windows use a Windows 10 or later SDK and a volume with ACL support.

```bash
cmake -S . -B build/portable -DPHOTONSTACK_PORTABLE_ONLY=ON -DCMAKE_BUILD_TYPE=Release
cmake --build build/portable --config Release --parallel 4
ctest --test-dir build/portable -C Release --output-on-failure --no-tests=error
```

On macOS the normal CTest suite also runs the portable checks against the full
engine. With Swift and Python present, `photonstack_engine_boundaries` compares
the CMake target's evaluated sources, the SwiftPM bridge manifest and the
engine files on disk. It checks the direction of Swift package dependencies
and flags direct platform imports outside the platform layer and existing
adapters. To run it alone after configuring the debug preset, use
`ctest --preset debug -R photonstack_engine_boundaries`.

Keep system headers in `engine/src/Platform` or a dedicated platform header.
Use `photonstack/Platform/System.hpp` for profiling and
`photonstack/Platform/ExclusiveRename.hpp` for exclusive publication.
Frame reads retain the existing strip size, read-ahead budget and profiling
fast path. The Apple pixel allocator still provides page-aligned storage for
Metal. See [workflow comparisons](architecture-v2.md#reproducing-a-comparison)
for independent Release builds and image digest checks.

## Script Reference

- `tools/scripts/build.sh`: configure and build the CMake targets
- `tools/scripts/test.sh`: configure, build, and run the CMake tests
- `tools/scripts/test-swift.sh`: run SwiftPM tests with isolated app settings on macOS
- `tools/scripts/format.sh`: apply the repository C++ formatting rules
- `tools/scripts/build-macos.sh`: build the SwiftPM macOS app target
- `tools/scripts/package-macos.sh`: package the macOS app bundle and embedded CLI
- `tools/scripts/package-dmg.sh`: create a verified DMG from the packaged app
- `tools/scripts/run-macos-dev.sh`: local helper for launching, debugging, or log-streaming the packaged app
- `tools/scripts/test-raw-smoke.sh`: RAW workflow smoke test for a local sample file

## macOS App Packaging

Build and package the app with:

```bash
tools/scripts/package-macos.sh
```

The packaged app is written to:

```text
build/PhotonStack.app
```

`tools/scripts/package-macos.sh` currently:

- builds the CLI and macOS app targets in Release mode, including the in-process image engine
- creates `build/PhotonStack.app`
- embeds the `photonstack` CLI in the app bundle
- writes bundle metadata and build identity files
- generates `AppIcon.icns` from the repository PNG source when Python and Pillow are available
- applies ad hoc signing when `codesign` is available

To package binaries already built with a specific SDK, use
`tools/scripts/package-macos.sh --prebuilt /absolute/path/PhotonStackMac /absolute/path/photonstack`.
The output path and bundle identifier remain `build/PhotonStack.app` and
`dev.photonstack.mac`.

Run `tools/scripts/install-macos.sh` to replace `/Applications/PhotonStack.app`
with that verified build. It preserves the installed path and application
identifier, saves the previous version as a ZIP under `artifacts/app-backups`, and
does not launch another app instance. Use this same installed app for subsequent
upgrades instead of creating versioned review applications. Stable identity
avoids treating each review build as a separate app; ad hoc signing and host
permission policy can still require renewed authorization after an update.

To create a local disk image with the packaged app and an Applications shortcut:

```bash
bash tools/scripts/package-dmg.sh "$HOME/Downloads/PhotonStack.dmg"
```

The output must not already exist. The script verifies the app signature and
disk-image integrity and removes its temporary staging folder. This uses the
app's existing ad hoc signature; it does not add Developer ID signing or Apple
notarization.

## Local App Development

Helper examples:

```bash
tools/scripts/run-macos-dev.sh run
tools/scripts/run-macos-dev.sh debug
tools/scripts/run-macos-dev.sh logs
tools/scripts/run-macos-dev.sh telemetry
tools/scripts/run-macos-dev.sh verify
```

These modes package the app first, then launch or inspect the packaged build.

## CLI Examples

```bash
build/debug/apps/PhotonStackCLI/photonstack --version
build/debug/apps/PhotonStackCLI/photonstack inspect path/to/image.png
build/debug/apps/PhotonStackCLI/photonstack preview --input path/to/image.png --output preview.png --width 1600
build/debug/apps/PhotonStackCLI/photonstack stack --output result.tiff --method average image-a.png image-b.png
build/debug/apps/PhotonStackCLI/photonstack calibrate --light light.nef --output calibrated.fits --dark master-dark.fits
PHOTONSTACK_PROGRESS=1 build/debug/apps/PhotonStackCLI/photonstack run workflow.psflow
```

## Notes

- `build/` and `.build/` are local build outputs and are intentionally ignored by Git.
- Apple imaging and Metal are available only in the macOS app and worker.
- For the current public repository, `README.md` stays intentionally short and this document is the main build reference.
