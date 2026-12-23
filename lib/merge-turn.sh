#!/bin/bash
# merge-turn.sh — whose merge lands next on a source branch. Sourced by scripts/finish-merge.sh, which takes, checks and
# drops turns under the repo lock, and by scripts/merge-turn.sh, which waits for one without it. finish-merge.test.sh
# covers both.
#
# A merge refused because source had moved (exit 5, or an exit-2 conflict) sends its session off to check the combined
# tree with the lock released. Any sibling that landed meanwhile made that check worthless, and nothing bounded how often:
# on 2026-12-23 one issue was refused three times over 44 minutes, and eight refusals across five ships cost 105 minutes
# of repeated checks. So a refused merge holds the next turn on its source branch, and later arrivals line up behind it.
#
# The record is <common git dir>/worktrees/<name>/finish-merge-turn, one per worktree, so `git worktree remove` ends the
# turn with the worktree. Lines of key=value:
#   seq      place in the line; lower lands first. Assigned under the repo lock, kept from the first wait to the landing.
#   source   the branch the merge lands on; a turn never holds a merge into another branch
#   state    gating  — refused; the session is checking the combined tree, and lands next
#            waiting — behind a turn; its session runs `merge-turn.sh wait`, which refreshes `since`
#   since    epoch seconds: when the refusal was, or the waiter's last sign of life
#   issue, wt, session, job, pid, pid_start   who holds it, and what its liveness is judged by
#
# A turn stands until its worktree is gone, its session is gone, or `since` is older than its state's limit. One that no
# longer stands is ignored by every reader and deleted by the next merge into that branch, so nothing is cleaned by hand.
# A merge run by no session (the launchd drainer, a person's own terminal) respects turns and takes none: nobody would be
# checking the tree the others wait for.

MT_FILE=finish-merge-turn
# One full project check plus its wait for a place on the machine: the rounds measured on 2026-12-23 took 16 to 21 minutes.
MT_GATE_SECS="${MERGE_TURN_GATE_SECS:-2700}"
# How long a waiter keeps its place without a sign of life, which is also how long it has to come back once called.
MT_WAIT_SECS="${MERGE_TURN_WAIT_SECS:-600}"

if ! declare -f _wtid_owner_tuple_alive >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$HOME/.claude/scripts/wt-identity.sh"
fi

mt_common_dir() { git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null; }   # <dir in the repo>

# <wt> → the path of that worktree's record, whether or not it exists; 1 when <wt> is not a linked worktree.
mt_record() {
  local gd
  [ -n "$1" ] && [ -d "$1" ] || return 1
  gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
  case "$gd" in */worktrees/*) printf '%s/%s' "$gd" "$MT_FILE" ;; *) return 1 ;; esac
}

# <record> → MT_SEQ MT_SOURCE MT_STATE MT_SINCE MT_ISSUE MT_WT MT_SESSION MT_JOB MT_PID MT_PID_START; 1 when unreadable.
mt_read() {
  local line
  MT_SEQ="" MT_SOURCE="" MT_STATE="" MT_SINCE="" MT_ISSUE="" MT_WT="" MT_SESSION="" MT_JOB="" MT_PID="" MT_PID_START=""
  [ -f "$1" ] || return 1
  while IFS= read -r line; do
    case "$line" in
      seq=*) MT_SEQ=${line#*=} ;;         source=*) MT_SOURCE=${line#*=} ;;
      state=*) MT_STATE=${line#*=} ;;     since=*) MT_SINCE=${line#*=} ;;
      issue=*) MT_ISSUE=${line#*=} ;;     wt=*) MT_WT=${line#*=} ;;
      session=*) MT_SESSION=${line#*=} ;; job=*) MT_JOB=${line#*=} ;;
      pid=*) MT_PID=${line#*=} ;;         pid_start=*) MT_PID_START=${line#*=} ;;
    esac
  done < "$1" 2>/dev/null || return 1
  case "$MT_SEQ" in ''|*[!0-9]*) return 1 ;; esac
  case "$MT_SINCE" in ''|*[!0-9]*) return 1 ;; esac
}

# <record> — writes the loaded MT_* whole, by rename: `wait` rewrites its own record without the lock.
mt_put() {
  local tmp="$1.$$"
  printf 'seq=%s\nsource=%s\nstate=%s\nsince=%s\nissue=%s\nwt=%s\nsession=%s\njob=%s\npid=%s\npid_start=%s\n' \
    "$MT_SEQ" "$MT_SOURCE" "$MT_STATE" "$MT_SINCE" "$MT_ISSUE" "$MT_WT" "$MT_SESSION" "$MT_JOB" "$MT_PID" "$MT_PID_START" \
    2>/dev/null > "$tmp" && mv -f "$tmp" "$1" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

mt_limit() { if [ "$1" = gating ]; then printf '%s' "$MT_GATE_SECS"; else printf '%s' "$MT_WAIT_SECS"; fi; }   # <state>

# 0 when the loaded turn's session is positively gone. Unknown is not gone; the time limit covers it.
mt_session_gone() {
  # shellcheck disable=SC2034  # read by _wtid_owner_tuple_alive
  ( WTID_OWNER_SESSION="$MT_SESSION" WTID_OWNER_JOB_DIR="$MT_JOB" WTID_OWNER_PID="$MT_PID" WTID_OWNER_PID_START="$MT_PID_START"
    _wtid_owner_tuple_alive >/dev/null 2>&1 || true
    [ "$WTID_OWNER_ALIVE" = dead ] )
}

# <record> → 0 and MT_* loaded while the turn stands. A caller running in the recorded session passes `mine`: it is its
# own proof of life, and the daemon's state file can still carry the `done` of the turn before.
mt_stands() {
  mt_read "$1" || return 1
  [ -d "$MT_WT" ] || return 1
  [ $(( $(date +%s) - MT_SINCE )) -le "$(mt_limit "$MT_STATE")" ] || return 1
  if [ "${2:-}" = mine ] && [ -n "$MT_SESSION" ] && [ "$MT_SESSION" = "$(wt_identity_owner)" ]; then return 0; fi
  ! mt_session_gone
}

# <common dir> <source> <own record> [<own seq>] → 0 and MT_* loaded with the turn at the head of the line, when one
# stands ahead of the caller: a lower seq than its own, or any at all while it has none.
mt_ahead() {
  local f best="" best_seq="" own
  own=$(basename "$(dirname "$3")")
  for f in "$1"/worktrees/*/"$MT_FILE"; do
    # By worktree name: the two sides can spell the common dir differently under a symlinked path.
    [ -f "$f" ] && [ "$(basename "$(dirname "$f")")" != "$own" ] || continue
    mt_read "$f" && [ "$MT_SOURCE" = "$2" ] || continue
    [ -z "${4:-}" ] || [ "$MT_SEQ" -lt "$4" ] || continue
    [ -z "$best_seq" ] || [ "$MT_SEQ" -lt "$best_seq" ] || continue
    mt_stands "$f" || continue
    best="$f"; best_seq="$MT_SEQ"
  done
  [ -n "$best" ] && mt_read "$best"
}

# <common dir> <source> <own record> — under the repo lock only: deletes the records on <source> that no longer stand, so a
# session that comes back to life after losing its turn starts again at the end of the line.
mt_prune() {
  local f own mine
  own=$(basename "$(dirname "$3")")
  for f in "$1"/worktrees/*/"$MT_FILE"; do
    [ -f "$f" ] || continue
    mine=""; [ "$(basename "$(dirname "$f")")" != "$own" ] || mine=mine
    if mt_read "$f" && [ "$MT_SOURCE" != "$2" ] && [ -z "$mine" ]; then continue; fi
    # A worktree re-pointed at another branch takes no place it earned on the old one.
    if mt_stands "$f" "$mine" && [ "$MT_SOURCE" = "$2" ]; then continue; fi
    rm -f "$f"
  done
}

# <common dir> — under the repo lock only: the next free place, past every record that exists.
mt_next_seq() {
  local f max=0
  for f in "$1"/worktrees/*/"$MT_FILE"; do
    mt_read "$f" && [ "$MT_SEQ" -gt "$max" ] && max="$MT_SEQ"
  done
  printf '%s' $((max + 1))
}

# <wt> <seq> <source> <issue> <state> — under the repo lock only: records this session's turn. 1, writing nothing, when no
# session is running it.
mt_take() {
  local rec
  rec=$(mt_record "$1") || return 1
  MT_SESSION=$(wt_identity_owner); MT_JOB="${CLAUDE_JOB_DIR:-}"
  MT_PID=$(wtid_harness_pid) || MT_PID=""
  [ -n "$MT_SESSION$MT_PID" ] || return 1
  MT_PID_START=""; [ -z "$MT_PID" ] || MT_PID_START=$(wtid_pid_start "$MT_PID")
  MT_WT=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 1
  MT_SEQ="$2" MT_SOURCE="$3" MT_ISSUE="$4" MT_STATE="$5"
  MT_SINCE=$(date +%s)
  mt_put "$rec"
}

mt_drop() { # <wt> — ends that worktree's turn; nothing to do once the worktree is gone
  local rec
  rec=$(mt_record "$1") || return 0
  rm -f "$rec"
}

mt_clock() { date -r "$1" +%H:%M 2>/dev/null || date -d "@$1" +%H:%M 2>/dev/null || printf '%s' "$1"; }   # <epoch>
