#!/bin/bash
# merge-turn.sh — wait for, give up, or list the turns finish-merge.sh hands out (lib/merge-turn.sh has the rules).
#
# Usage:
#   merge-turn.sh wait <wt-dir>      Blocks until this worktree's merge is next on its source branch, then says so. Holds no
#                                    lock and moves nothing; the wait can outlast a foreground command's ten minutes, so
#                                    run it with run_in_background and re-run the merge when it returns.
#   merge-turn.sh release <wt-dir>   Gives up this worktree's turn or place, for a session that stops short of landing
#                                    (a red combined tree, a conflict left for a person). Idempotent.
#   merge-turn.sh list [<dir>]       The turns in <dir>'s repository (default: the cwd's), in landing order.
#
# Exit codes: 0 — re-run the merge now (wait), or done · 1 — usage, not a worktree, or the worktree or its session ended
# while waiting: there is no merge to re-run.
set -eo pipefail

# shellcheck source=/dev/null
. "$HOME/.claude/lib/merge-turn.sh"

POLL_SECS="${MERGE_TURN_POLL_SECS:-15}"

usage() { echo "Usage: $0 wait <wt-dir> | release <wt-dir> | list [<dir>]" >&2; exit 1; }

cmd_wait() {
  local wt="$1" rec common seq source issue said=""
  rec=$(mt_record "$wt") || { echo "ERROR: '$wt' is not a linked worktree." >&2; exit 1; }
  common=$(mt_common_dir "$wt")
  issue=$(basename "$wt" | tr '[:lower:]' '[:upper:]')
  while :; do
    if [ ! -d "$wt" ]; then echo "TURN: none — the worktree $wt is gone."; exit 1; fi
    if ! mt_stands "$rec"; then
      if [ -n "$MT_SEQ" ] && mt_session_gone; then echo "TURN: none — the session waiting for $issue has ended."; exit 1; fi
      echo "TURN: $issue holds no place in the line (it expired, or was never taken) — re-run the merge to land or to take one."
      exit 0
    fi
    seq="$MT_SEQ" source="$MT_SOURCE"
    if [ "$MT_STATE" = gating ]; then echo "TURN: $issue already lands next on $source — re-run the merge."; exit 0; fi
    MT_SINCE=$(date +%s)
    mt_put "$rec" || true
    if ! mt_ahead "$common" "$source" "$rec" "$seq"; then
      echo "TURN: $issue lands next on $source — re-run the merge within $((MT_WAIT_SECS / 60)) minutes, or the place goes to the next in line."
      exit 0
    fi
    if [ "$said" != "$MT_ISSUE" ]; then
      echo "TURN: $issue waits for $MT_ISSUE to land on $source."
      said="$MT_ISSUE"
    fi
    sleep "$POLL_SECS"
  done
}

cmd_list() {
  local common f rows="" stands
  common=$(mt_common_dir "${1:-.}") || { echo "ERROR: '${1:-.}' is not in a git repository." >&2; exit 1; }
  for f in "$common"/worktrees/*/"$MT_FILE"; do
    mt_read "$f" || continue
    stands=yes; mt_stands "$f" || stands="no (ignored; the next merge into it removes this)"
    rows="$rows$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$MT_SOURCE" "$MT_SEQ" "$MT_ISSUE" "$MT_STATE" "$(mt_clock "$MT_SINCE")" "$stands")"$'\n'
  done
  if [ -z "$rows" ]; then echo "merge-turn: no turns held"; return 0; fi
  { printf 'SOURCE\tPLACE\tISSUE\tSTATE\tSINCE\tSTANDS\n'; printf '%s' "$rows" | sort -t "$(printf '\t')" -k1,1 -k2,2n; } | column -t -s "$(printf '\t')"
}

case "${1:-}" in
  wait)    [ $# -eq 2 ] || usage; cmd_wait "$2" ;;
  release) [ $# -eq 2 ] || usage; mt_drop "$2"; echo "TURN: released $(basename "$2" | tr '[:lower:]' '[:upper:]')." ;;
  list)    [ $# -le 2 ] || usage; cmd_list "${2:-}" ;;
  *) usage ;;
esac
