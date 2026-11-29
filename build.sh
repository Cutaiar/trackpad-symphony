#!/bin/sh
# Builds trackpad-symphony for Apple Silicon and Intel Macs.
set -e
cd "$(dirname "$0")"

[ "$(uname -s)" = "Darwin" ] || { echo "trackpad-symphony builds on macOS only"; exit 1; }
command -v swiftc >/dev/null 2>&1 || { echo "install Xcode or the Command Line Tools first"; exit 1; }

mkdir -p build
echo "building for Apple Silicon…"
swiftc -O -target arm64-apple-macos12 trackpad-symphony.swift -o build/trackpad-symphony-arm64

echo "building for Intel…"
if ! swiftc -O -target x86_64-apple-macos12 trackpad-symphony.swift -o build/trackpad-symphony-x86_64 2>/dev/null; then
    echo "  Intel macOS 12 needs full Xcode; falling back to macOS 13+ for Intel"
    swiftc -O -target x86_64-apple-macos13 trackpad-symphony.swift -o build/trackpad-symphony-x86_64
fi

lipo -create build/trackpad-symphony-arm64 build/trackpad-symphony-x86_64 -output build/trackpad-symphony
codesign -s - -f build/trackpad-symphony 2>/dev/null || true
mv -f build/trackpad-symphony trackpad-symphony
echo "built ./trackpad-symphony ($(lipo -archs trackpad-symphony))"
