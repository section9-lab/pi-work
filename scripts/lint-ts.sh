#!/bin/bash
# Run the Agent Host TypeScript linters the way the hooks and CI do.
#
#   scripts/lint-ts.sh                 staged .ts files (what pre-commit runs)
#   scripts/lint-ts.sh all             whole AgentHost (what CI runs)
#   scripts/lint-ts.sh files a b       explicit files (repo-relative)
#   scripts/lint-ts.sh fix [files]     safe auto-fixes (Biome lint --write)
#   scripts/lint-ts.sh format-new      format only files added vs origin/main
#   scripts/lint-ts.sh format-new --check
#
# Two tools, two jobs:
#   - Biome: formatting + cheap correctness/style rules (fast, one binary).
#   - ESLint + typescript-eslint: type-aware rules (floating promises,
#     exhaustive switches, double assertions, readonly fields).
#
# Formatting is intentionally scoped to NEW files, mirroring scripts/format-new.sh:
# the existing tree is not formatter-clean and reformatting it would destroy blame.
#
# Missing tooling is not an error by default (a fresh clone should still commit);
# set LINT_REQUIRED=1 to enforce it. CI and scripts/check-local.sh do that.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST="$ROOT/AgentHost"
cd "$HOST"

if [ ! -x node_modules/.bin/biome ] || [ ! -x node_modules/.bin/eslint ]; then
  echo "lint-ts: AgentHost/node_modules 缺少 biome 或 eslint（先在 AgentHost 跑 bun install），已跳过。" >&2
  if [ "${LINT_REQUIRED:-0}" = "1" ]; then
    echo "lint-ts: LINT_REQUIRED=1，按失败处理。" >&2
    exit 1
  fi
  exit 0
fi

BIOME="node_modules/.bin/biome"
ESLINT="node_modules/.bin/eslint"

mode="${1:-staged}"
if [ "$#" -gt 0 ]; then shift; fi

# Accept repo-relative paths and turn them into paths relative to AgentHost.
rel() {
  local file="$1"
  case "$file" in
    AgentHost/*) printf '%s\n' "${file#AgentHost/}" ;;
    *) printf '%s\n' "$file" ;;
  esac
}

lint_biome() {
  "$BIOME" lint "$@"
}

lint_eslint() {
  # ESLint only type-checks src/ and tests/ (scripts/ is not in tsconfig).
  local -a checked=()
  for file in "$@"; do
    case "$file" in
      src|tests|src/*|tests/*) checked+=("$file") ;;
    esac
  done
  if [ "${#checked[@]}" -gt 0 ]; then
    "$ESLINT" "${checked[@]}"
  fi
}

staged_files() {
  while IFS= read -r file; do
    case "$file" in
      AgentHost/*.ts|AgentHost/*/*.ts|AgentHost/*/*/*.ts)
        if [ -f "$ROOT/$file" ]; then
          printf '%s\n' "$(rel "$file")"
        fi
        ;;
    esac
  done < <(git -C "$ROOT" diff --cached --name-only --diff-filter=ACMR -- 'AgentHost/**/*.ts')
}

case "$mode" in
  all)
    lint_biome src tests scripts
    lint_eslint src tests
    ;;
  files)
    if [ "$#" -eq 0 ]; then
      exit 0
    fi
    files=()
    for file in "$@"; do files+=("$(rel "$file")"); done
    lint_biome "${files[@]}"
    lint_eslint "${files[@]}"
    ;;
  staged)
    files=()
    while IFS= read -r file; do files+=("$file"); done < <(staged_files)
    if [ "${#files[@]}" -eq 0 ]; then
      exit 0
    fi
    lint_biome "${files[@]}"
    lint_eslint "${files[@]}"
    ;;
  fix)
    if [ "$#" -gt 0 ]; then
      files=()
      for file in "$@"; do files+=("$(rel "$file")"); done
      lint_biome --write "${files[@]}"
      lint_eslint --fix "${files[@]}"
      exit 0
    fi
    lint_biome --write src tests scripts
    lint_eslint --fix src tests
    ;;
  format-new)
    check=0
    if [ "${1:-}" = "--check" ]; then check=1; fi
    base="${FORMAT_BASE:-origin/main}"
    git -C "$ROOT" rev-parse --verify --quiet "$base" >/dev/null 2>&1 || {
      echo "lint-ts: 没有 $base，跳过新文件格式检查。"
      exit 0
    }
    added=()
    while IFS= read -r file; do
      case "$file" in
        AgentHost/src/*.ts|AgentHost/tests/*.ts|AgentHost/scripts/*.ts)
          if [ -f "$ROOT/$file" ]; then added+=("$(rel "$file")"); fi
          ;;
      esac
    done < <(git -C "$ROOT" diff --name-only --diff-filter=A "$base"...HEAD -- 'AgentHost/**/*.ts')
    if [ "${#added[@]}" -eq 0 ]; then
      echo "lint-ts: 没有新增的 TypeScript 文件。"
      exit 0
    fi
    if [ "$check" = "1" ]; then
      "$BIOME" format "${added[@]}"
    else
      "$BIOME" format --write "${added[@]}"
      echo "lint-ts: 已格式化 ${#added[@]} 个新增文件。"
    fi
    ;;
  *)
    echo "usage: scripts/lint-ts.sh [staged|all|files <paths...>|fix [paths...]|format-new [--check]]" >&2
    exit 2
    ;;
esac
