#!/bin/bash
# Render the native SwiftUI gallery offscreen, using independent fake preferences and sample data.
set -euo pipefail
output="$1"
shift
mkdir -p "$output"
output=$(cd "$output" && pwd -P)
cd "$(dirname "$0")/.."
scratch=$(mktemp -d -t BloodDriveViews)
trap 'rm -r "$scratch"' EXIT
mkdir "$scratch/home"
for f in Relay.swift Coordinator.swift Desktop.swift UI/*.swift Tests/Render.swift; do
    sed -e 's/FileManager\.default\.homeDirectoryForCurrentUser/URL(fileURLWithPath:ProcessInfo.processInfo.environment["HOME"]!)/g' \
        -e 's/let prefs = UserDefaults\.standard/let prefs = UserDefaults(suiteName:"app.relayfiles.render."+UUID().uuidString)!/' "$f" > "$scratch/$(basename "$f")"
done
if grep -q -e 'FileManager.default.homeDirectoryForCurrentUser' -e 'let prefs = UserDefaults.standard' "$scratch/"*.swift; then exit 1; fi
swiftc -DTESTING -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library -j 2 "$scratch/"*.swift -o "$scratch/render"
HOME="$scratch/home" "$scratch/render" "$output" "$@"
