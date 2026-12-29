#!/bin/bash
# Tests use isolated directories and a disposable local rclone destination.
set -euo pipefail
cd "$(dirname "$0")/.."
release="${1:-../Blood-Drive-0.11.0.zip}"
baseline="${2:-}"
scratch=$(mktemp -d -t RelayTests)
trap 'rm -r "$scratch"' EXIT
ditto -x -k "$release" "$scratch/new"
app="$scratch/new/Blood Drive.app"
codesign --verify --deep --strict "$app"
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = 0.11.0
test "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" = 17
test "$(plutil -extract CFBundlePackageType raw "$app/Contents/Info.plist")" = APPL
for key in LSUIElement LSBackgroundOnly; do
  if [[ "$(plutil -extract "$key" raw "$app/Contents/Info.plist" 2>/dev/null || true)" == true ]]; then
    echo "Blood Drive must launch as a regular Dock app ($key was true)." >&2
    exit 1
  fi
done
test "$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")" = 26.0
test ! -d "$app/Contents/Resources/Runtime"
export RELAY_WORKER="$app/Contents/MacOS/relay-worker"
for exe in "$app/Contents/MacOS/"*; do
  test "$(lipo -archs "$exe")" = arm64
done
python3 -B Tests/test_sync.py
python3 -B Tests/test_engine.py
python3 -B Tests/test_private_names.py
python3 -B Tests/test_handoffs.py
if [[ -n "${RELAY_LAST:-}" ]];then
  ditto -x -k "$RELAY_LAST" "$scratch/previous"
  codesign --verify --deep --strict "$scratch/previous/Relay.app"
  export BLOOD_DRIVE_BASELINE="$scratch/previous/Relay.app/Contents/MacOS/relay-worker"
fi
python3 -B Tests/test_review.py
python3 -B Tests/test_inspection.py
python3 -B Tests/test_desktop.py "$release"
python3 -B Tests/test_schedule.py
if [[ -n "$baseline" ]]; then
  ditto -x -k "$baseline" "$scratch/old"
  old="$scratch/old/Relay.app"
  codesign --verify --strict --deep "$old"
  test "$(plutil -extract CFBundleShortVersionString raw "$old/Contents/Info.plist")" = 0.2.0
  python3 -B Tests/compatibility.py "$RELAY_WORKER" "$old"
  if [[ "${RELAY_BENCHMARK:-0}" == 1 ]]; then
    python3 -B Tests/perf.py "$RELAY_WORKER" "$old" --output "../Relay-performance-$(date +%Y%m%d-%H%M%S).json"
  fi
fi
echo 'Blood Drive release checks passed.'
