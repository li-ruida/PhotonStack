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
