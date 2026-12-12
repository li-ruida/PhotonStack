# UI and preview performance follow-up

## Interface

- The sidebar and canvas source menu expose the current edited result. Browsing
  source frames does not discard its output, operation provenance or canvas mode.
  The bookmark persists with the project and is protected from preview cleanup.
  Navigation checks the output at execution time. Changed edit/layer/mask state
  marks the returned result for replay; missing-preview fallbacks and new projects
  do not acquire the previous result's identity.
- Asset search matches filenames, including mosaic children, without navigating
  away from the current image. Role groups collapse; searching temporarily shows
  matching groups and clearing search restores their collapsed state. Delete
  does not act on a selection hidden by filtering.
- History parameters are collapsed initially. Expanded numeric controls retain
  visible names, show five significant digits when unfocused, and expose the full
  stored string while editing. Merely focusing a field must not round its value
  or start a replay.

## Performance

- Pointer RGB samples publish only to the readout, not the canvas controller.
  This avoids reevaluating the preview source menus and their file checks at the
  pointer sampling rate. Loading, zoom and provenance still update normally.
- One serial image loader belongs to the workspace canvas controller. Native view
  replacement on source changes retains its bounded pixel cache (two entries,
  existing 256–512 MiB limit). File modification/size checks remain in place.
- Full deep-sky runs capture input and engine file generations before launch.
  Their completion uses the SHA-256 values from that invocation's validated CLI
  report after checking frame identity, order, size, timestamps, paths and all
  held file generations. This removes the redundant App-side content pass for
  lights with engine hashes. Older engines and calibration sources without
  hashes retain independent reads. Saved reports cannot seed the digest cache.

## Validation

See `artifacts/ui-performance-20261210/` for final build/test evidence.
Runtime speedup percentages and full 711-frame processing timings are not claimed.
The regressions verify observation counts, native A → B → A image identity,
cache invalidation, native sidebar selection, history focus behavior, result
navigation/save/reopen, and source changes during digest reuse. The existing
small real-CLI integration exercises processing, receipts and export.

Final verification: `swift test --scratch-path build/swift --no-parallel` with
`PHOTONSTACK_TEST_CLI` set to the existing Release CLI completed successfully:
719 test functions passed; 20 opt-in functions requiring additional datasets or
services were skipped (739 discovered). This includes the real-CLI processing,
export, analysis-cache reuse and refinish integrations. Native preview and
history focus tests use isolated, never-shown hosts.

The Release build completed and was installed at `/Applications/PhotonStack.app`
(build `20261209164236`). Strict code-signature verification passed, and both
installed executable hashes match the packaged build. A previous app bundle is
retained at the backup path in `install-verification.json`. The installed app
was launched and its native sidebar search was visually checked.

## Test isolation incident and current project state

This run mistakenly invoked `swift test` directly instead of the repository's
`tools/scripts/test-swift.sh` isolated runner. Existing tests wrote the default
Application Support settings file. The synthetic recent-project entry was
removed and the known M31 recent-project entry was restored through the app.
There was no pre-run settings snapshot, so restoration of all previous user
preferences cannot be verified. The post-test settings file was preserved with
these artifacts. Future runs must use the documented isolated runner.

The M31 project JSON remains byte-identical to the pre-UI-check hash, and its
exported TIFF exists with SHA-256
`93604f11533e845da322b878e16857e5602e66d054c95e91edc9a45e7612775c`.
The project's recorded stack/report/denoise paths under the old temporary
`PhotonStackPreviews` directory are currently missing; loading the project
therefore falls back to its original frame. Their disappearance was not dated
or attributed by this audit. No restacking or project rewrite was performed.
