# Preview performance and workspace interaction

## Results

Local arm64 macOS Release builds 20261210163241 and 20261212004557. Both
bundled CLIs ran in alternating order with the same inputs, guarded Malvar
demosaicing, full resolution and new temporary TIFF destinations. One warmup
per build per workload was excluded. All 16 paired TIFFs, including warmups,
had matching SHA-256 digests.

| Median elapsed time | Previous | Current |
| --- | ---: | ---: |
| M31 single exposure, 7 different FITS files | 354.08 ms | 187.13 ms |
| M31 linear color stack preview, 7 runs | 179.65 ms | 132.51 ms |
| 711 synthetic assets, 20 sets of warm model lookups | 20.48 ms | 0.02 ms |

CLI times include process startup and output writing. The Swift lookup test
uses a Debug build and measures only selected asset, light, dark, mosaic and
registration queries. The full-suite rerun measured 0.03 ms. These results do
not measure click-to-display time or a full stack run.

Using the saved 711-frame report in a separate, offscreen native settings
host, the first layout took 122 ms. Parameter changes reached the native field
in 5.72 ms median and 6.38 ms p95 after warmup. The report still identifies
654 selected frames and 57 exclusions. The original project's recorded master
and developed preview files were unavailable. No project rewrite or restacking
was performed.

## Behavior

- Large populations use parallel histograms to locate exact order statistics.
  The final selection uses original samples. Even medians crossing bins,
  dominant bins and infinite deviations retain comparison selection.
  Binary masks omit hidden samples without allocating weighted copies.
- Guarded demosaicing measures candidate sky and noise in parallel. Overlap
  resolution, corrections and replay remain in detection order.
- The workspace invalidates asset indexes on changes to assets, roles and
  mosaic configuration. Preview caches follow file replacements and check the
  source again before publishing new pixels.
- Command-F reveals asset search even in focus mode. Return opens the first
  match, including a matching mosaic child. Escape clears the search.
  Filtering alone preserves the canvas. Failed image loads can be retried.

## Verification

The isolated Swift run used `tools/scripts/test-swift.sh` with
`PHOTONSTACK_TEST_CLI` and `PHOTONSTACK_ASSET_BENCHMARK=1`. Of 751 discovered
functions, 731 passed and 20 were conditional skips. Three of those skipped
checks subsequently passed with the real report and recipe supplied from
temporary copies. All 99 Release CTest cases passed.

The QA bundle passed 37 workspace and 42 Chinese frame-review checks. A
separate recovery check restored a missing synthetic FITS file and pressed
Retry without changing the selection. Native trackpad pinch was not automated.
The Release bundle passed strict local code-signature verification. The real
project JSON and application settings hashes were unchanged.

Local logs and benchmark samples are under `artifacts/perf-20261212/`.
