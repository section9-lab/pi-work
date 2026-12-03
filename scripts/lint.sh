#!/bin/bash
# Run SwiftLint the way the git hooks and reviewers do.
#
#   scripts/lint.sh              staged Swift files (what pre-commit runs)
#   scripts/lint.sh all          the whole project (what CI/release run)
#   scripts/lint.sh files a b    explicit files
#   scripts/lint.sh baseline     rewrite scripts/lint-budget.json
#   scripts/lint.sh fix [files]  run SwiftLint's safe auto-fixes
#   scripts/lint.sh shadow RULE   measure a candidate rule without failing
#
# Grandfathered violations live in `scripts/lint-budget.json` and are counted per
# (rule, file) by `scripts/lint_gate.py`, not by SwiftLint's own `--baseline`.
# Size-based rules (file_length, type_body_length, …) report their violation at
# the last line and quote the measured size, so SwiftLint's baseline goes stale
# whenever a baselined file changes size — which is every commit on a large view.
# The count-based budget keeps the same promise without that drift.
#
# Missing SwiftLint is not an error by default (a fresh clone should still be
# able to commit); set LINT_REQUIRED=1 to enforce it. CI and release checks use
# scripts/install-swiftlint.sh so everyone runs the pinned version.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="$ROOT/.swiftlint.yml"
BUDGET="$ROOT/scripts/lint-budget.json"
GATE="$ROOT/scripts/lint_gate.py"
VERSION_FILE="$ROOT/.swiftlint-version"
if [ -f "$VERSION_FILE" ]; then
  SWIFTLINT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
  SWIFTLINT_VERSION="0.65.1"
fi
cd "$ROOT"

if [ -n "${SWIFTLINT_BIN:-}" ]; then
  SWIFTLINT="$SWIFTLINT_BIN"
elif [ -x "$ROOT/build/swiftlint-$SWIFTLINT_VERSION/swiftlint" ]; then
  SWIFTLINT="$ROOT/build/swiftlint-$SWIFTLINT_VERSION/swiftlint"
else
  SWIFTLINT="$(command -v swiftlint || true)"
fi

if [ -z "$SWIFTLINT" ] || [ ! -x "$SWIFTLINT" ]; then
  echo "lint: 找不到 swiftlint（brew install swiftlint，或跑 scripts/install-swiftlint.sh），已跳过。" >&2
  if [ "${LINT_REQUIRED:-0}" = "1" ]; then
    echo "lint: LINT_REQUIRED=1，按失败处理。" >&2
    exit 1
  fi
  exit 0
fi

ACTUAL_VERSION="$("$SWIFTLINT" version 2>/dev/null || true)"
if [ "$ACTUAL_VERSION" != "$SWIFTLINT_VERSION" ]; then
  echo "lint: 警告：当前 SwiftLint $ACTUAL_VERSION，仓库固定版本是 $SWIFTLINT_VERSION。" >&2
  if [ "${LINT_REQUIRED:-0}" = "1" ]; then
    echo "lint: 版本不一致会让预算数字漂移，按失败处理。" >&2
    exit 1
  fi
fi

mode="${1:-staged}"
if [ "$#" -gt 0 ]; then shift; fi

report="$(mktemp "${TMPDIR:-/tmp}/pi-work-lint.XXXXXX")"
trap 'rm -f "$report"' EXIT

# SwiftLint exits 2 as soon as it finds a serious violation, including the
# grandfathered ones, so the exit status cannot decide anything here. The gate
# reads the JSON report instead; a report that cannot be parsed fails loudly in
# lint_gate.py.
swiftlint_run() {
  set +e
  "$SWIFTLINT" lint --config "$CONFIG" --reporter json --output "$report" "$@" >/dev/null
  local status=$?
  set -e
  if [ ! -s "$report" ]; then
    echo "lint: SwiftLint 没有产出报告（exit $status），按失败处理。" >&2
    exit 1
  fi
}

case "$mode" in
  baseline)
    swiftlint_run
    python3 "$GATE" write --report "$report" --budget "$BUDGET" --root "$ROOT"
    ;;
  all)
    swiftlint_run
    python3 "$GATE" check --report "$report" --budget "$BUDGET" --root "$ROOT"
    ;;
  files)
    if [ "$#" -eq 0 ]; then
      exit 0
    fi
    swiftlint_run -- "$@"
    python3 "$GATE" check --partial --report "$report" --budget "$BUDGET" --root "$ROOT"
    ;;
  staged)
    # Lint the same set as `all`: the config's `included` paths. Explicit file
    # arguments bypass `included`, so staging a `scripts/*.swift` harness used
    # to fail the gate with violations that CI never reports.
    changed=()
    while IFS= read -r file; do
      case "$file" in
        PiWork/*|PiWorkTests/*)
          if [ -f "$file" ]; then
            changed+=("$file")
          fi
          ;;
      esac
    done < <(git diff --cached --name-only --diff-filter=ACMR -- '*.swift')
    if [ "${#changed[@]}" -eq 0 ]; then
      exit 0
    fi
    swiftlint_run -- "${changed[@]}"
    python3 "$GATE" check --partial --report "$report" --budget "$BUDGET" --root "$ROOT"
    ;;
  fix)
    if [ "$#" -gt 0 ]; then
      "$SWIFTLINT" lint --fix --config "$CONFIG" -- "$@"
      exit 0
    fi
    changed=()
    while IFS= read -r file; do
      case "$file" in
        PiWork/*|PiWorkTests/*)
          if [ -f "$file" ]; then
            changed+=("$file")
          fi
          ;;
      esac
    done < <(git diff --cached --name-only --diff-filter=ACMR -- '*.swift')
    if [ "${#changed[@]}" -eq 0 ]; then
      exit 0
    fi
    "$SWIFTLINT" lint --fix --config "$CONFIG" -- "${changed[@]}"
    ;;
  shadow)
    if [ "$#" -ne 1 ]; then
      echo "usage: scripts/lint.sh shadow <rule>" >&2
      exit 2
    fi
    swiftlint_run --only-rule "$1"
    python3 "$GATE" summary --report "$report" --root "$ROOT"
    ;;
  *)
    echo "usage: scripts/lint.sh [staged|all|baseline|files <paths...>|fix [paths...]|shadow <rule>]" >&2
    exit 2
    ;;
esac
