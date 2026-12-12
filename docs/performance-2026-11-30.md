# Analysis reuse and desktop response checks

The reported session contained 711 M31 lights, with 654 retained and 57 excluded.
The original analysis and completed stack selected the same paths; excluded
frames contributed zero stack samples. The optimization addresses repeated
analysis and expensive presentation work, without changing that selection rule.

## Changes

- Export availability now builds one path-to-asset index per dependency traversal
  instead of resolving all assets again for every recorded operation parameter.
  The next check creates a new index and still checks current file availability.
- Display recipes and effective settings now survive unrelated project updates.
  Analysis/result/stack recipe comparisons share a display cache. Processing
  actions still build a fresh recipe and verify current sources.
- The settings panel groups fields once, uses a narrow settings snapshot and
  avoids rebuilding for unrelated report/job/preview changes. Preflight resolves
  live paths when executing a check, rather than on each render.
- Review selection caches path resolution within a report, and the native table
  computes a frame's evidence once for its four columns. Decision and report
  changes invalidate the corresponding display data.
- Tool sheets initialize their minimum size before attachment and restore a
  lost AppKit minimum constraint without resetting the user's chosen size.
- The engine can reuse validated analysis measurements and registration, then
  reassess selection and combine retained frames. See [cache behavior and
  supported modes](deep-sky-recipe.md#reusing-analysis).

## Measurements

Read-only measurements use the existing 711-frame report and 93-field schema,
with a separate model, disabled autosave and isolated settings. The baseline uses
the preserved pre-change UI module; the new build also measures the old
uncached operation as a control. Warm medians are shown below.

| Work | Before | After |
| --- | ---: | ---: |
| Export availability, completed 711-frame stack | 1,018.396 ms | 13.851 ms |
| Export availability plus toolbar presentation, completed stack | 2,073.408 ms | 27.628 ms |
| Refinish button availability | 10.365 ms | 0.0046 ms |
| Three workflow state reads | 8.755 ms | 0.338 ms |
| Toolbar presentation values, lightweight model | 32.763 ms | 0.977 ms |
| 100 effective-settings reads | 29.680 ms | 0.0845 ms |
| 10 review-list computations | 43.58 ms | 3.70 ms |
| Four-column evidence for all 711 rows | 82.63 ms | 19.99 ms |

The old uncached refinish operation still takes 11.122 ms in the new build;
fresh action recipe generation remains 7.127 ms. Rendering improvements do not
weaken execution-time validation. The selected-frame checksum remains unchanged.

The completed-stack fixture reproduces the actual operation's 719 parameters,
including 711 input paths, calibration IDs, recipe, report and output, with its
saved preview operation and no synthetic input or layer. Export availability
stays true in every timed sample. The earlier lightweight toolbar fixture did
not contain that provenance and therefore missed the main quadratic hot path.

These are internal computation costs, not click-to-screen latency. A real
`NSHostingView` containing the 711-frame model's parameter panel mounted and laid
out in 129.989 ms in one cold measurement. An isolated parameter change through
to the native text field displaying the value took median 28.936 ms, p95
31.528 ms, including polling. The warm no-change layout cost was 0.0055 ms.
An idle production-process sample showed the main thread waiting for events;
it does not measure the user's clicking or prove the absence of other hangs.

## Verification evidence

Artifacts are under `artifacts/performance-20261130/`:

- `engine-related-tests.log`: 29 related engine/CLI tests, including cache
  invalidation, source/calibration content changes, manual decisions, malformed
  data and rotated/scaled/subpixel Bicubic cold/reused equivalence.
- `release-cache-tests.log`: three Release workflow/cache test targets pass.
- `swift-full.log`: complete isolated Swift suite succeeds (712 discovered,
  693 executed, 19 conditional tests skipped). The two opt-in latency tests
  were exercised separately; other skipped cases require additional data or
  live services. The new cache integration runs against the Release CLI.
- `export-final-regressions.log`: the parameter host, sheet-sizing lifecycle
  and export dependency checks pass. The export fixture follows valid symlink
  retargeting, dangling targets and restoration with real file checks enabled.
- `review-release-final/`: all 43 strict native interaction checks pass on the
  final Release build, including real minimum-size dragging, settings-tab focus
  isolation, sorting, marking, undo, reference comparison, measurement scrolling
  and preflight refresh/Escape. Synthetic original hashes remain unchanged.
  These functional checks use seven frames; the 711-frame computation timings
  above are separate. Native Debug diagnostic runs exposed intermittent minimum
  constraint initialization; acceptance uses the actual Release toolchain and
  the unchanged strict driver, not a weakened size check.
- `model-optimized-test.log`, `ui-latency-diagnosis.md`: model benchmarks and
  display-cache/selection regressions.
- `ui-review/`: list/evidence computation benchmark; native settings, search,
  edit, sort and focus checks use isolated windows.
- `real-m31-release/comparison.json`: 12 real M31 FITS inputs (199 MB), 11
  retained after a manual exclusion. Cold and reused runs have identical frame
  evidence and reference, and byte-identical linear master, background master,
  developed TIFF and both rejection maps. Excluded frames contribute no stack
  samples; original size, modification time and SHA-256 remain unchanged.
  Analysis took 1.49 s; a cold full run took 6.18 s and a reused run 6.01 s.
  These single small-sample timings do not establish a 711-frame speedup or a
  new image-quality improvement. An earlier Debug comparison exposed serial
  retained-frame reconstruction; the final implementation uses bounded parallel
  reconstruction and passes the worker-count equivalence checks.

Historical reports without an analysis cache rebuild once. Unsupported modes
fall back to complete analysis and record the reason; this change does not
claim that every processing mode can skip measurement.

## Installed build

Installed `/Applications/PhotonStack.app` 0.1.5, build `20261129183940`, from the
current uncommitted worktree (`cd10c0d2b8e8-dirty`). The app's strict signature
check passes, packaged Mach-O code/data sections match the Release build, and
installed executable hashes match the package. Receipts are
`package-verification.json` and `install-verification.json`.

The existing production process was left running to preserve its unsaved
711-frame session. Save the project, then quit and reopen PhotonStack to activate
the UI changes. The staging app and previous-version backup were moved to Trash;
all six temporary QA bundles were closed and removed. Final LaunchServices
inventory contains only `/Applications/PhotonStack.app` for PhotonStack.
