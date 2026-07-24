#!/usr/bin/env bash
# bring-up-local.sh — ONE canonical recipe to bring up a local dev environment for testing/debugging.
# Purpose: remove the per-session improvisation that keeps costing hours. It applies the correct
# wiring for the chosen scenario, runs a MANDATORY smoke check, and only prints a URL once the
# whole chain is proven — so failures surface here, never on the user.
#
# ── Scenarios (what is under test decides the topology) ─────────────────────────────────────────
#   --scenario backend    BACKEND change (API/service logic): local <api> with its async/background-
#                         processing feature flag forced OFF (so the SYNCHRONOUS code path runs the
#                         changed logic in-process) + frontend -> LOCAL <api>.
#   --scenario frontend   FRONTEND-only change: no local <api>; frontend -> deployed QA/staging <api>.
#   --scenario view       VIEW-RENDER change (<view-service>): local <view-service> with SYNCHRONOUS
#                         generation (no background-job queue) + CACHE-BYPASS (always recompute), the
#                         <web-host> pointed at it (its "view-service URL" config key). Add --with-api
#                         to also run the local <api>.
#   --scenario admin      Server-rendered screens (Admin/Configuration/...): the <web-host> (install +
#                         asset build). Add --with-api if the ticket also changes the core <api> (the
#                         host's "API URL" config key -> local <api>).
#
#   --frontend devserver|docker   (backend/frontend only) the <spa> dev server (fast) or the whole
#                                 <web-host> in Docker (high fidelity; needs a Docker VM with enough
#                                 memory + a raised Node heap for the SPA compile — ADAPT to your stack).
#
# ── Management (the "never get lost after a change" story) ──────────────────────────────────────
#   --doctor              Preflight a workspace (esp. a FRESH one): names every missing prerequisite
#                         (BLOCK = fix first, auto-heal = the scenario fixes it itself, just slower).
#   --status               What is up right now? Reads the state file, probes every recorded port,
#                         and lists which debug bypasses are currently applied.
#   --restart <svc>       Rebuild + restart ONE service after a code change, leaving the rest
#                         untouched (svc: api | view | host | devserver).
#                         With devserver add --spa-core to rebuild the SPA's core/shared package first.
#                         With host add --assets to force the asset rebuild.
#   --ttl <min>           Idle auto-stop threshold for this bring-up (default 60; 0 disables).
#                         Every bring-up/restart arms a detached watchdog that samples ESTABLISHED
#                         connections to the stack's ports; after <min> minutes with no client it
#                         runs plain --down itself — nobody has to remember to stop services.
#   --down                Stop services (docker too). TEMP EDITS ARE KEPT — by design: they speed
#                         up the next ticket's bring-up. complete-ticket scope-checks them at entry.
#   --down --clean        Full teardown: also revert every temp edit and clear state.
#   --revert <id|all>     Selectively revert one temp edit (ids: featureflag spa_host view_sync
#                         view_nocache host_overrides).
#   --guard               List temp edits present in the working trees; exit 1 if any. The
#                         COMMITTED variant is hard-blocked by push-branch.sh at push time.
#
# ── Bypass mechanism (decision: tracked edits are the accepted default) ──────────────────────────
# Local-only bypasses are TRACKED, marker-tagged source edits that persist across tickets. Safety
# is layered instead of reverting eagerly: push-branch.sh blocks any committed bypass; the
# complete-ticket entry checks pending edits against the new ticket's scope and reverts only
# conflicts (--revert <id>). If your stack ever carries an env-gate for one of these overrides
# (optional hardening spec: skills/start-stack/local-bypass-gates.md), the script auto-prefers it —
# no source edit needed. ADAPT: the apply_*/revert_*/present_* functions below are PLACEHOLDERS —
# wire them to your own stack's actual files (each one has an EXAMPLE comment showing the technique
# that proved reliable internally).
# State: $WORKSPACE_ROOT/.claude/local-stack.state
#
# Options: --plan <recordId/versionId>  --view <viewDefId>  --with-api  --api-port N (5210)
#          --view-svc-port N (5211)  --web-port N (5000)  --dev-port N (3000)
#          --no-smoke  --smoke-save (reserved)  --assets  --spa-core
#
# Output (last line): PLAN_URL:/VIEW_URL:/ADMIN_URL:/READY| on success, FAIL|<reason> otherwise.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
STATE_FILE="$WORKSPACE_ROOT/.claude/local-stack.state"

SCENARIO=""; FRONTEND=""; PLAN=""; VIEW=""; WITH_API=0
API_PORT=5210; VIEW_SVC_PORT=5211; WEB_PORT=5000; DEV_PORT=3000; DOCKER_PORT=8090
SMOKE=1; SMOKE_SAVE=0; ASSETS=0; SPACORE=0; CLEAN=0
MODE="up"; RESTART_SVC=""; REVERT_ID=""; TTL=60
while [ $# -gt 0 ]; do
  case "$1" in
    --scenario)      SCENARIO="$2"; shift ;;
    --frontend)      FRONTEND="$2"; shift ;;
    --plan)          PLAN="$2"; shift ;;
    --view)          VIEW="$2"; shift ;;
    --with-api)      WITH_API=1 ;;
    --api-port)      API_PORT="$2"; shift ;;
    --view-svc-port) VIEW_SVC_PORT="$2"; shift ;;
    --web-port)      WEB_PORT="$2"; shift ;;
    --dev-port)      DEV_PORT="$2"; shift ;;
    --no-smoke)      SMOKE=0 ;;
    --smoke-save)    SMOKE_SAVE=1 ;;
    --assets)        ASSETS=1 ;;
    --spa-core)      SPACORE=1 ;;
    --ttl)           TTL="$2"; shift ;;
    --watchdog)      MODE="watchdog"; TTL="$2"; shift ;;
    --status)        MODE="status" ;;
    --doctor)        MODE="doctor" ;;
    --restart)       MODE="restart"; RESTART_SVC="$2"; shift ;;
    --down)          MODE="down" ;;
    --clean)         CLEAN=1 ;;
    --revert)        MODE="revert"; REVERT_ID="$2"; shift ;;
    --guard)         MODE="guard" ;;
    *) echo "FAIL|unknown arg: $1"; exit 1 ;;
  esac
  shift
done

# ── Paths (the load-bearing files) — ADAPT every one of these to your real repo layout ───────────
API_DIR="$WORKSPACE_ROOT/api"
FEATURE_SVC="$API_DIR/<path/to/your-feature-flag-service>"                     # ADAPT
HOST_APP_DIR="$WORKSPACE_ROOT/web"
SPA_DIR="$WORKSPACE_ROOT/web/ui"
SPA_CORE_DIR="$SPA_DIR/ui-core"
UTILS_JS="$SPA_DIR/<path/to/your-spa-data-host-config>"                        # ADAPT
VIEW_SVC_DIR="$WORKSPACE_ROOT/view-service"                                    # ADAPT: rename/repoint to your own view-rendering service
VIEW_SVC_CONTROLLER="$VIEW_SVC_DIR/<path/to/your-views-controller>"           # ADAPT
VIEW_CACHE_FILE="$VIEW_SVC_DIR/<path/to/your-view-cache-repository>"          # ADAPT
HOST_APPSETTINGS="$HOST_APP_DIR/<path/to/your-per-environment-settings-file>" # ADAPT
HOST_DOCKERFILE="$HOST_APP_DIR/Dockerfile"

# ── Build/run commands — ADAPT (there is no single generic build command; see the scenario table
# above for what each service is). Every start_* function fails fast with a clear message if unset.
API_BUILD_CMD="${API_BUILD_CMD:-}"            # e.g. `dotnet build <proj>.csproj` or `npm run build`
API_RUN_CMD="${API_RUN_CMD:-}"                # must bind to $API_PORT; backgrounds itself
VIEW_SVC_BUILD_CMD="${VIEW_SVC_BUILD_CMD:-}"
VIEW_SVC_RUN_CMD="${VIEW_SVC_RUN_CMD:-}"      # must bind to $VIEW_SVC_PORT
HOST_INSTALL_CMD="${HOST_INSTALL_CMD:-npm i}"
HOST_ASSETS_CMD="${HOST_ASSETS_CMD:-}"        # front-end asset build the host serves, if any
HOST_BUILD_CMD="${HOST_BUILD_CMD:-}"
HOST_RUN_CMD="${HOST_RUN_CMD:-}"              # must bind to $WEB_PORT
SPA_INSTALL_CMD="${SPA_INSTALL_CMD:-npm i}"
SPA_CORE_BUILD_CMD="${SPA_CORE_BUILD_CMD:-npm run build}"
SPA_RUN_CMD="${SPA_RUN_CMD:-}"                # must bind to $DEV_PORT

BYPASS_MARK="local-verify feature-flag bypass"
VIEWSYNC_MARK="local-verify view-sync bypass"
NOCACHE_MARK="local-verify view-nocache bypass"
QA_API_HOST="https://api.qa.example.com"      # ADAPT: your deployed QA/staging API

log(){ echo "[bring-up-local] $*"; }

# ── State file (KEY=VALUE; the memory that survives between invocations) ────────────────────────
state_set(){ mkdir -p "$(dirname "$STATE_FILE")"; touch "$STATE_FILE"
  grep -v "^$1=" "$STATE_FILE" > "$STATE_FILE.tmp" 2>/dev/null || true
  echo "$1=$2" >> "$STATE_FILE.tmp"; mv "$STATE_FILE.tmp" "$STATE_FILE"; }
state_get(){ [ -f "$STATE_FILE" ] && grep -E "^$1=" "$STATE_FILE" | head -1 | cut -d= -f2- || true; }
mark_edit(){ local cur; cur=$(state_get EDITS); case ",$cur," in *",$1,"*) ;; *) state_set EDITS "${cur:+$cur,}$1" ;; esac; }

# ── Port helpers (never kill a foreign workspace's process) ──────────────────────────────────────
port_pid(){ netstat -ano 2>/dev/null | grep -E ":$1\s+.*LISTENING" | awk '{print $NF}' | head -1; }
pid_cmdline(){ powershell.exe -NoProfile -Command "(Get-CimInstance Win32_Process -Filter 'ProcessId=$1' -ErrorAction SilentlyContinue).CommandLine" 2>/dev/null | tr -d '\r'; }
port_is_ours(){ # $1=port $2=pid — recorded pid, or cmdline under this workspace
  local rec; rec=$(state_get "SVC_PID_$1"); [ -n "$rec" ] && [ "$rec" = "$2" ] && return 0
  # Separator-ANCHORED on both slash forms — a bare prefix match made workspace `ws1` claim (and
  # kill) `ws2`/`ws3` processes: C:\source\ws1 is a plain substring of C:\source\ws12\… (round-3
  # audit; reap_devserver_orphans below always anchored correctly — the port matcher did not).
  local wroot wrootf cmd; wroot=$(cygpath -w "$WORKSPACE_ROOT" 2>/dev/null); wrootf=$(cygpath -m "$WORKSPACE_ROOT" 2>/dev/null); cmd=$(pid_cmdline "$2")
  [ -n "$cmd" ] || return 1
  { [ -n "$wroot" ] && echo "$cmd" | grep -qF "$wroot\\"; } || { [ -n "$wrootf" ] && echo "$cmd" | grep -qF "$wrootf/"; }
}
kill_port_safe(){ # bring-up: FAIL on a foreign holder (parallel-workspace rule: pick another port)
  local p; p=$(port_pid "$1"); [ -z "$p" ] && { log ":$1 free"; return 0; }
  if port_is_ours "$1" "$p"; then taskkill //PID "$p" //F >/dev/null 2>&1 && log "stopped :$1 (PID $p)"
  else echo "FAIL|:$1 held by a FOREIGN process (PID $p) — another workspace? Use --api-port/--view-svc-port/--web-port/--dev-port to pick a free one instead of killing it."; exit 1; fi
}
kill_port_down(){ # teardown: skip foreign holders instead of failing
  local p; p=$(port_pid "$1"); [ -z "$p" ] && { log ":$1 already free"; return 0; }
  if port_is_ours "$1" "$p"; then taskkill //PID "$p" //F >/dev/null 2>&1 && log "stopped :$1 (PID $p)"
  else log ":$1 held by a foreign process (PID $p) — leaving it alone"; fi
}
# Reap the SPA dev-server process FAMILY for THIS workspace (a supervisor/parent process that
# kill_port_down orphans — it only frees the port-holder leaf; the git-bash $! of the launch is a
# cygwin pid, unusable for taskkill, so we match by cmdline instead). Scoped via ENV VARS, never a
# backslash path through argv (MSYS mangles those → matches nothing). Only called when OUR stack
# recorded a devserver, so it never touches a user's unrelated dev server. Matches on the SPA_DIR
# basename dynamically, so this self-adapts once you point SPA_DIR at your real project.
reap_devserver_orphans(){
  local ws; ws=$(basename "$WORKSPACE_ROOT")
  local spa_base; spa_base="$(basename "$SPA_DIR")"
  WSNAME="$ws" SPABASE="$spa_base" powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='node.exe'\" | Where-Object { \$_.CommandLine -like ('*\' + \$env:WSNAME + '\' + \$env:SPABASE + '*') } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }" >/dev/null 2>&1 || true
  log "reaped any stale SPA dev-server processes for $ws"
}

health(){ curl -sk -o /dev/null -w "%{http_code}" --retry "${2:-40}" --retry-delay 3 --retry-connrefused --retry-all-errors --max-time 6 "$1" 2>/dev/null; }

read_env(){ grep -E "^$1=" "$WORKSPACE_ROOT/e2e/.env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '\r"'; }

# ═════════════════════════ DEBUG-EDIT REGISTRY (env-gate first, tracked-edit fallback) ══════════
# Each bypass follows the SAME shape: gate_* (is a merged env-gate already available in this working
# tree, so no source edit is needed?) / apply_* (idempotent, MARKER-tagged tracked edit) / revert_*
# (surgical revert) / present_* (is the edit currently in the tree? — powers --guard/--status).
#
# ADAPT: your stack — none of the five *_FILE paths above exist in this example repo, so every
# apply_*/present_*/gate_* below is a SAFE NO-OP (present_* never finds its marker, so --guard/
# --status report clean, and apply_* fails loudly with an ADAPT message instead of silently doing
# nothing). Point each *_FILE variable at a real file in your stack and fill in the apply_*/revert_*
# body. The technique that proved reliable on a real C#/Node stack: perl -0777 (NOT sed / a plain
# \n string-replace — those silently no-op on CRLF line endings on Windows) to insert/remove a
# single MARKER-tagged comment + override line, so apply/revert are exactly idempotent and
# `--guard`/`git diff` show one reviewable line.

# 1) API feature-flag override — forces an async/background-processing feature OFF so the
#    SYNCHRONOUS code path runs the changed logic in-process (no queued job to wait for).
gate_featureflag(){ grep -q "LOCAL_FEATUREFLAG_OVERRIDE_GATE" "$FEATURE_SVC" 2>/dev/null; }
present_featureflag(){ grep -qE "$BYPASS_MARK" "$FEATURE_SVC" 2>/dev/null; }
apply_featureflag(){
  present_featureflag && { log "feature-flag bypass already present"; return 0; }
  # ADAPT: your stack — e.g.
  #   perl -0777 -i -pe 's/(public bool IsEnabled\(string name\)\r?\n\s*\{\r?\n)/$1    \/\/ DEBUG ($BYPASS_MARK)\r\n    if (name == "<YourAsyncFeature>") return false;\r\n/' "$FEATURE_SVC"
  echo "FAIL|apply_featureflag is a placeholder — point FEATURE_SVC at a real file and fill in the edit"; exit 1
}
revert_featureflag(){
  present_featureflag || { log "feature-flag file already clean"; return 0; }
  # ADAPT: your stack — surgical perl -0777 removal (mirror apply_*), or `git checkout -- <file>` as a blunt fallback.
  log "feature-flag bypass reverted (ADAPT: wire the actual revert — see comment above)"
}

# 2) SPA data-host override — the one rule that makes a UI run against a working-tree API.
gate_spa_host(){ grep -q "LOCAL_API_HOST_GATE" "$UTILS_JS" 2>/dev/null; }
present_spa_host(){ grep -qE "https?://localhost" "$UTILS_JS" 2>/dev/null; }
set_spa_host(){ # $1 = host to point the SPA at
  # ADAPT: your stack — surgically rewrite the SPA's data-host config (see start-stack's
  # local-bypass-gates doc for the proven perl -0777 recipe). Placeholder: nothing to edit here.
  echo "FAIL|set_spa_host is a placeholder — point UTILS_JS at your SPA's real data-host config file"; return 1
}
revert_spa_host(){ present_spa_host && log "spa-host override reverted (ADAPT: wire the actual revert)" || log "UTILS_JS already clean"; }

# 3) View-service SYNC generation — no background-job queue available locally.
gate_view_sync(){ grep -q "LOCAL_VIEW_SYNC_GATE" "$VIEW_SVC_CONTROLLER" 2>/dev/null; }
present_view_sync(){ grep -qE "$VIEWSYNC_MARK" "$VIEW_SVC_CONTROLLER" 2>/dev/null; }
apply_view_sync(){
  present_view_sync && { log "view-sync bypass already applied"; return 0; }
  # ADAPT: your stack — perl -0777 -i -pe '...' "$VIEW_SVC_CONTROLLER" to force synchronous generation.
  echo "FAIL|apply_view_sync is a placeholder — point VIEW_SVC_CONTROLLER at a real file and fill in the edit"; exit 1
}
revert_view_sync(){
  present_view_sync || { log "view-service controller already clean"; return 0; }
  log "view-sync bypass reverted (ADAPT: wire the actual revert — see comment above)"
}

# 4) View-service CACHE-BYPASS — always recompute with the local fix instead of reusing a cached view.
gate_view_nocache(){ grep -q "LOCAL_VIEW_NOCACHE_GATE" "$VIEW_CACHE_FILE" 2>/dev/null; }
present_view_nocache(){ grep -qE "$NOCACHE_MARK" "$VIEW_CACHE_FILE" 2>/dev/null; }
apply_view_nocache(){
  present_view_nocache && { log "view-nocache bypass already applied"; return 0; }
  # ADAPT: your stack — perl -0777 -i -pe '...' "$VIEW_CACHE_FILE" to skip cache reuse.
  echo "FAIL|apply_view_nocache is a placeholder — point VIEW_CACHE_FILE at a real file and fill in the edit"; exit 1
}
revert_view_nocache(){
  present_view_nocache || { log "view cache repository already clean"; return 0; }
  log "view-nocache bypass reverted (ADAPT: wire the actual revert — see comment above)"
}

# 5) Host config URL overrides (env vars often do NOT reliably override in a deployed-style config
#    layering, so this one is typically a tracked FILE edit; revert = git checkout).
present_host_overrides(){ grep -q "localhost" "$HOST_APPSETTINGS" 2>/dev/null; }
apply_host_overrides(){ # $1 = view-service URL override (or "") $2 = API URL override (or "")
  if git -C "$HOST_APP_DIR" rev-parse --git-dir >/dev/null 2>&1 && ! git -C "$HOST_APP_DIR" diff --quiet -- "$HOST_APPSETTINGS" 2>/dev/null; then
    present_host_overrides || { echo "FAIL|$HOST_APPSETTINGS has UNRELATED local changes — resolve them first (script would overwrite the file)"; exit 1; }
  fi
  # ADAPT: your stack — write your host's real per-environment config file here. Placeholder shape:
  { echo '{'
    echo '  "Common": {'
    if [ -n "$1" ] && [ -n "$2" ]; then printf '    "ViewServiceUrl": "%s",\n    "ApiUrl": "%s"\n' "$1" "$2"
    elif [ -n "$1" ]; then printf '    "ViewServiceUrl": "%s"\n' "$1"
    else printf '    "ApiUrl": "%s"\n' "$2"; fi
    echo '  }'
    echo '}'
  } > "$HOST_APPSETTINGS" 2>/dev/null || { echo "FAIL|could not write $HOST_APPSETTINGS — ADAPT this to your host's real config file"; exit 1; }
  log "host config override written (${1:+ViewServiceUrl->$1 }${2:+ApiUrl->$2})"
}
revert_host_overrides(){
  present_host_overrides && { git -C "$HOST_APP_DIR" checkout -- "$HOST_APPSETTINGS" 2>/dev/null; log "host config override reverted"; } || log "host config already clean"
}

revert_all_edits(){ revert_featureflag; revert_spa_host; revert_view_sync; revert_view_nocache; revert_host_overrides; }

# ── Idle watchdog: services stop THEMSELVES — no one should have to remember --down ─────────────
# A detached loop samples ESTABLISHED connections to the stack's ports (an open browser tab or a
# test run counts as "in use"). After --ttl minutes with no client (default 60; --ttl 0 disables),
# it runs plain --down: services stop, temp edits stay (the keep policy).
# Is a watchdog for THIS workspace running? Match by cmdline (scoped via env var, real Windows pid
# from CIM) — NOT by the recorded $! (git-bash hands back a cygwin pid that Windows tools can't use).
# Watchdog cmdline match is separator-BOUNDED on both slash forms — an unanchored `*<ws>*` made
# workspace `ws1` count and disarm `ws2`/`ws3` watchdogs (their stacks silently lost idle auto-stop).
# The armed cmdline carries the workspace name inside a path, so `/ws1/` or `\ws1\`.
watchdog_running(){
  local ws; ws=$(basename "$WORKSPACE_ROOT")
  local n; n=$(WSNAME="$ws" powershell.exe -NoProfile -Command "(Get-CimInstance Win32_Process | Where-Object { \$_.CommandLine -like ('*/' + \$env:WSNAME + '/*bring-up-local*--watchdog*') -or \$_.CommandLine -like ('*\' + \$env:WSNAME + '\*bring-up-local*--watchdog*') } | Measure-Object).Count" 2>/dev/null | tr -d '\r')
  [ -n "$n" ] && [ "$n" -gt 0 ] 2>/dev/null
}
disarm_watchdog(){
  local ws; ws=$(basename "$WORKSPACE_ROOT")
  WSNAME="$ws" powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process | Where-Object { \$_.CommandLine -like ('*/' + \$env:WSNAME + '/*bring-up-local*--watchdog*') -or \$_.CommandLine -like ('*\' + \$env:WSNAME + '\*bring-up-local*--watchdog*') } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }" >/dev/null 2>&1 || true
  state_set WATCHDOG_PID ""
}
arm_watchdog(){
  disarm_watchdog
  if [ "$TTL" = "0" ]; then log "idle auto-stop disabled (--ttl 0)"; return 0; fi
  nohup bash "${BASH_SOURCE[0]}" --watchdog "$TTL" >/tmp/bul-watchdog.log 2>&1 &
  state_set WATCHDOG_PID "$!"
  log "idle watchdog armed: auto-stop after ${TTL}m with no client connection (--ttl 0 to disable)"
}

# ── GUARD: report every debug edit still present (push-branch.sh blocks on the committed variant) ─
run_guard(){
  local found=0
  g(){ echo "GUARD|debug edit present: $1 — $2"; found=1; }
  present_featureflag     && g "feature-flag bypass"        "$FEATURE_SVC (revert: --down)"
  present_spa_host        && g "SPA host override"          "$UTILS_JS (revert: --down)"
  present_view_sync       && g "view-service sync force"    "$VIEW_SVC_CONTROLLER (revert: --down)"
  present_view_nocache    && g "view-service cache-bypass"  "$VIEW_CACHE_FILE (revert: --down)"
  present_host_overrides  && g "host config URL override"   "$HOST_APPSETTINGS (revert: --down)"
  git -C "$HOST_APP_DIR" diff --name-only 2>/dev/null | grep -q "Dockerfile" && g "host Dockerfile modified" "likely a debug edit — NOT script-managed: revert by hand (git checkout) or commit deliberately; no --revert id"
  [ "$found" = "0" ] && echo "GUARD|clean — no known debug edits in any working tree"
  return $found
}

# ═════════════════════════════════════ MODES ════════════════════════════════════════════════════
if [ "$MODE" = "watchdog" ]; then
  # Detached idle monitor. Test hooks: BUL_TICK_SECS (sample interval, default 60),
  # BUL_IDLE_SECS (idle threshold override, default TTL*60).
  tick="${BUL_TICK_SECS:-60}"; idle_limit="${BUL_IDLE_SECS:-$(( TTL * 60 ))}"
  last_active=$(date +%s)
  echo "[watchdog] armed: idle limit ${idle_limit}s, tick ${tick}s"
  while true; do
    sleep "$tick"
    ports=$(grep -E "^SVC_(api|view|host|devserver|docker)=" "$STATE_FILE" 2>/dev/null | cut -d= -f2 | tr '\n' '|' | sed 's/|$//')
    [ -z "$ports" ] && { echo "[watchdog] no services recorded — exiting"; exit 0; }
    if netstat -ano 2>/dev/null | grep "ESTABLISHED" | grep -qE ":($ports)\s"; then
      last_active=$(date +%s)
    fi
    now=$(date +%s)
    if [ $(( now - last_active )) -ge "$idle_limit" ]; then
      echo "[watchdog] idle ${idle_limit}s — stopping services (temp edits kept)"
      state_set WATCHDOG_PID ""   # don't let --down try to kill us mid-run
      bash "${BASH_SOURCE[0]}" --down
      exit 0
    fi
  done
fi

if [ "$MODE" = "guard" ]; then run_guard; exit $?; fi

if [ "$MODE" = "doctor" ]; then
  # Preflight for a workspace that may not be ready yet — names every gap instead of failing mid-flight.
  # BLOCK = you must fix it; warn(auto-heal) = the scenario fixes it itself (first run just slower).
  hard=0; warn=0
  ok(){ echo "DOCTOR|ok        | $1"; }
  bad(){ echo "DOCTOR|BLOCK     | $1 — fix: $2"; hard=$((hard+1)); }
  wrn(){ echo "DOCTOR|warn      | $1 — $2"; warn=$((warn+1)); }
  heal(){ echo "DOCTOR|auto-heal | $1 — $2"; }
  command -v node >/dev/null 2>&1 && ok "node $(node --version 2>/dev/null)" || bad "node missing" "install Node (LTS)"
  command -v npm  >/dev/null 2>&1 || bad "npm missing" "install Node (LTS)"
  # ADAPT: add a check here for your own runtime/SDK (e.g. `command -v dotnet`, `command -v go`, …)
  [ -f "$WORKSPACE_ROOT/e2e/.env" ] && ok "e2e/.env" || bad "e2e/.env missing" "cd e2e && node build-env.mjs <environment> <user> (verify-ticket Step 2 owns this)"
  [ -d "$WORKSPACE_ROOT/e2e/node_modules/playwright" ] && ok "e2e deps (playwright)" || wrn "e2e/node_modules missing" "cd e2e && npm install — the render smoke needs it"
  for dir in "$API_DIR" "$VIEW_SVC_DIR" "$HOST_APP_DIR" "$SPA_DIR"; do
    [ -d "$dir" ] && ok "repo present: $dir" || wrn "repo not present: $dir" "ADAPT the *_DIR variables at the top of this script to your real repo paths; scenarios touching a missing one will FAIL"
  done
  [ -d "$SPA_DIR/node_modules" ]      && ok "SPA node_modules"    || heal "SPA node_modules missing" "backend/frontend devserver installs it (slow first time)"
  [ -d "$HOST_APP_DIR/node_modules" ] && ok "host node_modules"   || heal "host node_modules missing" "view/admin installs it (slow first time)"
  docker info >/dev/null 2>&1 && ok "docker daemon" || wrn "docker daemon not running" "only needed for --frontend docker"
  for p in "$API_PORT" "$VIEW_SVC_PORT" "$WEB_PORT" "$DEV_PORT"; do
    pid=$(port_pid "$p"); [ -z "$pid" ] && continue
    if port_is_ours "$p" "$pid"; then wrn ":$p held by THIS workspace (PID $pid)" "bring-up will restart it"
    else wrn ":$p held by a FOREIGN process (PID $pid)" "pass --api-port/--view-svc-port/--web-port/--dev-port to avoid it"; fi
  done
  echo "DOCTOR|$hard blocker(s), $warn warning(s) — auto-heal items just make the first run slower"
  [ "$hard" -gt 0 ] && exit 1 || exit 0
fi

if [ "$MODE" = "status" ]; then
  if [ ! -f "$STATE_FILE" ]; then echo "STATUS|no local stack recorded (state file absent)"; run_guard || true; exit 0; fi
  echo "STATUS|scenario=$(state_get SCENARIO) frontend=$(state_get FRONTEND) plan=$(state_get PLAN) view=$(state_get VIEW)"
  for svc in api view host devserver docker; do
    port=$(state_get "SVC_$svc"); [ -z "$port" ] && continue
    scheme="https"; { [ "$svc" = "devserver" ] || [ "$svc" = "host" ] || [ "$svc" = "docker" ]; } && scheme="http"
    code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 4 "$scheme://localhost:$port/" 2>/dev/null)
    [ "$code" = "000" ] && echo "STATUS|$svc :$port DOWN (was recorded up — --restart $svc)" || echo "STATUS|$svc :$port up (HTTP $code)"
  done
  edits=$(state_get EDITS); [ -n "$edits" ] && echo "STATUS|tracked debug edits applied: $edits (kept on --down; '--down --clean' reverts)"
  if watchdog_running; then echo "STATUS|idle watchdog armed (auto-stop on idle)"
  else echo "STATUS|idle watchdog NOT armed — services will not auto-stop"; fi
  run_guard || true
  exit 0
fi

if [ "$MODE" = "down" ]; then
  disarm_watchdog
  log "stopping local services"
  devserver_port=$(state_get SVC_devserver)
  for svc in api view host devserver; do
    port=$(state_get "SVC_$svc"); [ -n "$port" ] && kill_port_down "$port"
  done
  # kill_port_down freed the port-holder; if OUR stack ran a devserver, also reap its orphaned
  # process family (gated on SVC_devserver so a user's unrelated dev server is never touched).
  [ -n "$devserver_port" ] && reap_devserver_orphans
  # state-less fallback: default ports
  [ -f "$STATE_FILE" ] || { kill_port_down "$API_PORT"; kill_port_down "$DEV_PORT"; kill_port_down "$VIEW_SVC_PORT"; kill_port_down "$WEB_PORT"; }
  ( cd "$HOST_APP_DIR" && docker compose --file docker-compose.yml down 2>/dev/null ) && log "docker host down" || true
  if [ "$CLEAN" = "1" ]; then
    revert_all_edits
    rm -f "$STATE_FILE"
    echo "DONE|full teardown (services stopped, ALL temp edits reverted, state cleared)"
  else
    # Temp edits are KEPT by design: they speed up the next ticket's bring-up. Safety: push-branch.sh
    # blocks committed variants; complete-ticket scope-checks at entry and selectively reverts
    # conflicts via --revert <id>.
    if [ -f "$STATE_FILE" ]; then
      grep -E "^EDITS=" "$STATE_FILE" > "$STATE_FILE.tmp" 2>/dev/null || true
      mv "$STATE_FILE.tmp" "$STATE_FILE"
    fi
    run_guard || true
    echo "DONE|services stopped; TEMP EDITS KEPT (see GUARD lines — '--down --clean' reverts all, '--revert <id>' one)"
  fi
  exit 0
fi

if [ "$MODE" = "revert" ]; then
  case "$REVERT_ID" in
    featureflag)     revert_featureflag ;;
    spa_host)        revert_spa_host ;;
    view_sync)       revert_view_sync ;;
    view_nocache)    revert_view_nocache ;;
    host_overrides)  revert_host_overrides ;;
    all)             revert_all_edits ;;
    *) echo "FAIL|--revert must be one of: featureflag spa_host view_sync view_nocache host_overrides all"; exit 1 ;;
  esac
  # bookkeeping: recompute the EDITS list from what is actually still present
  new=""
  present_featureflag    && new="$new,featureflag"
  present_spa_host       && new="$new,spa_host"
  present_view_sync      && new="$new,view_sync"
  present_view_nocache   && new="$new,view_nocache"
  present_host_overrides && new="$new,host_overrides"
  state_set EDITS "${new#,}"
  echo "DONE|revert $REVERT_ID complete"
  exit 0
fi

# ── shared preconditions for up/restart ─────────────────────────────────────────────────────────
[ -f "$WORKSPACE_ROOT/e2e/.env" ] || { echo "FAIL|e2e/.env missing — build it first (verify-ticket/build-env.mjs)"; exit 1; }

# ═══════════════════════════════ SERVICE STARTERS ═══════════════════════════════════════════════
start_api(){
  kill_port_safe "$API_PORT"
  local extra_env=""
  if gate_featureflag; then extra_env="LOCAL_FEATUREFLAG_OVERRIDE=true"; log "async-processing feature flag off via env-gate (no source edit)"
  else apply_featureflag; mark_edit featureflag; fi
  [ -n "$API_BUILD_CMD" ] && [ -n "$API_RUN_CMD" ] || { echo "FAIL|API_BUILD_CMD/API_RUN_CMD not set — ADAPT this script's top-of-file build/run commands to your stack"; exit 1; }
  log "building API..."
  ( cd "$API_DIR" && eval "$API_BUILD_CMD" ) >/tmp/bul-apibuild.log 2>&1 || { echo "FAIL|API build failed (see /tmp/bul-apibuild.log)"; exit 1; }
  log "starting API on :$API_PORT..."
  ( cd "$API_DIR" && env PORT="$API_PORT" ${extra_env:+$extra_env} nohup bash -c "$API_RUN_CMD" >/tmp/bul-api.log 2>&1 & )
  local code; code=$(health "https://localhost:$API_PORT/" 50)
  [ "$code" = "200" ] || { echo "FAIL|local API not healthy on :$API_PORT (got $code; see /tmp/bul-api.log)"; exit 1; }
  state_set SVC_api "$API_PORT"; state_set "SVC_PID_$API_PORT" "$(port_pid "$API_PORT")"
  log "API healthy"
}

start_view_svc(){
  kill_port_safe "$VIEW_SVC_PORT"
  local extra_env=""
  if gate_view_sync; then extra_env="LOCAL_VIEW_SYNC_OVERRIDE=true"; log "view-service sync-generation via env-gate"
  else apply_view_sync; mark_edit view_sync; fi
  if gate_view_nocache; then extra_env="$extra_env LOCAL_VIEW_NOCACHE_OVERRIDE=true"; log "view-service cache-bypass via env-gate"
  else apply_view_nocache; mark_edit view_nocache; fi
  [ -n "$VIEW_SVC_BUILD_CMD" ] && [ -n "$VIEW_SVC_RUN_CMD" ] || { echo "FAIL|VIEW_SVC_BUILD_CMD/VIEW_SVC_RUN_CMD not set — ADAPT this script's top-of-file build/run commands to your stack"; exit 1; }
  log "building view-service..."
  ( cd "$VIEW_SVC_DIR" && eval "$VIEW_SVC_BUILD_CMD" ) >/tmp/bul-viewbuild.log 2>&1 || { echo "FAIL|view-service build failed (see /tmp/bul-viewbuild.log)"; exit 1; }
  log "starting view-service on :$VIEW_SVC_PORT (sync gen + no cache reuse)..."
  ( cd "$VIEW_SVC_DIR" && env PORT="$VIEW_SVC_PORT" ${extra_env:+$extra_env} nohup bash -c "$VIEW_SVC_RUN_CMD" >/tmp/bul-view.log 2>&1 & )
  local code; code=$(health "https://localhost:$VIEW_SVC_PORT/" 50)
  case "$code" in
    200) log "view-service healthy (200)";;
    000) echo "FAIL|view-service not answering on :$VIEW_SVC_PORT (see /tmp/bul-view.log)"; exit 1;;
    *)   log "view-service answering on :$VIEW_SVC_PORT (HTTP $code) — treating as up";;
  esac
  state_set SVC_view "$VIEW_SVC_PORT"; state_set "SVC_PID_$VIEW_SVC_PORT" "$(port_pid "$VIEW_SVC_PORT")"
}

start_host(){ # $1 = view-service URL override (or "")  $2 = API URL override (or "")
  kill_port_safe "$WEB_PORT"
  [ -n "$HOST_BUILD_CMD" ] && [ -n "$HOST_RUN_CMD" ] || { echo "FAIL|HOST_BUILD_CMD/HOST_RUN_CMD not set — ADAPT this script's top-of-file build/run commands to your stack"; exit 1; }
  if [ ! -d "$HOST_APP_DIR/node_modules" ]; then
    log "installing host deps..."
    ( cd "$HOST_APP_DIR" && eval "$HOST_INSTALL_CMD" ) >/tmp/bul-host-npm.log 2>&1 || { echo "FAIL|host dependency install failed (see /tmp/bul-host-npm.log)"; exit 1; }
  fi
  # ADAPT: "dist/.built" is a stand-in freshness marker — point it at whatever your own asset
  # build actually produces (a dist folder, a hash file, …).
  if [ -n "$HOST_ASSETS_CMD" ] && { [ ! -f "$HOST_APP_DIR/dist/.built" ] || [ "$ASSETS" = "1" ]; }; then
    log "building host assets..."
    ( cd "$HOST_APP_DIR" && eval "$HOST_ASSETS_CMD" ) >/tmp/bul-host-assets.log 2>&1 || { echo "FAIL|host asset build failed (see /tmp/bul-host-assets.log)"; exit 1; }
  else
    log "host assets step skipped/present (--assets to force; set HOST_ASSETS_CMD to enable)"
  fi
  if [ -n "$1" ] || [ -n "$2" ]; then apply_host_overrides "$1" "$2"; mark_edit host_overrides
    state_set HOST_VIEW_URL "$1"; state_set HOST_API_URL "$2"; fi
  log "building host..."
  ( cd "$HOST_APP_DIR" && eval "$HOST_BUILD_CMD" ) >/tmp/bul-host-build.log 2>&1 || { echo "FAIL|host build failed (see /tmp/bul-host-build.log)"; exit 1; }
  log "starting host on :$WEB_PORT..."
  ( cd "$HOST_APP_DIR" && env PORT="$WEB_PORT" nohup bash -c "$HOST_RUN_CMD" >/tmp/bul-host.log 2>&1 & )
  # -L: an unauthenticated route may redirect to a login page — follow it and judge the FINAL code.
  # LESSON worth keeping when you adapt this: a host that silently serves an error/login page instead
  # of your target route is easy to mistake for "up" — a 200 alone is not proof; eyeball $eff too.
  local probe; probe=$(curl -sk -o /dev/null -w "%{http_code} %{url_effective}" -L --retry 50 --retry-delay 3 --retry-connrefused --retry-all-errors --max-time 8 "http://localhost:$WEB_PORT/" 2>/dev/null)
  local code="${probe%% *}"; local eff="${probe#* }"
  [ "$code" = "200" ] || { echo "FAIL|host not healthy on :$WEB_PORT (final code $code at $eff; see /tmp/bul-host.log)"; exit 1; }
  state_set SVC_host "$WEB_PORT"; state_set "SVC_PID_$WEB_PORT" "$(port_pid "$WEB_PORT")"
  log "host healthy (landed on $eff)"
}

start_devserver(){ # $1 = data host the SPA must target
  reap_devserver_orphans   # clear any stale dev-server processes from a prior run before starting fresh
  if gate_spa_host; then SPA_GATE_ENV="LOCAL_API_HOST=$1"; log "SPA host via env-gate"
  else set_spa_host "$1" || { echo "FAIL|could not point the SPA at $1 (see UTILS_JS)"; exit 1; }; mark_edit spa_host; SPA_GATE_ENV=""; fi
  # self-heal a fresh workspace: SPA deps are a hard prerequisite for the dev server
  if [ ! -d "$SPA_DIR/node_modules" ]; then
    log "installing SPA deps (first run on this workspace, slow)..."
    ( cd "$SPA_DIR" && eval "$SPA_INSTALL_CMD" ) >/tmp/bul-spa-npm.log 2>&1 || { echo "FAIL|SPA dependency install failed (see /tmp/bul-spa-npm.log)"; exit 1; }
  fi
  if [ -d "$SPA_CORE_DIR" ] && { [ ! -d "$SPA_CORE_DIR/dist" ] || [ "$SPACORE" = "1" ]; }; then
    if [ ! -d "$SPA_CORE_DIR/node_modules" ]; then
      log "installing SPA core-package deps..."
      ( cd "$SPA_CORE_DIR" && eval "$SPA_INSTALL_CMD" ) >/tmp/bul-spacore-npm.log 2>&1 || { echo "FAIL|SPA core-package install failed (see /tmp/bul-spacore-npm.log)"; exit 1; }
    fi
    log "building SPA core package..."
    ( cd "$SPA_CORE_DIR" && eval "$SPA_CORE_BUILD_CMD" ) >/tmp/bul-spacore.log 2>&1 || { echo "FAIL|SPA core-package build failed (see /tmp/bul-spacore.log)"; exit 1; }
  fi
  [ -n "$SPA_RUN_CMD" ] || { echo "FAIL|SPA_RUN_CMD not set — ADAPT this script's top-of-file build/run commands to your stack"; exit 1; }
  kill_port_safe "$DEV_PORT"
  log "starting SPA dev server on :$DEV_PORT (a real compile can take minutes)..."
  ( cd "$SPA_DIR" && env PORT="$DEV_PORT" ${SPA_GATE_ENV:+$SPA_GATE_ENV} nohup bash -c "$SPA_RUN_CMD" >/tmp/bul-dev.log 2>&1 & )
  local code; code=$(health "http://localhost:$DEV_PORT/" 60)
  [ "$code" = "200" ] || { echo "FAIL|dev server not healthy on :$DEV_PORT (got $code; see /tmp/bul-dev.log)"; exit 1; }
  state_set SVC_devserver "$DEV_PORT"; state_set "SVC_PID_$DEV_PORT" "$(port_pid "$DEV_PORT")"
  log "dev server healthy (200)"
}

start_docker_frontend(){ # $1 = scenario (backend rewires the SPA's data host first — it's baked into the image)
  command -v docker >/dev/null 2>&1 || { echo "FAIL|docker not available"; exit 1; }
  docker info >/dev/null 2>&1 || { echo "FAIL|docker daemon not running (start Docker Desktop)"; exit 1; }
  if [ "$1" = "backend" ]; then set_spa_host "https://localhost:$API_PORT" || { echo "FAIL|could not point the SPA at the local API"; exit 1; }; mark_edit spa_host; fi  # baked into the image -> rebuild
  log "docker compose build+up (slow first time; needs enough Docker memory + a raised Node heap for the SPA compile — ADAPT to your stack via ~/.wslconfig / NODE_OPTIONS)..."
  ( cd "$HOST_APP_DIR" && docker compose --file docker-compose.yml up -d --build local ) >/tmp/bul-docker.log 2>&1 || { echo "FAIL|docker compose up failed (see /tmp/bul-docker.log)"; exit 1; }
  local code; code=$(health "http://localhost:$DOCKER_PORT/" 40)
  { [ "$code" = "200" ] || [ "$code" = "302" ]; } || { echo "FAIL|dockerized host not healthy on :$DOCKER_PORT (got $code)"; exit 1; }
  state_set SVC_docker "$DOCKER_PORT"
  log "dockerized host healthy"
}

# ── Record URL + render smoke (backend/frontend scenarios) ──────────────────────────────────────
# Mirrors e2e/fixtures/auth.ts + example-app.ts (acquireToken/recordPath/authParam) so the URL this
# mints and the one your e2e specs mint are built the SAME way — read those fixtures for the exact
# token/impersonation flow this reuses.
build_url(){
  node -e '
    const fs=require("fs");const env={};
    for(const l of fs.readFileSync(process.env.WORKSPACE_ROOT+"/e2e/.env","utf8").split(/\r?\n/)){const m=l.match(/^([A-Z0-9_]+)=(.*)$/);if(m)env[m[1]]=m[2].trim();}
    const pick=b=>b?.token??b?.authToken??b?.Token??b?.AuthToken;
    (async()=>{
      process.env.NODE_TLS_REJECT_UNAUTHORIZED="0";
      let t=env.E2E_TOKEN;
      if(!t){
        let r=await fetch(`${env.E2E_AUTH_URL}/users/getauthenticationtoken`,{method:"POST",headers:{environment:env.E2E_ENVIRONMENT,"content-type":"application/json"},body:JSON.stringify({userName:env.E2E_USER,password:env.E2E_PASSWORD})});
        t=pick(await r.json());
      }
      if(env.E2E_IMPERSONATE){let r=await fetch(`${env.E2E_AUTH_URL}/users/getauthenticationtoken?username=${encodeURIComponent(env.E2E_IMPERSONATE)}`,{headers:{token:t}});t=pick(await r.json());}
      const auth=Buffer.from(JSON.stringify({env:process.env.E2E_UI_ENV||"REMOTE",login:env.E2E_USER,password:env.E2E_PASSWORD,environment:env.E2E_ENVIRONMENT,token:t})).toString("base64");
      const path = "/" + process.env.PLAN;   // ADAPT: environment-prefixed/docker-hosted routes may need env.E2E_UI_PATH-style templating (see e2e/fixtures/example-app.ts recordPath)
      console.log(process.env.FE_URL + path + "?auth=" + auth);
    })().catch(e=>{console.error("URLERR",e.message);process.exit(2);});
  '
}

render_smoke(){ # $1 = record URL, $2 = API host the SPA must hit
  log "smoke: render check (waits for a UI marker + confirms a request hit $2)..."
  local selector="${SMOKE_SELECTOR:-[data-test]}"   # ADAPT: a selector that reliably appears once the record has rendered
  local out; out=$(WORKSPACE_ROOT="$WORKSPACE_ROOT" URL="$1" API_HOST="$2" SELECTOR="$selector" node -e '
    const { chromium } = require(process.env.WORKSPACE_ROOT + "/e2e/node_modules/playwright");
    (async()=>{
      const b=await chromium.launch();const c=await b.newContext({ignoreHTTPSErrors:true});const p=await c.newPage();
      const hits=new Set();p.on("request",r=>{const u=r.url();const h=process.env.API_HOST.replace(/^https?:\/\//,"");if(u.includes(h))hits.add("TARGET");});
      await p.goto(process.env.URL,{waitUntil:"domcontentloaded",timeout:60000}).catch(()=>{});
      let ok=false;try{await p.waitForSelector(process.env.SELECTOR,{timeout:100000});ok=true;}catch(e){}
      console.log(JSON.stringify({rendered:ok,hitTarget:hits.has("TARGET")}));
      await b.close();
    })().catch(e=>{console.log(JSON.stringify({rendered:false,err:e.message}));});
  ' 2>/dev/null)
  echo "$out" | grep -q '"rendered":true' || { echo "FAIL|record did not render — smoke failed ($out). Check /tmp/bul-*.log; env NOT handed off."; exit 1; }
  echo "$out" | grep -q '"hitTarget":true' || log "WARN: render ok but no request observed to $2"
  log "smoke render OK ($out)"
}

# ═══════════════════════════════════ RESTART MODE ═══════════════════════════════════════════════
if [ "$MODE" = "restart" ]; then
  [ -f "$STATE_FILE" ] || { echo "FAIL|no state file — nothing recorded to restart (bring a scenario up first)"; exit 1; }
  PLAN=$(state_get PLAN)
  case "$RESTART_SVC" in
    api)
      API_PORT=$(state_get SVC_api); [ -n "$API_PORT" ] || { echo "FAIL|api was not part of this stack"; exit 1; }
      start_api
      log "frontend NOT touched — a backend change never needs a frontend rebuild"
      if [ -n "$PLAN" ] && [ "$SMOKE" = "1" ] && [ -n "$(state_get SVC_devserver)" ]; then
        FE_URL="http://localhost:$(state_get SVC_devserver)"
        URL=$(WORKSPACE_ROOT="$WORKSPACE_ROOT" FE_URL="$FE_URL" PLAN="$PLAN" build_url) && render_smoke "$URL" "https://localhost:$API_PORT"
      fi
      echo "READY|api restarted on :$API_PORT" ;;
    view)
      VIEW_SVC_PORT=$(state_get SVC_view); [ -n "$VIEW_SVC_PORT" ] || { echo "FAIL|view-service was not part of this stack"; exit 1; }
      start_view_svc
      log "host NOT touched — it still points at :$VIEW_SVC_PORT"
      echo "READY|view-service restarted on :$VIEW_SVC_PORT" ;;
    host)
      WEB_PORT=$(state_get SVC_host); [ -n "$WEB_PORT" ] || { echo "FAIL|host was not part of this stack"; exit 1; }
      start_host "$(state_get HOST_VIEW_URL)" "$(state_get HOST_API_URL)"
      echo "READY|host restarted on :$WEB_PORT" ;;
    devserver)
      DEV_PORT=$(state_get SVC_devserver); [ -n "$DEV_PORT" ] || { echo "FAIL|devserver was not part of this stack"; exit 1; }
      API_HOST=$(state_get API_HOST); [ -n "$API_HOST" ] || API_HOST="$QA_API_HOST"
      start_devserver "$API_HOST"
      if [ -n "$PLAN" ] && [ "$SMOKE" = "1" ]; then
        FE_URL="http://localhost:$DEV_PORT"
        URL=$(WORKSPACE_ROOT="$WORKSPACE_ROOT" FE_URL="$FE_URL" PLAN="$PLAN" build_url) && render_smoke "$URL" "$API_HOST"
      fi
      echo "READY|devserver restarted on :$DEV_PORT (SPA core rebuilt: $([ "$SPACORE" = "1" ] && echo yes || echo "only if missing"))" ;;
    *) echo "FAIL|--restart must be one of: api view host devserver"; exit 1 ;;
  esac
  arm_watchdog   # restart = fresh activity: re-arm the idle timer
  exit 0
fi

# ═══════════════════════════════════ SCENARIO BRING-UP ══════════════════════════════════════════
case "$SCENARIO" in backend|frontend|view|admin) ;; *) echo "FAIL|--scenario must be backend, frontend, view or admin"; exit 1;; esac

state_set SCENARIO "$SCENARIO"; state_set PLAN "${PLAN:-}"; state_set VIEW "${VIEW:-}"

if [ "$SCENARIO" = "view" ]; then
  # ── VIEW-RENDER: local view-service (sync + no cache) + host pointed at it ──
  start_view_svc
  [ "$WITH_API" = "1" ] && start_api
  start_host "https://localhost:$VIEW_SVC_PORT/" "$([ "$WITH_API" = "1" ] && echo "https://localhost:$API_PORT/" || echo "")"
  arm_watchdog
  log "READY."
  api_part=""; [ "$WITH_API" = "1" ] && api_part=" api=:$API_PORT"
  if [ -n "$VIEW" ]; then
    echo "VIEW_URL: http://localhost:$WEB_PORT/<view-route>?id=$VIEW"   # ADAPT: your host's real view-detail route
    log "log in with E2E_USER + impersonate per ticket; the view-service recomputes fresh (cache-bypass active)"
  else
    echo "READY|view-service=:$VIEW_SVC_PORT host=:$WEB_PORT$api_part (pass --view <id> for a direct view-detail URL)"
  fi
  exit 0
fi

if [ "$SCENARIO" = "admin" ]; then
  # ── ADMIN: the working-tree code under test IS the server-rendered host — no API rewiring unless asked ──
  [ "$WITH_API" = "1" ] && start_api
  start_host "" "$([ "$WITH_API" = "1" ] && echo "https://localhost:$API_PORT/" || echo "")"
  arm_watchdog
  log "READY."
  echo "ADMIN_URL: http://localhost:$WEB_PORT/"
  exit 0
fi

# ── BACKEND / FRONTEND (record-save & SPA scenarios) ─────────────────────────────────────────────
[ "$FRONTEND" = "devserver" ] || [ "$FRONTEND" = "docker" ] || { echo "FAIL|--frontend must be devserver or docker (for backend/frontend scenarios)"; exit 1; }
state_set FRONTEND "$FRONTEND"

if [ "$SCENARIO" = "backend" ]; then API_HOST="https://localhost:$API_PORT"; else API_HOST="$QA_API_HOST"; fi
state_set API_HOST "$API_HOST"

[ "$SCENARIO" = "backend" ] && start_api

if [ "$FRONTEND" = "devserver" ]; then
  start_devserver "$API_HOST"
  FE_URL="http://localhost:$DEV_PORT"
else
  start_docker_frontend "$SCENARIO"
  FE_URL="http://localhost:$DOCKER_PORT"
fi

if [ -z "$PLAN" ]; then arm_watchdog; log "no --plan given; skipping URL + smoke"; echo "READY|API_HOST=$API_HOST FE=$FE_URL (no record URL requested)"; exit 0; fi

URL=$(WORKSPACE_ROOT="$WORKSPACE_ROOT" FE_URL="$FE_URL" PLAN="$PLAN" build_url) || { echo "FAIL|could not mint token / build URL"; exit 1; }
[ -n "$URL" ] || { echo "FAIL|empty record URL"; exit 1; }

if [ "$SMOKE" = "1" ]; then
  render_smoke "$URL" "$API_HOST"
  [ "$SMOKE_SAVE" = "1" ] && log "NOTE: --smoke-save is reserved — prove the save via the ticket's verify spec instead"
fi

arm_watchdog
log "READY."
echo "PLAN_URL: $URL"
