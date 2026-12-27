# Build and Packaging

PhotonStack currently targets macOS first.

For source-content provenance the engine uses CommonCrypto on Apple systems,
Windows CNG on Windows and OpenSSL Crypto on Linux. The Linux portable build
requires the OpenSSL development package (for example `libssl-dev` on Ubuntu).

## Requirements

Install the following on macOS:

- Xcode with the macOS SDK
- Homebrew
- CMake 3.20 or later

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
sudo apt-get install build-essential cmake ninja-build python3 libssl-dev libxml2-dev zlib1g-dev libpng-dev libjpeg-dev libtiff-dev liblcms2-dev libraw-dev
```

On Windows, use an MSYS2 UCRT64 shell and a filesystem with ACL support.
Keep the UCRT64 bin directory on PATH for both building and testing.

```bash
pacman -S --needed mingw-w64-ucrt-x86_64-{gcc,cmake,ninja,python,openssl,libxml2,zlib,libpng,libjpeg-turbo,libtiff,lcms2,libraw}
```

Run these commands from the repository root on either host.

```bash
cmake -S . -B build/worker -G Ninja -DCMAKE_BUILD_TYPE=Release -DPHOTONSTACK_ENABLE_IPO=OFF
cmake --build build/worker --parallel 4 --target photonstack photonstack_imaging_tests photonstack_raster_tests
PYTHONUTF8=1 ctest --test-dir build/worker --output-on-failure --no-tests=error -L cpu-worker
build/worker/apps/PhotonStackCLI/photonstack capabilities --json
```

The five worker checks cover the FITS and display buffers, raster codecs,
profile and alpha handling, a generated Bayer DNG, capability reporting and
a six-frame analysis-cache replay with Unicode paths. Python 3 runs the
three CLI checks. Windows builds include a UTF-8 process manifest. The Windows
worker reports no stdin controls and does not launch external solvers or
plugins. See [image backend limits](architecture.md#image-backends).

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
LibRaw offers LGPL 2.1 or CDDL 1.0 terms. A future binary package must
document the selected license and meet its distribution obligations.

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
- The repository is macOS-first; some workflows depend on Apple imaging support.
- For the current public repository, `README.md` stays intentionally short and this document is the main build reference.
