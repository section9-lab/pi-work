#!/bin/bash
# Format only newly added Swift files with the repository's .swift-format.
#
# Why only new files: the existing tree is not formatter-clean. Running
# swift-format across it would rewrite thousands of lines and destroy git
# blame. New files can start clean without that one-time cost.
#
#   scripts/format-new.sh                 # format added files vs origin/main
#   scripts/format-new.sh --check         # lint only, do not write
#   scripts/format-new.sh path/to/File.swift
#
# Set FORMAT_BASE to compare against a different branch.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="$ROOT/.swift-format"
cd "$ROOT"

check=0
if [ "${1:-}" = "--check" ]; then
    check=1
    shift
fi

if ! command -v xcrun >/dev/null 2>&1; then
    echo "format-new: 找不到 xcrun；需要 Xcode command line tools。" >&2
    exit 1
fi

files=()
if [ "$#" -gt 0 ]; then
    files=("$@")
else
    base="${FORMAT_BASE:-origin/main}"
    if git rev-parse --verify --quiet "$base" >/dev/null 2>&1; then
        while IFS= read -r file; do
            files+=("$file")
        done < <(git diff --name-only --diff-filter=A "$base"...HEAD -- '*.swift')
    fi
    while IFS= read -r file; do
        files+=("$file")
    done < <(git diff --cached --name-only --diff-filter=A -- '*.swift')
    while IFS= read -r file; do
        files+=("$file")
    done < <(git diff --name-only --diff-filter=A -- '*.swift')
    # --check is used by CI/check-local and must only judge files git knows
    # about; an unrelated untracked file should not fail the gate. Formatting
    # mode includes untracked files so a developer can format a new file before
    # staging it.
    if [ "$check" = "0" ]; then
        while IFS= read -r file; do
            files+=("$file")
        done < <(git ls-files --others --exclude-standard -- '*.swift')
    fi
fi

if [ "${#files[@]}" -eq 0 ]; then
    echo "format-new: 没有新增的 Swift 文件。"
    exit 0
fi

selected=()
for file in "${files[@]}"; do
    case "$file" in
        PiWork/*|PiWorkTests/*)
            if [ -f "$file" ]; then
                selected+=("$file")
            fi
            ;;
    esac
done

if [ "${#selected[@]}" -eq 0 ]; then
    echo "format-new: 没有新增的 Swift 文件。"
    exit 0
fi

if [ "$check" = "1" ]; then
    xcrun swift-format lint --strict --configuration "$CONFIG" "${selected[@]}"
else
    xcrun swift-format format --in-place --configuration "$CONFIG" "${selected[@]}"
    echo "format-new: 已格式化 ${#selected[@]} 个新增文件。"
fi
