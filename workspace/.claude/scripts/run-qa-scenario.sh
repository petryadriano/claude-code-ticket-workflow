#!/usr/bin/env bash
# run-qa-scenario.sh — run a scenario from the QA team's qa-automation suite against the LOCAL
# working-tree stack. This is how the lifecycle REUSES the QA regression library instead of
# authoring throwaway specs: most e2e scope for a ticket's covered area already lives there.
#
# It owns three things so a caller never has to: (1) provision the QA repo per workspace
# (clone + npm install + transpile + chromium, all idempotent/cached), (2) ensure the right local
# stack is up (delegates to bring-up-local.sh), (3) run the tag with the env that points the suite
# at the local host/API, then report pass/fail + the report path.
#
# The QA suite drives the server-rendered host UI, so its scenarios need the HOST up — hence the
# default `--scenario admin --with-api` stack (host :5000 + local API :5210). Their EnvUtil honors
# BASE_URL / API_BASE_URL overrides, so pointing it local is pure env (proven in practice).
#
# Usage:
#   run-qa-scenario.sh --tag '@example-tag'                            # provision+stack+run
#   run-qa-scenario.sh --tag '@example-tag' --scenario admin --with-api # explicit stack
#   run-qa-scenario.sh --ensure                                        # provision only (manual prewarm; idempotent — nothing in the flow calls it)
#   run-qa-scenario.sh --search 'example'                               # list matching scenarios/tags, no run
#
# Options: --scenario admin|view|backend|frontend (default admin) · --with-api (default ON for the
#   host scenarios) · --tenant <name> (default = the QA suite's own tenant from its .env.qa, else
#   <qa tenant> — NOT the workspace's ticket tenant; the QA pool users live in the suite's tenant) ·
#   --headed · --rebuild (force transpile) · --no-stack (assume a stack is already up) ·
#   --lane ci|local (RUN_LANE; default ci).
# Env: QA_AUTO_DIR overrides the clone location (default $WORKSPACE_ROOT/qa-automation).
#
# Output (last line): QA_PASS|<summary>  (e.g. "QA_PASS|1 scenario (1 passed)")
#                     QA_FAIL|rc=<n>|<summary>|report: <path>
#                     FAIL|<reason>  (setup/precondition failure)  ·  READY|<msg> (--ensure/--search)

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
STATE_FILE="$WORKSPACE_ROOT/.claude/local-stack.state"
QA_URL="https://git.example.com/qa-group/qa-automation.git"   # ADAPT: your QA suite's real clone URL (mirrors sync-repos.sh's repo_url entry for qa-automation)
QA_DIR="${QA_AUTO_DIR:-$WORKSPACE_ROOT/qa-automation}"
BRING_UP="$SCRIPT_DIR/bring-up-local.sh"

TAG=""; SCENARIO="admin"; WITH_API=1; TENANT=""; HEADED=0; REBUILD=0; NO_STACK=0; LANE="ci"
MODE="run"
while [ $# -gt 0 ]; do
  case "$1" in
    --tag)       TAG="$2"; shift ;;
    --scenario)  SCENARIO="$2"; shift ;;
    --with-api)  WITH_API=1 ;;
    --no-api)    WITH_API=0 ;;
    --tenant)    TENANT="$2"; shift ;;
    --headed)    HEADED=1 ;;
    --rebuild)   REBUILD=1 ;;
    --no-stack)  NO_STACK=1 ;;
    --lane)      LANE="$2"; shift ;;
    --ensure)    MODE="ensure" ;;
    --search)    MODE="search"; TAG="$2"; shift ;;
    *) echo "FAIL|unknown arg: $1"; exit 1 ;;
  esac
  shift
done

log(){ echo "[run-qa] $*"; }
state_get(){ [ -f "$STATE_FILE" ] && grep -E "^$1=" "$STATE_FILE" | head -1 | cut -d= -f2- || true; }
# The QA suite runs against ITS OWN tenant + user pool (<qa tenant> by default — see its
# userPool.json), NOT the ticket's tenant. So the default tenant here comes from the QA suite's
# .env.qa, never from the workspace's e2e/.env (a ticket tenant generally has no QA pool users).
# The local host resolves <qa tenant> fine (it's a real QA tenant). --tenant overrides for the
# rare scenario whose data must live in the ticket tenant.
qa_default_tenant(){ grep -E "^TENANT=" "$QA_DIR/.env.qa" "$QA_DIR/.env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r"' || true; }

# ── build on first use (idempotent): npm install → transpile → chromium ─────────────────────────
# The clone itself is normally provisioned by sync-repos (qa-automation is a first-class workspace
# repo); the clone branch here is a self-heal for a workspace that hasn't synced yet.
# core.longpaths=true: qa-automation commits a deep dependency tree (e.g. a vendored/IaC directory)
# that can exceed Windows' 260-char path limit mid-checkout.
ensure_repo(){
  if [ ! -d "$QA_DIR/.git" ]; then
    log "qa-automation not present — self-heal clone into $QA_DIR (normally sync-repos provisions it)…"
    git clone --recurse-submodules -c core.longpaths=true -b main "$QA_URL" "$QA_DIR" >/tmp/qa-clone.log 2>&1 \
      || { echo "FAIL|clone failed (see /tmp/qa-clone.log) — check Git host access to $QA_URL"; exit 1; }
  fi
  [ -f "$QA_DIR/package.json" ] || { echo "FAIL|$QA_DIR has no package.json (partial/failed clone) — remove it and re-run"; exit 1; }
  if [ ! -d "$QA_DIR/node_modules" ]; then
    log "npm install (--ignore-scripts; skips native module builds)…"
    ( cd "$QA_DIR" && npm install --ignore-scripts ) >/tmp/qa-npm.log 2>&1 \
      || { echo "FAIL|npm install failed (see /tmp/qa-npm.log)"; exit 1; }
  fi
  # Rebuild when dist is missing, --rebuild given, OR any source is newer than dist: if a step-def
  # .ts was edited locally (e.g. while debugging a scenario), a stale compiled form would run and a
  # green result would be meaningless (only newly-ADDED steps fail loudly as undefined).
  if [ ! -d "$QA_DIR/dist" ] || [ "$REBUILD" = "1" ] \
     || [ -n "$(find "$QA_DIR/src" -name '*.ts' -newer "$QA_DIR/dist" -print -quit 2>/dev/null)" ]; then
    log "transpile (npx tsc)…"
    ( cd "$QA_DIR" && npm run transpile ) >/tmp/qa-transpile.log 2>&1 \
      || { echo "FAIL|transpile failed (see /tmp/qa-transpile.log)"; exit 1; }
  fi
  # chromium is cached in the user profile across workspaces; the install is a fast no-op once present
  ( cd "$QA_DIR" && npx playwright install chromium ) >/tmp/qa-browser.log 2>&1 \
    || { echo "FAIL|playwright chromium install failed (see /tmp/qa-browser.log)"; exit 1; }
  log "QA suite provisioned at $QA_DIR"
}

if [ "$MODE" = "ensure" ]; then ensure_repo; echo "READY|qa-automation provisioned at $QA_DIR"; exit 0; fi

if [ "$MODE" = "search" ]; then
  ensure_repo
  [ -n "$TAG" ] || { echo "FAIL|--search needs a term"; exit 1; }
  log "scenarios/tags matching '$TAG' in the QA suite:"
  grep -rniE "$TAG" "$QA_DIR/features" --include='*.feature' 2>/dev/null \
    | grep -iE "Scenario|@" | sed "s#$QA_DIR/##" | head -40
  echo "READY|search complete (adjust a match, or run it with --tag)"
  exit 0
fi

# ── run mode ────────────────────────────────────────────────────────────────────────────────────
[ -n "$TAG" ] || { echo "FAIL|--tag is required (e.g. --tag '@example-tag'); or use --search <term> / --ensure"; exit 1; }
[ -f "$WORKSPACE_ROOT/e2e/.env" ] || { echo "FAIL|e2e/.env missing — build it first (verify-ticket/build-env.mjs)"; exit 1; }

ensure_repo

# tenant: the QA suite's own tenant (pool users live there), NOT the workspace's ticket tenant — unless --tenant given
[ -n "$TENANT" ] || TENANT=$(qa_default_tenant)
[ -n "$TENANT" ] || TENANT="<qa-tenant>"   # ADAPT: your QA suite's own default tenant/pool (e.g. its userPool.json)

# stack: reuse a running one, else bring it up for the chosen scenario
WEB_PORT=$(state_get SVC_host); API_PORT=$(state_get SVC_api)
if [ "$NO_STACK" = "1" ]; then
  [ -n "$WEB_PORT" ] || { echo "FAIL|--no-stack but no host recorded in the stack state"; exit 1; }
  log "reusing running stack (host :$WEB_PORT)"
elif [ -n "$WEB_PORT" ] && [ "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 4 "http://localhost:$WEB_PORT/$TENANT" 2>/dev/null)" != "000" ]; then
  log "reusing running stack (host :$WEB_PORT already answering)"
else
  log "bringing up local stack (--scenario $SCENARIO$([ "$WITH_API" = "1" ] && echo ' --with-api'))…"
  up_args=(--scenario "$SCENARIO"); [ "$WITH_API" = "1" ] && up_args+=(--with-api)
  bash "$BRING_UP" "${up_args[@]}" || { echo "FAIL|stack bring-up failed (see its output above)"; exit 1; }
  WEB_PORT=$(state_get SVC_host); API_PORT=$(state_get SVC_api)
fi
[ -n "$WEB_PORT" ] || { echo "FAIL|no host port after bring-up — the QA UI suite needs the host"; exit 1; }

BASE_URL="http://localhost:$WEB_PORT/"
API_BASE_URL="$([ -n "$API_PORT" ] && echo "https://localhost:$API_PORT" || echo "")"
log "running QA tag $TAG against BASE_URL=$BASE_URL${API_BASE_URL:+ API_BASE_URL=$API_BASE_URL} tenant=$TENANT lane=$LANE"

RESULTS="$QA_DIR/test-results/reports"
set +e
( cd "$QA_DIR" && env \
    ENVIRONMENT=qa TENANT="$TENANT" BASE_URL="$BASE_URL" ${API_BASE_URL:+API_BASE_URL="$API_BASE_URL"} \
    RUN_LANE="$LANE" HEADLESS=$([ "$HEADED" = "1" ] && echo false || echo true) RETRIES=0 PARALLEL_THREAD=1 \
    npx cucumber-js --config=localConfig/cucumber.js \
      --require 'dist/web/steps/**/*.js' --require dist/support/config/localhooks.js \
      --format json:./test-results/reports/qa-local.json \
      --tags "$TAG" ) 2>&1 | tee /tmp/qa-run.log
rc=${PIPESTATUS[0]}
set -e

# ground truth = the cucumber summary line, not our own claim. `|| true`: under `set -e`+pipefail a
# no-match grep (cucumber CRASHED before any scenario ran — bad config, module error, partial dist)
# would otherwise abort the script HERE, skipping the QA_FAIL| line that exists for exactly that case.
summ=$(grep -E "^[0-9]+ scenario" /tmp/qa-run.log | tail -1 || true)
log "cucumber: ${summ:-<no summary line>}"
if [ "$rc" = "0" ] && echo "$summ" | grep -qE "\(([0-9]+ passed)\)" && ! echo "$summ" | grep -qE "failed|undefined|ambiguous"; then
  echo "QA_PASS|${summ:-ok}"
else
  echo "QA_FAIL|rc=$rc|${summ:-see /tmp/qa-run.log}|report: $RESULTS/qa-local.json"
  exit 1
fi
