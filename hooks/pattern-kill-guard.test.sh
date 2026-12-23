#!/usr/bin/env bash
# Regression harness for pattern-kill-guard.sh: feeds Bash tool commands through the hook from a worktree and a main-checkout
# cwd and asserts BLOCK/ALLOW.
#
# The commands are the shapes agents actually sent. The ALLOW half matters as much: a kill scoped to the session's own worktree,
# a kill by pid or group, and every command that only mentions pkill must never be refused.
#
# GROW THIS SUITE, NEVER PRUNE IT — same contract as its hook siblings.

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

PASS=0
FAIL=0
REPO=$(mktemp -d "${TMPDIR:-/tmp}/pattern-kill-guard.XXXXXX")
REPO=$(cd "$REPO" && pwd -P)
trap 'rm -rf "$REPO"' EXIT
git -C "$REPO" init -q
WT="$REPO/.claude/worktrees/pl-12-export"
mkdir -p "$WT/apps/app" "$REPO/.claude/worktrees/pl-99-other"

t() { # want desc cwd command
  local want="$1" desc="$2" cwd="$3" cmd="$4" out rc got
  out=$(jq -n --arg c "$cmd" --arg d "$cwd" '{cwd:$d, tool_input:{command:$c}}' | ./pattern-kill-guard.sh 2>&1)
  rc=$?
  got=$([[ $rc -eq 2 ]] && echo BLOCK || echo ALLOW)
  if [[ "$got" == "$want" ]]; then
    PASS=$((PASS + 1)); printf '  ok   %-6s %s\n' "$got" "$desc"
  else
    FAIL=$((FAIL + 1)); printf '  FAIL want=%s got=%s  %s\n       %s\n' "$want" "$got" "$desc" "$(head -1 <<<"$out")"
  fi
}

echo "pattern-kill-guard.sh —"
echo "  must BLOCK:"
t BLOCK "1 a sibling's quality gate"         "$WT" 'pkill -f "pnpm check"'
t BLOCK "2 two relative script names"        "$WT" 'pkill -f "run-muts.mjs" ; pkill -f "vitest.mut.config.ts"'
t BLOCK "3 a relative wait script"           "$WT" 'pkill -f "tmp/wait-check.sh"'
t BLOCK "4 a bare tool name"                 "$WT" 'pkill -f vitest'
t BLOCK "5 the polling idiom itself"         "$WT" 'pkill -f "until grep -q"'
t BLOCK "6 by exact name"                    "$WT" 'pkill -x yes'
t BLOCK "7 killall"                          "$WT" 'killall node'
t BLOCK "8 kill \$(pgrep)"                   "$WT" 'kill $(pgrep -f vitest)'
t BLOCK "9 kill \"\$(pgrep)\" quoted"        "$WT" 'kill -9 "$(pgrep -f vitest)"'
t BLOCK "10 kill \`pgrep\`"                  "$WT" 'kill `pgrep -f vitest`'
t BLOCK "11 pgrep | xargs kill"              "$WT" 'pgrep -f vitest | xargs kill'
t BLOCK "12 pgrep | head | xargs -r kill -9" "$WT" 'pgrep -f vitest | head -3 | xargs -r kill -9'
t BLOCK "13 after another statement"         "$WT" 'sleep 1; sudo pkill -9 -f vitest || true'
t BLOCK "14 inside a branch"                 "$WT" 'if [ -f tmp/x ]; then pkill -f vitest; fi'
t BLOCK "15 a scoped one, then an unscoped"  "$WT" 'pkill -f "pl-12-export.*vitest"; pkill -f vitest'
t BLOCK "16 another worktree's name"         "$WT" 'pkill -f "pl-99-other.*vitest"'
t BLOCK "17 a longer name than this one"     "$WT" 'pkill -f "xpl-12-export.*vitest"'
t BLOCK "18 the main root from a worktree"   "$WT" "pkill -f '$REPO.*vitest'"
t BLOCK "19 a sibling's path from main"      "$REPO" "pkill -f \"$REPO/.claude/worktrees/pl-99-other/x\""
t BLOCK "20 the repo's basename from main"   "$REPO" "pkill -f '$(basename "$REPO").*vitest'"
t BLOCK "21 no cwd in the payload"           "" 'pkill -f vitest'
t BLOCK "42 after a lone &"                  "$WT" 'sleep 1 & pkill -f vitest'
t BLOCK "43 a sibling extending this name"   "$WT" 'pkill -f "pl-12-export-v2.*vitest"'
t BLOCK "44 a signal name ending in P"       "$WT" 'pkill -HUP vitest'
t BLOCK "45 a pattern that contains -P"      "$WT" 'pkill -f "next dev -P 3000"'
t BLOCK "46 killall -l (known residual)"     "$WT" 'killall -l'
t BLOCK "47 a liveness probe (residual)"     "$WT" 'kill -0 $(pgrep -f vitest)'
t BLOCK "57 a signal name starting with P"   "$WT" 'pkill -PIPE vitest'
t BLOCK "58 another"                         "$WT" 'pkill -PROF vitest'
t BLOCK "59 a signal name starting with F"   "$WT" 'pkill -FPE vitest'
t BLOCK "60 behind if"                       "$WT" 'if pkill -f vitest; then echo gone; fi'
t BLOCK "61 behind !"                        "$WT" '! pkill -f vitest'
t BLOCK "62 behind while !"                  "$WT" 'while ! pkill -f vitest; do sleep 1; done'
t BLOCK "63 behind an assignment"            "$WT" 'LC_ALL=C pkill -f vitest'
t BLOCK "64 behind a quoted assignment"      "$WT" 'A="x y" B=$(date +%s) pkill -f vitest'
t BLOCK "65 behind time"                     "$WT" 'time pkill -f vitest'
t BLOCK "66 behind env and its operands"     "$WT" 'env -u FOO BAR=1 pkill -f vitest'
t BLOCK "67 behind command"                  "$WT" 'command pkill -f vitest'
t BLOCK "68 behind nohup"                    "$WT" 'nohup pkill -f vitest &'
t BLOCK "69 behind exec"                     "$WT" 'exec pkill -f vitest'
t BLOCK "70 sudo with a flag"                "$WT" 'sudo -n pkill -f vitest'
t BLOCK "71 sudo with an operand"            "$WT" 'sudo -u root pkill -f vitest'
t BLOCK "72 by another absolute path"        "$WT" '/bin/pkill -f vitest'
t BLOCK "73 a prefixed killall"              "$WT" 'if killall node; then :; fi'
t BLOCK "74 a prefixed kill \$(pgrep)"       "$WT" 'sudo -n kill $(command pgrep -f vitest)'
t BLOCK "75 a prefixed pgrep | xargs kill"   "$WT" 'if /bin/pgrep -f vitest | xargs kill; then :; fi'

echo "  must ALLOW:"
t ALLOW "22 this worktree's name"            "$WT" 'pkill -f "pl-12-export.*vitest"'
t ALLOW "23 its name after a heredoc"        "$WT" $'python3 - <<\'PY\'\nprint("x")\nPY\ncd ../../.. && pkill -f "pl-12-export.*vitest"'
t ALLOW "24 its path below the name"         "$WT" "pkill -f 'worktrees/pl-12-export/node_modules/.pnpm/vitest@5.0.5.*/dist/workers/forks.js'"
t ALLOW "25 from a nested cwd"               "$WT/apps/app" 'pkill -f "pl-12-export/node_modules.*vitest"'
t ALLOW "26 its absolute path"               "$WT" "pkill -f \"$WT\""
t ALLOW "27 the checkout's own path"         "$REPO" "pkill -f '$REPO/node_modules/.bin/vitest'"
t ALLOW "28 children of a pid"               "$WT" 'pkill -P 123'
t ALLOW "29 a process group"                 "$WT" 'pkill -TERM -g 4567'
t ALLOW "30 kill by group"                   "$WT" 'kill -- -4567'
t ALLOW "31 kill by pid"                     "$WT" 'kill 3154 29998'
t ALLOW "32 a scoped kill \$(pgrep)"         "$WT" 'kill $(pgrep -f "pl-12-export.*vitest")'
t ALLOW "33 children fed to kill"            "$WT" 'pgrep -P 123 | xargs kill'
t ALLOW "34 list without killing"            "$WT" 'pgrep -fl vitest'
t ALLOW "35 list, then kill a pid"           "$WT" 'pgrep -fl vitest; kill 3154'
t ALLOW "36 a grep pattern"                  "$WT" "grep -E 'pkill|killall' f"
t ALLOW "37 a search argument"               "$WT" 'rg pkill'
t ALLOW "38 quoted prose"                    "$WT" 'echo "pkill -f x"'
t ALLOW "39 which"                           "$WT" 'which pkill'
t ALLOW "40 a heredoc body"                  "$WT" $'cat > tmp/n.md <<EOF\npkill -f x\nEOF'
t ALLOW "41 no pattern tool"                 "$WT" 'ls -la && pnpm check'
t ALLOW "48 children of a quoted variable"   "$WT" 'pkill -P "$pid"'
t ALLOW "49 children of the last job"        "$WT" 'pkill -P $!'
t ALLOW "50 children of a pid from a file"   "$WT" 'pkill -P $(cat tmp/dev.pid)'
t ALLOW "51 the same in backticks"           "$WT" 'pkill -P `cat tmp/dev.pid`'
t ALLOW "52 a group in a variable"           "$WT" 'pkill -TERM -g "$pgid"'
t ALLOW "53 a pidfile"                       "$WT" 'pkill -F tmp/dev.pid'
t ALLOW "54 a signal, then children"         "$WT" 'pkill -HUP -P "$pid"'
t ALLOW "55 children listed for kill"        "$WT" 'kill $(pgrep -P "$pid")'
t ALLOW "56 children piped to kill"          "$WT" 'pgrep -P $! | xargs kill'
t ALLOW "76 a lookup, not a run"             "$WT" 'command -v pkill >/dev/null && echo yes'
t ALLOW "77 a value that names it"           "$WT" 'TOOL=pkill; echo "$TOOL"'
t ALLOW "78 env read for the word"           "$WT" 'env | grep pkill'
t ALLOW "79 a prefixed, scoped kill"         "$WT" 'if pkill -f "pl-12-export.*vitest"; then echo gone; fi'
t ALLOW "80 a prefixed list"                 "$WT" 'if pgrep -f vitest; then echo up; fi'
t ALLOW "81 -PIPE to children of a pid"      "$WT" 'pkill -PIPE -P 123'
t ALLOW "82 -P with its pid attached"        "$WT" 'pkill -P123'
t ALLOW "83 sudo by pid"                     "$WT" 'sudo -n kill 3154'

# A prefix run that ends in no kill must fail fast: the hook sits in front of every Bash call.
long=$(printf 'A=$(x) %.0s' $(seq 1 400))"env $(printf -- '-u X B=1 %.0s' $(seq 1 400))true # pkill"
SECONDS=0
t ALLOW "84 a long prefix run, no kill"      "$WT" "$long"
if [[ $SECONDS -le 3 ]]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "  FAIL case 84 took ${SECONDS}s"; fi

out=$(jq -n --arg d "$WT" '{cwd:$d, tool_input:{command:"pkill -f vitest"}}' | ./pattern-kill-guard.sh 2>&1)
if grep -qF '`pkill -f vitest`' <<<"$out" && grep -qF "\`pl-12-export\` or path \`$WT\`" <<<"$out" && grep -qF 'write $! to' <<<"$out"; then
  PASS=$((PASS + 1)); echo "  ok   the refusal names the command, this worktree and the pid route"
else
  FAIL=$((FAIL + 1)); printf '  FAIL refusal text:\n%s\n' "$out"
fi

echo
echo "  $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
