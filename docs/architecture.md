# Architecture

PhotonStack shares a C++20 processing engine and a versioned command-line
worker across macOS and Windows. The native macOS workspace and portable
desktop share the v1 project format through separate host adapters.

## Repository layout

```text
apps/
  PhotonStackCLI/       C++ command dispatch, protocol and host processes
  PhotonStackDesktop/   Portable deep-sky workspace and Python worker client
  PhotonStackMac/       SwiftUI macOS application entry point
core/                   C++20 recipe dependency policy with a C interface
engine/
  include/photonstack/  Public C++ engine headers
  src/                  C++20 processing and C ABI adapter
  src/Preview/          Display sampling and immutable preview grids
  src/Platform/         Native paths, source handles, digests, raster and GPU adapters
packages/
  PhotonStackAppCore/   Project, settings, and workspace models
  PhotonStackProcessing/ Swift-to-engine processing services
  PhotonStackUI/        SwiftUI views and native macOS integrations
tests/                  C++ engine and CLI tests
tools/scripts/          Build, test, formatting, and packaging helpers
```

## Runtime structure

```text
SwiftUI workspace + AppCore                Portable deep-sky workspace
        |                                             |
Processing services                            Python worker client
        |              \                              |
        |               +------- C++ CLI worker ------+
        |                        |           |
        +---- C ABI adapter -----+           |
                    |                        |
                    +----- C++20 engine -----+
                                |
                     Workflow + platform adapters
```

The macOS app keeps project state, UI behavior, and file-panel integration in
Swift packages. Image-processing operations are implemented by the shared C++
engine and exposed to the app through the repository's bridge and CLI-facing
services. The CLI links the same engine directly.

The portable desktop reads capabilities and the complete recipe schema from
the selected worker. The client transports quoted strings, absolute paths,
JSON progress and checkpoint requests. Validation, frame decisions, cache
identity and all pixel calculations stay in the worker. A recipe transports
processing instructions. Use a project to transfer history and products.
See [build and packaging](build.md#portable-deep-sky-desktop).

In the portable client, `PhotonStack.pyw` and `project_panel.py` own the
workspace. `editor.py`, `registration.py`, `mosaic_window.py` and `layers.py` share the Tk
task lifecycle in `tool_window.py`. Their corresponding `*_jobs.py` modules
run without Tk and verify requests and results through `worker.py`.
The client holds at most eight display PNGs of up to 2 MiB each, keyed by
path, file generation and preview bounds. Processing always reads the source.
On Windows, in-memory version checks include the file digest because the
stat creation time can survive an in-place rewrite with a restored timestamp.
Browsing images larger than 4 MiB on Windows skips the PNG cache to avoid a
full file read. Edits and registration still check the source version.
Single-image steps create immutable artifacts with string parameters.
Exporting a copy keeps the current working source. The undo history switches
between files while the tool is open. A saved project retains those products
without inserting unsupported replay instructions into a native edit graph.
`edit_replay.py` follows the selected branch and checks source digests.
Stored paths locate dependencies only. `native_edits.py` translates explicit
Swift parameters for full-resolution image transforms, including the old
color-transfer defaults. A stack can serve as an anchor only through a
verified archive. The client refuses ambiguous producers, unsupported
domains and missing session parameters. Each step runs through the same
worker adapter as an interactive edit. Intermediate files remain private
and the last file is published exclusively after verifying the original.
Modified sequences are saved as new artifacts with a versioned step list.
Stage order, disabled steps and the original native branch survive a save.
`project.py` maps the workspace to a project, keeping
unrecognized fields, edit graphs and native layers. `relink.py` rebinds
originals by identity. `journal.py` owns revision transactions and
`project_files.py` verifies immutable products. The legacy JSON adapter only
copies recognized, explicitly referenced products inside the old directory.
No desktop client implements its own pixel processing.

The portable project adapter resolves native mosaic membership before it
projects frame weights, reference and selection into the light table.
Saving maps these positions back to their source identities. A portable
stitch records the exact input order and SHA-256 values in its own artifact.
Relinking updates a recorded source only when its identity agrees. A stored
folder selection and the current contents of a folder can be different.
The adapter never discovers additional panels while opening a project.

During automatic RAW registration, a catalog match can feed the CPU warp
directly from overlapping decoder strips. `runtime::extraRawBandWorkerFits`
only admits a third reader when two full retries, one strip reader, the
reference, matching scratch and all sampling grids fit. The admission limit
also respects storage and worker caps. `DenseRegistrationSlots` limits any
concurrent fallbacks to two after the strip buffers are released. The decoder
rectangle remains 512 rows. Changing it can alter the rendered samples.

CMake builds the C ABI as `photonstack_bridge` over `photonstack_engine`.
The engine depends on `photonstack_workflow` and cannot include the bridge.
SwiftPM compiles the same implementation directory in its Clang target.
`tools/scripts/check-engine-boundaries.py` compares the expanded source lists
and checks dependency direction. CLI commands share argument and output
helpers. Detection, mask geometry and repair have separate implementations.

### Preview accuracy

[Cross-platform decisions and verification, in Chinese](architecture/README.zh-CN.md)

Curve previews retain one immutable working grid, keyed by file version,
dimensions, decode options and scientific-source requirements. A changed
source invalidates reuse. A late decode cannot repopulate a cleared cache.
One-off file exports leave the preview cache alone. Curve and tone previews
skip cache admission for the current and two preceding change-time seconds.
A file rewritten within a coarse timestamp tick can keep its inode and size.

For small display previews of eligible single-plane 16-bit FITS, the decoder
scans the entire plane for its exact normalization range. It reconstructs only
the source pixels needed by the bilinear resizer. The original channel order,
Bayer offsets and interpolation arithmetic apply. For display-normalized
non-CFA planar FITS, the decoder streams the full physical range per color
group, retains just the required neighbors and reuses straight-alpha sampling.
Column and row centers have one explicit fused rounding across compilers.
Scientific reads, non-finite masks, special color domains and unsupported
layouts retain the full path. The portable preview tests compare Float32
storage, decoded metadata, rendered RGBA and a fixed half-code alpha case.

## Workflow and project compatibility

SwiftPM and CMake compile the same `core/PhotonWorkflow.cpp`. The Mac app and
CLI use its stage membership and ordered input edges. Run
`photonstack deep-sky schema --dependencies` for the stage of each field and
the ordered graph. Plain `schema` keeps its original response. A new field
defaults to invalidating the entire workflow. Assign a narrower scope only
after checking the first operation that reads the field. Stage order and input
order contribute to persisted fingerprints. The Swift display policy ignores
legacy defaults while the receipt policy also accounts for stack line order.

`ProjectReplayPlanner` in AppCore resolves preview, export and reusable workflow
lineage against one snapshot. An explicit operation ID has priority. The
legacy path fallback requires a unique enabled producer. Only preview can
fall back to the saved workspace preview. A FITS display copy starts at its
recorded master. Capturing the copy as a workflow can restore its original
stack recipe. Layer dependency traversal visits each layer, artifact and edit
ID once and shares a compiled edit graph within that traversal. Discard these
lookups after each decision so relinks and symlink changes are observed.

AppCore owns `EditOperationDefinition`, `EditParameters`, `ProcessingLimits`
and the branch mutations on `EditGraph`. An operation definition supplies
editable fields, structural validation and the ordered key material used
by replay. Keep missing-value defaults at the original call site and preserve
unknown keys when changing an existing operation. Reordering builds one
producer and consumer index per action. Only an unambiguous linear branch
can be rewired. A FITS display copy still breaks an upstream dependency.

Both legacy JSON and journal revisions retain their existing schema. Preserve
asset and artifact UUIDs, source paths, archived product hashes and transfer
versions. Opening a document does not migrate it. For loose offline originals,
select the replacement of their common parent directory. Recovery tries the
relative subpath, then the historical flat filename. Each candidate must pass
the existing digest, file generation and symlink checks. Unverified originals
stay offline. Backup manifests retain their UUID layout and separate mosaic
and calibration checks. Recovery still requires confirmation in the app.

`ProjectResourcePath` interprets a stored absolute path or file URL before
the host tries to open it. A drive or a UNC server and share form a volume.
Directory and filename case is preserved. Backslashes inside a POSIX
filename are literal. Archive restoration uses only the validated leaf under
the product UUID and rejects duplicate normalized product keys. External
Windows paths on macOS stay offline until relinked. Neither the drive letter
nor a UNC host grants access to a local file with the same suffix.

The portable journal compares the latest revision number, owner and digest
inside the write transaction. Saving from a historical version appends a
new version. A competing writer causes a conflict. Product folders are
written before the transaction and may be left unreferenced by an interrupted
save. Original exposures remain external. Decisions in a project use absolute
asset identities. Only the worker recipe uses a positional vector. The
bidirectional test in `DesktopProjectExchangeTests.swift` removes the original
output folders before opening the package and verifies a neutral linear
reconstruction against the archived master.

`ReviewRenderRequest` builds the preview command from typed transfer and decode
settings. The cache uses those same decode flags. A v5 cache key selects a
candidate only. Keep the build, image and receipt checks before reuse.
`StagedOutputValidator` checks files and scientific bundles before the CLI
service publishes them. The macOS adapter provides ImageIO decoding.
The standalone portable target includes workflow policy. Project persistence,
document UI and platform image decoding still require their own host adapters.

## Platform boundaries

| Concern | Shared behavior | Host implementation |
| --- | --- | --- |
| Image input and output | `ImageCodec` selects FITS, validates options, handles display conversion and measures output range | `Platform/RasterBackend.cpp` and `RasterMetadata.cpp` own ImageIO, Core Graphics, Apple RAW dispatch and profile selection |
| Compute | Algorithms own scientific eligibility and CPU fallback. `Runtime/ComputePolicy.hpp` owns size thresholds and device limits | `Platform/Accelerator.hpp` binds a typed `Compute/KernelSet.hpp` at compile time |
| Files | Native filesystem paths for I/O, UTF-8 at metadata boundaries, exclusive creation for scientific copies | `Platform/Paths` creates private cache directories and new files. Windows uses wide paths, POSIX uses owner-only directories |
| Provenance | `DigestingFileReader` hashes each byte once, checks the original handle and checks the named file after reading | `Platform/SourceFile.hpp` handles positional reads and identity. `Platform/SHA256.hpp` selects the OS digest provider |
| Documents | Project v1, SHA-256 of revision bytes, stable asset IDs, immutable products | Swift AppCore and PhotonStorage on macOS, project and journal adapters on the portable desktop |

Preserve the generation strings used by existing projects. Archived products
use five fields. The v2 source stamp also includes modification seconds and
nanoseconds. Revision digests remain 32-byte SQLite blobs. File and graph
digests remain lowercase hexadecimal strings. Resolve the database parent
before opening the leaf with no-follow semantics. A file stamp can invalidate
an optimization but cannot establish authenticity of an archived product.

### Compute dispatch

Each kernel binding is optional. The compiler can remove missing operations
on CPU-only builds. A provider can support a subset of warp, CFA, calibration,
measurement, curves and reduction. Return a declined dispatch before publishing
an invalid result so the caller can run the original CPU implementation.
Keep registration, reduction and measurement thresholds consistent with
preflight. Preserve the existing operation order and precision of each path.

Metal borrows aligned buffers through synchronous completion on devices with
unified memory. Only page-padded storage can extend a partial last page.
Unaligned inputs and devices without sharing use staging buffers. The
`accelerator` object in `performance.json` counts logical bytes submitted by
successful commands, buffer allocations and reuse, and declined dispatches.
Repeated submissions count repeatedly. These totals are independent of
resident memory and file I/O.

## Image backends

The host selects one raster implementation at build time. macOS retains
ImageIO, Core Graphics and Core Image RAW. The lightweight portable target
keeps the unsupported raster stubs. The full Linux and Windows targets define
`PHOTONSTACK_SYSTEM_RASTER`. All three use the existing FITS codec and
processing kernels. The Swift project host still depends on CryptoKit and
a Swift SQLite module. Project schemas, asset identifiers and graph keys
are independent of the raster library.

- `SystemRaster.cpp` handles profiles, orientation and proxy sizing. Little
  CMS converts embedded RGB or grayscale profiles into display sRGB.
  Untagged images default to sRGB. A PNG with gamma 1 and no profile is
  treated as linear. Generated profiles use a fixed creation timestamp so
  repeat TIFF encodes have the same file digest.
- `RasterIO.cpp` uses libpng, libjpeg-turbo and LibTIFF. The engine stores
  straight Float32 RGBA. PNG carries straight alpha, TIFF output carries
  associated alpha and JPEG flattens over black in linear light. TIFF input
  supports contiguous strips of unsigned 8/16-bit gray or RGB with optional
  alpha. Tiled, planar and floating-point TIFF layouts are outside this
  implementation. HEIF remains Apple-only.
- `RawBackend.cpp` uses the LibRaw C API. Camera white balance, sensor
  correction and interpolation produce 16-bit linear RGB. The shared RAW
  adjustments then apply black level, balance, exposure and output transfer.
  Fast, balanced and high use LibRaw quality levels 0, 1 and 3. Decoder
  support, camera rendering and metadata coverage can differ from Core Image.
- `PixelSource` converts arbitrary byte ranges with the same quantizer as
  whole-image output. At 64 MiB of encoded pixels, macOS TIFF output uses
  a direct provider. ImageIO controls the size and order of its reads.
  A one-pass row producer retains the memory or private file path because
  ImageIO can revisit earlier rows. ImageIO can allocate internal buffers
  and a digest-only request still retains the encoded file.
- System TIFF output converts one scanline at a time. Ordinary writes go
  directly to libtiff. Digest and row-producer requests need seekable storage
  for the final directory offsets. They use memory below 64 MiB and a private
  file at or above that size. A rejected sequence leaves the destination
  untouched. The system raster limit remains 2^28 pixels. Decoding,
  proxy scaling and PNG/JPEG output can still require full image buffers.

Compare scientific samples separately from container hashes and ICC-managed
readback when validating across hosts. Within one backend, verify both the
final file digest and the row-producer digest. See the
[CPU worker checks](build.md#linux-and-windows-cpu-worker).

## Workspace responsibilities

`PhotonStackRootView` composes the main split view and routes import, document,
workflow and navigation actions. Independent `Workspace*` views own the sidebar,
image preview, inspectors, products/layers, batch queue and console. Window-close
and application-state adapters live in `WorkspaceLifecycle.swift`; they preserve
the processing interruption and unsaved-document guards.

`PhotonStackWorkspaceModel` still owns workspace state and asynchronous task
generations. Selection changes, cancellation, undo and artifact publication must
stay coordinated here until narrower state owners can preserve those contracts.
Pure wire-report validation is extracted into `WorkspaceReportDecoder`, with
forwarding methods maintaining the existing model API. It has no dependency on
workspace selection, task ownership or view rendering.

`ProjectReplayPlanner` resolves source-based export names and `ExportOptions`
selects effective depth and values. AppCore applies manual deep-sky selections.
The workspace still handles file panels, overwrite protection and cancellation.
`ImageWorkerRequest` in Processing serializes crop, temporal cloud correction,
XISF exchange, channel operations, PSF operations and saved-recipe requests.
The console keeps its explicit argument entry point. New typed commands
must preserve the worker's argument order, optional fields and existing
staging and result checks.

`DeepSkySettingsView` reads labels, defaults, limits and applicability from the
engine schema. Its concise presentation hides advanced defaults, never modified
values; search covers every setting. It does not supply another set of numerical
defaults. `DeepSkyReview.evidenceCodes` is the shared source for attention counts,
frame filters and result-review cues. Missing measurements are not passing checks.

## Long-running processing boundaries

`ProcessOutputAccumulator` handles subprocess streams independently of the image
engine. It retains at most 32 MiB of complete structured stdout and 256 KiB of the
stderr tail. Progress records stream separately. A report overflow stops the
command with an explicit error; a truncated report must never become a successful
result. Diagnostic truncation is marked. Notifications are emitted outside the
accumulator lock, so observers can inspect or cancel their job without deadlock.
Output files are only published after the existing validation/atomic staging path
succeeds. User cancellation remains distinct from output overflow.

The engine's streaming average paths share `StreamingStackAccumulator`: Float64
signal and coverage accumulation, Float32 final image. This avoids Float32-sum
overflow and preserves small signed residuals between large finite values. Memory
is independent of frame count, but the accumulator costs twice as much as the old
Float32 one (about 127 MiB extra for 2160×3840 RGBA). This is a numerical precision
guarantee for tested cases, not photometric calibration or an image-quality score.

## Resource lifetime, result reuse and storage

`DeepSkyRunPlan` maps a desktop request to the products it needs. Assessment
and full stacking get a new output directory and can offer an analysis
checkpoint. A fresh run skips checkpoint discovery. An explicit refinish
requires an unchanged stack recipe, the master and any required noise bundle.
The service validates those inputs again during execution. A display replay
can use a verified result under its preview or recorded-export policy. A
scientific replay rebuilds the recorded recipe to obtain the cropped FITS.
`DeepSkyWorkerCommand` owns the worker arguments for these paths and preflight.

`DeepSkyExecutionPlan` in the engine is shared by preflight and processing.
It resolves the requested backend against the compiled worker and checks the
device only for a potential Metal path. Automatic registration retains the
validated 64–240 frame FITS family. Automatic combination has an independent
16-frame threshold and needs at least 16,384 reference pixels. Preflight
uses header dimensions. Execution uses the measured reference. Combination
alone does not disqualify an analysis checkpoint. A Metal registration plan
stays ineligible even if one kernel falls back to CPU. Kernel telemetry in
`performance.json` records the devices actually used. Plans remain transient
and do not participate in the saved recipe or project schema.

### Analysis checkpoint identity

The desktop offers a candidate from the registration graph. The worker verifies
the checksum and computes its own key from the ordered canonical paths, byte
counts, content digests, calibration roles, effective decoder options, execution
backend and measurement parameters. `ps_workflow_field_in_checkpoint` shares
the recipe policy with the desktop. Unknown fields default to a miss. Sampling
geometry and star measurement affect the key. Assessment thresholds, manual
decisions and later processing are evaluated again on every run.

On a cold, cache-eligible FITS run the first decode supplies the file digest
through `DigestingFileReader`. Header padding, skipped regions and trailing
bytes are covered. Repeated reads of a byte range never feed the digest twice.
An existing checkpoint requires full validation before reuse. Independent
noise, sensor-pattern and CFA drizzle workflows still establish distinct input
identities before measurement. The `io.fusedHashBytes` counter is a subset of
`io.hashedBytes` and records how much validation shared the decode pass.

The CMake worker derives versioned SHA-256 digests in
[`engine/AnalysisIdentity.cmake`](../engine/AnalysisIdentity.cmake).
The common code, build configuration and measurement implementation always
participate. FITS, system raster, RAW, calibration and registration code enter
the key when those paths are used. RAW includes the raster fallback. Master
construction depends on the stacker. Mixed read/write codecs remain conservative.
Unclassified source files and headers participate in the common digest. When
moving code between stages, review the unit lists and extend
[`test_analysis_identity.py`](../tests/cli/test_analysis_identity.py).

The Mac worker checks the selected Apple compiler and SDK at configure time.
Its build timestamp and Git label remain available for provenance. A SwiftPM
host without the generated header still uses the executable digest. The cache
holds measurements, transforms and temporal grids together, so a change in
any participating stage rebuilds that checkpoint as a unit. The v2 key uses
the existing v1 binary envelope. Earlier keys safely miss. No project migration
is required. Display previews, saved recipes and full-result receipts retain
their existing validation rules.

### Measurement and registration

Analysis and full runs measure eligible FITS frames concurrently within a CPU and
memory budget. Results are consumed in input order, including reference selection
and its tie break. Registration workers share a read-only reference image and
star catalog. Translation voting uses a bounded histogram and falls back to
the original vote ordering for tied peaks.

For scientific Malvar interpolation of uncalibrated 16-bit Bayer data, the
CPU reconstructs adjacent colour and green samples together. The fast path
requires unit scale and gains, a zero offset of 0 or 32768 and no BLANK
keyword. The stencil sums are exact in binary32. Borders, incomplete blocks
and other sample domains use the general interpolation path.

On repeat reads of uncalibrated Malvar-guarded FITS, the decoder checks
dimensions, CFA phase, gains, mask setting and a SHA-256 digest before
reapplying stellar corrections in order. The default digest covers the
scientific mosaic. For dense integer input with a verified reader and at
most 1 MiB of non-pixel data, the decoder can use the entire file instead.
The header and integer samples then determine the mosaic exactly. Each
repeat read must revalidate the same representation. The 64 MiB allowance
covers registration and, for streaming stacks, the final read of selected
frames. Records stay local to one run. Missing or incomplete records trigger
normal stellar detection. The report counts verified replays in `io.guardHits`.

Workers interpolate the
temporal sampling grid and the adjacent pixels used to measure noise with the
selected transform and interpolation method. With alignment disabled, the first decode supplies
both the native measurements and the temporal grid. The grids are released
after assessment. Completed reports retain the scalar measurements and decisions.
Sigma/MAD clipping reuses each worker's retained-sample scratch.

On cold RAW runs an admitted measurement worker hashes its source before
decoding. Cache candidates still complete validation before reuse. CPU
measurement of uncalibrated, all-RAW sequences can admit a second decoder
when both native workspaces fit. The decoder settings, admission limits
for registration and ordered publication of results stay independent.

### Memory planning and preflight

`Runtime/ResourcePlan.hpp` contains the host-independent calculations. The
platform adapter samples available memory. The engine uses that estimate for
optional caches and concurrent work. A launcher may lower the estimate for its
child process. The full-resolution output and one active worker can exceed this
allowance. Required allocations such as CFA drizzle retain their own safety
checks.

The analysis pass accounts for calibration masters and guarded demosaic replay
before dividing the remainder between retained frames and transient scratch.
At the transition to registration, all measurement workers have joined. If the
new allowance falls below the planned scratch, the coordinator reduces worker
admission and discards decoded inputs from the end of the queue as needed.
The input identity checks still apply when the worker reads an image again.
The streaming stack keeps calibration masters until its final input read.
Other paths release them before combine.

For separate measurement and registration passes, decoded lights can also
use the idle registered-frame allowance. The aggregate limit stays fixed.
Ordered measurement drops planes that can no longer fit before returning
results to the queue. The coordinator samples occupancy once before starting
the warps. When large images use the extra allowance, it limits simultaneous
warps while keeping the worker pool available for parallel pixel operations.
Streaming reducers borrow cached inputs during registration and consume them
on the final pass. The reference can transfer ownership after all solves join.

Large sequences of 16-bit guarded FITS can retain compact native lights.
Each candidate RGB value must round-trip to its original Float32 bits.
Other samples and non-unit coverage use verbatim RGBA exceptions. When
exceptions exceed 2.5% of pixels the frame falls back to normal retention
or a fresh read. A streaming reducer may read one upcoming FITS light
while warping the current one. It still accumulates in selection order.

After measurement, a run with at least 8 GiB available and no drop in
the original allowance can trade scratch for registered frames if the
estimated packed sequence fits. The new retention limit is at most 7/16
of that allowance and 6 GiB. Worker admission uses the reduced scratch
budget. When source windows are unavailable, a uniform full-plane FITS run
of at least 64 candidates can also retain a partial sequence. It may use
up to 3/8 of the allowance and 5 GiB only when the original registration
worker ceiling still fits in the remaining scratch. The ceiling stays fixed.
Actual reservations use encoded lengths, including exceptions.

Standalone median, Sigma, Winsorized Sigma and percentile stacks use the
same tile reader and lossless frame storage as the deep-sky reducer. They
reserve the reference and overlapping decoder workspaces before retaining
at most a quarter of the allowance and 3 GiB of frames. A zero allowance
keeps row streaming to the original disk cache. Callers that supply an
`inputConsumed` callback still get a fully closed file before each callback.
If a full set of expanded files would exceed free space, the optional cache
can check disk headroom incrementally as frames spill.

Sensor-pattern estimation keeps a prefix of its original Float32 residual
and confidence planes. The prefix fits within one third of the budget and
4 GiB after reserving extraction workers and the fold combination workspace.
Remaining planes use the existing sequential files. A tile visits the two
stores in original frame order. All residuals are released before model
evaluation and correction.

Robust stacking limits its tile data to `StackOptions.combineTileBytes` (64 MiB by
default). When a whole row across all frames exceeds this budget, tiles split rows
at pixel boundaries. A budget smaller than one all-frame pixel fails before any
input-consumed callback. Before allocating file windows, the robust combiner
reserves space for selected resident frames, the actual output and diagnostic
planes, tile buffers and packed block decoders. It can disable the second tile
and reduce concurrent decoders while preserving strip boundaries. Read-ahead
uses at most half the sampled allowance and fits within the remaining space.
The preflight estimate is advisory. Actual buffering depends on the selected
frames and live memory at combine time.

### Source and temporary volumes

`Platform/StorageProfile.hpp` resolves volume hints. `Storage/AccessPlan.hpp`
sets concurrency ceilings and the maximum encoded read window per disk file.
An observed network volume reduces concurrency for mixed input directories.
The temporary directory is classified independently when a file is needed.
The Mac worker forwards these optional environment settings.

| Setting | Applies to | Accepted values |
| --- | --- | --- |
| `PHOTONSTACK_SOURCE_STORAGE` | Measurement, registration and reads from original FITS during integration | `local`, `ssd`, `hdd`, `network` |
| `PHOTONSTACK_WORK_STORAGE` | Reads of registered temporary planes | `local`, `ssd`, `hdd`, `network` |

| Profile | Maximum concurrent frames | Maximum tile readers | Additional encoded window |
| --- | ---: | ---: | ---: |
| Local or SSD | 32 | 8 | 0 |
| HDD | 2 | 1 | 4 MiB |
| Network | 4 | 4 | 2 MiB |

Unset or unknown values use native network detection and otherwise retain
local defaults. Use the HDD hint for known rotating disks. A USB connection
alone gives no reliable indication of drive type. The reader reserves decoded
windows first and coalesces complete adjacent encoded blocks only when at
least two blocks fit. All additional encoded windows together use at most
256 MiB of the existing read-ahead allowance. Memory-backed frames bypass
file opens. `performance.json` records the chosen profiles, logical spill
bytes, read calls and packed resident bytes. Device write totals can differ
because filesystem caching and other processes affect the physical drive.
These decisions, offsets and buffers expire with the run. Project files,
recipe fields and archived science products do not store them.

[Windowed registration](architecture-v2.md#temporary-frame-storage) interleaves
source reads across many selected frames. With no hint, it is restricted to
the startup data volume on Apple Silicon. The `ssd` hint explicitly enables
eligibility on other fast volumes. Other hints retain the ordinary aligned
cache for the whole sequence. Source windows include CPU registration work
and use the combine worker budget. The table's tile reader limits apply to
the ordinary cache path. A slow temporary volume also limits mixed reads.

### Preflight estimates

`DeepSkyPreflight` shares the canonical C++ recipe and header inspector. Opening
the resource estimate requests an asynchronous read-only plan. The view drops
stale results after settings or destination changes. Capacity reflects the disk
space available at the time of the check. See the CLI resource-planning contract
for the scope of the buffer and storage estimates.

### Result receipts and storage

`DeepSkyResultReuse` records an exact canonical recipe, app/CLI identities, source
content hashes, report hash and developed-image hash. Source identity includes
both the logical path and its resolved destination, so retargeted symbolic links
invalidate reuse even when the old destination remains unchanged. Verified full
resolution results can feed export replay directly; absent, legacy or mismatched
receipts fall back to the original replay. Sources are rechecked around processing
before publishing a reusable receipt. This avoids repeated calibration/registration
and stacking without substituting a preview for a full-resolution result.

Refinishing can retain an older scientific master across software builds. Its
source-content check is independent of the old renderer, but a new full-workflow
reuse receipt requires the original stack and current processing implementation to
match. A source snapshot verified before refinishing is checked again afterward.
Historical runs without content receipts retain their older size/mtime and
available master-digest checks; they do not acquire a stronger reuse guarantee.

Export destination validation protects project originals and processing
dependencies before replay and before conversion. Canonical paths, symlink targets
and filesystem identities cover path aliases and hard links. Photo export writes only the
chosen image. Existing metadata files beside it are left untouched, including
when the user replaces a previous export.

`WorkspaceStorageScanner` supplies both the read-only storage snapshot and cleanup
candidates. It retains unknown files and protects originals, graph/report/master
provenance, and undo/redo references; it does not traverse symbolic links. Cleanup
recomputes eligibility before deletion. The snapshot runs off the main actor and
only covers the displayed directory, not every project source or output volume.

## Verification boundaries

Keep numerical engine tests, CLI contract tests, Swift task/state tests, real FITS
acceptance and native UI inspection distinct. A successful report proves execution,
not the absence of residual gradients, clipping, trails or lost faint structure.
Real-image acceptance uses explicit input manifests, fresh output directories and
source hash checks; existing projects and originals are not fixtures.

Use `tools/scripts/qa/workflow_parity.py` once per engine and backend with
the same recipe and fresh output directories. Pass the first run to
`--baseline` for exact comparisons and use `--verify-inputs` to check
originals. For a known accelerator workload add `--require-accelerator`
or `--require-shared-output` on unified memory. A CPU run rejects unexpected
accelerator activity. Compare CPU and Metal against their own prior results.
Use the separate backend comparison for cross-backend numerical tolerances.

## Build structure

The C++ engine and CLI use CMake presets. The macOS application is organized as
a Swift package. On Apple platforms, the engine builds its Objective-C++ RAW
decoder and links the Apple imaging frameworks declared in
[`engine/CMakeLists.txt`](../engine/CMakeLists.txt).

For build and packaging commands, see [`build.md`](build.md). For the current
user-facing capabilities, see [`features.md`](features.md).
