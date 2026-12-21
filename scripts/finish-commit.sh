#!/bin/bash
# finish-commit.sh — Commit pre-staged changes with a Linear-linked message.
# Pushing is opt-in (--push); by default the commit stays local.
#
# Usage: finish-commit.sh <issue-id> <message-file> [--push]
#
# Contract: caller has already staged the files to commit (via `git add
# <files>`). This script does NOT stage anything — that decision is the
# caller's. It commits whatever is currently staged.
#
# Path selection by git state:
#   - Staged changes exist, in a linked worktree, with tracked changes left
#     unstaged → error, nothing committed. A `/start wt` worktree holds one
#     issue's work, so what is unstaged there is the rest of this commit: after
#     a `git add` that failed and staged nothing, BF-3733 landed as a
#     rename-only commit and a second one. The shared checkout carries other
#     sessions' edits and is not judged.
#   - Staged changes exist → commit -F <message-file>, then push under --push.
#   - Nothing staged but unstaged tracked changes exist → error (caller
#     forgot to stage).
#   - Already committed, ahead of upstream → push under --push, else a reminder.
#   - No upstream (branch never pushed) → under --push, publish with
#     --set-upstream origin HEAD; otherwise say how to.
#   - In sync with upstream → no-op.
#
# Validates that the message contains the issue ID (Linear auto-linking
# requires it).
#
# Exit codes:
#   0 success
#   1 validation error (bad ID, missing message file, ID not in message, unknown flag)
#   2 git/push failure, unstaged-only state, or a partial commit refused in a linked worktree

set -eo pipefail

if [ "$#" -ge 1 ] && { [ "$1" = "-h" ] || [ "$1" = "--help" ]; }; then
  sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

if [ $# -lt 2 ]; then
  echo "Usage: $0 <issue-id> <message-file> [--push]" >&2
  exit 1
fi

issue_id="$1"
message_file="$2"
shift 2

push=0
while [ $# -gt 0 ]; do
  case "$1" in
    --push) push=1; shift ;;
    *) echo "ERROR: unknown arg '$1' (expected: --push; the default is no push)" >&2; exit 1 ;;
  esac
done

if ! [[ "$issue_id" =~ ^[A-Z]+-[0-9]+$ ]]; then
  echo "ERROR: issue-id '$issue_id' must match ^[A-Z]+-[0-9]+\$" >&2
  exit 1
fi

if [ ! -f "$message_file" ]; then
  echo "ERROR: message file '$message_file' does not exist" >&2
  exit 1
fi
if [ ! -s "$message_file" ]; then
  echo "ERROR: message file '$message_file' is empty" >&2
  exit 1
fi

if ! grep -q -F "$issue_id" "$message_file"; then
  echo "ERROR: commit message must contain '$issue_id' for Linear auto-linking." >&2
  echo "       Message file: $message_file" >&2
  exit 1
fi

# Probe state.
has_staged=0
if ! git diff --cached --quiet; then has_staged=1; fi

has_unstaged=0
if ! git diff --quiet; then has_unstaged=1; fi

has_upstream=0
ahead=0
if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  has_upstream=1
  ahead=$(git rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
fi

do_push() {
  if [ "$push" -eq 0 ]; then
    if [ "$has_upstream" -eq 1 ]; then
      echo "Not pushed (push is opt-in: \`/finish push\`). Push when ready: \`git push\`"
    else
      echo "Not pushed (push is opt-in: \`/finish push\`). Branch has no upstream; publish when ready: \`git push --set-upstream origin HEAD\`"
    fi
    return 0
  fi
  if [ "$has_upstream" -eq 1 ]; then
    if ! git push; then
      echo "ERROR: git push failed" >&2
      return 2
    fi
  else
    # No upstream — the branch was never pushed. Set it on first push; a bare
    # `git push` fails here unless push.autoSetupRemote is enabled. This is the
    # common case for /finish pr on an ad-hoc local branch.
    if ! git push --set-upstream origin HEAD; then
      echo "ERROR: git push --set-upstream origin HEAD failed" >&2
      return 2
    fi
  fi
}

in_linked_worktree=0
git_dir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null || true)
common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
if [ -n "$git_dir" ] && [ -n "$common_dir" ] && [ "$git_dir" != "$common_dir" ]; then in_linked_worktree=1; fi

if [ "$has_staged" -eq 1 ]; then
  if [ "$in_linked_worktree" -eq 1 ] && [ "$has_unstaged" -eq 1 ]; then
    unstaged=$(git diff --name-status)
    echo "ERROR: refusing a partial commit — this worktree has tracked changes that are not staged:" >&2
    head -20 <<<"$unstaged" | sed 's/^/         /' >&2
    echo "       Nothing was committed. Stage them (\`git add <files>\`; one that exits non-zero can have staged nothing) and re-run." >&2
    echo "       A change that is not this issue's: in a /start wt worktree restore it from HEAD by copy" >&2
    echo "       (\`git show HEAD:<path> >| <path>\`) and re-run the check; in any other worktree ask whose it is first." >&2
    exit 2
  fi
  if ! git commit -F "$message_file"; then
    echo "ERROR: git commit failed" >&2
    exit 2
  fi
  if ! do_push; then exit 2; fi
  exit 0
fi

if [ "$has_unstaged" -eq 1 ]; then
  echo "ERROR: tracked changes exist but nothing is staged." >&2
  echo "       Stage relevant files first (\`git add <files>\`), then re-run." >&2
  exit 2
fi

if [ "$ahead" -gt 0 ]; then
  echo "Already committed; $ahead commit(s) ahead of upstream."
  if ! do_push; then exit 2; fi
  exit 0
fi

if [ "$has_upstream" -eq 0 ]; then
  # Nothing to commit, but the branch has no upstream — it was never pushed, so it is NOT on the
  # remote (don't falsely report "nothing to do"). Under --push publish it so a PR / the remote has
  # the branch; otherwise do_push names the publish command.
  if [ "$push" -eq 1 ]; then
    echo "Branch has no upstream; publishing it to origin."
  fi
  if ! do_push; then exit 2; fi
  exit 0
fi

echo "Code is already on remote — nothing to do."
exit 0
