# Local bypass env-gates — OPTIONAL hardening spec (not the plan of record)

> **Decision 2026-07-19 (supersedes an earlier gate-first stance from 2026-07-17):** the tracked,
> marker-tagged source edits `bring-up-local.sh` applies by default are the **accepted default** —
> they persist across tickets on purpose (they speed up the next bring-up). Safety is layered
> instead: `push-branch.sh` hard-blocks a COMMITTED bypass, and `complete-ticket`'s entry scope-checks
> pending edits and selectively reverts conflicts (`--revert <id>`). The env-gates below are kept as
> an **optional future hardening** — ship them only if the tracked-edit mechanism starts hurting
> (e.g. recurring merge conflicts on the bypass files). `bring-up-local.sh` already auto-prefers a
> gate the moment your source carries one (`gate_*` in the script greps for it), so shipping any
> subset needs no script change.

*Read when: deciding whether to ship an env-gate MR for your stack, or when `bring-up-local.sh` logs
"via env-gate" and you want to understand what that means.*

## Why gates were considered

Every local bring-up needs the same handful of bypasses (an async/background-processing feature flag
forced off, the view-service forced to synchronous no-cache generation, the SPA's data-host pointed
at the local API). As source edits they can in principle leak into commits — that risk is now covered
by the push guard + the `complete-ticket` scope check, which is why gates are "optional", not "plan
of record".

## The contract with `bring-up-local.sh` (do not break it)

The script decides gate-vs-edit **per file, by grep** — this is exactly what each `gate_*` function in
the script does: if the gate's literal env-var name appears in the file named below, it sets the env
var and skips the tracked edit; otherwise it applies the tracked edit instead. So, for each gate you
ship:

- Your source change **MUST contain the literal env-var name in the file the script's corresponding
  `*_FILE`/`*_SVC`/`*_DIR` variable points at** (that literal string is the detection signature the
  `gate_*` grep matches on — nothing fancier).
- Read the variable **directly** from the process environment — NOT through a config/DI layer that
  might re-load and shadow it after the process starts (observed on a real stack: a config source
  re-added its own per-environment settings file AFTER the env-var source, silently shadowing the
  override). ADAPT: know your own config-layering order before you rely on an env var winning.
- No behavior change when the variable is unset. Never set these in a deployed environment's task
  definition/manifest — they are local-only by design.

## The gates

Each gate below names the **exact public identifier** `bring-up-local.sh` already greps for — these
are not suggestions, they are the literal strings the shipped script checks (see its `gate_*`
functions). Point the file at your real one; the variable name itself must not change.

### 1. `<api>` — feature-flag override (`FEATURE_SVC`)

**File:** wherever your API's feature-flag/feature-toggle check lives — the file
`bring-up-local.sh`'s `FEATURE_SVC` variable points at (ADAPT it to your real file).
**Var:** `LOCAL_FEATUREFLAG_OVERRIDE=true` — forces the ONE async/background-processing feature the
`backend` scenario cares about OFF, so the synchronous code path runs your changed logic in-process.

```
// Local-dev override (bring-up-local.sh): force the async/background feature off. No effect when unset.
if (Environment.GetEnvironmentVariable("LOCAL_FEATUREFLAG_OVERRIDE") == "true" && featureName == "<YourAsyncFeature>")
{
    return false;
}
```

Replaces the tracked feature-flag-bypass edit (`apply_featureflag`/`revert_featureflag` in the
script). Keep the check narrow to the one flag your local-verify story needs — this is not meant to
become a general local feature-flag override mechanism.

### 2. `<view-service>` — sync generation, no background-job queue (`VIEW_SVC_CONTROLLER`)

**File:** the view-service's cache/generation entry point — `bring-up-local.sh`'s
`VIEW_SVC_CONTROLLER` variable.
**Var:** `LOCAL_VIEW_SYNC_OVERRIDE=true` — force synchronous generation, since a local dev box
typically has no background-job/queue infrastructure (e.g. no local job-storage backend) initialized.

```
// Local-dev (bring-up-local.sh): force sync generation — no local background-job storage.
if (Environment.GetEnvironmentVariable("LOCAL_VIEW_SYNC_OVERRIDE") == "true") { model.Async = false; }
```

### 3. `<view-service>` — skip cache reuse, always recompute (`VIEW_CACHE_FILE`)

**File:** the view-service's cache-repository layer — `bring-up-local.sh`'s `VIEW_CACHE_FILE`
variable, around wherever it returns an existing cached view instead of recomputing.
**Var:** `LOCAL_VIEW_NOCACHE_OVERRIDE=true` — always recompute with your locally-running fixed code,
instead of serving a stale cached view generated before your fix.

```
var skipCacheReuse = Environment.GetEnvironmentVariable("LOCAL_VIEW_NOCACHE_OVERRIDE") == "true";
if (existingCachedView != null && !skipCacheReuse)
{
    return existingCachedView;
}
```

### 4. `<spa>` — data-host override (`UTILS_JS`)

**File:** the SPA's data-API-host config — `bring-up-local.sh`'s `UTILS_JS` variable (+ the dev-server
bundler config, since the value must be injected at build/serve time, e.g. via an
`EnvironmentPlugin`/`DefinePlugin`-style mechanism).
**Var:** `LOCAL_API_HOST` (e.g. `https://localhost:5210`) — the script passes this as
`SPA_GATE_ENV="LOCAL_API_HOST=$1"` to the dev-server process when a gate is present (see
`start_devserver` in `bring-up-local.sh`).

```js
// utils.js — the SPA's data-host resolution
hostname: process.env.LOCAL_API_HOST || 'https://api.qa.example.com',
```

Replaces the tracked `hostname:`-style rewrite (`apply`/`revert` under `spa_host` in the script).
Note a bare `API_SERVER`-style env var (if your stack has one) typically does **not** reach this
value on its own — confirm your SPA's actual data-host resolution path before assuming an existing
var already does this.

## Troubleshooting — a view spins forever (an orphaned in-progress job record)

Symptom: with `--scenario view`, a view never finishes rendering (the client polls indefinitely) — and
it may spin in a **deployed** environment too, if that environment shares the same backing store and
the poll is keyed by user+view.

Cause: restarting the local view-service **MID-GENERATION** (e.g. `--restart view` while a view is
still building) can orphan an in-progress job/request record in whatever store tracks generation
status — the poll endpoint then reports "in progress" indefinitely. `LOCAL_VIEW_NOCACHE_OVERRIDE`
does **not** help here — the request is stuck *before* cache reuse is ever reached.

Release it (ADAPT to your own store/schema; this is direct DB access, same convention as the e2e
harness's own `mssql`/`E2E_DB_CONNECTION` direct-access rule — get the usual write-approval before
touching a shared-environment table):
```sql
-- inspect:
SELECT Id, ViewId, UserName, Status, Created FROM <your-view-cache-request-table> WHERE Status = 0;
-- release an orphaned in-progress row -> failed; the poll then returns cleanly and a reload regenerates:
UPDATE <your-view-cache-request-table> SET Status = 2, IsError = 1, Completed = GETUTCDATE()
WHERE Status = 0;
```
Mark it **failed** — do NOT delete it; a poll that null-refs on a request vanishing mid-poll is a
common failure mode for this kind of endpoint. Prevent it in the first place: don't `--restart view`
while a view is actively generating; if you did, release the orphan as above.

## Stays a tracked edit (no gate)

- **The web host's per-environment config file (`HOST_APPSETTINGS`)** — a plain config-layering
  problem (whatever source normally wins can get shadowed by another layer added later in your
  stack's config-builder order), and the clean file is typically empty/near-empty, so the script
  simply writes/reverts the whole file (`apply_host_overrides`/`revert_host_overrides`). A durable
  fix (re-ordering your config-builder sources so an env var always wins last) is a bigger, separate
  review — out of scope for the gate MRs described here.

## Rollout

One small MR per repo that owns a gate — `<api>` (gate 1), the view-service (gates 2+3), the SPA
(gate 4) — each a no-op when its var is unset. No `bring-up-local.sh` change needed: the script
detects each gate per workspace the moment the merge lands in that working tree (the `gate_*` grep
just starts matching) and stops applying the tracked edit for that file. The push guard keeps
protecting workspaces that haven't merged the gate yet.
