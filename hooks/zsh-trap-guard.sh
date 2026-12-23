#!/usr/bin/env bash
# Claude PreToolUse(Bash) hook: refuse the bash-only idioms that fail silently under the zsh tool shell, and a backgrounded
# call whose exit status is lost to a trailing echo or tail.
#
# WHY: every Bash tool call runs zsh. `${PIPESTATUS[0]}` expands to nothing, `status=` dies on a read-only variable
# after the captured command already ran, `path=` / `for path in` replace the command search path, `${var,,}` aborts the
# call, and `$tag:apps/x` is a history modifier. Each prints a plausible result and exits 0, so the model reads a failure
# as a clean answer. standards/shell.md carries the mechanics; this hook makes the deterministic ones impossible to send.
#
# The backgrounded check is not a zsh trap: under any shell the completion notification reports the LAST statement, so
# `cmd > log 2>&1; echo "EXIT=$?"` notifies 0 whatever cmd did. The rule was written down and lost: of 236 backgrounded calls
# that read a status, 89 ended on such a reporter (2026-11), and one of them announced a red CI run as exit 0. It refuses only
# when the call reads a status, never re-raises it with `exit`, and ends on a command that cannot fail for the reason that
# matters. A per-item status loop and a detached `&` run are left alone: neither has one status to re-raise. It cannot see a
# foreground call that outlives its timeout and is moved to the background, since that one arrives with the flag unset.
#
# Skips: anything in single quotes, which no shell expands, and, for the zsh traps only, a string handed to bash (`bash -c …`,
# `bash file.sh`), where bash idioms are correct. Fails OPEN if the analyzer cannot run.
#
# Run ./zsh-trap-guard.test.sh after ANY change.

set -uo pipefail

INPUT=$(cat)
COMMAND=$(echo "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)
[[ -z "${COMMAND:-}" ]] && exit 0
BACKGROUND=$(echo "$INPUT" | jq -r '.tool_input.run_in_background // false' 2>/dev/null)

# Cheap pre-filter: none of the trap tokens present → nothing to analyze.
grep -qE 'PIPESTATUS|status|path|,,\}|\^\^\}|\$\{?\?|\$[A-Za-z_][A-Za-z0-9_]*:[aAcehlPqQrstu]' <<<"$COMMAND" || exit 0

VERDICT=$(COMMAND="$COMMAND" BACKGROUND="$BACKGROUND" python3 -c '
import os, re, sys

cmd = os.environ["COMMAND"]

STATUS_READ = r"(?<!\\)\$(\?|\{\?\}|\{?pipestatus\b)"
REPORTERS = set("echo printf print tail head cat wc grep sed awk sort uniq cut tr true : ls date".split())


def lost_status(command):
    """The reporter a backgrounded command ends on when it reads an exit status and never re-raises it, else None."""
    scan = re.sub(r"\x27[^\x27]*\x27", " ", command)
    if not re.search(STATUS_READ, scan) or re.search(r"\bdo\b.*" + STATUS_READ + r".*\bdone\b", scan, re.S):
        return None
    flat = scan
    for _ in range(3):  # nested command substitutions, innermost first
        flat = re.sub(r"\$\([^()]*\)", " X ", flat)
    flat = re.sub(r"`[^`]*`", " X ", flat)
    flat = re.sub(r"\"(?:\\.|[^\"\\])*\"", " X ", flat)
    if re.search(r"(^|[;&|({\n]|\b(then|else|do)\b)\s*exit\b", flat):
        return None
    flat = re.sub(r">>?\|", ">", flat)
    flat = re.sub(r"\d*>&\d*|&>>?|<&\d*", " ", flat)
    if re.search(r"(?<![&|])&(?![&>])", flat):  # detached
        return None
    segments = [s.strip() for s in re.split(r"&&|\|\||;|\n", re.sub(r"[(){}]", " ", flat)) if s.strip()]
    if not segments:
        return None
    words = [w for w in segments[-1].split("|")[-1].split() if not re.match(r"[A-Za-z_][A-Za-z0-9_]*=", w)]
    word = words[0].rsplit("/", 1)[-1] if words else ""
    return word if word in REPORTERS else None


if os.environ.get("BACKGROUND") == "true":
    reporter = lost_status(cmd)
    if reporter:
        print(reporter)
        sys.exit(3)

# bash executes these strings and files itself, so bash idioms are correct inside them.
if re.search(r"(^|[;&|\s])bash\s+(-[A-Za-z]*\s+)*(-c\b|\S+\.sh\b)", cmd):
    sys.exit(0)

scan = re.sub(r"\x27[^\x27]*\x27", " ", cmd)  # single-quoted text is literal in zsh

ASSIGN = r"(^|[;&|(\s])(local\s+|typeset\s+|declare\s+|export\s+)?"
checks = (
    (r"(?<!\\)\$\{PIPESTATUS\b",
     "${PIPESTATUS[..]} is empty in zsh",
     "use ${pipestatus[1]} (lowercase, 1-indexed), set -o pipefail, or redirect to a file and echo \"EXIT=$?\" "
     "(backgrounded: capture rc and end on exit $rc)"),
    (r"(?<!\\)\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?(,,|\^\^)\}",
     "${var,,} / ${var^^} is a bad substitution in zsh and aborts the whole call",
     "use ${var:l} / ${var:u}"),
    (ASSIGN + r"status\+?=",
     "status is a read-only synonym for $? in zsh; the assignment aborts the call AFTER the captured command ran",
     "use rc=$?"),
    (ASSIGN + r"(path|cdpath|fpath|manpath)\+?=",
     "path/cdpath/fpath/manpath are tied to PATH in zsh; assigning one replaces the command search path",
     "name the variable p, file or dir"),
    (r"\bfor\s+(path|cdpath|fpath|manpath)\s+in\b",
     "for path in … replaces PATH for the rest of the shell",
     "loop over p or file instead"),
    (r"\bread\s+(-[A-Za-z]+\s+)*([A-Za-z_][A-Za-z0-9_]*\s+)*(path|cdpath|fpath|manpath)(\s|$)",
     "read … path assigns PATH",
     "read into p or file instead"),
    (r"(?<![\\$])\$[A-Za-z_][A-Za-z0-9_]*:[aAcehlPqQrstu]",
     "$var: followed by a modifier letter is a zsh modifier, quoted or not (git rev:path is the usual victim)",
     "brace the name: ${var}:path"),
)
for pat, what, fix in checks:
    if re.search(pat, scan):
        print(f"{what}\n  fix: {fix}")
        sys.exit(1)
sys.exit(0)
' 2>/dev/null)
RC=$?

# Block ONLY on a non-zero exit that also produced a verdict: an analyzer that failed to start must fail OPEN.
if [[ $RC -eq 3 && -n "${VERDICT:-}" ]]; then
  cat >&2 <<EOF
🛑 BLOCKED: backgrounded call reads an exit status but ends on \`$VERDICT\` — the completion notification will report
\`$VERDICT\`'s status, not the command's, so a failure arrives as exit 0.
  fix: make the command the final statement, or re-raise what you captured:
       rc=0; cmd > tmp/out.log 2>&1 || rc=\$?; echo "EXIT=\$rc" >> tmp/out.log; exit \$rc
       (several captures: end on the first non-zero, e.g. exit \$(( a_rc ? a_rc : b_rc )))

Command: $COMMAND

Mechanics: ~/.claude/standards/shell.md § Exit status.
EOF
  exit 2
fi

if [[ $RC -ne 0 && -n "${VERDICT:-}" ]]; then
  cat >&2 <<EOF
🛑 BLOCKED: zsh trap — $VERDICT

Command: $COMMAND

The tool shell is zsh, and this idiom fails silently there: a wrong exit code or an empty value reads as success.
Mechanics for every trap: ~/.claude/standards/shell.md.
EOF
  exit 2
fi

exit 0
