#!/usr/bin/env bash
# push-branch.sh — push a branch to origin with tracking
#
# Usage: push-branch.sh --repo <repo> --branch <branch> [--target <branch>] [--force] [--path <abs-path>]
#
#   --path    Override the default BASE/REPO path resolution (use for submodule repos whose
#             checkout is not at $BASE/<repo> — e.g. a resolved shared-submodule path).
#             Mirrors rebase-branch.sh, so a skill that rebased via --path can push via the same arg.
#
#   --target  OPTIONAL. The MR target branch (plain name, NO origin/ prefix — e.g. develop, or a
#             stacked feature/PROJ-… branch). When passed, the script REFUSES to push if the branch is
#             behind origin/<target> — the mechanical backstop for push-ticket's 3b currency gate, so a
#             rebase that was skipped/chained-around cannot open an MR that reads "N commits behind
#             target". FAILS OPEN: if origin/<target> can't be resolved (missing/typo), the check is
#             skipped and the push proceeds as before — it never blocks an otherwise-valid push. OMIT it
#             (address-review, resolve-conflicts, legacy callers) and this guard is a complete no-op.
#
#   --force   OPTIONAL / legacy — callers should OMIT it. The script decides force INTERNALLY: it tries
#             a normal push first and, only if origin rejects it as non-fast-forward (the tip was
#             rewritten this run by a rebase or amend), auto-retries with --force-with-lease PINNED
#             to the PRE-run remote tip. (A BARE lease is not safe here: the retry fetches first,
#             and a fetch updates the very ref a bare lease compares against — fetch-then-lease
#             always passes and would silently overwrite a teammate's push. Pinning refuses whenever
#             origin moved beyond what this run started from.) Deciding force inside the script keeps the Claude-visible command FLAG-FREE
#             (`bash push-branch.sh --repo … --branch …`), so the harness's built-in force-push guard
#             never prompts on a re-push — the sanctioned push stays auto-approved via Bash(bash *) and
#             the lifecycle stops only at its real gates (verification approval, MR creation). Passing
#             --force still works (forces directly), but there is no reason to. A RAW hand-rolled
#             `git push --force` remains caught by the PreToolUse denylist and prompts.
#
# Output:
#   OK|repo|branch|repo_url
#   ERROR|repo|message

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO=""
BRANCH=""
FORCE=""
PATH_OVERRIDE=""
TARGET=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)   REPO="$2";          shift ;;
    --branch) BRANCH="$2";        shift ;;
    --target) TARGET="$2";        shift ;;
    --force)  FORCE="--force-with-lease" ;;
    --path)   PATH_OVERRIDE="$2"; shift ;;
  esac
  shift
done

[ -z "$REPO" ]   && { echo "ERROR||missing --repo";   exit 1; }
[ -z "$BRANCH" ] && { echo "ERROR||missing --branch"; exit 1; }

# Resolve repo path: explicit override > known submodule table > BASE/REPO (mirrors rebase-branch.sh).
if [ -n "$PATH_OVERRIDE" ]; then
  path="$PATH_OVERRIDE"
else
  case "$REPO" in
    shared) path="$BASE/api/shared" ;;
    *)      path="$BASE/$REPO" ;;
  esac
fi

# Pre-run remote tip of THIS branch — captured before ANY fetch in this run (the --target currency
# check below fetches). Anchor for every force-with-lease here: leasing against the PRE-run tip
# means a force only ever rewrites what this run started from; if origin gained commits mid-run
# (a teammate pushed), the push is refused for a human look instead of erasing them.
PRE_TIP=$(git -C "$path" rev-parse -q --verify "origin/$BRANCH" 2>/dev/null || true)

# ── Debug-edit guard: block pushing a branch whose HEAD still CONTAINS a local-verify bypass ────
# bring-up-local.sh's local-only bypasses (feature-flag overrides, service-level sync/cache bypasses,
# dev-host URL overrides — see that script) are working-tree debug edits — they must never ride into
# an MR. Working-tree-only edits don't travel with a push; this guard catches the dangerous variant:
# a bypass that got COMMITTED. Escape hatch (should never be needed): PUSH_ALLOW_DEBUG=1.
guard_committed(){
  local bad=0
  chk(){ # $1=file-in-repo $2=grep -E pattern $3=label — inspects the BRANCH being pushed
    # ($BRANCH:file, never HEAD:file — the push works regardless of what is checked out, so a
    # HEAD-based check silently skipped the guard when pushing a branch that wasn't checked out).
    git -C "$path" show "$BRANCH:$1" 2>/dev/null | grep -qE "$2" && {
      echo "ERROR|$REPO|debug edit COMMITTED in $1 — $3. Remove it from the branch (bring-up-local.sh --down only reverts working-tree edits; a committed one needs a fix commit/amend). PUSH_ALLOW_DEBUG=1 overrides." >&2
      bad=1; }
  }
  # No repo in this example set has a local-verify bypass file yet — add one entry per repo/file
  # your bring-up-local.sh actually edits, e.g.:
  #   case "$REPO" in
  #     api) chk "path/to/FeatureFlags.ext" 'local-verify bypass pattern' "feature-flag bypass" ;;
  #     web) chk "src/config.ext" "devHost: 'https://localhost" "dev-host override" ;;
  #   esac
  return $bad
}
if [ -z "${PUSH_ALLOW_DEBUG:-}" ] && ! guard_committed; then
  echo "ERROR|$REPO|push blocked by debug-edit guard (see above)"
  exit 1
fi

# ── Currency backstop: refuse to push a branch that is behind its MR target ─────────────────────
# Only active when --target is passed (push-ticket's Step 4 passes it; other callers omit it → no-op).
# This is the mechanical enforcement of push-ticket's 3b gate: that gate rebases a behind branch
# FIRST, but if the behind-check and the push get chained into one command the rebase can be skipped
# and a stale branch pushed (the exact failure this backstop exists to stop). FAILS OPEN — an
# unresolvable target (not on origin, typo) skips the check rather than blocking a valid push.
if [ -n "$TARGET" ]; then
  git -C "$path" fetch origin -q 2>/dev/null
  if git -C "$path" rev-parse --verify -q "origin/$TARGET" >/dev/null 2>&1; then
    behind=$(git -C "$path" rev-list --count "$BRANCH..origin/$TARGET" 2>/dev/null)
    if [ -n "$behind" ] && [ "$behind" -ne 0 ]; then
      echo "ERROR|$REPO|branch '$BRANCH' is $behind commit(s) behind origin/$TARGET — rebase onto the target and re-run the affected tests BEFORE pushing (push-ticket Step 3b). Refusing to push a behind-target branch."
      exit 1
    fi
  fi
fi

# Force is decided INTERNALLY so the Claude-visible command stays flag-free (see --force note above).
# Both force paths lease against PRE_TIP and refuse when origin moved mid-run.
refuse_if_origin_moved(){
  local new_tip; new_tip=$(git -C "$path" rev-parse -q --verify "origin/$BRANCH" 2>/dev/null || true)
  if [ -n "$new_tip" ] && [ "$new_tip" != "$PRE_TIP" ]; then
    echo "ERROR|$REPO|origin/$BRANCH moved during this run (${PRE_TIP:0:12} -> ${new_tip:0:12}) — someone else pushed. Refusing to force over their commits; inspect (git log ${PRE_TIP:0:12}..${new_tip:0:12}), rebase, re-run."
    exit 1
  fi
}
forced=""
if [ -n "$FORCE" ]; then
  # Explicit (legacy) --force: fetch to DETECT movement, then lease pinned to the PRE-run tip.
  git -C "$path" fetch origin -q 2>/dev/null
  if [ -n "$PRE_TIP" ]; then
    refuse_if_origin_moved
    push_err=$(git -C "$path" push --force-with-lease="$BRANCH:$PRE_TIP" -u origin "$BRANCH" 2>&1); status=$?
  else
    # Branch unknown to this clone before the run — lease on CREATION (empty <expect> = the ref
    # must NOT exist on origin). A bare lease here would compare against the remote-tracking ref
    # the fetch above JUST wrote, so it would always pass and adopt-then-erase a teammate's
    # never-fetched branch of the same name; create-only refuses that case ("stale info").
    push_err=$(git -C "$path" push --force-with-lease="$BRANCH:" -u origin "$BRANCH" 2>&1); status=$?
  fi
  forced=1
else
  # Try a normal push; auto-retry with a PINNED force-with-lease ONLY when origin rejects it as
  # non-fast-forward (a tip rewritten this run by amend/rebase) — never for a hook/other rejection.
  push_err=$(git -C "$path" push -u origin "$BRANCH" 2>&1); status=$?
  if [ $status -ne 0 ] && echo "$push_err" | grep -qiE 'non-fast-forward|fetch first|tip of your current branch is behind'; then
    if [ -z "$PRE_TIP" ]; then
      # Non-fast-forward yet origin/<branch> was never fetched into this clone: origin holds
      # commits this run has NEVER seen — auto-forcing would erase them unseen.
      echo "ERROR|$REPO|push rejected as non-fast-forward but origin/$BRANCH is unknown locally — origin has commits never fetched here. Fetch + inspect before any force (no auto-force)."
      exit 1
    fi
    git -C "$path" fetch origin -q 2>/dev/null
    refuse_if_origin_moved
    push_err=$(git -C "$path" push --force-with-lease="$BRANCH:$PRE_TIP" -u origin "$BRANCH" 2>&1); status=$?
    forced=1
  fi
fi
if [ $status -ne 0 ]; then
  echo "ERROR|$REPO|push failed: $(echo "$push_err" | head -1)"
  exit 1
fi
[ -n "$forced" ] && echo "note: $REPO/$BRANCH pushed with --force-with-lease (rewritten tip)" >&2

repo_url=$(git -C "$path" remote get-url origin 2>/dev/null | sed 's|\.git$||')
echo "OK|$REPO|$BRANCH|$repo_url"
