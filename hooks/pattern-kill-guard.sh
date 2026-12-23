#!/usr/bin/env bash
# Claude PreToolUse(Bash) hook: refuse a kill that picks its processes by matching command text, unless the pattern names this
# session's own worktree.
#
# WHY: parallel sessions share one machine, and every Bash tool call runs as `zsh -c … eval '<the whole command>'`, so
# `pkill -f "pnpm check"` matches each sibling's quality gate and also any sibling tool shell whose text merely contains the
# words. The rule was already in standards/agent-coordination.md and in the harness's own instructions, and lost: subagents do
# not load standards/, and in one 2026-12-17 run they made four unscoped calls, of which the auto-mode classifier refused one.
#
# SCOPE is read from the payload's cwd, never from a `cd` inside the command. In a worktree the pattern passes when it contains
# the worktree's name as a whole token or its absolute path; elsewhere, the checkout's absolute path, but not one of the
# worktrees nested under it. `-P <pid>`, `-g <pgid>` and `-F <pidfile>` select by parentage, group or pidfile and always pass,
# whatever the operand is.
#
# Known residual. Passed: a kill through a variable (`pids=$(pgrep …); kill $pids`), a pattern feeding one of those operands
# (`pkill -P $(pgrep …)`), a kill inside another shell's string (`zsh -c '…'`), and one behind a wrapper PREFIX does not list
# (`timeout 5 pkill …`, `xargs pkill`). Refused though harmless: `killall -l`, and `kill -0 $(pgrep …)` as a liveness probe. Fails OPEN if the
# analyzer cannot run.
#
# Run ./pattern-kill-guard.test.sh after ANY change.

set -uo pipefail

INPUT=$(cat)
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)
[[ -z "${COMMAND:-}" ]] && exit 0

# Cheap pre-filter: no pattern tool named → nothing to analyze.
grep -qE 'pkill|killall|pgrep' <<<"$COMMAND" || exit 0

CWD=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
NAME=""
if [[ "$CWD" =~ ^(.*/\.claude/worktrees/([^/]+)) ]]; then
  ROOT="${BASH_REMATCH[1]}"
  NAME="${BASH_REMATCH[2]}"
else
  ROOT=$(git -C "${CWD:-.}" rev-parse --show-toplevel 2>/dev/null) || ROOT="$CWD"
fi

VERDICT=$(COMMAND="$COMMAND" ROOT="$ROOT" NAME="$NAME" python3 -c '
import os, re, sys

cmd, root, name = os.environ["COMMAND"], os.environ["ROOT"], os.environ["NAME"]


def blank(m):
    return re.sub(r"[^\n]", "\x01", m.group(0))


# Quoted text and heredoc bodies are data: a command position inside them is not one. Lengths are kept, so an offset found in
# the masked text reads the same span of the original.
masked = re.sub(r"<<-?\s*([\x22\x27]?)(\w+)\1[^\n]*\n.*?\n\s*\2(?=\n|$)", blank, cmd, flags=re.S)
masked = re.sub(r"\x27[^\x27]*\x27", blank, masked)


def blank_double(m):
    # `$(…)` and backticks still run inside double quotes, so a kill fed by one stays visible.
    keep = re.sub(r"[^\n]", "\x01", m.group(0))
    for s in re.finditer(r"\$\([^()]*\)|`[^`]*`", m.group(0)):
        keep = keep[: s.start()] + s.group(0) + keep[s.end():]
    return keep


masked = re.sub(r"\x22(?:\\.|[^\x22\\])*\x22", blank_double, masked, flags=re.S)

# What can stand between a command position and the command it runs. `command -v pkill` runs nothing, so only -p is an option
# there. No two alternatives match the same text: a command that fails to match must not backtrack exponentially.
VALUE = r"(?:\$\([^()]*\)|`[^`]*`|\$(?!\()|[^\s;|&$`])*"
ASSIGN = r"[A-Za-z_]\w*=" + VALUE
PREFIX = (
    r"(?:(?:then|do|else|elif|if|while|until|!|nohup|builtin"
    r"|command(?:[ \t]+-p)?|time(?:[ \t]+-[lp]+)?|exec(?:[ \t]+-[cl]+)?|nice(?:[ \t]+-n[ \t]*-?\d+|[ \t]+-\d+)?"
    r"|(?:sudo|env)(?:[ \t]+(?:-[CDSRTUghprtu][ \t]+[^\s;|&=-][^\s;|&=]*|-[^\s;|&]*|" + ASSIGN + r"))*"
    r"|" + ASSIGN + r")[ \t]+)*"
)
BIN = r"(?:/[^\s;|&()]*/)?"
START = r"(?:^|[;|&({\n`])[ \t]*" + PREFIX + BIN
SEGMENT = r"[^;|&\n`)]*"
# Spelled as pkill/pgrep flag letters, so a signal name ending in P (-HUP, -STOP) is not read as -P; one that starts with P or
# F (-PIPE, -FPE) would read as the flag with its operand attached, so those are named.
BY_ID = re.compile(r"\s-(?!(?i:PIPE|PROF|PWR|POLL|FPE)\b)[ILafilnoqvx]*[PgF][ \t]*[^\s;|&)]")


def scoped(start, end):
    # Options are read from the masked text, where a quoted pattern that contains "-P 3000" is blank; one more character lets a
    # backticked operand count.
    if BY_ID.search(masked[start:end + 1]):
        return True
    segment = cmd[start:end]
    for m in re.finditer(re.escape(root) + r"(?=$|[^A-Za-z0-9_.-])", segment) if root else ():
        if not segment.startswith("/.claude/worktrees/", m.end()):
            return True
    return bool(name) and re.search(
        r"(^|[^A-Za-z0-9_-])" + re.escape(name) + r"([^A-Za-z0-9_-]|$)", segment) is not None


def refuse(start, end):
    print(re.sub(r"\s+", " ", cmd[start:end]).strip())
    sys.exit(1)


for m in re.finditer(START + r"(killall)\b" + SEGMENT, masked):
    refuse(m.start(1), m.end())
for m in re.finditer(START + r"(pkill)\b" + SEGMENT, masked):
    if not scoped(m.start(1), m.end()):
        refuse(m.start(1), m.end())
for m in re.finditer(START + r"(kill)\b[^;|&\n]*?(?:\$\(|`)[ \t]*" + PREFIX + BIN + r"(pgrep\b[^;&\n`)]*)", masked):
    if not scoped(m.start(2), m.end(2)):
        refuse(m.start(1), m.end())
for m in re.finditer(START + r"(pgrep\b" + SEGMENT + r")(?:\|[^;|&\n]*)*\|[ \t]*xargs\b[^;|&\n]*\bkill\b", masked):
    if not scoped(m.start(1), m.end(1)):
        refuse(m.start(1), m.end())
sys.exit(0)
' 2>/dev/null)
RC=$?

# Block ONLY on a non-zero exit that also produced a verdict: an analyzer that failed to start must fail OPEN.
if [[ $RC -ne 0 && -n "${VERDICT:-}" ]]; then
  if [[ -n "$NAME" ]]; then
    OWN="this worktree's name \`$NAME\` or path \`$ROOT\`"
  else
    OWN="this checkout's path \`$ROOT\`"
  fi
  cat >&2 <<EOF
🛑 BLOCKED: pattern kill — \`$VERDICT\` picks processes by matching command text. Every parallel session's tool shell carries
its whole command in argv, so the pattern also matches other sessions' scripts and in-flight tool calls.

  A backgrounded tool task:       TaskStop <task id>, or kill -- -<pgid> with \`ps -o pgid= -p <pid>\`
  A process you start inline:     write \$! to a tmp/ file when you start it, then kill that pid or its group
  Neither was captured:           pgrep -fl '<pattern>', then kill only the listed pids that are yours

A pattern passes only if it contains $OWN. A process started by a relative path (zsh tmp/<name>.sh, pnpm check)
carries neither. ps | grep | kill falls under the same rule. If the user asked you to stop processes this session did not
start, list them with pgrep -fl and kill the listed pids.
Mechanics: ~/.claude/standards/agent-coordination.md, ~/.claude/standards/shell.md.
EOF
  exit 2
fi

exit 0
