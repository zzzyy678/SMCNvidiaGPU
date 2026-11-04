#!/bin/bash
# Build and install the nvidia-smi compatible command into /usr/local/bin.
#
#   sudo ./install.sh            build + install to /usr/local/bin/nvidia-smi
#   sudo ./install.sh --uninstall
#
# The menu bar app already carries the same command, so this script is only for people
# who want it without installing the app. Needs the Command Line Tools (clang).
set -euo pipefail
cd "$(dirname "$0")"

TARGET=/usr/local/bin/nvidia-smi

if [ "${1:-}" = "--uninstall" ]; then
    rm -f "$TARGET"
    echo "removed $TARGET"
    exit 0
fi

if ! command -v clang >/dev/null 2>&1; then
    echo "clang not found. Install the Command Line Tools: xcode-select --install" >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo: sudo ./install.sh" >&2
    exit 1
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
clang -O2 -o "$TMP/nvidia-smi" nvidia-smi.c \
    -framework IOKit -framework CoreFoundation -framework CoreGraphics
install -m 755 "$TMP/nvidia-smi" "$TARGET"
echo "installed $TARGET  ($("$TARGET" -V))"
