#!/bin/sh
# Installs trackpad-symphony without cloning the repository:
#   curl -fsSL https://raw.githubusercontent.com/Cutaiar/trackpad-symphony/main/install.sh | sh
set -e

fail() { printf '\ntrackpad-symphony install: %s\n\n' "$1" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "macOS only"
[ "$(uname -m)" = "arm64" ] || fail "modern Apple Silicon Macs only"
{ xcode-select -p >/dev/null 2>&1 && command -v swiftc >/dev/null 2>&1; } || fail "install Xcode or Command Line Tools first: xcode-select --install"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "downloading trackpad-symphony…"
curl -fsSL "https://github.com/Cutaiar/trackpad-symphony/archive/refs/heads/main.tar.gz" -o "$tmp/source.tar.gz" || fail "download failed"
tar -xzf "$tmp/source.tar.gz" -C "$tmp"

cd "$tmp/trackpad-symphony-main"
echo "building…"
./build.sh

dest="$HOME/.local/bin"
mkdir -p "$dest"
cp trackpad-symphony "$dest/trackpad-symphony"
chmod +x "$dest/trackpad-symphony"

echo "installed $dest/trackpad-symphony"
case ":$PATH:" in
    *":$dest:"*) ;;
    *) echo "note: add this to your shell profile if the command is not found: export PATH=\"$dest:\$PATH\"" ;;
esac
echo "run: trackpad-symphony --help"
