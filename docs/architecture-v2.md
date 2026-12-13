# PhotonStack 2.0 migration

Development branch `codex/photonstack-2.0`. Reference tree `f4574ba`. Keep the production application and real user projects independent from this checkout's test artifacts.

## Contract and acceptance

| Phase | Deliverables | Acceptance evidence |
| --- | --- | --- |
| 0 | Independent Release build, scientific regression and timing harness | Per-frame input identities, PSF metrics, transform, coverage, exclusions, rejection counts, crop and image digests, including 32/64/272/711-frame runs |
| 1 | Budgeted resident and spill storage, rectangular tiles with halos, adaptive strips, reusable buffers, pressure-aware cache | Short and oversized rows, odd extents, bounds, failure recovery, peak memory and temporary bytes |
| 2 | Shared CPU, I/O and Metal scheduling, priorities, lifecycle, cancellation and resumable boundaries | Ordered callbacks, bounded outstanding work, nested scheduling, parity on supported backends |
| 3 | Versioned typed DAG and dependency fingerprinting | Recompute only affected nodes, including branches, undo, preview, export and invalidation |
| 4 | Modular detection, matching, transform selection and tiled integration | Numerical equivalence, estimator validation, masks, clipping, normalization, noise and drizzle |
| 5 | Metal viewport with resolution pyramid | Native pan/zoom, point and region edits, preview fidelity and full-resolution export |
| 6 | Scene coordinator and narrow observable feature stores | Selection, task generations, undo, window lifecycle and UI latency |
| 7 | Transactional project package, SQLite records, durable masters, history and recovery | Legacy import without in-place modification, relinking, reopen after cache removal and interrupted saves |
| 8 | In-process preview bridge, isolated heavy worker, scriptable CLI over shared engine | Worker restart, cancellation, provenance, CLI and app parity |
| 9 | Mosaic, planetary and development workflows, quality and resource gates | Full engine, Swift and UI tests, scientific references, measured resource and performance results |

## Reproducing a comparison

Use equivalent Release builds, the same immutable recipe and a fresh output path per invocation. Full-size test frames and results belong in ignored artifacts. The harness samples peak logical spill size, which can miss transient files and does not measure device writes. It compares the entire frame report and every output FITS/TIFF digest. Cache headers contain the engine build identity and are intentionally excluded.

```sh
python3 tools/scripts/qa/workflow_parity.py --engine "$REFERENCE" --recipe "$RECIPE" --output "$RUN/baseline"
python3 tools/scripts/qa/workflow_parity.py --engine "$CANDIDATE" --recipe "$RECIPE" --baseline "$RUN/baseline" --output "$RUN/candidate"
```

Use `tools/scripts/test-swift.sh` with its isolated settings and scratch directory.

## Memory and execution boundaries

- `FrameResources` owns the run's reservations. Decoded inputs release their leases on transfer to an active worker. Registered outputs can use that freed memory. Analysis admission budgets for live per-frame scratch independently.
- `TileLayout` separates non-overlapping output rectangles from input neighborhoods. `StripLayout` represents the linear, frame-major layout used by robust stack kernels, including partial rows.
- `FrameTileReader` keeps immutable source ownership and independent per-frame read windows. Only one caller may read each frame at a time. Reads output tightly packed float samples.
- `TilePlan` fits both buffers inside the configured shared tile cap. For suitable Metal reductions CPU workers load and normalize the next strip while the caller reduces the current strip. Publication and cancellation remain on the caller after speculative work has joined.

### Temporary frame storage

The workflow can relinquish an aligned RGBA allocation to `SpillWriter`. It encodes independent 65,536-pixel blocks into one scratch block and compacts them into the original allocation. Shared references remain read-only. A 256-pixel patch retains all low 24 color bits, a common high byte per channel, coverage codes and an exact exception table. Raw patches and entire raw blocks bypass expansion. Block offsets have run-local lifetime. Never use this codec for project interchange.

The reader accounts for retained decoded windows separately from the transient per-worker block. Corrupt offsets, incomplete patches and short reads fail the stage. Tests compare arbitrary float bit patterns, exceptional coverage, unaligned strip boundaries, raw blocks and truncated files, including a sanitizer run.

### Reference comparisons on Apple M5 Pro

One Release run per configuration with the same M31 light sequence and automatic backend. The comparison uses the owned-buffer codec in `cc6cf09`. These observations are workload-specific. Wall time includes validation, I/O, stack and development.

| Lights | Selected | Reference / candidate seconds | Reference / candidate peak resident GiB | Reference / candidate sampled spill GiB |
| ---: | ---: | ---: | ---: | ---: |
| 32 | 30 | 6.22 / 6.30 | 6.96 / 6.87 | 0 / 0 |
| 64 | 57 | 10.16 / 8.97 | 9.97 / 9.66 | 3.63 / 2.26 |
| 272 | 251 | 50.37 / 40.09 | 10.19 / 10.20 | 29.53 / 17.54 |
| 711 | 654 | 135.70 / 107.00 | 10.85 / 10.38 | 83.92 / 49.48 |

Every frame report and output image digest matched. Longer runs benefit from reduced spill size. The smallest sequence fits in memory and showed no end-to-end gain.

`runWindows` reserves one scratch workspace per active lane for the duration of an image pass. Nonlocal RGB denoising computes the reflected border once per tile, reuses the 60 edge arrays and copies the central output region only. A separate comparison with the reference code used one and six workers on 1×5, 129×116 and 547×534 inputs, including partial patches and fractional masks. Both modes produced byte-identical floats.

## Processing dependencies

`PhotonGraph` validates each dependency, rejects duplicate node IDs and cycles, and orders reachable work with shared producers evaluated once. Each SHA-256 identity covers the algorithm, version, length-prefixed fields and ordered input keys. Cache lookups must verify actual artifacts independently of recipe identity.

`DeepSkyGraph` models calibration, registration, review, manual selection, integration, crop, channel alignment, background, noise, development and retained outputs. The display policy recognizes legacy defaults. The receipt policy keeps the exact ordered inputs and stack settings. Source generations, engine digest, backend, master digest and report validation remain in the processing service.

`EditDependencyGraph` indexes earlier producers by canonical path when importing linear history. Replay, workflow capture and full-size export use the target's ancestry. An ambiguous producer blocks its descendants. Pure preview transforms also validate cache receipts and effective settings. Sequence macros and layer composites retain their additional source checks.

## Worker admission and control

The desktop scheduler admits CLI subprocesses across workspaces using separate interactive and image lanes. Large sequence commands consume the image lane and share the existing native CPU pool and device budgets within the child process. Queue order respects task priority, with FIFO at equal priority. Cancellation removes queued work or triggers the active child's termination handler.

For a foreground deep-sky workflow the parent connects a private socket to the child's standard input. The coordinator honors pause and resume at progress boundaries. Already issued work can finish. A paused process retains memory, scheduler admission and temporary products. Cancellation is still available. A lost controller releases the wait. Normal CLI calls leave stdin untouched. This control is independent of durable recovery after process termination.

## Project packages

New macOS project saves use a `.photonstack` directory. Plain directories containing `project.json` keep their original format. To migrate one, open it and use **Save Project As…** with a new destination. **Open Revision as Copy…** reads an earlier revision into an unsaved workspace, leaving the selected history unchanged. Save or discard pending edits before opening a different revision.

- `project.sqlite` uses full synchronous commits, foreign keys, an application identifier, a versioned schema, per-revision SHA-256 and ordered asset, edit, artifact and layer records. Manual versions are retained along with the twelve latest autosaves. Identical automatic revisions are coalesced.
- `Products/<UUID>/` holds immutable groups of rendered images, masters, auxiliary diagnostics and available source receipts. Original lights and calibration data remain linked. Moving a package remaps the generated product URLs. Reopening checks their content. A verified export or refinish additionally checks the original report and source evidence.
- A failed or interrupted save cannot replace an earlier committed revision. A failed copy or expired revision can leave an unreferenced product folder. Do not remove these folders without checking every retained revision. Historical data recovery depends on an intact SQLite database and the referenced product files.

## Registration

`Registration/TransformGeometry.hpp` defines the shared point mappings and finite checks for fitting and rendering. `Registration/Resampler.cpp` owns the CPU row streaming, coordinate grid, interpolation, distortion warping and Metal dispatch. A prepared reference owns its centroid fits and at most two immutable matching indexes for the dense catalog and a brightness-ranked prefix. A cell stores a 32-bit chain head. Inserting in reverse preserves the previous traversal and tie order.

On the same 32/64/272-frame recipes, the star-matching stage reported 0.015/0.038/0.180 seconds compared with 0.034/0.076/0.331 seconds on the reference. End-to-end times were 6.25/9.22/40.18 seconds. This change helps matching but the stage is a small part of the total. All frame reports and file hashes matched.

## Native display

The canvas keeps its NSScrollView geometry and gesture handlers. Large sRGB display bitmaps can be uploaded once into a mipmapped Metal texture. The drawable follows the intersection of the document with the visible clip, scaled to backing pixels. Sampling is linear with mip selection when fitting and nearest at pixel zoom. Bitmap changes cancel prior uploads. Small, unsupported, oversized and annotated images retain the AppKit path. Neither path feeds display pixels back into scientific export.

Viewport tests cover orientation and crop using a four-color Metal render target, visible-area bounds, texture lifetime during source changes and AppKit overlay fallback. The test target runs these device checks when Metal is available.

## Scene lifetime

Each editor owns a scene coordinator. Library selection and indexes, canvas state, job progress and bounded edit history live in separate Observation stores. The workspace model remains the command facade for existing controls. Reading selection alone does not subscribe a view to worker progress. Closing a workspace retires its foreground and batch generations. A cancelled job is still entered in the ledger unless its scene has already been retired. Results and partial reports must belong to the current job.

## Restart and preview transport

The interactive app names each new workflow directory with a schema, backend, registration node digest and unique attempt ID. A retry considers a previously reported analysis and matching sibling runs with a complete analysis file. The engine validates the payload, original inputs, calibration, options and build before accepting it. This works across worker or application restarts when the processing directory survives. Later processing restarts in a new directory. Incomplete output images and spill blocks are never promoted. A forced stop during a 32-frame integration followed by a cache hit yielded all five reference FITS/TIFF digests.

The packaged application routes bounded preview requests (width 1 through 4096) through the interactive lane to the in-process bridge, preserving the same raw decoding parameters, output transaction and CLI entry point. An explicit external worker retains its own command protocol. Full-size requests and sequence jobs run in a child process.

Transform estimation and pixel integration have separate compilation boundaries. `Registration/TransformFit` consumes matched pairs without knowing how catalogs are produced. Its private API is used directly by the degeneracy tests. `Integration/RobustTile` implements coverage, weighted estimators, rejection, accepted-group variance and CPU/Metal dispatch. It has no filesystem or frame-lifetime responsibilities.
