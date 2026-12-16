#!/usr/bin/env bash
# Claude PreToolUse(Bash|Read) hook: refuse a command that prints a machine's secrets into the transcript.
#
# WHY: a tool result is written to the transcript and sent to the model, so a secret printed once has to be rotated. On the
# 2026-12-15 basefund fleet six of nine sessions printed live credentials while debugging something else, in three shapes:
#   - reading `.env.local` unmasked, to find the line that broke a script;
#   - `bash -x` on a script that sources `.env.local`, which echoes every assignment with its value;
#   - `pgrep -fl rspec`, to see whether a suite was running. RVM starts gem executables through a wrapper that rewrites the
#     process title, and macOS then lists that process's whole environment after its arguments (`ps` does the same).
# Each has an equally good form that prints names only, so the refusal costs one retry.
#
# NOT COVERED, deliberately: a path held in a variable, a trace inside a script file, `ps -p <pid>`, and `grep <KEY> .env.local`,
# which is how a session reads its own STACK_SLOT. A false block costs real work, so the patterns stay on the shapes above.
#
# Only `*.local` env files are treated as secret: a committed `.env` holds no secrets and is read all the time.
# SECRET_GUARD_OS overrides `uname -s` for the tests. Fails open when python3 is missing or the analyzer breaks.

set -uo pipefail

INPUT=$(cat)
case "$INPUT" in
  *.local*|*pgrep*|*"ps "*|*sh\ -*x*|*xtrace*) ;;
  *) exit 0 ;;
esac

VERDICT=$(INPUT="$INPUT" python3 -c '
import json, os, re, shlex, sys

data = json.loads(os.environ["INPUT"])
inp = data.get("tool_input") or {}
ENV_FILE = re.compile(r"(?:^|/)\.env(?:\.[\w-]+)*\.local$")

def verdict(kind):
    print(kind)
    sys.exit(1)

if "command" not in inp:
    if ENV_FILE.search(str(inp.get("file_path") or "")):
        verdict("env")
    sys.exit(0)

def strip_heredocs(cmd):
    out, delim = [], None
    for line in cmd.split("\n"):
        if delim is not None:
            if line.strip() == delim:
                delim = None
            continue
        m = re.search(r"(?<!<)<<-?\s*[\x27\"]?([A-Za-z_]\w*)", line)
        if m:
            delim = m.group(1)
        out.append(line)
    return "\n".join(out)

def pipelines(cmd):
    """Pipelines as lists of segment texts. Quotes are honored; a command substitution, also inside double quotes, is its own."""
    runs, run, seg, stack, i = [], [], "", [], 0
    def end_seg():
        nonlocal seg
        if seg.strip():
            run.append(seg.strip())
        seg = ""
    def end_run():
        nonlocal run
        end_seg()
        if run:
            runs.append(run)
        run = []
    outer = []
    while i < len(cmd):
        c, top = cmd[i], (stack[-1] if stack else None)
        if c == "\\" and top != "s" and i + 1 < len(cmd):
            if cmd[i + 1] != "\n":
                seg += cmd[i:i + 2]
            i += 2
            continue
        if top == "s":
            seg += c
            if c == "\x27":
                stack.pop()
        elif cmd.startswith("$(", i) and not cmd.startswith("$((", i):
            # The enclosing pipeline is set aside and resumed at the closing parenthesis.
            outer.append((run, seg)); run, seg = [], ""
            stack.append("(")
            i += 1
        elif top == "d":
            seg += c
            if c == "\"":
                stack.pop()
        elif c == "\x27":
            seg += c; stack.append("s")
        elif c == "\"":
            seg += c; stack.append("d")
        elif c == ")" and top == "(":
            end_run(); stack.pop()
            run, seg = outer.pop()
            seg += " _ "
        elif c == "|" and cmd.startswith("||", i):
            end_run(); i += 1
        elif c == "|" and seg.endswith(">"):
            seg += c
        elif c == "|":
            if cmd.startswith("|&", i):
                seg += " 2>&1"; i += 1
            end_seg()
        elif c == "&" and (seg.endswith(">") or cmd.startswith("&>", i)):
            seg += c
        elif c in ";&\n()":
            end_run()
        else:
            seg += c
        i += 1
    end_run()
    while outer:
        run, seg = outer.pop()
        end_run()
    return runs

PREFIX = {"env", "command", "exec", "time", "nohup", "sudo", "do", "then", "else", "elif", "if", "while", "until", "!", "{"}

def words(seg):
    try:
        ws = shlex.split(seg)
    except ValueError:
        ws = seg.split()
    while ws:
        if re.match(r"^[A-Za-z_]\w*=", ws[0]) or ws[0] in PREFIX:
            ws = ws[1:]
        elif ws[0] in ("timeout", "gtimeout"):
            ws = ws[1:]
            while ws and (ws[0].startswith("-") or re.match(r"^[\d.]+[smhd]?$", ws[0])):
                ws = ws[1:]
        else:
            break
    return ws

def name(ws):
    return ws[0].rsplit("/", 1)[-1] if ws else ""

def flags(ws):
    return "".join(w[1:] for w in ws[1:] if re.match(r"^-[A-Za-z]+$", w))

# A substitution that swallows what follows the "=", a cut to the name, or a consumer that prints a count or a digest.
MASK_SUB = re.compile(r"s(.).*=\)?[.\[(]")
def masks(ws):
    n, rest = name(ws), " ".join(ws[1:])
    if n in ("sed", "gsed", "perl"):
        return bool(MASK_SUB.search(rest) or re.search(r"mask|redact", rest, re.I))
    if n in ("awk", "gawk"):
        return ("=" in rest or "length" in rest) and not re.search(r"-F\s*=.*\$(2|NF)\b", rest)
    if n in ("python3", "python", "ruby"):
        return "=" in rest
    if n == "cut":
        return bool(re.search(r"-d\s*=", rest))
    if n in ("grep", "egrep", "rg"):
        return bool(re.search(r"[cql]", flags(ws)))
    return n in ("wc", "shasum", "sha256sum", "md5", "md5sum", "cksum")

def to_file(seg):
    bare = re.sub(r"\x27[^\x27]*\x27|\"[^\"]*\"", " ", seg)
    return bool(re.search(r"(?<![0-9&>])>{1,2}\|?\s*(?![&>\s]|/dev/(?:stdout|stderr|tty))", bare))

READERS = {"cat", "head", "tail", "less", "more", "bat", "nl", "tac", "strings", "xxd", "od", "cut", "sed", "gsed", "diff"}
RUBY = re.compile(r"ruby|rspec|rails|rake|puma|sidekiq|bundle|spec/", re.I)

def prints_env_file(ws):
    if name(ws) not in READERS or not any(ENV_FILE.search(w) for w in ws[1:]):
        return False
    if name(ws) in ("sed", "gsed") and any(re.match(r"^(-[A-Za-z]*i|--in-place)", w) for w in ws[1:]):
        return False
    if name(ws) == "diff" and re.search(r"(^| )(-\w*q|--brief)", " ".join(ws[1:])):
        return False
    return not masks(ws)

def sources_env_file(ws, cwd):
    script = next((w for w in ws[1:] if not w.startswith("-")), "")
    starts = [cwd]
    if script:
        starts.append(os.path.dirname(os.path.join(cwd, os.path.expanduser(script))))
    home = os.path.expanduser("~")
    for d in starts:
        d = os.path.normpath(d or ".")
        while d not in ("/", home, "."):
            if os.path.isfile(os.path.join(d, ".env.local")):
                return True
            # A path that is not POSIX-absolute (a Windows cwd, a leading "//") never reaches "/": stop where dirname stops moving.
            up = os.path.dirname(d)
            if up in ("", d):
                break
            d = up
    return False

def traces(ws):
    if name(ws) not in ("bash", "zsh", "sh", "ksh"):
        return False
    opts = []
    for w in ws[1:]:
        if not w.startswith("-") and not (opts and opts[-1] == "-o"):
            break
        opts.append(w)
    return any(re.match(r"^-[A-Za-z]*x[A-Za-z]*$", w) for w in opts) or "xtrace" in opts

def prints_fields(ws):
    """awk reduced to numbered fields, such as the pid: the arguments it can reach are too few to run into the environment."""
    rest = " ".join(ws[1:])
    return name(ws) in ("awk", "gawk") and bool(re.search(r"\$[1-9]\b", rest)) and not re.search(r"\$(0|NF)\b|print\s*[};]", rest)

def lists_ruby_env(ws, later):
    n, f = name(ws), flags(ws)
    if n == "pgrep":
        return "f" in f and "l" in f and bool(RUBY.search(" ".join(ws[1:]))) and not any(prints_fields(w) for w in later)
    if n != "ps":
        return False
    rest = " ".join(ws[1:])
    cols = re.findall(r"-[A-Za-z]*[oO]\s*(\S+)", rest)
    if cols and not re.search(r"\b(command|args)\b", ",".join(cols)):
        return False
    if re.search(r"(^| )-\w*p(\s|\d)", rest) or re.search(r"(^| )-\w*c", rest):
        return False
    if any(prints_fields(w) for w in later):
        return False
    filters = [" ".join(w[1:]) for w in later if name(w) in ("grep", "egrep", "rg", "awk", "gawk")]
    return bool(RUBY.search(" ".join(filters))) if filters else True

cwd = str(data.get("cwd") or os.getcwd())
for run in pipelines(strip_heredocs(inp["command"])):
    segs = [words(s) for s in run]
    if segs and name(segs[0]) == "cd" and len(segs[0]) > 1:
        cwd = os.path.normpath(os.path.join(cwd, os.path.expanduser(segs[0][1])))
        continue
    for i, ws in enumerate(segs):
        later = segs[i + 1:]
        masked = any(masks(w) for w in later)
        if traces(ws) and sources_env_file(ws, cwd) and not (masked and "2>&1" in run[i]):
            verdict("trace")
        if masked or to_file(run[-1]):
            continue
        if prints_env_file(ws):
            verdict("env")
        if lists_ruby_env(ws, later) and (os.environ.get("SECRET_GUARD_OS") or os.uname().sysname) == "Darwin":
            verdict("process")
sys.exit(0)
' 2>/dev/null)
RC=$?

# Block only on a verdict: an analyzer that failed to start exits non-zero with empty stdout and must fail open.
[[ $RC -ne 0 && -n "${VERDICT:-}" ]] || exit 0

case "$VERDICT" in
  env)
    cat >&2 <<'EOF'
🛑 BLOCKED: this prints the values in a machine's .env.local

Tool output is kept in the transcript and sent to the model, so every secret it shows has to be rotated. Print the names, or
mask the values:

  cut -d= -f1 .env.local                                   # names only
  sed -n '28,36p' .env.local | sed -E 's/=.*/=<redacted>/' # some lines, masked
  grep '^STACK_SLOT=' .env.local                           # one setting you know is not a secret

To change a line without showing it: sed -i '' -E '33,34s/^/# /' .env.local
EOF
    ;;
  trace)
    cat >&2 <<'EOF'
🛑 BLOCKED: tracing a script in a checkout that has a .env.local

`-x` echoes every assignment as the script sources .env.local, values included, and a redirect only moves them into a file you
then read. Read the script and its stderr first; the failing line is usually already named there. If you need the trace, mask
it in the same pipeline, with stderr merged:

  bash -x ./tools/compose start_db 2>&1 | sed -E 's/=.*/=<redacted>/' | tail -15
EOF
    ;;
  process)
    cat >&2 <<'EOF'
🛑 BLOCKED: this process listing can print a Ruby process's whole environment

RVM starts gem executables through a wrapper that rewrites the process title, and macOS then lists the process's environment,
credentials included, after its arguments. Use a form that cannot show it:

  pgrep -f rspec                                           # pids; add `| wc -l` for a count
  ps -axo pid,pcpu,etime,comm                              # every process, executable name only
  pgrep -fl rspec | sed -E 's/ [A-Za-z_][A-Za-z0-9_]*=.*//' # full arguments, environment cut off
EOF
    ;;
  *) exit 0 ;;
esac
exit 2
