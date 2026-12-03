#!/bin/bash
# Install the pinned SwiftLint binary used by CI and local checks.
#
# Pinning matters: the budget in scripts/lint-budget.json is a count per
# (rule, file). A different SwiftLint release can change how many violations a
# file reports, which would make the budget look stale for no code change.
#
#   scripts/install-swiftlint.sh
#
# The binary is cached under build/ (already gitignored) and its path is
# printed on stdout, so callers can use:
#
#   SWIFTLINT_BIN="$(scripts/install-swiftlint.sh)" scripts/lint.sh all
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/.swiftlint-version")"
DEST="$ROOT/build/swiftlint-$VERSION"
BIN="$DEST/swiftlint"
URL="https://github.com/realm/SwiftLint/releases/download/$VERSION/portable_swiftlint.zip"
SHA256="c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0"

if [ "$(uname -s)" != "Darwin" ]; then
    echo "install-swiftlint: 只支持 macOS（portable_swiftlint.zip 是 Mach-O universal binary）。" >&2
    exit 1
fi

if [ -x "$BIN" ]; then
    actual="$("$BIN" version 2>/dev/null || true)"
    if [ "$actual" = "$VERSION" ]; then
        echo "$BIN"
        exit 0
    fi
fi

tmp="$(mktemp -d "${TMPDIR:-/tmp}/swiftlint.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

echo "install-swiftlint: downloading SwiftLint $VERSION" >&2
curl -fsSL --retry 3 --retry-delay 2 -o "$tmp/swiftlint.zip" "$URL"
echo "$SHA256  $tmp/swiftlint.zip" | shasum -a 256 -c - >/dev/null

unzip -q "$tmp/swiftlint.zip" -d "$tmp"
mkdir -p "$DEST"
install -m 0755 "$tmp/swiftlint" "$BIN"

actual="$("$BIN" version)"
if [ "$actual" != "$VERSION" ]; then
    echo "install-swiftlint: 下载到的版本是 $actual，期望 $VERSION。" >&2
    exit 1
fi

echo "$BIN"
