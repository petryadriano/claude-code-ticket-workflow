#!/usr/bin/env bash
# ensure-e2e.sh — provision the e2e verification harness into THIS workspace on first use.
#
# The harness scaffold (Playwright config + core fixtures + domain modules + build-env /
# extract-evidence) is maintained ONCE in the standards repo at workspace/e2e/. /setup deliberately
# does NOT install it (keeps setup fast). This copies the scaffold into $WORKSPACE_ROOT/e2e and installs
# deps the first time a ticket needs an AUTO spec. Idempotent: a no-op once set up.
#
# For .env it first tries to COPY one from a SIBLING workspace of the same developer (same standards
# clone) — the .env is a per-developer, reuse-every-ticket artifact, so a rebuild is wasteful when a
# valid one already exists next door. Only if NO sibling has one does it fall back to the human-finish
# step (build-env.mjs needs valid cloud credentials + an environment user + the developer's creds); it
# prints how.
#
# Result (stdout, final line is exactly one of):
#   E2E|ready             — harness present, deps installed, .env present → specs can run
#   E2E|needsenv|<hint>   — harness + deps present, but .env not built yet (run build-env.mjs)
#   E2E|installed         — scaffold just copied + deps installed AND .env already present
#   E2E|noscaffold|<why>  — standards scaffold not found (workspace not /setup-provisioned?)
#   E2E|failed|<why>      — copy or npm install failed
# Progress → stderr (":: " prefixed) so /implement-ticket can stream it live like /sync-repos.

set -o pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
E2E="$WORKSPACE_ROOT/e2e"
progress() { printf ':: %s\n' "$1" >&2; }

# Locate the standards scaffold via the standards-root marker (written by /setup); fall back to
# walking up from the (junctioned) scripts dir.
MARKER="$WORKSPACE_ROOT/.claude/standards-root"
if [ ! -f "$MARKER" ]; then
  # The standards clone is only locatable via this marker (the .claude junction target is not
  # recoverable from pwd). No marker → not /setup-provisioned → can't find the scaffold.
  echo "E2E|noscaffold|no standards-root marker at $MARKER (workspace not provisioned by /setup?)"
  exit 0
fi
STD="$(tr -d '\r\n' < "$MARKER")"
SCAFFOLD="$STD/workspace/e2e"

# 1 — copy the scaffold if this workspace has no harness yet
if [ ! -d "$E2E" ]; then
  if [ ! -d "$SCAFFOLD" ]; then
    echo "E2E|noscaffold|no scaffold at $SCAFFOLD (is this workspace provisioned by /setup?)"
    exit 0
  fi
  progress "provisioning e2e harness from $SCAFFOLD …"
  cp -R "$SCAFFOLD" "$E2E" || { echo "E2E|failed|copy from $SCAFFOLD failed"; exit 1; }
fi

# 1b — keep SHARED scaffold files in sync even when $E2E already exists, so scaffold improvements (new
# fixtures, config/helper fixes) reach EXISTING workspaces on the next ticket. Workspace-LOCAL files are
# never touched: tests/, .env, node_modules, package-lock.json. (package.json is left alone too — a
# dependency change is rare and would need a deliberate npm ci, not a silent overwrite.)
if [ -d "$SCAFFOLD" ]; then
  progress "syncing shared e2e scaffold files (fixtures/config/helpers) …"
  mkdir -p "$E2E/fixtures"
  cp -f "$SCAFFOLD"/fixtures/*.ts "$E2E/fixtures/" 2>/dev/null || true
  for f in playwright.config.ts build-env.mjs extract-evidence.mjs README.md .env.example .gitignore; do
    [ -f "$SCAFFOLD/$f" ] && cp -f "$SCAFFOLD/$f" "$E2E/$f"
  done
fi

# 2 — install deps if missing (one-time; the slow part)
installed=false
if [ ! -d "$E2E/node_modules" ]; then
  if [ -f "$E2E/package-lock.json" ]; then
    progress "installing e2e dependencies (one-time: npm ci) …"
    ( cd "$E2E" && npm ci ) >&2 || { echo "E2E|failed|npm ci failed"; exit 1; }
  else
    progress "installing e2e dependencies (one-time: npm install) …"
    ( cd "$E2E" && npm install ) >&2 || { echo "E2E|failed|npm install failed"; exit 1; }
  fi
  installed=true
fi

# 2b — Playwright browser for UI specs (best-effort). API/DB specs don't need it; UI specs do.
# Idempotent (Playwright skips if already present). A failure here is non-fatal — UI specs would
# then fail with Playwright's own "run playwright install" message; API/DB specs are unaffected.
if $installed; then
  progress "installing Playwright chromium (one-time, for UI specs) …"
  ( cd "$E2E" && npx --yes playwright install chromium ) >&2 || progress "WARN: 'playwright install chromium' failed — UI specs need it; API/DB specs are unaffected."
fi

# 2c — if .env is missing, COPY it from a sibling workspace that already has one, BEFORE asking the
# human to rebuild it. The e2e .env is a per-developer, per-machine artifact (env creds + tenant/
# environment), built ONCE and reused for every ticket (see .env.example) — so the same developer's
# other workspaces on this machine already hold a valid one. Trust anchor = the SAME standards clone:
# only a sibling whose OWN .claude/standards-root points at the same $STD is considered (the same
# marker the autoapprove hook trusts) — never an arbitrary directory. Pick the most-recently-modified
# one (freshest creds — a password refreshed in one workspace should win). Safe degradation: no valid
# sibling → fall through to the build-env.mjs human-finish step below. This is a local same-developer
# file copy, not a gate.
if [ ! -f "$E2E/.env" ]; then
  norm_path() { tr -d '\r\n' | sed 's#\\#/#g'; }
  STD_N="$(printf '%s' "$STD" | norm_path)"
  PARENT="$(cd "$WORKSPACE_ROOT/.." && pwd)"
  newest=""; newest_mt=0
  for sib in "$PARENT"/*/; do
    sib="${sib%/}"
    [ "$sib" = "$WORKSPACE_ROOT" ] && continue
    sibmarker="$sib/.claude/standards-root"
    [ -f "$sibmarker" ] || continue
    [ "$(norm_path < "$sibmarker")" = "$STD_N" ] || continue
    cand="$sib/e2e/.env"
    [ -f "$cand" ] || continue
    mt="$(stat -c %Y "$cand" 2>/dev/null || stat -f %m "$cand" 2>/dev/null || echo 0)"
    if [ "$mt" -gt "$newest_mt" ]; then newest_mt="$mt"; newest="$cand"; fi
  done
  if [ -n "$newest" ]; then
    progress "no .env yet — copying e2e/.env from sibling workspace $(dirname "$(dirname "$newest")") (same developer, same standards clone) …"
    if cp -f "$newest" "$E2E/.env"; then
      progress "copied .env from a sibling workspace — reused this developer's existing creds (no rebuild needed). Confirm E2E_ENVIRONMENT/E2E_IMPERSONATE match THIS ticket's test_scope; rerun build-env.mjs if not."
    else
      progress "WARN: copy of $newest failed — falling back to build-env.mjs below."
    fi
  fi
fi

# 3 — .env is the human-finish step (needs valid cloud credentials + an environment user + creds) —
# reached only if no sibling .env was found/copied above
if [ ! -f "$E2E/.env" ]; then
  progress "e2e harness ready, but .env is not built yet — build it ONCE for this workspace (reused for every ticket):"
  progress "  cd \"$E2E\"  &&  node build-env.mjs <environment> <user> [--with=<domain>]   # prints LOGIN_NEEDED + scaffolds .login on first run (password stored gitignored)"
  progress "  (<environment> = the ticket's test_scope target environment; uses your existing cloud credentials — refresh them only if it errors)"
  echo "E2E|needsenv|run build-env.mjs in $E2E"
  exit 0
fi

$installed && echo "E2E|installed" || echo "E2E|ready"
