# PhotonStack

PhotonStack is a native macOS workspace for astrophotography. Inspect
exposures, stack the best frames, build mosaics and finish images in the app.
The command-line tools use the same C++20 engine.

[![The Andromeda Galaxy in PhotonStack’s macOS workspace](docs/page/assets/sky/m31/workspace.webp)](https://astro.ruida.li/?workflow=m31&step=workspace#process)

**M31 · Andromeda Galaxy** — 654 of 711 exposures.
[Compare the dust lanes](https://astro.ruida.li/?workflow=m31&step=finish#process) ·
[View the full image](docs/page/assets/sky/m31/full.jpg)

## What it does

- Imports RAW, ProRAW, FITS, TIFF, JPEG, PNG, and HEIF without modifying the
  source files.
- Measures star shape, noise, registration quality, and local anomalies before
  stacking.
- Explains every automatic frame exclusion with the filename, metric, group
  median, and threshold. You can override a decision or restore automatic selection.
- Supports calibration, registration, normalization, Winsorized and other
  stacking modes, drizzle, star detection, masks, and star reduction.
- Builds sky mosaics from overlapping pointings. Import one folder per panel or
  start with stacked masters, inspect the alignment stars, and blend the panels.
- Provides deep-sky development, histogram and curves, background and color
  correction, contrast, denoise, sharpen, deconvolution, and artifact controls.
- Keeps processing history and exports the final image separately from the
  editable project.
- Exposes the core processing pipeline through the macOS app and CLI for
  repeatable workflows.

[中文指南 · 检查成片、选择导出版本与恢复项目](docs/workspace-review.zh-CN.md)

## Workflow examples

These four images use 1,294 of 1,460 exposures. View the workspace in
[English](https://astro.ruida.li/?lang=en&step=workspace#process) or
[中文](https://astro.ruida.li/?lang=zh&step=workspace#process).

Each comparison pairs one exposure that went into the stack with the
finished image. **View uncropped frame** opens the full field of that
exposure. The slider shows the same area on both sides after alignment
and cropping. Drag it to move the matching 2× close-ups.

For M31, the Helix and the Eastern Veil, the single FITS frame is
demosaiced and mapped from the fixed 0–65,535 range to sRGB without
stretching or color correction. Faint nebulosity can be hard to see.
The Milky Way example uses the camera's JPEG preview embedded in the NEF.
The right side includes both stacking and final adjustments.

| Field | Frames stacked / captured | 16-bit sRGB TIFF | Compare |
| --- | ---: | ---: | --- |
| [Andromeda Galaxy](#andromeda-galaxy-m31) | 654 / 711 | 1923 × 2404 | [Dust lanes](https://astro.ruida.li/?workflow=m31&step=finish#process) |
| [Helix Nebula](#helix-nebula-ngc-7293) | 329 / 359 | 900 × 900 | [Ring detail](https://astro.ruida.li/?workflow=helix&step=finish#process) |
| [Veil Nebula mosaic](#veil-nebula-mosaic) | 133 / 144 and 101 / 112 | 3703 × 3655 | [Filaments](https://astro.ruida.li/?workflow=mosaic&step=finish#process) |
| [Milky Way over Shexian](#milky-way-over-shexian) | 77 / 134 | 4783 × 3604 | [Star field](https://astro.ruida.li/?workflow=milkyway&step=finish#process) |

<a id="real-m31-workflow-200-source-frames"></a>

### Andromeda Galaxy (M31)

The opening screenshot shows M31 at 100% with the **Curves** panel open.
To follow the same workflow, import the FITS light frames in **Stack & finish**
and run the analysis.
Review the measurements for excluded frames before registering and stacking
the selection. All four examples used Winsorized stacking.

For M31, the Helix and the Veil, run **Calibrate star colors (SPCC)** on
the plate-solved linear master with the appropriate response profile and
star catalog. Create a new display copy with **SPCC · Emphasize structure**.
Compare a single 60-second exposure with the 654-frame stack. Follow the
dust lanes out from the bright core and check the outlines of the
foreground stars as you switch views.

### Helix Nebula (NGC 7293)

[![A square crop of the Helix Nebula open in PhotonStack](docs/page/assets/sky/helix/workspace.webp)](https://astro.ruida.li/?workflow=helix&step=workspace#process)

The **Basic** panel is open with the 900 × 900 crop fitted to the window.
Switch to **1:1** to compare the fine texture inside the ring with the
grain in the darker sky. Check the bright stars outside the ring for loss
of color near white.

[Compare the ring](https://astro.ruida.li/?workflow=helix&step=finish#process) ·
[View the full image](docs/page/assets/sky/helix/full.jpg)

<a id="two-panel-sky-mosaic"></a>

### Veil Nebula mosaic

[![The two-panel Veil Nebula mosaic open in PhotonStack](docs/page/assets/sky/mosaic/workspace.webp)](https://astro.ruida.li/?workflow=mosaic&step=workspace#process)

In **Sky mosaic**, import one light-frame folder per pointing or start
with the two stacked masters. Inspect the alignment stars in the overlap,
then blend the panels with exposure matching and feathering. Calibrate
the stitched master and follow the red and teal filaments across the field.
The comparison stays within the Eastern Veil, outside the overlap. It
shows one 60-second frame against the 133-frame stack. The Western Veil
adds 101 frames to the full mosaic.

[Compare the filaments](https://astro.ruida.li/?workflow=mosaic&step=finish#process) ·
[View the full mosaic](docs/page/assets/sky/mosaic/full.jpg)

### Milky Way over Shexian

[![The wide-field Milky Way over Shexian open in PhotonStack](docs/page/assets/sky/milkyway/workspace.webp)](https://astro.ruida.li/?workflow=milkyway&step=workspace#process)

Choose **Wide-field Milky Way** and enable **Develop after stacking**.
Compare one 25-second exposure with the result of stacking 77 frames.
Look at the separation between faint stars and the surrounding sky.
To bring out the dark lanes, try
**Milky Way dust · Local contrast** on the TIFF.

[Compare the star field](https://astro.ruida.li/?workflow=milkyway&step=finish#process) ·
[View the full image](docs/page/assets/sky/milkyway/full.jpg)

The linked JPEGs show the full compositions at web resolution. The
[display and color guide](docs/review-color-pipeline.md) explains how
PhotonStack keeps display adjustments separate from linear image data.

## Architecture

- **Engine** — C++20 registration, calibration, integration and development. A shared tile runtime budgets memory and overlaps strip reads with Metal reductions.
- **Processing** — Swift schedules bounded previews in process and sends large jobs to an isolated CLI worker. The same engine is available to scripts.
- **Dependencies** — PhotonGraph tracks inputs and changes across deep-sky recipes, mosaic panels and edit branches.
- **Projects** — PhotonStorage stores versioned SQLite revisions in `.photonstack` packages alongside generated products. Original exposures remain linked. Legacy project directories remain readable.
- **Workspace** — A scene coordinator owns library, canvas, history and job state. Metal draws the visible part of large previews, with an AppKit fallback.

See the [architecture, migration and verification notes](docs/architecture-v2.md) for module boundaries, recovery behavior and measured results.

## Documentation

Follow the [macOS build instructions](docs/build.md) or browse the
[documentation index](docs/README.md) for command references and design notes.

## License

PhotonStack is licensed under the Apache License 2.0. See [`LICENSE`](LICENSE)
for details.
