#!/usr/bin/env bash
# Regression suite for detect-state.sh's check-suite signals.
#
# Each case is a throwaway target in $TMP holding only a package.json (and, where the signal reads one, an empty script
# file), so the suite needs node and nothing else. The cases pin where the probe looks for the lanes: in `check`, one
# script down behind a lock wrapper, and inside an aggregate lane.

set -uo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/detect-state.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0

# <name> <scripts-members> [file...] — echoes the target dir. The members come without their braces: bash 3.2 brace-expands
# a `{a,b}` argument inside "$(…)" even when it is quoted there, and calls this once per member.
target() {
  local dir="$TMP/$1" file
  mkdir -p "$dir"
  printf '{"name":"t","private":true,"scripts":{%s}}\n' "$2" > "$dir/package.json"
  shift 2
  for file in "$@"; do
    mkdir -p "$dir/$(dirname "$file")"
    : > "$dir/$file"
  done
  printf '%s' "$dir"
}

t() { # <name> <target-dir> <KEY=value>...
  local name="$1" dir="$2" out want ok=1; shift 2
  out=$(bash "$SCRIPT" "$dir" 2>&1)
  for want in "$@"; do
    printf '%s\n' "$out" | grep -qx "$want" || ok=0
  done
  if [ "$ok" = 1 ]; then
    echo "  PASS  $name"; PASS=$((PASS+1))
  else
    echo "  FAIL  $name — want $*; got: $(printf '%s\n' "$out" | grep -E '^HAS_(CHECK|OUTPUT)' | tr '\n' ' ')"; FAIL=$((FAIL+1))
  fi
}

LANES='"check-biome":"biome check --write","check-clones":"node .claude/rules/check-clones.mjs","check-types":"turbo run check-types"'
WRAPPED='"check":"tools/scripts/check-locked.sh pnpm run check-unlocked"'

t "lanes in check itself" \
  "$(target flat "\"check\":\"run-p -c --aggregate-output check-types check-biome check-clones\",$LANES")" \
  HAS_CHECK_SUITE=true HAS_CHECK_CLONES=true HAS_CHECK_LOCK=false HAS_OUTPUT_WATCHDOG=false

t "lanes one script down, behind the lock wrapper" \
  "$(target wrapped "$WRAPPED,\"check-unlocked\":\"pnpm gen && run-p -c check-types check-biome check-clones\",$LANES" \
    tools/scripts/check-locked.sh)" \
  HAS_CHECK_SUITE=true HAS_CHECK_CLONES=true HAS_CHECK_LOCK=true

t "lanes inside an aggregate lane" \
  "$(target nested "$WRAPPED,\"check-unlocked\":\"run-p -c check-static check-types\",\"check-static\":\"run-p -c check-biome check-clones\",$LANES" \
    tools/scripts/check-locked.sh)" \
  HAS_CHECK_SUITE=true HAS_CHECK_CLONES=true HAS_CHECK_LOCK=true

t "a wrapper named in check whose script is missing is no lock" \
  "$(target nolockfile "$WRAPPED,\"check-unlocked\":\"run-p check-biome\",$LANES")" \
  HAS_CHECK_SUITE=true HAS_CHECK_LOCK=false

t "a sequential check is not the suite" \
  "$(target sequential "\"check\":\"pnpm check-biome && pnpm check-types\",$LANES")" \
  HAS_CHECK_SUITE=false HAS_CHECK_CLONES=false

t "a clone lane check never reaches is not wired" \
  "$(target unreached "\"check\":\"run-p check-types check-biome\",$LANES")" \
  HAS_CHECK_SUITE=true HAS_CHECK_CLONES=false

t "a lock wrapper kept outside tools/scripts" \
  "$(target elsewhere "\"check\":\"scripts/checks/check-locked.sh pnpm run check-unlocked\",\"check-unlocked\":\"run-p check-biome\",$LANES" \
    scripts/checks/check-locked.sh)" \
  HAS_CHECK_SUITE=true HAS_CHECK_LOCK=true

t "no check script at all" \
  "$(target nocheck "$LANES")" \
  HAS_CHECK_SUITE=false HAS_CHECK_CLONES=false HAS_CHECK_LOCK=false HAS_OUTPUT_WATCHDOG=false

t "a watchdog a script runs" \
  "$(target watchdog "\"check\":\"run-p check-biome\",\"test-storybook\":\"node tools/scripts/output-watchdog.mjs vitest run\",$LANES" \
    tools/scripts/output-watchdog.mjs)" \
  HAS_OUTPUT_WATCHDOG=true

t "a watchdog file no script runs" \
  "$(target idlewatchdog "\"check\":\"run-p check-biome\",$LANES" tools/scripts/output-watchdog.mjs)" \
  HAS_OUTPUT_WATCHDOG=false

echo ""
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
