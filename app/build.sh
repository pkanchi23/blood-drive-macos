#!/bin/bash
# Build a signed release archive. No user settings are read by the build or copied into it.
set -euo pipefail
cd "$(dirname "$0")"
src="$PWD"
output="${1:-$src/../Blood-Drive-0.11.0.zip}"
if [[ "$(uname -m)" != arm64 ]]; then echo "Use an Apple silicon build host." >&2;exit 1;fi
command -v blood >/dev/null || export PATH="$HOME/.blood/bin:$PATH"
scratch=$(mktemp -d -t BloodDriveRelease)
trap 'rm -r "$scratch"' EXIT
export SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"
export MACOSX_DEPLOYMENT_TARGET=26.0
app="$scratch/Blood Drive.app"
bin="$app/Contents/MacOS"
res="$app/Contents/Resources"
mkdir -p "$bin" "$res/Licenses" "$scratch/BloodDrive.iconset"
cp -X Info.plist "$app/Contents/"
cp -X Blood-*.txt Blood-*.md COPYING.rclone rclone-dependencies.txt "$res/Licenses"
swift Icon.swift "$scratch/BloodDrive.iconset"
iconutil --convert icns "$scratch/BloodDrive.iconset" --output "$res/BloodDrive.icns"
transport="${RELAY_TRANSPORT:-$HOME/Applications/Blood Drive.app/Contents/MacOS/rclone}"
if [[ ! -f "$transport" && -z "${RELAY_TRANSPORT:-}" ]]; then transport="$HOME/Applications/Relay.app/Contents/MacOS/rclone"; fi
if [[ -f "$transport" ]]; then
  if [[ "$(lipo -archs "$transport")" == arm64 ]]; then
    cp -X "$transport" "$bin/rclone"
  else
    lipo "$transport" -thin arm64 -output "$bin/rclone"
  fi
  echo "2df35883a035955af402df7fde370abf214f926f7f35506ec7d7e65736bbbead  $bin/rclone" | shasum -a 256 -c -
else
  echo "Set RELAY_TRANSPORT to the rclone helper inside a verified Blood Drive or Relay bundle." >&2
  exit 1
fi
(
  cd Core
  blood check
  blood test
  blood build relaycore --emit staticlib --emit-header "$scratch/RelayCore.h" -o "$scratch/core.a"
)
clang -Wall -Wextra -Werror -mmacosx-version-min=26.0 -O3 -I"$scratch" -c Worker/Native.c -o "$scratch/Native.o"
flags=(-j 3 -swift-version 5 -O -whole-module-optimization -parse-as-library -target arm64-apple-macos26.0 -file-prefix-map "$src=Relay" -file-prefix-map "$scratch=Build")
swiftc "${flags[@]}" -I "$scratch" -import-objc-header Worker/Native.h Worker/*.swift "$scratch/Native.o" "$scratch/core.a" -larchive -o "$bin/relay-worker"
swiftc "${flags[@]}" Relay.swift Coordinator.swift Desktop.swift UI/*.swift -o "$bin/Blood Drive"
strip -x "$bin/relay-worker" "$bin/Blood Drive"
for tool in rclone relay-worker;do codesign --force --sign - "$bin/$tool";done
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=1 "$app"
"$bin/rclone" version
ditto -c -k --norsrc --keepParent "$app" "$scratch/BloodDrive.zip"
mkdir "$scratch/check"
ditto -x -k "$scratch/BloodDrive.zip" "$scratch/check"
codesign --verify --deep --strict "$scratch/check/Blood Drive.app"
mv "$scratch/BloodDrive.zip" "$output"
echo "Verified $output"
