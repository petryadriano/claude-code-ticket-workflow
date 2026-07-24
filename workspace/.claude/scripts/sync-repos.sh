#!/usr/bin/env bash
# sync-repos.sh — workspace repo sync script
#
# Usage: sync-repos.sh [--repos "r1 r2"] [--root <ws-root>] [--clone-parallel N] [--ref-root <other-ws-root>]
#
# Clones any missing repos first, then auto-stashes dirty repos, syncs to latest, pops stash after.
#
# --clone-parallel and --ref-root are OPT-IN flags used only by /setup (bulk workspace
# provisioning); every other caller omits them and gets the unchanged default behavior.
#   --clone-parallel N  clone up to N missing repos concurrently (default 1 = serial)
#   --ref-root PATH     borrow git objects from the same repo in another local workspace
#                       (near-zero download for 2nd+ workspaces; falls back to a normal
#                       network clone per-repo when PATH/<repo> is absent)
#
# Output lines (pipe-delimited):
#   CLONE|repo|message      (repo folder was missing and was freshly cloned)
#   OK|repo|branch|commit
#   SUB|repo|submodule|branch|commit
#   WARN|repo|message
#   ERROR|repo|message
#   CONFLICT|repo|message   (stash pop had conflicts — user must resolve)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$SCRIPT_DIR/lib-branches.sh"   # provides ALL_REPOS + resolve_base
TARGET_REPOS="$ALL_REPOS"
# Base URL of your Git host's group/namespace where the repos live. Override as needed.
GIT_HOST_BASE="https://git.example.com/your-group"

# Per-repo clone URL. Product repos live under $GIT_HOST_BASE/<repo>. qa-automation lives on a
# different group path — EXAMPLE only; replace with your own repo's actual location.
repo_url() {
  case "$1" in
    qa-automation) echo "https://git.example.com/qa-group/qa-automation.git" ;;
    *)             echo "$GIT_HOST_BASE/$1.git" ;;
  esac
}
# Per-repo extra clone flags. qa-automation commits a deep dependency tree (e.g. a vendored/IaC
# directory) that can exceed Windows' 260-char default path length and abort checkout mid-clone
# (observed) — core.longpaths=true fixes it. EXAMPLE — swap in your own repo's known clone quirks.
repo_clone_flags() {
  case "$1" in
    qa-automation) echo "-c core.longpaths=true" ;;
    *)             echo "" ;;
  esac
}

CLONE_PARALLEL=1   # setup-only: >1 clones missing repos concurrently
REF_ROOT=""        # setup-only: local workspace to borrow objects from when cloning

while [ $# -gt 0 ]; do
  case "$1" in
    --repos)          TARGET_REPOS="$2";   shift ;;
    --root)           BASE="$2";           shift ;;   # provision into an explicit workspace root (used by /setup)
    --clone-parallel) CLONE_PARALLEL="$2"; shift ;;
    --ref-root)       REF_ROOT="${2%/}";   shift ;;
  esac
  shift
done

SCRIPT_T0=$(date +%s)

# ── helpers ──────────────────────────────────────────────────────────────────
source "$(dirname "${BASH_SOURCE[0]}")/lib-protected.sh"

# resolve_base comes from lib-branches.sh (single source of truth)

# auto-stash if dirty, checkout branch, pull, pop stash
# emits OK|label|branch|commit, CONFLICT|label|..., ERROR|label|..., or nothing on skip
safe_sync() {
  local path="$1" branch="$2" label="$3"

  # Snapshot protected files before any git operation — restored unconditionally at exit
  local protected_tmp
  protected_tmp=$(mktemp -d)
  [ -d "$protected_tmp" ] || { echo "ERROR|$label|failed to create temp dir for protected-file snapshot"; return 1; }
  save_protected "$path" "$protected_tmp"

  local stashed=false
  if [ -n "$(is_dirty "$path")" ]; then
    git -C "$path" stash --include-untracked -q 2>/dev/null \
      && stashed=true \
      || { restore_protected "$path" "$protected_tmp"; echo "ERROR|$label|stash failed"; return 1; }
  fi

  git -C "$path" checkout "$branch" -q 2>/dev/null \
    || { $stashed && git -C "$path" stash pop -q 2>/dev/null; restore_protected "$path" "$protected_tmp"; echo "ERROR|$label|checkout $branch failed"; return 1; }

  local pull_err
  pull_err=$(git -C "$path" pull 2>&1)
  if [ $? -ne 0 ]; then
    $stashed && git -C "$path" stash pop -q 2>/dev/null
    restore_protected "$path" "$protected_tmp"
    echo "ERROR|$label|pull failed: $(echo "$pull_err" | head -1)"
    return 1
  fi

  if $stashed; then
    git -C "$path" stash pop 2>/dev/null
    if [ $? -ne 0 ]; then
      restore_protected "$path" "$protected_tmp"
      echo "CONFLICT|$label|stash pop had conflicts — your changes are preserved in the stash"
      return 1
    fi
  fi

  # Always restore protected files last — they win over whatever git checked out
  restore_protected "$path" "$protected_tmp"

  echo "OK|$label|$(git -C "$path" rev-parse --abbrev-ref HEAD 2>/dev/null)|$(git -C "$path" log -1 --oneline 2>/dev/null)"
}

sync_sub() {
  local parent="$1" name="$2" rel_path="$3" branch="$4" label="$5"
  local full="$parent/$rel_path"
  git -C "$full" rev-parse --git-dir >/dev/null 2>&1 || return
  # safe_sync emits  OK|<label>|<branch>|<commit>  (or ERROR|/CONFLICT|). Reformat to the
  # documented 5-field submodule line, injecting the submodule NAME that safe_sync doesn't know:
  #   SUB|<repo>|<submodule>|<branch>|<commit>
  safe_sync "$full" "$branch" "$label" | while IFS='|' read -r kind lbl rest; do
    case "$kind" in
      OK)                printf 'SUB|%s|%s|%s\n'  "$lbl" "$name" "$rest" ;;
      ERROR|CONFLICT)    printf 'WARN|%s|%s|%s\n' "$lbl" "$name" "$rest" ;;
      *)                 printf '%s|%s|%s\n'      "$kind" "$lbl" "$rest" ;;
    esac
  done
}

# Progress goes to STDERR with a ":: " prefix so it streams live to the terminal (both /setup and
# /sync-repos run this as a foreground Bash command) without polluting the pipe-delimited result
# lines that callers parse from STDOUT.
progress() { printf ':: %s\n' "$1" >&2; }

# ── Phase 0: clone any missing repos ─────────────────────────────────────────
missing=""
for repo in $TARGET_REPOS; do
  git -C "$BASE/$repo" rev-parse --git-dir >/dev/null 2>&1 || missing="$missing $repo"
done
miss_total=$(echo $missing | wc -w)
[ "$miss_total" -gt 0 ] && progress "cloning $miss_total missing repo(s) — this is the slow part …"

# scrub_alternates <repo> — manual dissociation after a --reference clone: repack copies the
# borrowed objects into local packs (repack without -l includes alternate objects), then the
# alternates file is dropped so the clone is fully independent of the --ref-root workspace.
# Manual because `git clone --dissociate` can corrupt a clone on some git-for-Windows builds
# ("unable to parse commit …" at checkout — isolated case). Covers the top repo AND submodule
# gitdirs (.git/modules/**). If anything still borrows afterwards, warn loudly: deleting the
# reference workspace would corrupt this one.
scrub_alternates() {
  local repo="$1" alt gitdir leftover
  find "$BASE/$repo/.git" -path '*objects/info/alternates' 2>/dev/null | while IFS= read -r alt; do
    gitdir="${alt%/objects/info/alternates}"
    git --git-dir="$gitdir" repack -a -d -q 2>/dev/null && rm -f "$alt"
  done
  leftover=$(find "$BASE/$repo/.git" -path '*objects/info/alternates' 2>/dev/null | head -1)
  [ -n "$leftover" ] && echo "WARN|$repo|still borrowing objects from $REF_ROOT (repack failed) — do not delete that workspace"
}

# clone_one <repo> — clone with submodules; emits CLONE| or ERROR| on stdout.
# --jobs 8 fetches submodules in parallel (some repos carry several) — byte-identical result,
# just faster.
clone_one() {
  local repo="$1" url clone_err rc existed=false t0 dt
  local -a ref_flags=()
  t0=$(date +%s)
  url=$(repo_url "$repo")
  [ -e "$BASE/$repo" ] && existed=true
  # No --dissociate here — see scrub_alternates note above; it dissociates manually instead.
  [ -n "$REF_ROOT" ] && ref_flags=(--reference-if-able "$REF_ROOT/$repo")
  clone_err=$(git clone --recurse-submodules --jobs 8 "${ref_flags[@]}" $(repo_clone_flags "$repo") -q "$url" "$BASE/$repo" 2>&1)
  rc=$?
  if [ $rc -ne 0 ] && [ -n "$REF_ROOT" ]; then
    # Borrowing objects can race with background maintenance (gc/repack) in the reference
    # workspace — observed as "unable to parse commit …" mid-clone. Drop the partial clone
    # and retry once as a plain network clone.
    $existed || rm -rf "$BASE/$repo"
    progress "    $repo: reference clone failed — retrying as a plain network clone …"
    clone_err=$(git clone --recurse-submodules --jobs 8 $(repo_clone_flags "$repo") -q "$url" "$BASE/$repo" 2>&1)
    rc=$?
  fi
  dt=$(( $(date +%s) - t0 ))
  if [ $rc -eq 0 ]; then
    [ -n "$REF_ROOT" ] && scrub_alternates "$repo"
    echo "CLONE|$repo|cloned from $url"
    progress "    $repo cloned (${dt}s)"
  else
    # Never leave a half-clone behind (Phase B would "sync" it into a mess) — but only
    # remove a directory this clone attempt itself created, never one that pre-existed.
    $existed || rm -rf "$BASE/$repo"
    # Surface the real git error (auth / permission / not-found) instead of swallowing it.
    echo "ERROR|$repo|clone failed: $(printf '%s' "$clone_err" | head -1) — check access to $url"
    progress "    $repo FAILED to clone (after ${dt}s)"
  fi
}

if [ "$CLONE_PARALLEL" -gt 1 ] 2>/dev/null && [ "$miss_total" -gt 1 ]; then
  # Opt-in parallel mode (used by /setup): a sliding pool — each slot refills as soon as ANY
  # clone finishes. Poll-based on purpose: needs no `wait -n` (absent in macOS's bash 3.2)
  # and the poll loop doubles as the live progress reporter. Result lines are buffered per
  # repo (*.run, renamed to *.out on completion) and replayed in list order after the pool
  # drains, so stdout stays deterministic for the callers that parse it.
  progress "parallel mode: up to $CLONE_PARALLEL clones at a time …"
  clone_tmp=$(mktemp -d)
  pool_t0=$(date +%s)
  pool_launched=""
  pool_last_done=-1
  pool_last_beat=$pool_t0
  # Print a status line when the done-count changes, or every 30s as a heartbeat.
  pool_beat() {
    local done_n now running="" r
    done_n=$(ls "$clone_tmp"/*.out 2>/dev/null | wc -l)
    now=$(date +%s)
    if [ "$done_n" -ne "$pool_last_done" ] || [ $((now - pool_last_beat)) -ge 30 ]; then
      for r in $pool_launched; do
        [ -e "$clone_tmp/$r.out" ] || running="$running $r"
      done
      progress "  progress: $done_n/$miss_total done, cloning:${running:- finishing up} ($((now - pool_t0))s elapsed)"
      pool_last_done=$done_n
      pool_last_beat=$now
    fi
  }
  for repo in $missing; do
    while [ "$(jobs -pr | wc -l)" -ge "$CLONE_PARALLEL" ]; do
      sleep 3
      pool_beat
    done
    progress "  cloning $repo (with submodules) …"
    { clone_one "$repo" > "$clone_tmp/$repo.run"; mv "$clone_tmp/$repo.run" "$clone_tmp/$repo.out"; } &
    pool_launched="$pool_launched $repo"
  done
  while [ "$(jobs -pr | wc -l)" -gt 0 ]; do
    sleep 3
    pool_beat
  done
  wait
  for repo in $missing; do
    if [ -f "$clone_tmp/$repo.out" ]; then
      cat "$clone_tmp/$repo.out"
    else
      # A worker that DIED (killed/OOM — as opposed to a clone that failed and reported) never
      # renamed its buffer; without this line the repo would silently vanish from stdout and only
      # the summary's row count would catch it, late. Name it here instead.
      echo "ERROR|$repo|clone worker died without reporting (killed?) — re-run this repo's sync (idempotent)"
    fi
  done
  rm -rf "$clone_tmp"
else
  miss_i=0
  for repo in $missing; do
    miss_i=$((miss_i + 1))
    progress "[$miss_i/$miss_total] cloning $repo (with submodules) …"
    clone_one "$repo"
  done
fi

# ── Phase A: parallel fetch (repos + known submodule paths) ──────────────────
# Repos cloned seconds ago in Phase 0 are already at latest — skip their redundant fetch.
progress "fetching latest for all repos …"
for repo in $TARGET_REPOS; do
  case " $missing " in *" $repo "*) continue ;; esac
  git -C "$BASE/$repo" fetch origin -q 2>/dev/null &
done
# also prefetch nested submodule remotes that are already initialized
for repo in $TARGET_REPOS; do
  case " $missing " in *" $repo "*) continue ;; esac
  [ -f "$BASE/$repo/.gitmodules" ] && git -C "$BASE/$repo" submodule foreach --quiet \
    'git fetch origin -q 2>/dev/null' 2>/dev/null &
done
wait

# ── Phase B: sequential sync ─────────────────────────────────────────────────
sync_total=$(echo $TARGET_REPOS | wc -w)
sync_i=0
for repo in $TARGET_REPOS; do
  path="$BASE/$repo"
  git -C "$path" rev-parse --git-dir >/dev/null 2>&1 || continue   # skip missing repos (a failed clone was already reported in Phase 0)

  sync_i=$((sync_i + 1))
  progress "syncing $repo ($sync_i/$sync_total) …"
  default_branch=$(resolve_base "$repo" "$path")
  [ -z "$default_branch" ] && { echo "ERROR|$repo|cannot resolve default branch"; continue; }

  safe_sync "$path" "$default_branch" "$repo" || continue

  # submodules
  if [ -f "$path/.gitmodules" ]; then
    progress "  updating $repo submodules …"
    sub_err=$(git -C "$path" submodule update --init 2>&1) \
      || echo "WARN|$repo|submodule init failed: $(printf '%s' "$sub_err" | head -1)"
    # A shared submodule / vendored dependency tracked at the repo root.
    sync_sub "$path" "shared" "shared" "develop" "$repo"
    # EXAMPLE — replace with your app's own nested-submodule layout. The "web" repo here
    # demonstrates a repo whose UI submodule itself carries further nested submodules.
    if [ "$repo" = "web" ]; then
      sync_sub "$path" "ui"  "ui"  "develop" "$repo"
      sub_err=$(git -C "$path/ui" submodule update --init 2>&1) \
        || echo "WARN|$repo/ui|submodule init failed: $(printf '%s' "$sub_err" | head -1)"
      sync_sub "$path/ui" "ui-core"   "ui-core"   "main"    "$repo/ui"
      sync_sub "$path/ui" "ui-common" "ui-common" "develop" "$repo/ui"
    fi
  fi
done

progress "done in $(( $(date +%s) - SCRIPT_T0 ))s"
