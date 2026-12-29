#!/bin/bash
# This variant accepts a synthetic provider and must never ship.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v blood >/dev/null || export PATH="$HOME/.blood/bin:$PATH"
dst="$(cd "$1" && pwd -P)"
test -f "$2"
test -z "$(ls -A "$dst")" || { echo 'Use an empty temporary folder.' >&2; exit 1; }
if [[ "$dst" == *'.app/'* || "$dst" == *'.app' ]]; then echo 'Use a temporary folder outside any app.' >&2; exit 1; fi
export SDKROOT="$(xcrun --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET=26.0
(
  cd Core
  blood check
  blood test
  blood build relaycore --emit staticlib --emit-header "$dst/RelayCore.h" -o "$dst/core.a"
)
clang -Wall -Wextra -Werror -mmacosx-version-min=26.0 -O3 -I"$dst" -c Worker/Native.c -o "$dst/Native.o"
swiftc -swift-version 5 -target arm64-apple-macos26.0 -O -whole-module-optimization -j 2 \
    -parse-as-library -DTESTING -I "$dst" -import-objc-header Worker/Native.h Worker/*.swift \
    "$dst/Native.o" "$dst/core.a" -larchive -o "$dst/relay-worker"
cp -X "$2" "$dst/rclone"
echo "2df35883a035955af402df7fde370abf214f926f7f35506ec7d7e65736bbbead  $dst/rclone" | shasum -a 256 -c -
