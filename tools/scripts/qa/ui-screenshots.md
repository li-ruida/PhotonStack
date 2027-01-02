# Isolated native UI screenshots

`PhotonStackQualityQA` hosts the real `PhotonStackRootView` in its own bundle
(`dev.photonstack.qualityqa`). It never installs, terminates, or replaces the
production application. Build the Release CLI before staging the QA bundle.

```sh
tools/scripts/run-macos-quality-qa.sh --stage-only
python3 tools/scripts/qa/ui_screenshot_matrix.py \
  --app /absolute/path/from/staging/PhotonStackQualityQA.app \
  --output artifacts/ui-redesign-phase1/after --updated-chrome
```

By default the staging script builds the Debug QA host. For optimized UI
measurements, stage Release with inspection enabled in a separate build cache.
Set `PHOTONSTACK_QA_CLI` to test a specific worker, for example

```sh
PHOTONSTACK_QA_CONFIGURATION=release \
PHOTONSTACK_QA_CLI="$PWD/build/v2/apps/PhotonStackCLI/photonstack" \
tools/scripts/run-macos-quality-qa.sh --stage-only
```

An explicit `PHOTONSTACK_QA_EXECUTABLE` still takes precedence. Workspace
inspection, sheet lifecycle and FITS curve probes require a QA-instrumented
executable. Use fresh output directories when changing either executable.

The sheet matrix ignores saved macOS window state on launch so an earlier
minimum-size review cannot change the next case's initial dimensions. Within
each case, it still verifies that closing and reopening restores the actual
dragged size. Run both the capture and the geometry audit with matching filters.

```sh
python3 tools/scripts/qa/ui_sheet_matrix.py --app "$app" --output "$out" \
  --language zh --appearance dark --size 1120x720 --sheet deep-sky
python3 tools/scripts/qa/ui_sheet_audit.py "$out" \
  --language zh --appearance dark --sheet deep-sky
```

Build GUI executables with the same default SwiftPM build system used by
`tools/scripts/build-macos.sh`; do not add `--build-system native` to the GUI or
QA build. That flag remains part of the requested Swift test command only.
The current default XCBuild path links SDK 14.0 compatibility Aqua, matching
the repository's packaging route and frozen baseline. In this environment a native SwiftPM
GUI build instead links SDK 27.2 and enables modern glass rendering, which is
a different presentation pipeline even from identical Swift sources.

For a frozen baseline build, pass its executable with
`PHOTONSTACK_QA_EXECUTABLE=/absolute/path/to/PhotonStackQualityQA` when staging,
then omit `--updated-chrome` when capturing. The baseline retains its original
toolbar and content minimum; the new mode mirrors production's compact toolbar
and measures the actual chrome height to derive a 720 pt minimum window height.
The old minimum content height of 720 pt produces a 772 pt window on the QA Mac;
the JSON records both requested and actual dimensions instead of resizing the
baseline to conceal this constraint.

The default matrix is 2 languages × 2 appearances × 2 requested window sizes ×
7 scenes (56 PNGs). Optional `--scene`, `--language`, `--appearance`, and `--size`
select a subset. Each output directory records the QA and CLI executables' SHA256 hashes
and `vtool -show-build` output, including its linked SDK, in
`build-provenance.json`. `--resume` refuses a different executable hash or
existing PNGs with missing provenance. Existing captures cannot be mixed with
a different binary even for a non-resume subset refresh; use a fresh output
directory after rebuilding. `--scene curves` captures the additional curve editor.
Subset captures update the directory's complete `matrix.json` inventory.

The runner needs macOS GUI access and Accessibility permission for its calling
process. It compiles a small AX client and addresses only the launched QA PID.
The client enables the lazily generated SwiftUI accessibility tree, presses the
existing `finish.tab.advanced`/`finish.tab.curves`/`ghs.open` controls, and waits
for the GHS save action to become enabled. No coordinates are hard-coded. The
app uses existing public model operations and navigation notifications, and
waits for decoded native images before capture. It reactivates its own QA window
and requires the captured main window or sheet to be key; sidecars record
`applicationActive` and `activeWindowIsKey`.

Each PNG captures the live AppKit view hierarchy, including native controls;
it is not a SwiftUI `ImageRenderer` approximation or desktop screenshot. Tool
and frame-review scenes capture the attached sheet as its own surface. JSON
sidecars include requested/actual window frames, window minimum, content layout,
active sheet frame, backing scale, loaded appearance and effective NSAppearance.
`canvasViewports.rectPt` is the native image scroll viewport converted to window
coordinates in points; it is not source-image pixels or screenshot pixels.

These `NSView.cacheDisplay` snapshots are valid for the current default GUI
build's compatibility rendering pipeline. SDK 27.2 modern glass controls can
produce white artifacts in this view-cache capture despite their compositor
appearance; validating that pipeline requires compositor/window capture.
The current matrix is not evidence for a native-build modern-glass interface.

Settings for automated scenes live in an actor-local store. Explicit preview and
workflow paths, the calibration library, `CFFIXED_USER_HOME`, and `TMPDIR` all
point inside the staged QA data directory. Fixtures are deterministic synthetic
PNG display images; frame review uses Float32 FITS fixtures analyzed by the real
CLI. Missing-file errors reference a nonexistent QA fixture. These fixtures
provide UI coverage, not scientific image-quality evidence.

Supplemental accessibility captures use `--accessibility increased-contrast`,
`reduced-transparency`, or `reduced-motion`. These replace the corresponding
`NSWorkspace` getter only inside the QA process and post the framework change
notification; no system preference is written. SwiftUI's actual read-only
environment values and the effective NSAppearance are recorded, and capture
fails if the requested environment value did not become true. Keep these
simulated captures in a separate output directory from the normal matrix.

Use `--verify-dismissal` with `--scene tool` or `--scene review` to capture the
ready sheet, send a native Escape key event only to the QA PID, and assert the
sheet disappears both through AX and the app's `attachedSheet` state. The sidecar
then records `escapeDismissed: true`. `--scene sidebar-selection` selects the
second native outline row through AX, sends DownArrow, and checks the model
selected the third fixture. Keep interaction captures in their own directory.

Generate a portable offline comparison index after capture:

```sh
python3 tools/scripts/qa/ui_screenshot_index.py artifacts/ui-redesign-phase1
python3 tools/scripts/qa/ui_screenshot_audit.py artifacts/ui-redesign-phase1
```

The index links original images and sidecars, compares before/after, filters
language, appearance, requested size and scene, and includes `accessibility`,
`curves`, and `interaction` supplemental directories. It does not alter PNGs.
The audit requires the complete 120-image inventory, checks PNG dimensions against
active native frames, verifies actual/minimum main-window sizes, loaded/effective
appearance, accessibility readings and interaction outcomes, and writes `audit.json`
with image hashes and point-based canvas comparisons. All updated groups must
share one executable hash and every updated capture must be active and key. It refreshes after/extras
inventories without changing the frozen baseline. Use `--native-diagnostics` on
the capture runner to record native toolbar/button layout and attributed titles
when diagnosing a rendering issue.

Failures produce `.failure.json`, `.log`, and `.ax.txt` evidence. Successful
automated cases exit their own QA process after evidence and pending settings
work finish, including when a sheet is open. Running the staged app without QA
arguments leaves it open as a manual integration workspace.

### Background layout evidence

Pass `--background-capture` to the screenshot matrix with a separate output directory
when the QA window cannot become key. The host still waits for the actual scene,
image and layout, and captures only its own AppKit view. The report records the
actual focus state. This mode cannot establish active-control colors, keyboard
focus, Escape dismissal or Metal drawable contents. Do not combine its evidence
with the foreground audit. The default mode still requires a key window.

Compare two complete, separately staged seven-scene background runs with
`python3 tools/scripts/qa/ui_background_audit.py OLD NEW`. It checks active
surface dimensions, canvas geometry in physical pixels and the named control
inventory. Its output lists every nonidentical PNG for visual review, including
temporary file paths in the missing-file scenario. Background capture does not
satisfy the active-window requirements of `ui_screenshot_audit.py`.
