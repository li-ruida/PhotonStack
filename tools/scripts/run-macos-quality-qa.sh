#!/usr/bin/env bash
set -euo pipefail

# Deliberately separate from run-macos-dev.sh: never kill or replace a user App.
qa_mode="${1:-run}"
[[ "$qa_mode" == run || "$qa_mode" == --stage-only ]] || {
  echo 'Usage: tools/scripts/run-macos-quality-qa.sh [run|--stage-only]' >&2
  exit 2
}
qa_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if pgrep -f '/PhotonStackQualityQA.app/Contents/MacOS/PhotonStackQualityQA$' >/dev/null; then
  echo 'A QA instance is already running; inspect or close that instance first.' >&2
  exit 1
fi
qa_cli="${PHOTONSTACK_QA_CLI:-$qa_root/build/release/apps/PhotonStackCLI/photonstack}"
[[ -x "$qa_cli" ]] || { echo 'Build the CLI first.' >&2; exit 1; }
# A preserved baseline can supply its already-built executable. It is still
# staged into a separate QA bundle; the production app is never replaced.
qa_bin="${PHOTONSTACK_QA_EXECUTABLE:-}"
if [[ -z "$qa_bin" ]]; then
  qa_build=(swift build --package-path "$qa_root")
  case "${PHOTONSTACK_QA_CONFIGURATION:-debug}" in
    debug) ;;
    release)
      # Keep instrumentation out of the shipping application's build cache.
      qa_build+=(-c release --scratch-path "$qa_root/build/qa-swift" -Xswiftc -DPHOTONSTACK_QA)
      ;;
    *) echo 'PHOTONSTACK_QA_CONFIGURATION must be debug or release.' >&2; exit 2 ;;
  esac
  "${qa_build[@]}" --product PhotonStackQualityQA >&2
  qa_bin="$("${qa_build[@]}" --show-bin-path)/PhotonStackQualityQA"
fi
[[ -x "$qa_bin" ]] || { echo 'QA executable is missing.' >&2; exit 1; }
mkdir -p "$qa_root/artifacts"
qa_run="$(mktemp -d "$qa_root/artifacts/quality-qa-XXXXXXXX")"
qa_bundle="$qa_run/PhotonStackQualityQA.app"
mkdir -p "$qa_bundle/Contents/MacOS" "$qa_run/data"
cp "$qa_bin" "$qa_bundle/Contents/MacOS/PhotonStackQualityQA"
cp "$qa_cli" "$qa_bundle/Contents/MacOS/photonstack"
cp "$qa_root/tools/PhotonStackQualityQA/Info.plist" "$qa_bundle/Contents/Info.plist"
plutil -insert PhotonStackQADataRoot -string "$qa_run/data" "$qa_bundle/Contents/Info.plist"
# Default Foundation paths are isolated as well as explicit repositories.
mkdir -p "$qa_run/data/user" "$qa_run/data/tmp"
plutil -insert LSEnvironment -json "{\"CFFIXED_USER_HOME\":\"$qa_run/data/user\",\"TMPDIR\":\"$qa_run/data/tmp/\",\"PHOTONSTACK_CALIBRATION_LIBRARY\":\"$qa_run/data/calibration-library\"}" "$qa_bundle/Contents/Info.plist"
codesign --force --sign - "$qa_bundle"
echo "$qa_bundle"
if [[ "$qa_mode" == run ]]; then /usr/bin/open -n "$qa_bundle"; fi
