# Scientific image review and export

## Data ownership

The stacker operates on registered linear samples. Background normalization
adds a common per-frame offset per channel. The ensemble pedestal is weighted
by exposure weights and excludes entirely uncovered inputs. Partial-only
panels use their highest coverage samples. The direct, tiled and cached
paths call the same sky sampler. Mosaic matching solves relative panel
exposure before blending. Neither stage takes display white balance as input.

When development is disabled, keep the linear master, cropped FITS and
unadjusted TIFF. An explicitly developed TIFF or a saved display FITS
already has an appearance. Do not run a second stretch on that appearance.
Explicit development, spectral calibration and pre-existing editing recipes
retain their own processing paths.

## One review entry point

The macOS canvas, comparison of subframes, scientific mosaic previews and
unedited display exports call `makeDeepSkyReviewPreview`. The selected FITS
mode belongs to the workspace. Decode settings, mode and source revision
identify a cache entry. Retrying invalidates every mode for that source.

The CLI handles paths, decoding and TIFF precision. `ReviewRenderer` in the
engine takes a working image by value. Its modes have different contracts.

| Mode | Input and processing |
|---|---|
| Neutral | Scientific FITS, demosaic before common RGB conditioning, then the stages below |
| Structure | Ordinary linear RGB, separate stars from diffuse detail while retaining the input channel balance |
| Auto | Historical display-normalized decoding and auto stretch |
| Unstretched | Historical display transfer without auto stretch |
| Saved | Pass through display-tagged FITS |
| Spectral | Verified SPCC result. Estimate the sky and stretch with the existing channel balance |
| Spectral structure | Verified SPCC result. Use the structure transfer and retain calibration provenance |
| SPCC review | Reproduce the saved calibration review via `spcc-preview --full-resolution 1` |

The CLI retains the previous auto default for scripts. The app explicitly
selects neutral for ordinary FITS and spectral for recognized SPCC products. In a project with the original linear
files present, exporting a generated stack or mosaic to FITS uses scientific
samples. Display exports regenerate the full-resolution transfer at 16 bits
before format conversion. A new 16-bit sRGB display TIFF can be published
directly by the renderer. A replacement, a colour conversion or the saved SPCC
review stretch uses the normal display conversion path. Export metadata records the
master, requested mode, applied transfer and review measurements.
Standalone inputs with explicit scientific conversion and
operations with edit replay retain their export settings.

### From a visible FITS to a repeatable edit

Hold the backslash key or the inspector comparison button to switch a
linear FITS between neutral and auto at the current zoom and position.
Release to restore the selected mode. A held reference never changes the
export. Display-tagged products keep their saved appearance. Edits with
their own before image keep that comparison.

For an SPCC result this control switches between spectral and SPCC review.
When starting in spectral structure it shows spectral at the same zoom.
Use the calibration sheet for the original versus calibrated comparison
at a common scale. Both spectral modes require a complete saved
result and a valid linear RGB master. The CLI verifies the recipe, source,
dependencies and products. The renderer skips stellar alignment and a second
white balance. The structure transfer can lift the brightness of spatially
supported colour without assigning a hue to emission. A missing sky estimate
fails either mode explicitly. A scientific FITS export reuses the verified
bytes through `spcc-export`. The export sidecar records the original SPCC
gains, reference, fit counts, response quality and file hashes. A portable
editing workflow carries the transfer choice alone. Each target needs its
own validated calibration. See [SPCC](spectral-calibration.md).

### Emphasizing structure

Choose `--fits-preview structure` for ordinary linear RGB or
`--fits-preview spectral-structure` for a verified SPCC master. The latter
checks independent files concurrently and retains each integrity check.
Both modes estimate local sky and diffuse structure on the display copy.
New structure previews use transfer 4. An aperture still measures stellar
colour in linear light. Its feathered weights no longer control luminance
denoising, estimation of diffuse structure or point brightness. In particular,
a dim pixel in a bright star's outer wing receives no faint-star boost.
The diffuse lift tapers towards the sky and the second denoising scale
returns to the lower strength used in transfer 2. The transfer still
limits colour excursions into the display gamut. Very bright stars can
lose some saturation near white.

Saved display copies replay the transfer recorded at creation. Version 2
retains the compact-source shoulder, and version 3 also applies a faint-star
compensation and stronger second-scale filtering. Compare them with
`--render-version 2`, `--render-version 3` or `--render-version 4` on a
linear FITS in either structure mode. The chosen version appears in
`renderVersion`. Other modes keep their previous transfers. A saved display
FITS bypasses the linear transfer.

Very broad emission can contribute to the estimated sky. Check the same
region in Auto stretch or SPCC review before deciding whether faint outer
structure is present. Both the display copy and the calibration review are
visual checks. Use the linear master with a documented sky estimate for
flux measurements.

The star count in `stellarCorrections` describes that transfer. It does
not count photometric references. Check weak stars against the original
stretch, especially on bright nebulosity. Use the linear master for
photometry.

On a developed TIFF, the **Diffuse detail only · Protect stars** submenu
applies one star-protected adjustment. For example, choose **Milky Way
dust** on a wide-field TIFF after trail repair to keep the repaired star
shapes. This step carries no new calibration.

In Basic, **Edit from current preview** starts a full-size, 16-bit display
branch. The action becomes available once the native canvas displays the
selected source revision, decoder and mode. Subsequent adjustments work
from this branch. The operation records the master, version, requested and
applied modes, render version and CFA settings, independent of the screen
proxy. Undo returns to the FITS. Replacing the source requires review even
if a replacement has the same byte count and modification date.

When the FITS has partial coverage, **Trim incomplete coverage** optionally
selects the largest fully supported rectangle on the new copy. Invoke
`review-preview --trim-coverage full` for the same result. Measure the sky
and stars on the full frame first. Treat alpha within 1e-6 of unity as
opaque and reject crops smaller than 16 pixels on either side. An interior
hole can remove a large part of the field, so the control defaults to off.
The full FITS and its coordinates remain available.

Reusable workflows transfer the chosen mode, CFA settings and trim policy.
They render the new target's own cropped stack and calculate its coverage.
Source identities, cache addresses and crop coordinates stay with the
original project. A fresh neutral v2 copy uses a protected diffuse tone
adjustment for the astro finishing presets. Other display sources retain
the existing four-step presets. History stores actual parameters.

## Neutral processing order, render version 2

1. Use covered bounds and a single channel-independent affine scale.
   Exclude transparent padding from the coordinate system and range.
2. Fit a background using robust tile medians and a shared outlier mask.
   Poor spatial support falls back to a constant. The sky is an additive
   measurement, independent of the multiplicative response.
3. Measure compact stars in the original conditioned field. Estimate channel
   shifts separately from color. Reference count and spatial coverage control
   the correction continuously. Inconsistent regional log flux ratios reduce
   both color gains toward unity. A channel plateau is evidence of clipping.
   A bright but isolated peak is still usable.
4. Align supported apertures. Estimate the local background slope with
   opposite chords through each stellar annulus. Suppress fringes in
   proportion to the stellar contribution. Subtract the fitted sky, apply
   common stellar gains, then restore the sky pedestal. Partition by
   destination rows to keep aperture ownership deterministic.
5. Estimate the luminance transfer before smoothing. Measure noise from
   alternating short baselines in luminance and two signed colour
   differences. Filter rows and columns with bounded line buffers. Gate
   by signal differences, stellar support and valid coverage. Use a second
   chroma scale for steep transfers.
6. Use nonstellar cell medians and two normalized blur scales to adjust
   midtone structure. Apply a continuous shadow and highlight transfer to
   luminance. Taper both chroma axes together as they approach the gamut.

Relative stellar balance cannot establish absolute color. Broad emission
covering most of a frame can bias the sky estimate. Compare against Auto
or Unstretched when evaluating diffuse gradients. For scientific analysis,
measure the linear FITS.

## Interactive auto stretch

The inspector computes luminance statistics at the original resolution.
It applies the changing transfer to a smaller preview grid. A binary mask
uses exact unweighted ranks. With fractional coverage, the engine partitions
by rank, sorts disjoint ranges in the worker pool and uses a single array
for the weighted median and highlight percentile. To obtain the median
absolute deviation it walks outward from the center, taking the nearer
of the two next samples. This preserves the coverage weights and the
midpoint convention while avoiding a second full sample buffer.

Measure the first render separately from subsequent parameter changes.
Set `PHOTONSTACK_TONE_FITS` to a pipe-separated list of paths and run
`tools/scripts/test-swift.sh --filter liveTonePreviewRealFrameTiming` to
exercise both modes. Record the build configuration with the results.
The test times engine calls and image creation. End-to-end interaction
latency also includes event delivery, scheduling and presentation.

## Changes upstream of display

- Automatic linear mosaics share the registration interpolator. Locally
  supported detail uses bounded bicubic reconstruction. Missing support
  falls back to bilinear. Coverage, exposure and seam weights are separate.
- Pure camera RAW light sequences without calibration files disable
  decoder sharpening during linear stacking. Calibrated sequences retain
  the previous response so existing masters remain consistent. The
  resolved decoder flags participate in the analysis cache fingerprint.
- Wide-field alignment refines matches using independent patch residuals.
  The optional star restoration in development redistributes stellar
  excess along the trail. Only use the linear master for measurements.
- A standalone `deep-sky --from-master` report retains the original recipe.
  Its input and selection counts describe frames evaluated in that invocation.
  The app can attach the verified frame assessment from the original stack.

## Regression checks

Run the CTest targets for registered cache, stack weights, review preview,
generalized stretch and mosaic seams. The CLI tests include changes in
numeric units, padding, sparse or spatially inconsistent reference stars,
colored filaments and a bright extended nucleus. Run the Swift integration
tests through the isolated test script with PHOTONSTACK_TEST_CLI set.
The unadjusted stack test compares rendered pixels through Finder and
export, verifies scientific FITS data and checks explicit development.

For real RGB masters, compare a saved baseline CLI with the new build.
Supply the same four linear masters in both runs.

```sh
python3 tools/scripts/qa/review_color_regression.py --before "$OLD_CLI" --after "$NEW_CLI" --repeats 5 \
  "$M31" "$HELIX" "$VEIL" "$MILKY_WAY" > review-report.json
```

Inspect all fields together. Smaller background channel differences alone
cannot demonstrate better color. Check stellar flux distributions, centroid
separation, core clipping, visible diffuse structure and unchanged source
digests. With repeated runs, the script warms both binaries, alternates
order, checks pixel hashes and reports median CLI wall time including
decode and TIFF writing. This measures the review command alone.

The isolated macOS harness accepts a real, read-only FITS or TIFF. Supply
a new output directory for each capture. The script stages a separate QA
app with its own data directory.

```sh
app=$(PHOTONSTACK_QA_CONFIGURATION=release tools/scripts/run-macos-quality-qa.sh --stage-only)
open -n -W "$app" --args --qa-scene master --qa-master "$MASTER" \
  --qa-output "$OUT" --qa-language zh --qa-appearance dark --qa-compact-toolbar
```

Verify `display.tiff`, its sidecar and the JSON geometry report. AppKit
cache snapshots omit Metal drawables. For a composited canvas capture,
add `--qa-window-capture`. A window driver can use the PID and window
number from `*.window.json` and signal completion via the matching
`*.ready` file before export.
