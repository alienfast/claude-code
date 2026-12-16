#!/usr/bin/env bash
# Regression harness for secret-print-guard.sh. Feeds both surfaces, Bash (.tool_input.command) and Read (.tool_input.file_path),
# with a cwd, and asserts BLOCK/ALLOW plus which refusal was printed.
#
# The BLOCK commands are the 2026-12-15 basefund fleet's own, worktree paths replaced by the fixture checkout: each one put a live
# value, or a whole environment, into a transcript. The ALLOW half is the same sessions' masked reads and listings, which the
# guard must leave alone: an earlier draft read `sed -E "$mask"` and `awk '{print $2}'` as leaks. Before widening a pattern,
# replay a fleet's commands through the hook and read every block.
#
# GROW THIS SUITE, NEVER PRUNE IT — same contract as its hook siblings.

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
export MSYS_NO_PATHCONV=1 SECRET_GUARD_OS=Darwin

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/repo/tools" "$WORK/repo/apps/api" "$WORK/plain"
echo 'DUMMY_KEY=not-a-secret' > "$WORK/repo/.env.local"

# Every case is bounded, and the bound kills the hook's whole process group: an analyzer that never returns must read as a FAIL
# (rc=124), not hang the suite or leave a python spinning after it.
bounded() {
  perl -e '$p = fork; if (!$p) { setpgrp(0, 0); exec @ARGV } $SIG{ALRM} = sub { kill "KILL", -$p }; alarm 20; waitpid $p, 0;
           exit($? & 127 ? 124 : $? >> 8)' "$@"
}

run_case() { # want desc json
  local want="$1" desc="$2" json="$3" out rc got
  out=$(printf '%s' "$json" | bounded ./secret-print-guard.sh 2>&1)
  rc=$?
  got=ALLOW
  if [[ $rc -eq 2 ]]; then
    case "$out" in
      *"values in a machine's .env.local"*) got=ENV ;;
      *"tracing a script"*) got=TRACE ;;
      *"process listing"*) got=PROCESS ;;
      *) got=BLOCK-UNNAMED ;;
    esac
  elif [[ $rc -ne 0 || -n "$out" ]]; then
    got="rc=$rc"
  fi
  if [[ "$got" == "$want" ]]; then
    PASS=$((PASS + 1)); printf '  ok   %-7s %s\n' "$got" "$desc"
  else
    FAIL=$((FAIL + 1)); printf '  FAIL want=%s got=%s  %s\n' "$want" "$got" "$desc"
  fi
}
tb() { run_case "$1" "$2" "$(jq -n --arg c "$3" --arg d "${4:-$WORK/repo}" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')"; }
tr_() { run_case "$1" "$2" "$(jq -n --arg p "$3" '{tool_name:"Read",tool_input:{file_path:$p}}')"; }

echo "secret-print-guard.sh —"
echo "  .env.local, must BLOCK:"
tb ENV "1 plain cat after another command"          "sed -n 399,435p .claude/rules/environments.md; cat .env.local"
tb ENV "2 cat into head"                            "cat .env.local 2>/dev/null | head -20"
tb ENV "3 a width cut still shows the value"        "sed -n '28,36p' .env.local | cut -c1-60; ls -la .env.local"
tb ENV "4 another checkout's copy"                  "cat /w/.claude/worktrees/bf-1/.env.local"
tb ENV "5 quoted path"                              'cat "$PWD/.env.local"'
tb ENV "6 inside a command substitution"            'echo "$(cat .env.local)"'
tb ENV "7 sed that keeps only the value"            "sed -n '34s/^[^=]*=//p' .env.local"
tb ENV "8 a split that prints the value field"      "cat .env.local | awk -F= '{print \$2}'"
tb ENV "9 a named .local variant"                   "head -5 .env.development.local"
tb ENV "10 a diff of two copies"                    "diff .env.local ../main/.env.local"
tr_ ENV "11 the Read tool"                          "/w/.claude/worktrees/bf-3446/.env.local"

echo "  .env.local, must ALLOW:"
tb ALLOW "12 names only"                            "cut -d= -f1 .env.local"
tb ALLOW "13 masked lines"                          "sed -n 28,36p .env.local | sed -E 's/(=).{6,}/\\1<redacted>/'"
tb ALLOW "14 one sed that masks"                    "sed -E 's/^([^=]{1,40})=.*/\\1=<masked>/' .env.local"
tb ALLOW "15 names through cut"                     "sed -n '33,34p' .env.local | cut -d= -f1"
tb ALLOW "16 masks held in a variable"              "sed -n '28,36p' .env.local | sed -E \"\$mask\" | cat -n"
tb ALLOW "17 lengths only"                          "awk '{split(\$0,a,\"=\"); print NR\": \"a[1]\" \"length(\$0)}' .env.local"
tb ALLOW "18 one setting by name"                   "grep STACK_SLOT .env.local"
tb ALLOW "19 edit in place"                         "sed -i '' -E '33,34s/^/# /' .env.local"
tb ALLOW "20 metadata"                              "ls -la .env.local; wc -l .env.local; cmp .env.local ../x/.env.local; git check-ignore -v .env.local"
tb ALLOW "21 copy"                                  "cp ../main/.env.local .env.local"
tb ALLOW "22 the value as a search pattern, counted" 'echo "lines: $(sed -n "34s/^[^=]*=//p" .env.local | grep -cF -f - tmp/check.out)"'
tb ALLOW "23 the committed .env"                    "cat .env"
tb ALLOW "24 prose in a commit message"             "git commit -m \"never cat .env.local | head\""
tb ALLOW "25 prose in a heredoc body"               "$(printf 'cat > tmp/n.md <<%sEOF%s\ncat .env.local\npgrep -fl rspec\nEOF' "'" "'")"
tr_ ALLOW "26 Read of the committed .env"           "/w/.env"
tr_ ALLOW "27 Read of a file about it"              "/w/doc/env.local.md"

echo "  shell trace, must BLOCK:"
tb TRACE "28 trace into tail"                       "STACK_SLOT=4 bash -x ./tools/compose start_db 2>&1 | tail -15"
tb TRACE "29 trace into a file read afterwards"     "STACK_SLOT=8 bash -x ./tools/compose start_db >| tmp/startdb.x 2>&1; tail -15 tmp/startdb.x | cut -c1-250"
tb TRACE "30 from a subdirectory, after a cd"       "cd $WORK/repo/apps/api && bash -ex ./ci db_setup" "$WORK/plain"
tb TRACE "31 long option"                           "timeout 60 bash -o xtrace ./tools/compose start_db"
tb TRACE "32 masked stdout, unmasked stderr"        "bash -x ./tools/compose start_db | sed -E 's/=.*/=<redacted>/'"

echo "  shell trace, must ALLOW:"
tb ALLOW "33 masked trace"                          "bash -x ./tools/compose start_db 2>&1 | sed -E 's/=.*/=<redacted>/' | tail -15"
tb ALLOW "34 no .env.local in the checkout"         "bash -x hooks/foo.sh" "$WORK/plain"
tb ALLOW "35 a syntax check"                        "bash -n tools/compose && zsh tmp/x.sh -x"
tb ALLOW "36 an ordinary run"                       "STACK_SLOT=4 ./tools/compose start_db >| tmp/start.out 2>&1; tail -5 tmp/start.out"

echo "  process listing, must BLOCK:"
tb PROCESS "37 pgrep -fl rspec"                     "date; pgrep -fl rspec | head; tail -5 tmp/r2.out | cut -c1-200"
tb PROCESS "38 separate flags and an alternation"   "pgrep -f -l 'bf-956.*rspec|rspec.*spec/' | head -5"
tb PROCESS "39 ps filtered to a Ruby process"       "ps -axo pid,etime,command | grep -E 'run_rspec|bin/rspec' | grep -v grep | cut -c1-160"
tb PROCESS "40 ps aux filtered the same way"        "ps aux | grep -E \"rspec|pnpm check\" | grep -v grep | head -3"
tb PROCESS "41 the whole table, unfiltered"         "ps -Ao pcpu,etime,command -r | head -12 | cut -c1-170"

echo "  process listing, must ALLOW:"
tb ALLOW "42 pids"                                  "pgrep -f rspec; pgrep -f 'ci run_rspec' | wc -l"
tb ALLOW "43 environment cut off"                   "pgrep -fl rspec | sed -E 's/ [A-Za-z_][A-Za-z0-9_]*=.*//'"
tb ALLOW "44 executable names"                      "ps -axo pid,pcpu,etime,comm | sort -k2 -rn | head"
tb ALLOW "45 a filter that names no Ruby process"   "ps aux | grep '[n]ext-server' | head -3; pgrep -fl 'storybook dev'"
tb ALLOW "46 only the pid field"                    "ps aux | grep '[w]t-rspec.sh.*bf-600' | awk '{print \$2}'"
tb ALLOW "47 docker ps"                             "docker ps --format '{{.Names}} {{.Status}}' | grep rspec"
SECRET_GUARD_OS=Linux tb ALLOW "48 not macOS"       "pgrep -fl rspec"

echo "  fails open:"
run_case ALLOW "49 no tool input"                   '{"tool_name":"Bash","note":"pgrep"}'
run_case ALLOW "50 malformed JSON"                  '{"tool_input":{"command":"pgrep -fl rspec"'
tb ALLOW "51 an unterminated quote"                 "echo 'pgrep -fl rspec"

echo "  the .env.local walk ends on a path that never reaches /:"
tb ALLOW "52 a Windows-form cwd"                    "bash -x ./tools/compose start_db" 'C:\Users\x\proj'
tb ALLOW "53 a script path with two leading slashes" "bash -x //nonexistent/x.sh" "$WORK/plain"

echo
echo "$PASS passed / $FAIL failed"
[[ $FAIL -eq 0 ]]
