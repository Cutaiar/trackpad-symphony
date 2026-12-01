#!/bin/sh
# Builds trackpad-symphony for modern Apple Silicon Macs.
set -e
cd "$(dirname "$0")"

[ "$(uname -s)" = "Darwin" ] || { echo "trackpad-symphony builds on macOS only"; exit 1; }
[ "$(uname -m)" = "arm64" ] || { echo "this build targets modern Apple Silicon Macs"; exit 1; }
command -v swiftc >/dev/null 2>&1 || { echo "install Xcode or the Command Line Tools first"; exit 1; }

mkdir -p build
echo "building for Apple Silicon…"
swiftc -O -target arm64-apple-macos12 trackpad-symphony.swift -o build/trackpad-symphony
codesign -s - -f build/trackpad-symphony 2>/dev/null || true
mv -f build/trackpad-symphony trackpad-symphony
echo "built ./trackpad-symphony"
