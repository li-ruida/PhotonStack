# Export response investigation

## Findings

The production application was still the process preserved during the previous
upgrade. Opening Export reproduced a long pause. A 12-second process sample
captured the main thread in the old `canExportCurrentImage` dependency traversal,
resolving every asset for each operation parameter. No export CLI had started.
The running image had not yet loaded the previous path-index fix.

A separate export issue affected the same completed M31 project: its recorded
engine digest differs from the updated installed CLI. The generic processing
reuse check rejected that historical result solely because of the version
change, causing full-resolution export to rebuild the 711-frame stack.

## Changes

- An export sheet evaluates availability once per render. Busy workspaces return
  immediately, without inspecting files; idle checks remain live.
- Recorded-image export validates the exact recipe, report, source paths and
  contents, and output digest, while allowing the generating app/engine/backend
  to differ. Ordinary processing reuse retains the current-engine requirement.
- Export creates its progress/cancellation state before destination validation.
  File alias and inode checks run outside the main actor, cover image and sidecar
  in one pass, and observe cancellation. Source references and recipes are
  deduplicated. Each write boundary takes a fresh protection snapshot.
- Sidecar writes run outside the main actor. Export failures do not remove a
  protected source's preview receipt.
- Native restart verification found a related restoration bug: the sidebar
  selected the original asset owning a saved edited preview, and List binding
  writeback navigated back to that original. Sidebar selection now represents
  only an actually displayed original or mosaic frame, and ignores unchanged
  binding feedback. Explicit navigation to the original remains available.

`NSSavePanel.runModal` was not changed: the captured pause was in availability
computation, not a demonstrated modal-loop deadlock.

## Verification

Evidence is in `artifacts/export-hang-20261130/`.

- `production-open-export-sample.txt`: observed old-process main-thread stacks.
- `focused-final.log`: 12 test functions / 37 cases pass, including historical
  result export without restacking; changed recipe/report/source/output rejection;
  busy/idle file checks; cancellation; direct, symlink, parent alias and hardlink
  source protection; and managed-receipt preservation.
- `release-app-build.log`: Release app builds successfully with the existing CLI.
- `release-sidebar-build.log`: final Release app build passes after the sidebar
  restoration fix (82.05 s).
- `sidebar-restoration-focused.log`: both mounted-native-list cases pass
  (0.630 s), covering restored layer-composite and source-preview canvases,
  explicit selection of an original, and unchanged selection feedback.
- `swift-full.log`: full suite succeeds (699 executed, 20 conditional tests
  skipped). The opt-in real-project export was run separately. The subsequent
  sidebar restoration change has its own mounted-native-list regression and
  final native application verification.
- `real-project-export-test.log`: the saved real project exports a 1923 × 3637,
  16-bit TIFF with its denoise operation preserved. The guarded CLI records only
  `denoise` and `convert`; attempting `deep-sky` is prohibited. The final isolated
  run took 2.02 s, with a maximum 20-ms-heartbeat gap of 50.72 ms. An earlier cold
  run took 4.98 s. These measure export work and main-actor scheduling, not native
  click-to-frame latency. The original project, provenance, result and sampled
  original-image hashes remain unchanged.

The production application's Save action wrote the M31 project's `project.json`.
It contains 711 assets and the current stack and denoise operations; the canvas
remains the same 1923 × 3637 image. `saved-project-receipt.json` records its hash.

## Final installed application verification

Build `20261129190457` is installed at `/Applications/PhotonStack.app` and was
verified running as PID `96892`. `install-verification.json` records the build,
binary hashes, strict signature verification and agreement with the packaged
bundle.

Reopening the saved project in the native application retained the edited
`cache-denoise-924055ea2d9bd22d.png` preview at 1923 × 3637. Opening Export took
approximately 1.2 s for the CUA operation roundtrip; this is not a precise
measurement of UI latency. Cancelling the native save panel returned normally.
A second confirmed export completed and displayed
`已导出 M31-PhotonStack-export.tiff`.

Independent read-only checks with `sips`, `stat` and SHA-256 confirmed:

- Dimensions: 1923 × 3637; 16 bits per sample.
- File size: 55,958,614 bytes.
- SHA-256: `93604f11533e845da322b878e16857e5602e66d054c95e91edc9a45e7612775c`.
- Saved project SHA-256 remains
  `1d93ef2f666c0fc7472849018eeaf12d9d3e89242214b4c1582fc5db39042dcb`,
  matching the receipt captured before export.
