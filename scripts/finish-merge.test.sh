#!/usr/bin/env bash
# Functional suite for finish-merge.sh's generated-artifact discard guard (assert_no_ours_discards)
# plus the merge/conflict seams around it — including the merged-tree gate (exit 5): every merge of
# source into the worktree branch ends the invocation before anything lands, so the caller can run
# the project check on the combined tree, and the re-run finalizes. Builds throwaway repos with real linked worktrees and drives
# the real script end to end — including its unconditional with-repo-lock.py re-exec.
#
# The guard exists because a merge=ours driver on generated files (schema.json, codegen outputs,
# db/schema.rb) resolves a two-sided change by silently KEEPING the worktree branch's copy: a sibling
# issue's regenerated hunks are dropped from the shared branch with no conflict, every worktree forked
# afterwards inherits a red baseline, and CI can only rebuild derived outputs from the committed root
# artifact. The guard is content-based and audits every merge commit on the worktree branch, so it also
# catches a manual mid-issue `git merge <source>` that baked the loss before /finish ran.
#
# GROW THIS SUITE, NEVER PRUNE IT. Add the case WITH the fix; never delete one to "clean up".
#
# ENVIRONMENT FACTS THE CASES DEPEND ON:
#   • Each fixture repo sets `merge.ours.driver = true`, exactly as the consuming repos'
#     .gitattributes header prescribes. Without the config the driver named in .gitattributes is
#     undefined and git falls back to a normal text merge — the discard cases then CONFLICT instead of
#     silently keeping ours, and case 2 fails loudly on the wrong message rather than passing vacuously.
#   • Fixture worktrees are unstamped, so finish-merge.sh's wt-identity tier skips itself
#     (wt_identity_load fails → no corruption gate interferes with the cases). Case 9 stamps its own,
#     because the stamp's sidecar is what that case is about.
#   • finish-merge.sh re-execs itself and sources its libraries from $HOME/.claude, so the whole suite runs under a
#     fake HOME linking the tree beside it: under the real one, a worktree's run drives the installed copy. The lock
#     files with-repo-lock.py never deletes, and anything the merge queue writes, land there and go with the run.
#   • Cases 11–14 put the checkout on source to reach exit 3, which self-enqueues to the merge queue; they use a
#     second fake HOME without merge-queue.sh (run_fm_home).
#   • `gh` is a stub on PATH for the whole suite, so no case can reach the real one. It answers $ROOT/gh.json, fails
#     when that is absent, and logs each call to $ROOT/gh.log.
#   • Merge turns (cases 21 on) are held by sessions, so the suite drops the identity of the session running it and each
#     case names its own: `as <id>` presents a job dir whose state.json the case writes, `as -` presents none.

set -uo pipefail

# Inherited overrides would silently change what the cases prove: the lock sentinel skips the re-exec,
# the identity skip disables a gate, and the guard skip turns every discard case green.
unset _FINISH_MERGE_LOCK_PID _WITH_REPO_LOCK_HELD _WT_SKIP_IDENTITY_CHECK _FM_SKIP_OURS_GUARD
unset CLAUDE_JOB_DIR CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID CLAUDE_HARNESS_PID MERGE_TURN_GATE_SECS MERGE_TURN_WAIT_SECS

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM="$DIR/finish-merge.sh"

ROOT=$(mktemp -d)
# `cd ""` succeeds and `git -C ""` probes the invoking directory, so an empty workspace would silently
# retarget the reclaim below at the real repository's locks.
[ -n "$ROOT" ] || { echo "ERROR: mktemp -d failed; refusing an empty workspace path." >&2; exit 1; }
ROOT_PHYS="$(cd "$ROOT" && pwd -P)"
[ -n "$ROOT_PHYS" ] || { echo "ERROR: could not resolve a physical path for '$ROOT'." >&2; exit 1; }

trap 'rm -rf "$ROOT"' EXIT
trap 'exit 130' INT TERM

mkdir -p "$ROOT/suite-home/.claude/scripts" "$ROOT/bin"
ln -s "$DIR/../lib" "$ROOT/suite-home/.claude/lib"
for f in "$DIR"/*; do ln -s "$f" "$ROOT/suite-home/.claude/scripts/$(basename "$f")"; done
cat > "$ROOT/bin/gh" <<'EOF'
#!/bin/bash
echo "$(pwd -P) :: $*" >> "$GH_STUB_DIR/gh.log"
[ -f "$GH_STUB_DIR/gh.sleep" ] && exec sleep 60
[ -f "$GH_STUB_DIR/gh.json" ] || { echo "gh: HTTP 502" >&2; exit 1; }
cat "$GH_STUB_DIR/gh.json"
EOF
chmod +x "$ROOT/bin/gh"
export HOME="$ROOT/suite-home" GH_STUB_DIR="$ROOT" PATH="$ROOT/bin:$PATH"

pass=0; fail=0
ck() { # ck <label> <expected-substring> <actual-text>
  if printf '%s' "$3" | grep -q -- "$2"; then pass=$((pass+1)); echo "  PASS  $1"
  else fail=$((fail+1)); echo "  FAIL  $1"; echo "        want ~ $2"; echo "        got    $3"; fi
}
ck_eq() { # ck_eq <label> <want> <got>
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1"
  else fail=$((fail+1)); echo "  FAIL  $1"; echo "        want = $2"; echo "        got    $3"; fi
}
ck_absent() { # ck_absent <label> <forbidden-substring> <actual-text>
  if printf '%s' "$3" | grep -q -- "$2"; then fail=$((fail+1)); echo "  FAIL  $1"; echo "        must not contain $2"
  else pass=$((pass+1)); echo "  PASS  $1"; fi
}

# mk_repo <name> — fresh main repo (on `main`) + `source` branch + linked worktree on `bf-t`.
# gen.txt carries merge=ours (the generated artifact); src.txt is an ordinary file.
mk_repo() {
  local d="$ROOT/$1"
  R="$d/repo"; WT="$d/wt"; MSG="$d/msg.md"; SRC=source
  mkdir -p "$d"
  git -C "$d" init -q -b main repo
  git -C "$R" config user.email t@t.test
  git -C "$R" config user.name tester
  git -C "$R" config merge.ours.driver true
  printf 'gen.txt merge=ours\n' > "$R/.gitattributes"
  printf 'g0\n' > "$R/gen.txt"
  printf 's0\n' > "$R/src.txt"
  git -C "$R" add -A
  git -C "$R" commit -qm init
  git -C "$R" branch -q source
  git -C "$R" worktree add -q -b bf-t "$WT" source
  printf 'Merge bf-t\n' > "$MSG"
}

src_commit() { # src_commit <file> <content> [<file> <content> ...] — commit on source, restore main
  git -C "$R" checkout -q source
  while [ $# -ge 2 ]; do printf '%s\n' "$2" > "$R/$1"; shift 2; done
  git -C "$R" add -A
  git -C "$R" commit -qm "source work"
  git -C "$R" checkout -q main
}

wt_commit() { # wt_commit <file> <content> [...]
  while [ $# -ge 2 ]; do printf '%s\n' "$2" > "$WT/$1"; shift 2; done
  git -C "$WT" add -A
  git -C "$WT" commit -qm "wt work"
}

run_fm() { # run_fm [VAR=val] — sets RC and OUT (combined output)
  local envpair="${1:-}"
  if [ -n "$envpair" ]; then
    OUT=$( (cd "$R" && env "$envpair" "$FM" "$WT" "$SRC" bf-t "$MSG") 2>&1 ); RC=$?
  else
    OUT=$( (cd "$R" && "$FM" "$WT" "$SRC" bf-t "$MSG") 2>&1 ); RC=$?
  fi
}

blob() { git -C "$R" show "source:$1" 2>/dev/null; }

echo "=== case 1: control — each side changes a different file, no driver involvement; the merged-tree gate stops first ==="
mk_repo c1
src_commit src.txt s1
wt_commit gen.txt g2
run_fm
ck_eq "source advanced: exit 5 before anything lands" 5 "$RC"
ck "MERGED-SOURCE message" "MERGED-SOURCE" "$OUT"
ck_eq "worktree carries source's delta after the merge" s1 "$(cat "$WT/src.txt")"
ck_eq "source not advanced yet" g0 "$(blob gen.txt)"
run_fm
ck_eq "re-run after the gate: exit 0" 0 "$RC"
ck_eq "source has wt's gen" g2 "$(blob gen.txt)"
ck_eq "source kept its src" s1 "$(blob src.txt)"
ck "a landed merge still says so" "Merged successfully. Worktree and branch removed." "$OUT"
ck_absent "a landed merge is not a no-code" "NO-CODE" "$OUT"
[ ! -d "$WT" ] && { pass=$((pass+1)); echo "  PASS  worktree removed"; } || { fail=$((fail+1)); echo "  FAIL  worktree still present"; }

echo "=== case 1b: source-only change to the generated file fast-paths in (no driver, no fire) ==="
mk_repo c1b
src_commit gen.txt g1 src.txt s1
wt_commit feat.txt f1
run_fm
ck_eq "source advanced: exit 5 (gate)" 5 "$RC"
ck_absent "no driver fire on a one-sided generated change" "GENERATED-DISCARD" "$OUT"
run_fm
ck_eq "re-run after the gate: exit 0" 0 "$RC"
ck_eq "source keeps its gen" g1 "$(blob gen.txt)"

echo "=== case 2: two-sided generated change — discard detected, then regen clears it ==="
mk_repo c2
src_commit gen.txt g1-source src.txt s1-source
wt_commit gen.txt g2-wt
run_fm
ck_eq "exit 2" 2 "$RC"
ck "GENERATED-DISCARD message" "GENERATED-DISCARD" "$OUT"
ck "names the file" "gen.txt" "$OUT"
ck_absent "not reported as a conflict" "CONFLICT:" "$OUT"
ck_eq "driver kept ours in the worktree" g2-wt "$(cat "$WT/gen.txt")"
ck_eq "merge brought source's ordinary file" s1-source "$(cat "$WT/src.txt")"
wt_commit gen.txt g3-union   # the post-merge regeneration
run_fm
ck_eq "re-run after regen: exit 0" 0 "$RC"
ck_eq "source has the regenerated union" g3-union "$(blob gen.txt)"
ck_eq "source kept its ordinary file" s1-source "$(blob src.txt)"
[ ! -d "$WT" ] && { pass=$((pass+1)); echo "  PASS  worktree removed"; } || { fail=$((fail+1)); echo "  FAIL  worktree still present"; }

echo "=== case 3: two-sided but identical content — nothing discarded, no fire ==="
mk_repo c3
src_commit gen.txt gX src.txt s1
wt_commit gen.txt gX
run_fm
ck_eq "source advanced: exit 5 (gate), guard silent" 5 "$RC"
ck_absent "identical content is not a discard" "GENERATED-DISCARD" "$OUT"
run_fm
ck_eq "re-run after the gate: exit 0" 0 "$RC"
ck_eq "gen content correct" gX "$(blob gen.txt)"

echo "=== case 4: manual mid-issue merge baked the discard before /finish — still caught ==="
mk_repo c4
src_commit gen.txt g1-source src.txt s1-source
wt_commit gen.txt g2-wt
git -C "$WT" merge -q --no-edit source >/dev/null 2>&1
run_fm
ck_eq "exit 2" 2 "$RC"
ck "caught the baked manual merge" "GENERATED-DISCARD" "$OUT"

echo "=== case 5: escape hatch ships a deliberate discard ==="
mk_repo c5
src_commit gen.txt g1-source src.txt s1-source
wt_commit gen.txt g2-wt
run_fm _FM_SKIP_OURS_GUARD=1
ck_eq "exit 5 under _FM_SKIP_OURS_GUARD=1 (the gate still stops)" 5 "$RC"
run_fm _FM_SKIP_OURS_GUARD=1
ck_eq "re-run: exit 0 under _FM_SKIP_OURS_GUARD=1" 0 "$RC"
ck_eq "discard shipped deliberately" g2-wt "$(blob gen.txt)"

echo "=== case 6: ordinary conflict path unchanged, and the guard stays silent on the resolved merge ==="
mk_repo c6
src_commit src.txt s1-source
wt_commit src.txt s1-wt
run_fm
ck_eq "exit 2" 2 "$RC"
ck "reported as a conflict" "CONFLICT" "$OUT"
ck_absent "not a discard" "GENERATED-DISCARD" "$OUT"
printf 'sR\n' > "$WT/src.txt"
git -C "$WT" add src.txt
git -C "$WT" commit -q -F "$MSG"
run_fm
ck_eq "re-run after resolution: exit 0" 0 "$RC"
ck_eq "source has the resolution" sR "$(blob src.txt)"

echo "=== case 7: source advances between the gate and the re-run — the re-merge under the lock gates again, then lands ==="
mk_repo c7
src_commit src.txt s1
wt_commit feat.txt f1
run_fm
ck_eq "first catch-up merge: exit 5" 5 "$RC"
src_commit other.txt o1
run_fm
ck_eq "re-merge under the lock: exit 5 again" 5 "$RC"
ck "re-merge reported as MERGED-SOURCE" "MERGED-SOURCE" "$OUT"
ck_eq "worktree carries the second source delta" o1 "$(cat "$WT/other.txt")"
ck_eq "source still without the feature" "" "$(blob feat.txt)"
run_fm
ck_eq "third run lands: exit 0" 0 "$RC"
ck_eq "source has the feature" f1 "$(blob feat.txt)"
[ ! -d "$WT" ] && { pass=$((pass+1)); echo "  PASS  worktree removed"; } || { fail=$((fail+1)); echo "  FAIL  worktree still present"; }

echo "=== case 8: commit.gpgsign reaches the reconstructed merge commit — commit-tree is plumbing and ignores the config on its own ==="
mk_repo c8
src_commit src.txt s1
wt_commit feat.txt f1
run_fm
ck_eq "catch-up merge: exit 5" 5 "$RC"
# Configured only now, after the catch-up merge: the fixture's own commits and the in-worktree merge would
# otherwise fail on the bogus signer before the divergent re-run — the one path this case is about.
git -C "$R" config commit.gpgsign true
git -C "$R" config gpg.format openpgp
git -C "$R" config gpg.program /nonexistent-gpg
run_fm
ck_eq "signing on but broken: the reconstruction fails instead of landing unsigned" 1 "$RC"
ck "reports the commit-tree failure" "commit-tree failed" "$OUT"
ck_eq "source untouched" "" "$(blob feat.txt)"
git -C "$R" config commit.gpgsign false
run_fm
ck_eq "signing off: exit 0" 0 "$RC"
ck_eq "source has the feature" f1 "$(blob feat.txt)"
ck_eq "merge commit rebuilt with two parents" 2 "$(git -C "$R" cat-file -p source | grep -c '^parent ')"
ck_eq "and unsigned" 0 "$(git -C "$R" cat-file -p source | grep -c '^gpgsig')"

echo "=== case 9: a successful merge removes the worktree's identity sidecar with the worktree ==="
# CLAUDE_JOB_DIR is blanked on both the stamp and the merge so neither touches a real session's job dir. The
# worktree sits at the production path: the sidecar is keyed on the directory's basename, which /start makes
# the issue slug, and mk_repo's `wt` would name a sidecar nothing stamped.
mk_repo c9
git -C "$R" worktree remove "$WT"
WT="$R/.claude/worktrees/bf-t"
git -C "$R" worktree add -q "$WT" bf-t
git -C "$R" config extensions.worktreeConfig true
base=$(git -C "$R" rev-parse source)
CLAUDE_JOB_DIR='' bash -c '. "$1"; wt_identity_stamp "$2" "$2" BF-T bf-t source "$3" >/dev/null' _ "$DIR/wt-identity.sh" "$WT" "$base"
SIDECAR="$R/.claude/worktree-identity/wt-identity-bf-t.env"
ck_eq "fixture: the stamp wrote the repo sidecar" PRESENT "$([ -f "$SIDECAR" ] && echo PRESENT || echo ABSENT)"
wt_commit feat.txt f1
run_fm CLAUDE_JOB_DIR=
ck_eq "exit 0" 0 "$RC"
ck_eq "source has the feature" f1 "$(blob feat.txt)"
ck_eq "worktree removed" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"
ck_eq "the repo identity sidecar is removed with the worktree" ABSENT "$([ -f "$SIDECAR" ] && echo PRESENT || echo ABSENT)"
ck_eq "the identity directory's .gitignore stays" PRESENT "$([ -f "$R/.claude/worktree-identity/.gitignore" ] && echo PRESENT || echo ABSENT)"

echo "=== case 10: the merge lands but the worktree cannot be removed — reported as CLEANUP-FAILED, never as success and never forced ==="
# The 2026-10-07 shape: a tool wrote an untracked file into the worktree, so `git worktree remove` refuses after
# the merge has landed. Eleven issues shipped that way with the leftover reported nowhere. Source advances during
# the issue so the merge takes the divergent commit-tree path, which is what every fleet merge takes.
mk_repo c10
src_commit src.txt s1
wt_commit feat.txt f1
run_fm
ck_eq "catch-up merge: exit 5" 5 "$RC"
printf 'stray\n' > "$WT/AGENTS.md"
mkdir -p "$R/.claude/merge-queue" && : > "$R/.claude/merge-queue/wt.json"   # the slug finish-merge dequeues is the worktree's basename
run_fm
ck_eq "the merge still lands: exit 0" 0 "$RC"
ck_eq "source has the feature" f1 "$(blob feat.txt)"
ck_eq "merge commit rebuilt with two parents" 2 "$(git -C "$R" cat-file -p source | grep -c '^parent ')"
ck "the leftover is named on a tagged line" "CLEANUP-FAILED: worktree $WT" "$OUT"
ck "the blocking path is listed" "?? AGENTS.md" "$OUT"
ck "the remedy names the branch delete" "git branch -D 'bf-t'" "$OUT"
ck "the remedy names the orig ref" "refs/finish-merge/bf-t-orig" "$OUT"
ck_absent "no unconditional success line" "Worktree and branch removed" "$OUT"
ck_eq "worktree left in place (never --force)" PRESENT "$([ -d "$WT" ] && echo PRESENT || echo GONE)"
ck_eq "the untracked file survives" stray "$(cat "$WT/AGENTS.md")"
ck_eq "branch left intact" PRESENT "$(git -C "$R" rev-parse --verify --quiet bf-t >/dev/null 2>&1 && echo PRESENT || echo GONE)"
ck_eq "orig ref left intact" PRESENT "$(git -C "$R" show-ref --verify --quiet refs/finish-merge/bf-t-orig && echo PRESENT || echo GONE)"
ck_eq "a pending merge-queue marker is still cleared (the merge landed)" ABSENT "$([ -f "$R/.claude/merge-queue/wt.json" ] && echo PRESENT || echo ABSENT)"
# The remedy the message prints is what a human runs once the path is judged scratch.
rm -f "$WT/AGENTS.md"
git -C "$R" worktree remove "$WT" && git -C "$R" branch -D bf-t >/dev/null && git -C "$R" update-ref -d refs/finish-merge/bf-t-orig
ck_eq "the printed remedy clears the leftover" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"

# Cases 11–14 put the main checkout ON source, where the advance is `git merge --ff-only` over whatever the checkout holds. Any dirt
# there used to defer the merge, and on 2026-10-11 one uncommitted comment in a fleet's main checkout queued every session's last ship.
# Now git decides: an edit to a path the merge leaves alone rides along, one in its way defers. A deferral exits 3, which self-enqueues
# under $HOME, so these cases run under a fake HOME linking every real script except merge-queue.sh — enqueue_transient returns
# early when that file is absent.
FAKE_HOME="$ROOT/home"
mkdir -p "$FAKE_HOME/.claude/scripts"
ln -s "$DIR/../lib" "$FAKE_HOME/.claude/lib"
for f in "$DIR"/*; do
  [ "$(basename "$f")" = merge-queue.sh ] || ln -s "$f" "$FAKE_HOME/.claude/scripts/$(basename "$f")"
done
run_fm_home() { OUT=$( (cd "$R" && HOME="$FAKE_HOME" "$FM" "$WT" source bf-t "$MSG") 2>&1 ); RC=$?; }

echo "=== case 11: main checkout on source with an unstaged edit the merge does not touch — the merge lands and the edit survives ==="
mk_repo c11
wt_commit src.txt s2
git -C "$R" checkout -q source
printf 'g-dirty\n' > "$R/gen.txt"
run_fm_home
ck_eq "the merge lands: exit 0" 0 "$RC"
ck_eq "source has the worktree's change" s2 "$(blob src.txt)"
ck_eq "the checkout's tree was fast-forwarded" s2 "$(cat "$R/src.txt")"
ck_eq "the unrelated edit is untouched" g-dirty "$(cat "$R/gen.txt")"
ck_eq "and still uncommitted" " M gen.txt" "$(git -C "$R" status --porcelain)"

echo "=== case 12: main checkout on source with a STAGED edit the merge does not touch — the merge lands and the index survives ==="
mk_repo c12
wt_commit src.txt s2
git -C "$R" checkout -q source
printf 'g-staged\n' > "$R/gen.txt"
git -C "$R" add gen.txt
run_fm_home
ck_eq "the merge lands: exit 0" 0 "$RC"
ck_eq "source has the worktree's change" s2 "$(blob src.txt)"
ck_eq "the staged edit is still staged" "M  gen.txt" "$(git -C "$R" status --porcelain)"

echo "=== case 13: main checkout on source with an edit to a file the merge changes — deferred, nothing moved, the path named ==="
mk_repo c13
wt_commit src.txt s2
git -C "$R" checkout -q source
src_before=$(git -C "$R" rev-parse source)
printf 's-dirty\n' > "$R/src.txt"
run_fm_home
ck_eq "deferred: exit 3" 3 "$RC"
ck "the deferral says the checkout is in the way" "is in this merge's way" "$OUT"
ck "git's message names the path" "src.txt" "$OUT"
ck_absent "not misreported as contention" "continuous contention" "$OUT"
ck_eq "source did not move" "$src_before" "$(git -C "$R" rev-parse source)"
ck_eq "the edit is untouched" s-dirty "$(cat "$R/src.txt")"
ck_eq "the worktree is intact" PRESENT "$([ -d "$WT" ] && echo PRESENT || echo GONE)"

echo "=== case 14: main checkout on source with an untracked file where the merge adds one — deferred with the path, not 50 contention loops ==="
mk_repo c14
wt_commit new.txt n1
git -C "$R" checkout -q source
src_before=$(git -C "$R" rev-parse source)
printf 'n-untracked\n' > "$R/new.txt"
run_fm_home
ck_eq "deferred: exit 3" 3 "$RC"
ck "git's message names the untracked path" "new.txt" "$OUT"
ck_absent "not misreported as contention" "continuous contention" "$OUT"
ck_eq "source did not move" "$src_before" "$(git -C "$R" rev-parse source)"
ck_eq "the untracked file is untouched" n-untracked "$(cat "$R/new.txt")"

echo "=== case 15: a branch with no commits beyond source — NO-CODE, nothing merged, no catch-up round, no borrowed landing line ==="
# The 2026-10-31 shape (BF-2697, a deploy-gated measurement): source moved during the issue and the branch carries nothing.
# Before the check the empty branch was fast-forwarded onto source (exit 5, then a project check of source's own tip), the
# re-run took the no-op arm, and the run ended on `Merged successfully` above the latest commit on source — another issue's.
mk_repo c15
src_commit src.txt s1
src_tip=$(git -C "$R" rev-parse source)
run_fm
ck_eq "exit 0" 0 "$RC"
ck "the NO-CODE line names the issue and the branch" "NO-CODE: WT — bf-t carries no commits beyond source; nothing to merge" "$OUT"
ck_absent "no catch-up merge round" "MERGED-SOURCE" "$OUT"
ck_absent "not reported as a merge" "Merged successfully" "$OUT"
ck_absent "source's own commit is not printed as the landing" "source work" "$OUT"
ck "the cleanup is reported as a no-merge" "Nothing to merge. Worktree and branch removed." "$OUT"
ck_eq "source did not move" "$src_tip" "$(git -C "$R" rev-parse source)"
ck_eq "worktree removed" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"
ck_eq "branch removed" GONE "$(git -C "$R" rev-parse --verify --quiet bf-t >/dev/null 2>&1 && echo PRESENT || echo GONE)"
ck_eq "orig ref removed" GONE "$(git -C "$R" show-ref --verify --quiet refs/finish-merge/bf-t-orig && echo PRESENT || echo GONE)"

echo "=== case 15b: no commits and source unmoved — the same NO-CODE, not a fast-forward of nothing ==="
mk_repo c15b
src_tip=$(git -C "$R" rev-parse source)
run_fm
ck_eq "exit 0" 0 "$RC"
ck "NO-CODE line" "NO-CODE: WT — bf-t carries no commits beyond source" "$OUT"
ck_absent "not reported as a merge" "Merged successfully" "$OUT"
ck_eq "source did not move" "$src_tip" "$(git -C "$R" rev-parse source)"
ck_eq "worktree removed" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"

echo "=== case 15c: no commits but an untracked file — NO-CODE and CLEANUP-FAILED both, the worktree kept ==="
mk_repo c15c
src_commit src.txt s1
printf 'stray\n' > "$WT/AGENTS.md"
run_fm
ck_eq "exit 0" 0 "$RC"
ck "NO-CODE line" "NO-CODE: WT — bf-t carries no commits beyond source" "$OUT"
ck "the untracked file still surfaces as CLEANUP-FAILED" "CLEANUP-FAILED: worktree $WT" "$OUT"
ck "the cleanup failure is reported as a no-merge" "Nothing to merge, but the worktree could not be removed." "$OUT"
ck_absent "not reported as a merge" "Merged successfully" "$OUT"
ck_eq "worktree left in place (never --force)" PRESENT "$([ -d "$WT" ] && echo PRESENT || echo GONE)"
ck_eq "the untracked file survives" stray "$(cat "$WT/AGENTS.md")"

echo "=== case 15d: no commits but a forgotten tracked edit — still the precondition failure, never a no-code ==="
mk_repo c15d
printf 's-edit\n' > "$WT/src.txt"
run_fm
ck_eq "exit 1" 1 "$RC"
ck "reported as uncommitted tracked changes" "uncommitted tracked changes" "$OUT"
ck_absent "no NO-CODE on a dirty worktree" "NO-CODE" "$OUT"
ck_eq "worktree intact" PRESENT "$([ -d "$WT" ] && echo PRESENT || echo GONE)"

echo "=== case 16: an empty ship-record commit with source advanced — lands as a zero-diff merge commit so its subject enters source's history ==="
# /finish Step 7's third shape: the fix landed under another issue's commit, so the branch's only commit is empty and names
# this issue. The release sweep finds an issue by its id in a deployed commit subject. Until 2026-11-10 the equal-trees arm
# kept source's tip, deleted the branch with the commit, and printed a landing line for a merge that never happened; the
# issue then sat in Ready For Release with nothing for the sweep to find.
mk_repo c16
git -C "$WT" commit -q --allow-empty -m "BF-T: shipped in BF-X's 0123abc"
record=$(git -C "$WT" rev-parse HEAD)
src_commit src.txt s1
src_before=$(git -C "$R" rev-parse source)
run_fm
ck_eq "catch-up merge: exit 5" 5 "$RC"
run_fm
ck_eq "re-run lands: exit 0" 0 "$RC"
ck_eq "source's tip is a merge commit" 2 "$(git -C "$R" cat-file -p source | grep -c '^parent ')"
ck_eq "its first parent is the previous tip" "$src_before" "$(git -C "$R" rev-parse 'source^1')"
ck_eq "its second parent is the record commit" "$record" "$(git -C "$R" rev-parse 'source^2')"
ck_eq "its subject is the merge message" "Merge bf-t" "$(git -C "$R" log -1 --format=%s source)"
ck "a subject scan of source reads the record" "BF-T: shipped in BF-X's 0123abc" "$(git -C "$R" log --format=%s source)"
ck_eq "zero diff against the previous tip" "" "$(git -C "$R" diff --stat "$src_before" source)"
ck "the landing line is true" "Merged successfully. Worktree and branch removed." "$OUT"
ck_absent "not a no-code" "NO-CODE" "$OUT"
ck_eq "worktree removed" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"
ck_eq "branch removed" GONE "$(git -C "$R" rev-parse --verify --quiet bf-t >/dev/null 2>&1 && echo PRESENT || echo GONE)"
ck_eq "orig ref removed" GONE "$(git -C "$R" show-ref --verify --quiet refs/finish-merge/bf-t-orig && echo PRESENT || echo GONE)"

echo "=== case 16b: the same record with source unmoved — a fast-forward, as before ==="
mk_repo c16b
git -C "$WT" commit -q --allow-empty -m "BF-T: shipped in BF-X's 0123abc"
record=$(git -C "$WT" rev-parse HEAD)
run_fm
ck_eq "exit 0" 0 "$RC"
ck_absent "no catch-up round" "MERGED-SOURCE" "$OUT"
ck_eq "source fast-forwarded to the record commit" "$record" "$(git -C "$R" rev-parse source)"
ck "the landing line" "Merged successfully. Worktree and branch removed." "$OUT"
ck_eq "worktree removed" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"

echo "=== case 16c: the record already merged into source by hand, source moved on — nothing to advance, no redundant-parent merge commit ==="
mk_repo c16c
git -C "$WT" commit -q --allow-empty -m "BF-T: shipped in BF-X's 0123abc"
record=$(git -C "$WT" rev-parse HEAD)
src_commit src.txt s1
run_fm
ck_eq "catch-up merge: exit 5" 5 "$RC"
git -C "$R" checkout -q source && git -C "$R" merge -q --no-edit "$record" && git -C "$R" checkout -q main
src_commit other.txt o1
run_fm
ck_eq "re-merge under the lock: exit 5" 5 "$RC"
src_before=$(git -C "$R" rev-parse source)
run_fm
ck_eq "exit 0" 0 "$RC"
ck_eq "source did not move: the record is already in its history" "$src_before" "$(git -C "$R" rev-parse source)"
ck "a subject scan of source still reads the record" "BF-T: shipped in BF-X's 0123abc" "$(git -C "$R" log --format=%s source)"
ck_eq "worktree removed" GONE "$([ -d "$WT" ] && echo PRESENT || echo GONE)"
ck_eq "branch removed" GONE "$(git -C "$R" rev-parse --verify --quiet bf-t >/dev/null 2>&1 && echo PRESENT || echo GONE)"

echo "=== case 17: an integration branch whose PR has merged, none open — refused before anything moves ==="
# The 2026-11-24 shape: a fleet session merged a finished issue into the integration branch 54 minutes after that branch's PR had merged.
# The fixtures are divergent on purpose: without the refusal the catch-up merge rewrites the worktree (exit 5).
mk_int() { # mk_int <name> <integration-branch> — mk_repo with `source` renamed to it, both sides one commit on
  mk_repo "$1"
  src_commit src.txt s1
  wt_commit feat.txt f1
  SRC="$2"
  git -C "$R" branch -q -m source "$SRC"
  rm -f "$GH_STUB_DIR/gh.log" "$GH_STUB_DIR/gh.json" "$GH_STUB_DIR/gh.sleep"
}
gh_answers() { printf '%s\n' "$1" > "$GH_STUB_DIR/gh.json"; }
gh_calls() { if [ -f "$GH_STUB_DIR/gh.log" ]; then grep -c . "$GH_STUB_DIR/gh.log"; else echo 0; fi; }
tips() { git -C "$R" rev-parse "$SRC" bf-t HEAD | paste -sd' ' -; }

for int in epic/e-1 seq/s-1; do
  mk_int "c17-${int%%/*}" "$int"
  gh_answers '[{"number":12,"state":"MERGED"}]'
  before=$(tips)
  run_fm
  ck_eq "$int: exit 1" 1 "$RC"
  ck "$int: names the PR and the branch" "ERROR: PR #12 from $int has already merged and none is open" "$OUT"
  ck "$int: names the recovery" "Recovery: retarget the issue onto the base branch or a fresh integration branch" "$OUT"
  ck "$int: names the follow-up PR" "epic-pr.sh" "$OUT"
  ck_eq "$int: source, worktree branch and main HEAD unmoved" "$before" "$(tips)"
  ck_eq "$int: main checkout still on main and clean" "main:" "$(git -C "$R" branch --show-current):$(git -C "$R" status --porcelain)"
  ck_eq "$int: no orig ref written" "" "$(git -C "$R" for-each-ref refs/finish-merge)"
  ck_eq "$int: gh asked once, about this head, from the main checkout" \
    "$(cd "$R" && pwd -P) :: pr list --head $int --state all --json number,state" "$(cat "$GH_STUB_DIR/gh.log")"
  run_fm
  ck_eq "$int: a re-run refuses the same way" 1 "$RC"
  ck_absent "$int: the lock was released" "waiting for" "$OUT"
done

echo "=== case 17b: the same, invoked from inside the worktree — gh still runs in the main checkout ==="
mk_int c17b epic/e-1
gh_answers '[{"number":12,"state":"MERGED"}]'
OUT=$( (cd "$WT" && "$FM" "$WT" "$SRC" bf-t "$MSG") 2>&1 ); RC=$?
ck_eq "exit 1" 1 "$RC"
ck "gh ran in the main checkout" "^$(cd "$R" && pwd -P) :: pr list" "$(cat "$GH_STUB_DIR/gh.log")"

echo "=== case 18: merged plus open, none, and only closed — the merge proceeds silently ==="
n=0
for answer in '[{"number":14,"state":"OPEN"},{"number":12,"state":"MERGED"}]' '[]' '[{"number":9,"state":"CLOSED"}]'; do
  n=$((n + 1))
  mk_int "c18-$n" epic/e-1
  gh_answers "$answer"
  run_fm
  ck_eq "$answer: exit 5 (the merged-tree gate)" 5 "$RC"
  ck_absent "$answer: no warning" "WARN" "$OUT"
  ck_absent "$answer: no error" "ERROR" "$OUT"
  run_fm
  ck_eq "$answer: lands" 0 "$RC"
  ck_eq "$answer: the integration branch has the feature" f1 "$(git -C "$R" show "$SRC:feat.txt" 2>/dev/null)"
  ck_eq "$answer: asked on each invocation" 2 "$(gh_calls)"
done

echo "=== case 19: gh failing, or answering something that is not the list — one warning, and the merge proceeds ==="
n=0
for answer in FAIL 'not json' '{"message":"Bad credentials"}'; do
  n=$((n + 1))
  mk_int "c19-$n" epic/e-1
  [ "$answer" = FAIL ] || gh_answers "$answer"
  run_fm
  ck_eq "$answer: exit 5" 5 "$RC"
  ck_eq "$answer: exactly one warning" 1 "$(printf '%s\n' "$OUT" | grep -c '^WARN: could not read the PR state of epic/e-1')"
  run_fm
  ck_eq "$answer: lands" 0 "$RC"
done

# This one waits out the 15-second bound, so it runs beside the cases after it, on a gh stub of its own, and is reported at the end.
(
  export GH_STUB_DIR="$ROOT/hang"; mkdir -p "$GH_STUB_DIR"; pass=0; fail=0
  echo "=== case 19b: gh hanging — stopped at the bound, warned, and the merge proceeds ==="
  mk_int c19b epic/e-1
  : > "$GH_STUB_DIR/gh.sleep"
  started=$SECONDS
  run_fm
  ck_eq "exit 5" 5 "$RC"
  ck "warns" "WARN: could not read the PR state of epic/e-1" "$OUT"
  ck_eq "well inside the stub's 60s sleep" yes "$([ $((SECONDS - started)) -lt 45 ] && echo yes || echo "no, $((SECONDS - started))s")"
  echo "$pass $fail" > "$GH_STUB_DIR/tally"
) > "$ROOT/c19b.out" 2>&1 & hanging=$!

echo "=== case 20: a source branch outside epic/* and seq/* — gh is not called, whatever it would answer ==="
n=0
for plain in source feature/epic/x epics/x sequence; do
  n=$((n + 1))
  mk_int "c20-$n" "$plain"
  gh_answers '[{"number":12,"state":"MERGED"}]'
  run_fm
  ck_eq "$plain: exit 5" 5 "$RC"
  ck_eq "$plain: gh not called" 0 "$(gh_calls)"
done

# ---- merge turns (lib/merge-turn.sh) ----
# Several worktrees on one repo, each driven as its own session. A worktree is named for its issue: branch bf-<n>, file
# <n>.txt, session job-<n>.
JOBS="$HOME/.claude/jobs"
TURN="$DIR/merge-turn.sh"
# With no identity in the environment the harness pid is found by walking ps, which would find the session running this
# suite; a ps that answers nothing is a process tree with no session in it.
mkdir -p "$ROOT/nops" && printf '#!/bin/bash\nexit 1\n' > "$ROOT/nops/ps" && chmod +x "$ROOT/nops/ps"
session() { mkdir -p "$JOBS/job-$1"; printf '{"state":"%s"}\n' "$2" > "$JOBS/job-$1/state.json"; }   # <n> <state>
as() { # as <n|-> <command...> — run in the repo as that session, or as no session at all
  local who="$1"; shift
  if [ "$who" = - ]; then (cd "$R" && PATH="$ROOT/nops:$PATH" "$@")
  else (cd "$R" && CLAUDE_JOB_DIR="$JOBS/job-$who" "$@"); fi
}
mk_line() { # mk_line <repo> <n>... — one worktree per <n>, all ready to merge, source one commit ahead of each
  local n; mk_repo "$1"; shift
  for n in "$@"; do add_ready "$n"; done
  src_commit "src.txt" moved
}
add_ready() { # <n>
  git -C "$R" worktree add -q -b "bf-$1" "$R/../$1" source
  echo "$1" > "$R/../$1/$1.txt"; git -C "$R/../$1" add -A; git -C "$R/../$1" commit -qm "$1 work"
  session "$1" working
}
land() { # land <n> [as] [source] — sets RC and OUT
  OUT=$( as "${2:-$1}" "$FM" "$R/../$1" "${3:-source}" "bf-$1" "$MSG" 2>&1 ); RC=$?
}
record() { printf '%s/.git/worktrees/%s/finish-merge-turn' "$R" "$1"; }
age_turn() { # <n> <seconds> — as if the turn's last stamp were that old
  sed "s/^since=.*/since=$(( $(date +%s) - $2 ))/" "$(record "$1")" > "$ROOT/aged" && cp "$ROOT/aged" "$(record "$1")"
}
has() { git -C "$R" cat-file -e "source:$1.txt" 2>/dev/null && echo yes || echo no; }

echo "=== case 21: a merge refused because source moved lands next — a sibling that asks meanwhile waits and is told for whom ==="
mk_line c21 x y
land x
ck_eq "x is refused: exit 5" 5 "$RC"
ck "and told it holds the turn" "TURN: X lands next on source" "$OUT"
tip=$(git -C "$R" rev-parse source); ybefore=$(git -C "$R" rev-parse bf-y)
land y
ck_eq "y waits: exit 6" 6 "$RC"
ck "y is told which issue it waits for" "WAITING-TURN: Y waits for X to land on source" "$OUT"
ck "and how to wait" "merge-turn.sh wait '" "$OUT"
ck_eq "source did not move" "$tip" "$(git -C "$R" rev-parse source)"
ck_eq "nothing was merged into y's branch" "$ybefore" "$(git -C "$R" rev-parse bf-y)"
land y
ck_eq "asking again does not get y in" 6 "$RC"
land x
ck_eq "x lands on its next ask: exit 0" 0 "$RC"
land y
ck_eq "y then takes in x's landing and is gated on the combination: exit 5" 5 "$RC"
ck_eq "with x's code in the tree y checks" x "$(cat "$R/../y/x.txt" 2>/dev/null)"
ck_eq "and not yet landed" no "$(has y)"
land y
ck_eq "y lands: exit 0" 0 "$RC"
ck_eq "both are on source" "yes yes" "$(has x) $(has y)"

echo "=== case 21b: a sibling that needs no catch-up waits too — landing it would move source under the holder's check ==="
mk_line c21b x
git -C "$R" worktree add -q -b bf-y "$R/../y" source
echo y > "$R/../y/y.txt"; git -C "$R/../y" add -A; git -C "$R/../y" commit -qm "y work"; session y working
land x; land y
ck_eq "exit 6" 6 "$RC"
ck_eq "y did not land" no "$(has y)"

echo "=== case 22: three ready together land in the order they asked, each refused once ==="
mk_line c22 x y z
land x; ck_eq "x refused" 5 "$RC"
land y; ck_eq "y waits" 6 "$RC"
land z; ck_eq "z waits" 6 "$RC"
ck "z waits for the head of the line" "Z waits for X" "$OUT"
land x; ck_eq "x lands after one refusal" 0 "$RC"
land z; ck_eq "z asks first, and still waits" 6 "$RC"
ck "for y, whose place is ahead" "Z waits for Y to land on source — it is next in the line" "$OUT"
land y; ck_eq "y refused once" 5 "$RC"
land z; ck_eq "z waits while y checks" 6 "$RC"
land y; ck_eq "y lands after one refusal" 0 "$RC"
land z; ck_eq "z refused once" 5 "$RC"
land z; ck_eq "z lands after one refusal" 0 "$RC"
ck_eq "landing order" "x y z" "$(git -C "$R" log --reverse --format=%s source | sed -n 's/ work$//p' | grep -v source | tr '\n' ' ' | sed 's/ $//')"

echo "=== case 23: a turn ends with its worktree ==="
mk_line c23 x y
land x; land y; ck_eq "y waits" 6 "$RC"
git -C "$R" worktree remove --force "$R/../x"
land y; ck_eq "x's worktree removed: y goes on" 5 "$RC"
land y; ck_eq "and lands" 0 "$RC"

echo "=== case 23b: a turn ends with its session, and the session that comes back starts again at the end ==="
mk_line c23b x y
land x; land y; ck_eq "y waits" 6 "$RC"
# The daemon writes `done` at the end of every turn, so a session whose turn ended on its backgrounded check rests in it.
printf '{"state":"done","inFlight":{"tasks":1,"kinds":["local_bash"]}}\n' > "$JOBS/job-x/state.json"
land y; ck_eq "x's turn ended with its check still running: y waits" 6 "$RC"
session x stopped
land y; ck_eq "x's session stopped: y goes on" 5 "$RC"
session x working
land x; ck_eq "x resumed: now it waits" 6 "$RC"
ck "for y" "X waits for Y" "$OUT"
land y; ck_eq "y lands" 0 "$RC"

echo "=== case 23c: a session with no job dir is judged by its process ==="
mk_line c23c x y
sleep 300 & holder=$!
OUT=$( (cd "$R" && CLAUDE_CODE_SESSION_ID=interactive CLAUDE_HARNESS_PID=$holder "$FM" "$R/../x" source bf-x "$MSG") 2>&1 ); RC=$?
ck_eq "x refused" 5 "$RC"
ck_eq "the record names the process" "pid=$holder" "$(grep '^pid=' "$(record x)")"
kill "$holder"; wait "$holder" 2>/dev/null
land y; ck_eq "its process is gone: y goes on" 5 "$RC"

echo "=== case 23d: a turn ends after its limit, which outlasts the longest check and wait measured ==="
mk_line c23d x y
land x
age_turn x 1500; land y; ck_eq "25 minutes in, y still waits" 6 "$RC"
age_turn x 2760; land y; ck_eq "46 minutes in, y goes on" 5 "$RC"
land x; ck_eq "x is late, so it waits" 6 "$RC"
land y; ck_eq "y lands" 0 "$RC"
mk_line c23d2 x
land x; age_turn x 2760; land x
ck_eq "late with nobody waiting costs nothing" 0 "$RC"

echo "=== case 23e: a holder that stops short of landing holds nobody ==="
mk_line c23e x y
land x; echo dirt >> "$R/../x/x.txt"
land x; ck_eq "x fails a precondition: exit 1" 1 "$RC"
land y; ck_eq "y goes on" 5 "$RC"
mk_line c23e2 x y
land x; as x "$TURN" release "$R/../x" >/dev/null
land y; ck_eq "x released its turn (a red combined tree): y goes on" 5 "$RC"

echo "=== case 24: a turn holds only its own source branch ==="
mk_line c24 x y
git -C "$R" branch -q other bf-y~1
land x
land y y other
ck_eq "a merge into another branch lands" 0 "$RC"
ck_eq "on that branch" y "$(git -C "$R" show other:y.txt)"

echo "=== case 25: waiting holds no lock, returns when the turn comes, and ends with its session ==="
mk_line c25 x y z
land x; land y
MERGE_TURN_POLL_SECS=1 as y "$TURN" wait "$R/../y" > "$ROOT/wait.out" 2>&1 & waiter=$!
sleep 2
ck_eq "still waiting while x checks" yes "$(kill -0 "$waiter" 2>/dev/null && echo yes || echo no)"
age_turn y 500; sleep 2
ck_eq "each look renews the place" yes "$([ $(( $(date +%s) - $(sed -n 's/^since=//p' "$(record y)") )) -lt 60 ] && echo yes || echo no)"
land x; ck_eq "x lands past the waiter: exit 0" 0 "$RC"
wait "$waiter"; ck_eq "the wait returns 0" 0 $?
ck "having named x" "Y waits for X to land on source" "$(cat "$ROOT/wait.out")"
ck "and called y" "Y lands next on source — re-run the merge" "$(cat "$ROOT/wait.out")"
land z; ck_eq "a new arrival waits for the one called" 6 "$RC"
session y stopped
OUT=$(as y "$TURN" wait "$R/../y" 2>&1); ck_eq "a wait whose session ended: exit 1" 1 $?
ck "says so" "the session waiting for Y has ended" "$OUT"
session y working; age_turn y 660
land z; ck_eq "called and silent past ten minutes: the next in line goes on" 5 "$RC"
OUT=$(as z "$TURN" wait "$R/../z" 2>&1); ck_eq "waiting on a turn already held returns at once" 0 $?
OUT=$(as - "$TURN" list "$R" 2>&1)
ck "list names the holder" "source *[0-9]* *Z *gating" "$OUT"

echo "=== case 26: the merge-queue drainer respects a turn, takes none itself, and a session's drain takes one like any merge ==="
QHOME="$ROOT/queue-home"; mkdir -p "$QHOME/.claude/scripts"
ln -s "$DIR/../lib" "$QHOME/.claude/lib"; ln -s "$JOBS" "$QHOME/.claude/jobs"
for f in "$DIR"/*; do [ "$(basename "$f")" = mark-ready-for-release.sh ] || ln -s "$f" "$QHOME/.claude/scripts/$(basename "$f")"; done
printf '#!/bin/bash\necho "$1 -> Ready For Release"\n' > "$QHOME/.claude/scripts/mark-ready-for-release.sh"
printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/osascript"; chmod +x "$QHOME/.claude/scripts/mark-ready-for-release.sh" "$ROOT/bin/osascript"
mk_line c26 x tt-2 z
printf ".claude/\n" >> "$R/.git/info/exclude"
QROOT=$(cd "$R" && pwd -P)
queue() { OUT=$( HOME="$QHOME" as "$1" "$QHOME/.claude/scripts/merge-queue.sh" "${@:2}" 2>&1 ); }
field() { jq -r ".$1" "$QROOT/.claude/merge-queue/tt-2.json"; }
queue - add tt-2 "$QROOT/../tt-2" source bf-tt-2 "$MSG" "$QROOT" "blocked earlier"
land x; ck_eq "x holds the turn" 5 "$RC"
queue - drain "$QROOT"
ck "the drainer waits" "WAITING-TURN: TT-2" "$OUT"
ck_eq "y did not land" no "$(has tt-2)"
ck_eq "its marker is kept, unflagged and uncounted" "false false 0" "$(field hard_failed) $(field needs_gate) $(field attempts)"
ck_eq "and it takes no place" no "$([ -f "$(record tt-2)" ] && echo yes || echo no)"
land x; ck_eq "x lands" 0 "$RC"
queue - drain "$QROOT"
ck "the next pass merges source in and asks for a session" "NEEDS-GATE: TT-2" "$OUT"
ck_eq "still holding nobody, since no session is checking" no "$([ -f "$(record tt-2)" ] && echo yes || echo no)"
src_commit src.txt again
queue tt-2 drain TT-2
ck "a session's own drain is refused because source moved" "NEEDS-GATE: TT-2" "$OUT"
land z; ck_eq "and takes the turn: z waits" 6 "$RC"
ck "for y" "Z waits for TT-2" "$OUT"
queue tt-2 drain TT-2
ck "y lands from the queue" "DRAINED: TT-2" "$OUT"
land z; ck_eq "z goes on" 5 "$RC"

echo "=== case 27: a branch with nothing to merge waits for nobody ==="
mk_line c27 x
git -C "$R" worktree add -q -b bf-w "$R/../w" source; session w working
land x; land w
ck_eq "exit 0" 0 "$RC"
ck "NO-CODE" "NO-CODE: W" "$OUT"

echo "=== case 28: a conflict holds the turn while it is resolved ==="
mk_line c28 x y
echo mine > "$R/../x/src.txt"; git -C "$R/../x" commit -qam "x src"
land x; ck_eq "x conflicts: exit 2" 2 "$RC"
land y; ck_eq "y waits" 6 "$RC"
land x; ck_eq "x asks before resolving: exit 2 again" 2 "$RC"
land y; ck_eq "and keeps the turn" 6 "$RC"
echo both > "$R/../x/src.txt"; git -C "$R/../x" add src.txt; git -C "$R/../x" commit -qm resolved
land x; ck_eq "x lands" 0 "$RC"

wait "$hanging"; cat "$ROOT/c19b.out"
if read -r p f < "$ROOT/hang/tally"; then pass=$((pass + p)); fail=$((fail + f)); else fail=$((fail + 1)); echo "  FAIL  case 19b left no tally"; fi

echo ""
echo "finish-merge.test.sh: $pass passed, $fail failed"
[ "$fail" = 0 ]
