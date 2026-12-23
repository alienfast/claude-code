#!/usr/bin/env bash
# Regression harness for zsh-trap-guard.sh: feeds Bash tool commands through the hook and asserts BLOCK/ALLOW.
#
# The ALLOW half matters as much as the BLOCK half: `git status`, `--status=` flags, `exit_status=`, `realpath`, a
# single-quoted grep pattern and a string handed to bash are everyday shapes that must never be refused. For a backgrounded
# call they are the ones whose notification is honest: a re-raised status, a final real command or test, a per-item loop, a
# detached run with its own completion marker.
#
# GROW THIS SUITE, NEVER PRUNE IT — same contract as its hook siblings.

set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

PASS=0
FAIL=0

t() { # want desc command [run_in_background]
  local want="$1" desc="$2" cmd="$3" bg="${4:-}" out rc got
  # The flag is absent, not false, on a live foreground call.
  out=$(jq -n --arg c "$cmd" --arg bg "$bg" \
    '{tool_input: ({command:$c} + (if $bg == "" then {} else {run_in_background:true} end))}' | ./zsh-trap-guard.sh 2>&1)
  rc=$?
  got=$([[ $rc -eq 2 ]] && echo BLOCK || echo ALLOW)
  if [[ "$got" == "$want" ]]; then
    PASS=$((PASS + 1)); printf '  ok   %-6s %s\n' "$got" "$desc"
  else
    FAIL=$((FAIL + 1)); printf '  FAIL want=%s got=%s  %s\n       %s\n' "$want" "$got" "$desc" "$(head -1 <<<"$out")"
  fi
}

tb() { t "$1" "$2" "$3" background; }

echo "zsh-trap-guard.sh —"
echo "  must BLOCK:"
t BLOCK "1 PIPESTATUS"                       'cmd | tee tmp/out.log; echo "EXIT=${PIPESTATUS[0]}"'
t BLOCK "2 status= after capture"            'out=$(git rev-parse HEAD); status=$?; echo $status'
t BLOCK "3 local status="                    'f() { local status=$?; }'
t BLOCK "4 for path in"                      'for path in a b; do echo "$path"; done'
t BLOCK "5 read … path"                      'while read -r label path pat; do echo "$path"; done < tmp/list'
t BLOCK "6 path= assignment"                 'path=/tmp/x; ls $path'
t BLOCK "7 lowercase \${var,,}"              'id=BF-123; f="tmp/x-${id,,}.md"; echo $f'
t BLOCK "8 uppercase \${var^^}"              'echo ${name^^}'
t BLOCK "9 unbraced \$rev:path (git)"        'git cat-file -e "$tag:apps/x" 2>/dev/null && echo present'
t BLOCK "10 unbraced \$dir:tools"            'echo $tag:tools/x'

echo "  must ALLOW:"
t ALLOW "11 git status"                      'git status --short'
t ALLOW "12 --status= flag"                  'gh pr list --status=open'
t ALLOW "13 exit_status= variable"           'exit_status=1; echo $exit_status'
t ALLOW "14 rc=\$?"                           'out=$(cmd); rc=$?; echo $rc'
t ALLOW "15 for p in"                        'for p in a b; do echo "$p"; done'
t ALLOW "16 single-quoted grep pattern"      "grep -rn 'PIPESTATUS' ~/.claude/standards"
t ALLOW "17 bash -c string"                  "bash -c 'echo \${PIPESTATUS[0]}'"
t ALLOW "18 bash script file"                'bash scripts/x.sh && echo ${PIPESTATUS[0]}'
t ALLOW "19 braced \${tag}:path"             'git cat-file -e "${tag}:apps/x"'
t ALLOW "20 PATH export"                     'export PATH=$PATH:/usr/local/bin'
t ALLOW "21 realpath / filepath"             'realpath foo; filepath=bar; --output-path=x'
t ALLOW "22 zsh case modifiers"              'echo ${var:l} ${var:u}'
t ALLOW "23 pipestatus lowercase"            'cmd | tee tmp/out.log; echo "EXIT=${pipestatus[1]}"'
t ALLOW "24 escaped \\\$ in a regex"         'grep -E "\$var:a" file'
t ALLOW "25 url with colon"                  'curl -s https://example.com/path:a'
t ALLOW "26 no trap tokens"                  'ls -la && pnpm check'

INCIDENT='gh run watch 44927089746 --exit-status --interval 30 >| tmp/ci-first.log 2>&1; rc=$?; echo "CI_EXIT=$rc"; tail -12 tmp/ci-first.log'

echo "  backgrounded, must BLOCK:"
tb BLOCK "27 captured, printed, never re-raised" "$INCIDENT"
tb BLOCK "28 echo then tail"                 'pnpm lanes >| tmp/l.log 2>&1; echo "EXIT=$?"; tail -15 tmp/l.log'
tb BLOCK "29 status appended to the log"     'pnpm check >| tmp/c.log 2>&1; echo "EXIT=$?" >> tmp/c.log'
tb BLOCK "30 the same in a subshell"         '(pnpm check > tmp/c.log 2>&1; echo "RC=$?" >> tmp/c.log)'
tb BLOCK "31 a bash script file"             'bash tools/x.test.sh > tmp/x.log 2>&1; echo "EXIT=$?" >> tmp/x.log'
tb BLOCK "32 pipestatus after a watch"       'gh pr checks 7 --watch 2>&1 | tail -6; echo "CHECKS_RC=${pipestatus[1]}"'
tb BLOCK "33 two captures, one echo"         'a > tmp/a.log; a_rc=$?; b > tmp/b.log; b_rc=$?; echo "A=$a_rc B=$b_rc"'

echo "  backgrounded, must ALLOW:"
tb ALLOW "34 re-raised after a tail"         'gh run watch 45403184330 --exit-status --interval 60 >| tmp/w.log 2>&1; rc=$?; tail -5 tmp/w.log; exit $rc'
tb ALLOW "35 the shell.md form"              'rc=0; cmd > tmp/out.log 2>&1 || rc=$?; echo "EXIT=$rc" >> tmp/out.log; exit "$rc"'
tb ALLOW "36 exit inside a branch"           'cmd > tmp/o.log 2>&1; rc=$?; if [ $rc -ne 0 ]; then tail -20 tmp/o.log; exit $rc; fi; echo ok'
tb ALLOW "37 a final test"                   'cmd > tmp/o.log 2>&1; rc=$?; echo "EXIT=$rc"; [ "$rc" -eq 0 ]'
tb ALLOW "38 a final real command"           'pnpm build > tmp/b.log; echo "build=$?"; pnpm test'
tb ALLOW "39 a per-item loop"                'for t in a b; do pnpm test $t >| tmp/$t.log 2>&1; echo "$t EXIT=$?"; done'
tb ALLOW "40 detached with a marker"         'rm -f tmp/c.done && (pnpm check > tmp/c.log 2>&1; echo "rc=$?" > tmp/c.done) > /dev/null 2>&1 &'
tb ALLOW "41 the skills' nohup launch"       "$(grep -m1 '^nohup zsh -c' ../skills/triage/SKILL.md)"
tb ALLOW "42 the command alone"              'pnpm check >| tmp/c.log 2>&1'
tb ALLOW "43 a status in single quotes"      "grep -rn 'EXIT=\$?' standards; echo listed"
t  ALLOW "44 the incident in the foreground" "$INCIDENT"

out=$(jq -n --arg c "$INCIDENT" '{tool_input:{command:$c, run_in_background:true}}' | ./zsh-trap-guard.sh 2>&1)
if grep -qF 'ends on `tail`' <<<"$out" && grep -qF 'exit $rc' <<<"$out" && ! grep -q 'zsh trap' <<<"$out"; then
  PASS=$((PASS + 1)); echo "  ok   the backgrounded refusal names the reporter and the re-raise, not a zsh trap"
else
  FAIL=$((FAIL + 1)); printf '  FAIL backgrounded refusal text:\n%s\n' "$out"
fi

echo
echo "  $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
