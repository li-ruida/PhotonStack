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

Use equivalent Release builds, the same immutable recipe and a fresh output path per invocation. Full-size test frames and results belong in ignored artifacts. The harness samples peak logical spill size, which can miss transient files and does not measure device writes. It compares the entire frame report and every output FITS/TIFF digest. It excludes cache headers, whose [analysis identities](architecture.md#analysis-checkpoint-identity) can change across engine implementations.

```sh
python3 tools/scripts/qa/workflow_parity.py --engine "$REFERENCE" --recipe "$RECIPE" --output "$RUN/baseline"
python3 tools/scripts/qa/workflow_parity.py --engine "$CANDIDATE" --recipe "$RECIPE" --baseline "$RUN/baseline" --output "$RUN/candidate"
```

Run the candidate with `--retry-after-analysis` to interrupt an isolated child during integration, retain its checkpoint and checksum and require the next child to reuse that analysis. The retry must still reproduce the original frame reports and all products. Its timer covers the second child only.

Use `tools/scripts/test-swift.sh` with its isolated settings and scratch directory.

For a large real sequence, compare analysis independently before paying for
integration. Use the same exported recipe with absolute light paths and fresh
destinations. The optional input verification reads every light before and
after each run outside the timer, so this measures a warmed filesystem.

```sh
python3 tools/scripts/qa/workflow_parity.py --engine "$REFERENCE" --recipe "$RECIPE" --output "$RUN/old-analysis" --analyze-only --verify-inputs
python3 tools/scripts/qa/workflow_parity.py --engine "$CANDIDATE" --recipe "$RECIPE" --output "$RUN/new-analysis" --analyze-only --verify-inputs --baseline "$RUN/old-analysis"
```

For full integration omit `--analyze-only` on both commands. Use
`--memory-mib 0` to exercise the no-retention path or the same positive
ceiling on both builds. The optional `--source-storage` and `--work-storage`
flags select [volume profiles](architecture.md#source-and-temporary-volumes).
Record the physical medium separately. The summary reports candidate minus
reference for available timing, memory, decode and temporary I/O counters.
By default, performance differences are reported separately from failures
in scientific evidence. Use `--max-spill-mib 0` for a fixture known to fit
without temporary files. This checks the candidate's cumulative registered
writes even if a file was deleted between samples. The reference in a paired
run has no write limit. Alternate run order for timing measurements and
inspect the medians.

To run the comparison in alternating order with a fixed memory ceiling, use
two Release binaries and a new output directory.

```sh
python3 tools/scripts/qa/workflow_parity.py --engine "$CANDIDATE" --reference-engine "$REFERENCE" \
  --recipe "$RECIPE" --output "$RUN/paired" --pairs 4 --memory-mib 12288 --verify-inputs
```

Each run must match the first reference run. Paired mode keeps the summaries
and logs and releases each run's temporary products. `comparison.json` records
the engine hashes, per-run wall times and median memory, I/O and stage metrics.
Use `io.guardHits` and `io.decodedHits` to distinguish replayed corrections
from whole decoded frames. Concurrent stage durations overlap. Use the total
wall time to measure the change experienced by the user. Avoid builds and
other heavy workloads while gathering timing data.

## Memory and execution boundaries

- `FrameResources` owns the run's reservations. Decoded inputs release their leases on transfer to an active worker. Registered outputs can use that freed memory. Analysis admission budgets for live per-frame scratch independently.
- `TileLayout` separates non-overlapping output rectangles from input neighborhoods. `StripLayout` represents the linear, frame-major layout used by robust stack kernels, including partial rows.
- `FrameTileReader` keeps immutable source ownership and independent per-frame read windows. Only one caller may read each frame at a time. Reads output tightly packed float samples.
- `TilePlan` fits both buffers inside the configured shared tile cap. For suitable Metal reductions CPU workers load and normalize the next strip while the caller reduces the current strip. Publication and cancellation remain on the caller after speculative work has joined.

### Temporary frame storage

For large robust stacks on a fast local source, `RegisteredFits` can defer
the CPU warp until integration. The initial decode must be an uncalibrated
single-plane scientific 16-bit FITS with no BLANK, BSCALE 1 and BZERO 0 or
32768. Eligible decodes include monochrome, a native sensor mosaic and
unit-gain Bayer with bilinear, Malvar or guarded Malvar interpolation. The engine
reconstructs the interior from these samples and compares every Float32 bit
against the decoded image. It retains scalar edges, tails and all differing
RGB pixels, including star repairs, in the existing registered-frame budget.
An alignment reference keeps the ordinary cache. A transform with excessive row
overlap, a failed reservation or an unsupported decode uses that cache too.

Native frames bypass interpolation. Translation retains the renderer's
rounding on the full image grid, including negative half-pixel ties.
Bicubic translation, similarity and affine transforms share the inverse
maps of the full CPU renderer. Full Metal warps, distortion models,
calibration and sensor-pattern correction keep materialized frames.
Deep-sky jobs consider windows from 64 candidates when the projected
sequence would overflow the cache even at 3/8 of the original size.
Standalone file stacks can use them from 16 frames when expanded planes
would consume over half their retention limit. The file stack excludes
custom readers, destructive input callbacks and sky shifts applied before
alignment. Both plans check source storage, live memory, image geometry
and worker availability.

The selection grid and background samples use the same inverse mapping as
the full CPU image. For selected frames the reader computes a band of at most
96 output rows. Each read includes the interpolation and demosaic margins.
The original file's identity and version are checked on the open handle
before and after each read. A changed source stops the stack. Only the
application-owned cache path enters cleanup. All strip data enters the usual
normalization and reduction kernels in selection order, including mixed
resident, packed, disk and deferred inputs. Low live memory reduces the
read-ahead allowance and can leave one scratch row per worker.

The I/O profile counts frames prepared for deferred registration in
`io.deferredFrames`, including any later rejected by selection. Only selected
frames contribute to `io.sourceWindowBytes`. These source reads include
overlapping margins. The counters `io.spillBytes` and `io.readBytes` cover
registered temporary files. Final products, the analysis checkpoint and
physical device writes have separate accounting.

The workflow can relinquish an aligned RGBA allocation to `SpillWriter`. It encodes independent blocks of up to 65,536 pixels and compacts them into the original allocation. Under memory pressure, a smaller block reduces repeated reads at strip boundaries. Shared references remain read-only. The general encoder uses one scratch block. Each 256-pixel patch retains all low 24 color bits, a common high byte per channel, coverage codes and an exact exception table. Incompressible patches and blocks can pass through verbatim. The block index and encoding are private to a single run. Project files and analysis checkpoints never contain these blocks.

Sequences that fit in memory keep the original move-only path. When many
planes would spill, the writer requests exactly the encoded payload size
from the shared budget. If granted, the packed plane stays in a right-sized
buffer. If reservation or allocation fails, the same blocks go to a temporary
file. Both representations use one decoder. Rejected planes release their
storage after selection. Selected planes remain available through integration.

The reader accounts for retained decoded windows separately from the transient per-worker block. Corrupt offsets, incomplete patches and short reads fail the stage. Tests compare arbitrary float bit patterns, exceptional coverage, unaligned strip boundaries, raw blocks and truncated files, including a sanitizer run.

### Camera RAW decoding and retention

On macOS, ordinary robust stacks can pass the existing 512-row Core Image renders directly to the cache once the reference establishes geometry. At most two bands are live. One can be encoded while the next renders. The writer carries an incomplete block across band boundaries and streams to a private file when the plane cannot fit. The index becomes visible after the final band succeeds. If the decoder declines, the writer discards partial output and the regular reader retains its ImageIO fallback. Registration, background adjustment, whole-frame automatic levels, custom readers and input-consumed callbacks keep their full-frame paths. With no retention allowance, the ordinary RAW stack also avoids the band pair. It compacts owned input in place using at most 64 KiB of encoding scratch per worker.

All-RAW batches also try a lossless predictor on native and registered planes. It takes unsigned differences of the Float32 bit patterns of green, red minus green and blue minus green. Each independent block samples up to eight runs to choose between two layouts. Noisy blocks can keep the 64-bit record with 22, 20 and 20 low bits and a coverage code. In smoother blocks a seven-byte record carries 20, 18 and 18 bits. A bitmap identifies pixels that need the remaining byte. Both layouts store corrections for large differences and exceptional coverage. The choice only affects storage. Each patch restarts the predictor, stores a constant RGBA tuple once and can omit complete groups of 32 all-positive-zero pixels at either edge. Negative zero, hidden colour and NaN payloads retain their exact bits. The general encoder handles patches that would exceed its base size. Up to 12 blocks per active encoder can run on the existing worker pool. Commit order follows the input even when the blocks finish out of order.

The first pass of an aligned deep-sky stack can retain compressed native frames. A hit restores independent blocks directly into the registration input. A miss decodes from the source. This optional cache never spills its own copy. RAW-only runs omit the FITS demosaic replay reservation. On long sequences where even a half-size plane per input would exceed the retention limit, the output cache leaves up to one sixth of its allowance for transient work. Track `io.lightReads`, `io.decodedHits`, `io.packedResidentBytes`, `io.spillBytes` and process peak RSS together.

For aligned sequences of at least eight uncalibrated RAW lights, both the input paths and the resolved sources must qualify. With an explicit reference the worker measures that reference first, then measures and registers each moving frame from the same decode. A streaming average may still need a later read. Automatic selection preserves the score and input-order tie break. A full run can keep the provisional winner within its transient allowance. Once the pixel cache fills, translation, similarity and affine solves can reuse the exact native registration stars to reject unusable transforms before requesting pixels again. Distortion and centroid refinement retain the image-based solve. Quality sampling and selection rules are unchanged.

The bundled Mac app can pass selected, losslessly packed lights from analysis to the next sequence worker. The app holds one immediately unlinked shared-memory descriptor and never maps it. A matching checkpoint path, the normal analysis validation, a matching fingerprint, a payload digest and per-frame bounds checks precede reuse. The stack reads the compressed blocks in place. Only the temporary handoff uses parallel integrity checks for payloads over 16 MiB. It hashes the ordered SHA-256 digests of consecutive 16 MiB chunks, including the last partial chunk. A different sequence, a memory-pressure warning or a 120-second timeout discards the pending transfer. Previews and preflight leave it alone. Missing entries use normal decoding. The project, recipe and on-disk checkpoint formats are unchanged.

`StackMemoryPlan::rawReviewLimit` starts at one sixteenth of available optional memory, capped at 768 MiB, and disables sharing below 4 GiB. At 8 GiB and above, allow up to another eight bytes per pixel of the reference, subject to a combined ceiling of one twelfth of available memory and 1 GiB. Round the ceiling down to 64 KiB and recheck live headroom before transfer. Only complete selected entries and their indices contribute to the requested mapping size. Release each source allocation as it is copied. The same handoff works when all decoded lights would fit in a single worker. During review and reuse a pixel-based concurrency cap limits simultaneous restores and decodes. CPU, storage and transient memory admission can reduce it further.

In a direct stack with GPU RAW decoding and an automatic reference, the measurement pass reserves the provisional winner separately. When the ordinary calculation admits two decoders, the scheduler checks whether it can admit a third without budgeting a warp plane during measurement. This requires enough space for a complete candidate and all estimated decoder and detector scratch. The registration pass still budgets its warp planes.

Count `io.fusedRawFrames` for measurements fused with registration. `io.catalogHits` counts solves from native stars and `io.catalogRejects` counts the subset rejected before a second decode. `io.reviewBytes` measures the handoff payload. `io.reviewHits` counts restored pixels by frame and is included in `io.decodedHits`. For a separate review and stack, add the two `io.lightReads` values and compare against the number of distinct inputs. The per-process repeat counter starts over at each launch.

Once encoding completes, the writer can lend its scratch block to the
output stream until close. This keeps large writes together while keeping
one sequential writer per job. The temporary format and reader stay the
same. Compare `cache-write`, `cache-write-wait`, `io.spillBytes` and
`io.readBytes` separately. A faster transfer can write the same number
of bytes. These counters describe logical I/O inside the worker.

### Banded RAW registration and reduction

For large aligned RAW stacks the deep-sky worker can feed contiguous registered rows directly to the lossless block writer. The full-source path keeps its decoded pixels immutable. Each output pixel uses full-image coordinates, the original interpolator and the same edge and alpha handling as a dense warp. CPU registration uses up to 32 MiB or 512 rows of destination scratch. Metal uses up to 64 MiB or 1024 rows and keeps a single shared input binding alive through the synchronous dispatches for one source. Either path has a one-row minimum. The final dispatch publishes only the valid part of a reused buffer.

The cold path gathers the registered quality grid and its one-pixel Haar neighbours while the rows are live. Background normalization samples the original global stride and reuses the existing median routine. A checkpoint hit skips the quality grid and uses the stored transforms for the current selection. Native references bypass interpolation. A missed sky grid, declined accelerator or failed optional allocation discards the unpublished plane and permits the dense path. A failed write stops the job with the existing temporary-storage error. An incomplete file is removed even when the producer unwinds.

Admission requires at least 16 candidate lights (selected lights on replay), linear uncalibrated RAW, a registered cache, at least 16 MiB per plane and a batch large enough to justify compression. Translation, similarity and affine warps qualify. Distortion, drizzle, sensor correction, streaming reductions and analysis-only jobs keep their own paths. The optional budget still caps the sum of decoded and registered leases. A cold pass with at least 32 lights can trade up to the smaller of three quarters of one plane and 1/32 of the original allowance for packed blocks, subject to live pressure, the existing partial-spill ceiling and unchanged worker admission. Part of this space is reserved until the reference can be released. When a plane has a single cache entry, producers claim its actual bytes after the final band. A losing reservation writes the packed bytes already produced.

Blocks use whole rows when the tile budget permits. The encoder batches small blocks under its scratch limit and can compress a short final group of 32-pixel multiples. The reducer keeps its existing tile order, weighting and arithmetic. Whole blocks decode directly into worker-owned tile slots. When the final selection changes the strip height, a boundary block can use a bounded window or be reread under pressure. No per-frame decoded window is allocated for evenly divisible strips.

`io.bandedFrames` counts completed registered band streams. `io.directBlocks` counts whole blocks decoded into the combine tiles from either RAM or temporary files. Use `resources.bufferedBytes` for window allocations and `io.spillBytes` for logical temporary writes. Source reads, final products, process RSS and physical storage writes measure different costs. The band layout is run-local. Project and recipe schemas and the review transport are unchanged. As before, the analysis checkpoint includes implementation identity. An older engine fingerprint can trigger one fresh analysis while the saved project and previous cache stay intact.

### Regional RAW registration and integration

A compressed batch eligible for banded registration can use a consumable regional cache when a linear float RGBA plane is at least 32 MiB and the live allowance is at least 2 GiB. The registration planner checks frame worker admission before shifting any scratch space to compressed blocks. The shared ledger charges each completed group of lossless blocks. It can retain a prefix of a plane, including the unwarped reference, and spill the suffix in order. Once a file starts, all remaining blocks of that frame go to the same file. Its first byte corresponds to the first uncached block. The full logical offset table remains in memory. Partial files and leases belong to the current run and are discarded together on a failed producer.

When a catalog or a reusable analysis has already supplied the transform, a missing decoded light can feed registration from one forward Core Image render sequence. Existing decoded and review hits take priority. On replay an uncached reference can pass its native rows directly to the writer without an identity warp. The inverse map must advance monotonically down the source with at most 256 rows of vertical variation across a line. Each 512-row decode carries the preceding rows needed by the next interpolation footprint, with a small rounding margin. Only new pixels go through RAW finishing. The sampler uses the original global warp and handles the final short window. Full-image statistics, unsupported transforms and unavailable backends keep their existing paths. A decline after starting a source read discards the unpublished output and disables further speculative reads for that job. Already running workers can still finish or retry.

Global frame selection and background normalization finish before robust reduction. This keeps the full sample set and the original clipping order for every pixel. One forward reader owns each selected frame. It frees a compressed region after its last block reaches the tile or a retained boundary window. The reader prefetches adjacent compressed blocks within the shared read budget. Local files without consumable memory keep the 2 MiB regional window cap. Other media keep their existing access policy. Ordinary result and rejection planes reserve addresses once and grow with completed strips. Extra weight and noise products retain their original allocation paths.

The performance report adds `io.rawRegionFrames` for completed source streams (including a streamed native reference), `io.regionFallbacks` for retries after a source attempt, `io.partialFrames` for split planes and `io.releasedRegionBytes` for cache space returned during reduction. `io.lightReads` and `io.repeatReads` track input acquisitions. `io.readCalls` counts cache read requests. None of these measure physical device seeks. The format of saved projects, recipes, analysis checkpoints and review data is unchanged.

### Regional restore and shared combine windows

For eligible automatic-reference runs the analysis pass can retain the moving-star catalog alongside native lossless RAW blocks. The normal registration detector runs on the original pixels before destructive packing. Both entries count toward the decoded quota, with pixel reuse taking priority. Workers can finish packing before preceding inputs have claimed their space. When a packed plane no longer fits at ordered commit, the star list can still fit by itself. Only the current winner can keep a packed copy outside the regular cache, in the existing transient reference allowance. A new winner replaces it immediately. The chosen reference still supplies a full reference image for solving. A known transform lets a selected moving light stream directly from its compressed cache into the original resampler. A rejected fit needs no pixel restoration. A replay can also stream an accepted review mapping, including the unwarped reference, after the existing identity and integrity checks.

The decoder visits the index once in order. Complete blocks decode into a row buffer targeting 24 MiB of new pixels and at most 512 new rows. A single boundary block carries any unread samples across calls. The leading rows required by the warp are copied from the previous band. Both buffers use native floats. The input stays charged until registration publishes the entire plane. A declined stream leaves the original cache available for whole-frame restore before any file retry. Geometry, transform, calibration and memory restrictions still apply. No additional cache file is created.

For local spill files, the planner estimates the deferred part of the old read windows and can retain up to another quarter-plane or 64 MiB, whichever is smaller, without lowering the estimated worker count. The combine reader starts with a per-file allowance of at least one block and 512 KiB when the budget permits. Each released compressed region contributes its actual byte count once, after its storage and reservation have been released. Readers share those bytes evenly and grow on a miss, discarding the old allocation first. Growth is bounded by the existing read budget, a 256 MiB aggregate encoded-window limit and 4 MiB per file. Allocation failure leaves a single-block read path. Network and rotating media retain their fixed prefetch policy.

`io.cacheRegionFrames` counts completed cache streams, including `io.reviewRegionFrames` from review. `io.cacheRegionFallbacks` records declined cache attempts separately from RAW reads. `resources.regionCredit` is the extra registration allowance in bytes. `initialWindowBytes` counts the initial window allowance including fixed buffers. `bufferedBytes` is the allocation at the end of reduction and `recycledWindowBytes` is its positive increase over that allowance.

### Shared window measurements on Apple M5 Pro

This comparison uses the preceding regional pipeline as the baseline. Both Release workers processed the same 6048 × 4032 NEFs in the same order, with bicubic similarity registration, background normalization, Winsorized reduction and both rejection maps. The optional memory budget was 12 GiB except in the system-budget pair. The 96-light automatic row averages two runs per build. The 40-light fixed-budget and explicit Metal rows report medians of three. Other rows are single pairs. The review row covers only the second process. Each pair matched on selection, crop, frame reports and all five FITS/TIFF digests.

| Input and workflow | Worker seconds before / after | Peak RSS MiB before / after | Registered writes MiB before / after | Cache read calls before / after | Source reads before / after |
| --- | ---: | ---: | ---: | ---: | ---: |
| 96, automatic reference | 48.40 / 48.29 | 5,355 / 5,426 | 11,668 / 11,604 | 6,078 / 3,846 | 165 / 165 |
| 96, fixed reference | 40.68 / 40.19 | 5,399 / 5,416 | 11,666 / 11,604 | 6,076 / 3,940 | 96 / 96 |
| 96, stack after review | 26.41 / 26.79 | 4,938 / 4,353 | 11,946 / 11,882 | 6,224 / 4,053 | 79 / 79 |
| 40, automatic reference | 21.51 / 21.43 | 5,459 / 5,371 | 2,322 / 2,300 | 1,284 / 705 | 56 / 56 |
| 24, explicit Metal | 14.47 / 14.55 | 5,654 / 5,421 | 1,168 / 1,166 | 646 / 337 | 31 / 31 |
| 40, system budget | 19.92 / 20.03 | 7,730 / 7,113 | 1,575 / 1,576 | 873 / 421 | 52 / 52 |

The post-review stack streamed all 5 selected cache hits, and read each of the other 79 inputs once. Its windows grew from 33.5 to 256.0 MiB while registered prefixes were consumed. The first 96-light automatic run streamed 14 cached moving frames. It still needed 69 repeat reads for the batch. The reduction in logical read requests is larger than the reduction in spill volume. Peak RSS and elapsed time varied with the workflow. These results do not measure device writes or physical seek latency.

### Regional pipeline measurements on Apple M5 Pro

The reference is the preceding banded implementation. Both Release workers used the same 6048 × 4032 NEFs, recipe, order and 12 GiB optional budget except for the system-budget pair. The 96-light automatic result averages two runs per build. The 40-light fixed-budget and Metal results use medians of three. All other rows show one paired run. Repeats reverse the initial order. The review row covers the second process only. Each reported pair had identical selection, crop, per-frame reports and all five FITS/TIFF digests.

| Input and workflow | Worker seconds before / after | Peak RSS MiB before / after | Registered writes MiB before / after | Cache read calls before / after | Source reads before / after |
| --- | ---: | ---: | ---: | ---: | ---: |
| 96, automatic reference | 50.48 / 49.14 | 5,495 / 5,428 | 11,731 / 11,668 | 65,520 / 6,078 | 165 / 165 |
| 96, fixed reference | 40.94 / 40.66 | 5,212 / 5,401 | 11,731 / 11,666 | 65,520 / 6,076 | 96 / 96 |
| 96, stack after review | 27.88 / 26.80 | 4,531 / 4,944 | 12,089 / 11,946 | 67,536 / 6,224 | 79 / 79 |
| 40, automatic reference | 22.33 / 21.77 | 5,506 / 5,537 | 2,399 / 2,322 | 6,552 / 1,284 | 56 / 56 |
| 24, explicit Metal | 14.80 / 14.70 | 5,449 / 5,564 | 1,295 / 1,168 | 3,528 / 646 | 31 / 31 |
| 40, system budget | 21.47 / 20.30 | 7,580 / 7,746 | 1,663 / 1,575 | 4,536 / 873 | 52 / 52 |

The main benefit was fewer separate file reads. The compressed suffix still has to be read in full. Times and process RSS varied by workload. These local measurements do not establish physical seek counts, SSD wear or performance on rotating media. Automatic reference selection still required 69 repeated source reads in the 96-light pass. The separate review run restored five selected frames in memory and read 79 more once each.

### Banded registration measurements on Apple M5 Pro

The comparison used Release builds with the same 6048 × 4032 Nikon NEFs, a 12 GiB optional memory budget, bicubic similarity alignment, background normalization, Winsorized reduction and both rejection maps. Each pair had identical selection, frame reports, crop and five FITS/TIFF digests. The explicit Metal row uses the median of three runs per version. Other rows show one run per version. The two-stage row sums worker times and reports the larger peak RSS.

| Input and workflow | Selected | Seconds before / after | Peak worker RSS MiB before / after | Registered writes MiB before / after |
| --- | ---: | ---: | ---: | ---: |
| 96, automatic reference | 84 | 51.41 / 48.80 | 5529 / 5534 | 12239 / 11731 |
| 96, fixed reference | 84 | 41.28 / 40.68 | 5429 / 5218 | 12239 / 11731 |
| 96, review then stack | 84 | 69.27 / 69.14 | 4636 / 4493 | 12425 / 12089 |
| 40, automatic reference | 31 | 22.65 / 22.47 | 5636 / 5466 | 2932 / 2399 |
| 24, explicit Metal | 23 | 14.94 / 14.94 | 5642 / 5437 | 1655 / 1295 |

With 96 lights and automatic reference selection, the reader decoded 84,672 blocks into tiles and dropped its window allocation from 84 MiB to zero. The cache retained 19 registered frames instead of 16. Smaller blocks increased temporary read calls from 25,364 to 65,520 while the reduction took 2.57 seconds, down from 3.52 seconds. Storage latency can affect that trade. With 18 small synthetic DNGs and a 192 MiB allowance, registered writes rose from 13 to 14 MiB and peak RSS also increased.

### Adaptive RAW packing on Apple M5 Pro

One Release comparison used separate review and stack workers, 96 Nikon NEFs at 6048 × 4032, a 12 GiB optional allowance, automatic backend selection, similarity registration and Winsorized reduction. Both workers selected the same 84 inputs. Per-frame results, crop and five FITS/TIFF hashes matched the previous worker. The packed registered planes averaged 7.682 bytes per pixel, down from 8.223. Registered spill fell from 13382 to 12425 MiB. Five selected planes crossed the worker boundary instead of four. The shared payload grew from 764 to 927 MiB while peak worker RSS across both stages fell from 4749 to 4653 MiB. Total processing time was 68.71 seconds before and 65.16 seconds after the change. This trade depends on the data. Noisy blocks can keep the previous size, and CPU time for unpacking can increase.

### Earlier reference comparisons on Apple M5 Pro

The RAW comparison used 96 Nikon NEFs (6048 × 4032), the automatic backend, similarity alignment, Winsorized reduction and a 12 GiB optional memory allowance. Each row compares one Release run of the previous packed-cache worker with one run of the new worker. All selected 84 lights. The per-frame results and five FITS/TIFF digests matched. The fixed reference used the same zero-based index 69 as automatic selection.

| Workflow | Light reads before / after | Seconds before / after | Peak worker RSS MiB before / after | Registered writes MiB before / after |
| --- | ---: | ---: | ---: | ---: |
| Review then stack | 272 / 255 | 71.80 / 65.96 | 4736 / 4736 | 13382 / 13382 |
| Automatic reference, one run | 176 / 165 | 58.55 / 55.65 | 5540 / 5542 | 13382 / 13191 |
| Fixed reference, one run | 176 / 96 | 59.66 / 40.59 | 5536 / 5557 | 13382 / 13191 |

For separate workers, elapsed time sums both stages and peak RSS takes the larger reading. The review alone grew from 3538 to 3948 MiB and avoided 13 decodes. Four selected frames fit the handoff, saving another four decodes during stacking. Registered writes measure `io.spillBytes` and exclude system paging. To exercise the app path, provide the bundled worker in `PHOTONSTACK_TEST_CLI` and a sufficiently large aligned RAW recipe in `PHOTONSTACK_TEST_RAW_RECIPE`, then run `tools/scripts/test-swift.sh --filter bundledWorkerReusesSelectedRawPixelsAfterReview` with a 12 GiB optional memory budget.

One Release run per configuration with the same M31 light sequence and automatic backend. The comparison uses the owned-buffer codec in `cc6cf09`. These observations are workload-specific. Wall time includes validation, I/O, stack and development.

| Lights | Selected | Reference / candidate seconds | Reference / candidate peak resident GiB | Reference / candidate sampled spill GiB |
| ---: | ---: | ---: | ---: | ---: |
| 32 | 30 | 6.22 / 6.30 | 6.96 / 6.87 | 0 / 0 |
| 64 | 57 | 10.16 / 8.97 | 9.97 / 9.66 | 3.63 / 2.26 |
| 272 | 251 | 50.37 / 40.09 | 10.19 / 10.20 | 29.53 / 17.54 |
| 711 | 654 | 135.70 / 107.00 | 10.85 / 10.38 | 83.92 / 49.48 |

Every frame report and output image digest matched. Longer runs benefit from reduced spill size. The smallest sequence fits in memory and showed no end-to-end gain.

A later comparison isolated windowed registration using the previous packed
cache implementation and the staged Mac worker. Both runs used the same 711
2160×3840 M31 lights, a 12 GiB optional memory ceiling, CPU similarity
registration and Metal Winsorized reduction. Both selected 654 frames. The
frame report and all five FITS/TIFF digests matched.

| One Release run per build | Packed cache | Windowed registration |
| --- | ---: | ---: |
| Registered temporary writes | 48.85 GiB | 0 |
| Registered temporary reads | 44.99 GiB | 0 |
| Additional source band reads | 0 | 11.52 GiB |
| Peak resident memory | 9.58 GiB | 6.30 GiB |
| Full workflow | 65.22 s | 58.50 s |

These figures measure this sequence on the startup data volume. The full
cache estimate remains the preflight fallback. Results on other media,
calibrated inputs and GPU registration can differ.

`runWindows` reserves one scratch workspace per active lane for the duration of an image pass. Nonlocal RGB denoising computes the reflected border once per tile, reuses the 60 edge arrays and copies the central output region only. A separate comparison with the reference code used one and six workers on 1×5, 129×116 and 547×534 inputs, including partial patches and fractional masks. Both modes produced byte-identical floats.

## Processing dependencies

`PhotonGraph` validates each dependency, rejects duplicate node IDs and cycles, and orders reachable work with shared producers evaluated once. Each SHA-256 identity covers the algorithm, version, length-prefixed fields and ordered input keys. Cache lookups must verify actual artifacts independently of recipe identity.

`DeepSkyGraph` models calibration, registration, review, manual selection, integration, crop, channel alignment, background, noise, development and retained outputs. The display policy recognizes legacy defaults. The receipt policy keeps the exact ordered inputs and stack settings. Source generations, engine digest, backend, master digest and report validation remain in the processing service.

`EditDependencyGraph` indexes earlier producers by canonical path when importing linear history. Replay, workflow capture and full-size export use the target's ancestry. An ambiguous producer blocks its descendants. Pure preview transforms also validate cache receipts and effective settings. Sequence macros and layer composites retain their additional source checks.

## Worker admission and control

The desktop scheduler admits CLI subprocesses across workspaces using separate interactive and image lanes. Large sequence commands consume the image lane and share the existing native CPU pool and device budgets within the child process. Queue order respects task priority, with FIFO at equal priority. Cancellation removes queued work or triggers the active child's termination handler.

Before admitting image jobs, the host samples `photonstack_optional_memory_bytes_v1` and calls `photonstack_image_admission_v1` with the active count and outstanding reservations. The CPU and physical memory limit remains an upper bound. A single job can run with zero optional memory. Each additional job requires at least 1 GiB of unreserved allowance and a free slot. The host passes the granted share to the worker in `PHOTONSTACK_OPTIONAL_MEMORY_BYTES` and returns it on completion, failure or cancellation. A drop in available memory delays new jobs while active workers finish. The next admission attempt uses a fresh sample.

Exclusive sequences sample their own allowance at stage boundaries. Header-only deep-sky preflight, including requests specifying a proposed output directory, stays on the interactive lane and never claims a pause controller.

For a foreground deep-sky workflow the parent connects a private socket to the child's standard input. The coordinator honors pause and resume at progress boundaries. Already issued work can finish. A paused process retains memory, scheduler admission and temporary products. Cancellation is still available. A lost controller releases the wait. Normal CLI calls leave stdin untouched. This control is independent of durable recovery after process termination.

## Project packages

New macOS project saves use a `.photonstack` directory. Plain directories containing `project.json` keep their original format. To migrate one, open it and use **Save Project As…** with a new destination. **Open Revision as Copy…** reads an earlier revision into an unsaved workspace, leaving the selected history unchanged. Save or discard pending edits before opening a different revision.

- `project.sqlite` uses full synchronous commits, foreign keys, an application identifier, a versioned schema, per-revision SHA-256 and ordered asset, edit, artifact and layer records. Manual versions are retained along with the twelve latest autosaves. Identical automatic revisions are coalesced.
- `Products/<UUID>/` holds immutable groups of rendered images, masters, auxiliary diagnostics and available source receipts. Original lights and calibration data remain linked. Moving a package remaps the generated product URLs. Reopening checks their content. A verified export or refinish additionally checks the original report and source evidence.
- A failed or interrupted save cannot replace an earlier committed revision. A failed copy or expired revision can leave an unreferenced product folder. Do not remove these folders without checking every retained revision. Historical data recovery depends on an intact SQLite database and the referenced product files.

## Registration

The CPU similarity renderer can write disjoint rows directly into its
destination. Streaming callers still receive ordered strips. On ARM64 the
finite scan also checks RGBA opacity before enabling a SIMD bicubic kernel.
It accumulates channels independently in double precision, preserving tap
order, the central cell clamp and coverage rounding. Masked inputs use the
general sampler. Metal can borrow the page-aligned CFA plane for a synchronous
dispatch under the same device limits as the other image buffers.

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

## Desktop feature boundaries

Each `Workspace+*.swift` file is a command group on the scene facade, with UI state confined to the main actor. The public model still supports existing views and legacy projects. Cross-file commands share internal access inside PhotonStackUI. Rendering, processing, storage and graph types have independent interfaces.

- `LayerRenderer` handles layer and mask compositing. `MarkedPreviewRenderer` owns the marker overlay and its decoded source. `WorkspaceReportDecoder` validates detector reports and resolves recorded selections.
- Memory warnings suspend retention of decoded preview frames, clear the interactive curve cache and retire Metal mip textures. The active bitmap remains visible. Returning to normal pressure restores retention and allows a fresh upload.
- `MosaicGraph` keys panel preparation independently of stitch options, panel order and display width. `MosaicPanelProcessor` stages masters, checks source generations before publication and verifies cached master bytes against a SHA-256 receipt. Input generations use filesystem metadata. Altering file contents while preserving every observed attribute can evade a metadata comparison.
- `SerSequenceService` inspects video ranges, validates the extraction manifest and checks every selected FITS digest off the scene actor. The same import path handles extracted frames in single-target and mosaic workspaces. Sequence admission covers SER extraction, time series, calibration resume, sensor masters, timelapse cleaning, frequency coaddition and narrowband stacking.
- Finder dispatches project packages through the unsaved-document transition. The journal checks the previous revision digest and decodes its owner and product index on incremental saves. The package stores sorted compact JSON inside SQLite. Only project-open and history recovery need to deserialize the complete workspace.

## Release comparison after module separation

Scientific reference `f4574ba`. The last engine source change was `e9b3e6d`. The engine was rebuilt after the desktop changes. Its build identity changes on each CMake configure. The timing comparison uses the same engine sources as the packaged worker. All comparisons used the same inputs on the same Apple M5 Pro host. Values are individual observations and include filesystem and system-load variation.

| Frames | Selected | Reference / new wall time (s) | Reference / new matching (s) | Reference / new peak RSS (GiB) | Reference / new sampled spill (GiB) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 32 | 30 | 6.22 / 6.34 | 0.034 / 0.016 | 6.96 / 7.01 | 0 / 0 |
| 64 | 57 | 10.16 / 9.03 | 0.076 / 0.036 | 9.97 / 9.70 | 3.63 / 2.18 |
| 272 | 251 | 50.37 / 40.01 | 0.331 / 0.178 | 10.19 / 10.13 | 29.53 / 17.54 |
| 711 | 654 | 135.70 / 105.69 | 0.872 / 0.423 | 10.85 / 10.44 | 83.92 / 49.48 |

The 711-frame workflow also took 118.13 seconds with concurrent compilation. The table uses the separate run. CPU time averaged 8.88 cores compared with 6.85 on the reference. The robust stack stage used Metal and took 11.90 seconds, including 4.91 seconds of recorded GPU time. Concurrent stages overlap. Their durations cannot be summed to infer utilization.

On the 32-frame backend checks, CPU took 7.01 / 6.90 seconds and Metal took 5.55 / 5.46 seconds. Every run matched the corresponding reference backend's frame reports, selection, reference, crop and FITS/TIFF digests. Backend comparisons do not establish cross-backend bit equivalence.

## Export and UI checks

A 32-frame real-data test held back a completed run's receipt for one export, restored it and exported again. Rebuilding took 6.46 seconds. Validated reuse took 0.108 seconds, with no replay directory observed. The two TIFF files had identical hashes and all original hashes were unchanged. This comparison measures repeated export of an existing result.

On the completed 711-frame project the toolbar originally traversed the edit graph multiple times. The scene now accepts an available display source immediately, then checks original files. A missing original triggers the precise ancestry walk. The export action still resolves a full-resolution plan, validates sources and checks the destination. A regression test removes an unused asset, then a required asset, then replaces the required file without changing the model.

In isolated Swift debug tests, warm median availability checks fell from 19.34 to 1.91 ms. Combined toolbar presentation and availability went from 38.36 to 3.95 ms. The harness collected three baseline samples and seven follow-up samples and discarded the first in each set. The earlier hidden AppKit host measured 16.97 ms median for a parameter change to reach the native field. This is a control update metric, independent of display refresh.

Native viewport and interaction tests run without bringing the application to the foreground. The separate foreground automation for keyboard and pointer events needs an unlocked session. Its attempt stopped before the first interaction because the QA window could not become key.
