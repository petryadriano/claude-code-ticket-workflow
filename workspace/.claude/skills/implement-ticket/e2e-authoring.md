# e2e scenario authoring

*Read before building the harness `.env`, discovering test data, or writing any AUTO spec
(implement-ticket Step 6). This is the authoring craft that used to live inline in that step — obey it
literally; the lessons here are what the QA-reuse and DB-safety gates depend on.*

## 🥇 REUSE-FIRST — check the QA-automation library BEFORE authoring any UI spec

The QA team's `qa-automation` repo (a first-class workspace repo, `$WORKSPACE_ROOT/qa-automation`)
already holds durable scenarios for most of the app's UI behavior. **For any UI-behavior AC, search it
FIRST and prefer running an existing scenario over writing a throwaway Playwright spec.**
**CONSUME-ONLY: we RUN its scenarios; the lifecycle never creates, edits, branches, or MRs anything in
`qa-automation`** — it's the QA team's repo.

```bash
# 1) Does a scenario already cover this AC's surface?
bash "$WORKSPACE_ROOT/.claude/scripts/run-qa-scenario.sh" --search '<feature|tag|keyword>'
# 2) Run the matching tag against the LOCAL working-tree stack (brings the stack up itself):
bash "$WORKSPACE_ROOT/.claude/scripts/run-qa-scenario.sh" --tag '@<Tag>' --scenario admin --with-api
```

Decide per UI AC:
1. **A scenario covers it** → the verification plan is to RUN that tag via `run-qa-scenario.sh` (local
   stack). Record `qa_reuse: @<Tag>`. Not a local `e2e/tests/<ticket>` spec.
2. **Nothing covers it** (including *almost*-covers, and any `<spa>` grid / `<view-service>` mechanics
   the suite doesn't reach yet) → author the local Playwright spec (the rest of this doc). Record
   `qa_reuse: none (searched "<terms>")`. If a scenario *almost* fit (a tweak or new scenario would help
   the suite), add a `note` flagging it for the QA team — they own adjusting/adding it; the lifecycle
   still verifies THIS ticket with the local spec now.

Record the outcome as the scenario's **`qa_reuse`** field in the test guide (implement-ticket Step 6
makes this mandatory for every UI AC): `@<Tag>` = case 1, `none (searched "…")` = case 2. verify-ticket
runs the `@<Tag>` ones via `run-qa-scenario.sh` and folds the result into the evidence pack.

The QA suite runs against **its own** environment + user pool (default `<qa-tenant>` — see
`run-qa-scenario.sh`), not the ticket environment — `run-qa-scenario.sh` defaults correctly; pass
`--tenant` only when an AC's data must live in the ticket environment. The API/DB **mechanism** for an
AC still gets a local Playwright/contract assertion regardless (layered evidence) — reuse-first governs
the UI layer, not the mechanism layer.

## Direct DB access (diagnostics / repro / data discovery) — the proven pattern, never rediscover it

When you need to run SQL against the target environment's DB yourself (reproduce a slow query, inspect
data, discover per-AC state), **do NOT reach for an integrated-auth (SSPI) database client** — that path
needs a reachable domain controller and fails on dev machines even on VPN; it's a known multi-hour dead
end. The working pattern is already in every sibling workspace — a small scratch script using your DB
client package, run directly against `E2E_DB_CONNECTION`:

```js
// e2e/_scratch-<name>.mjs — run with: cd e2e && node _scratch-<name>.mjs
import 'dotenv/config'
import sql from 'mssql'   // or your DB's client package
const pool = await new sql.ConnectionPool(process.env.E2E_DB_CONNECTION).connect()  // SQL auth — no domain controller
const r = await pool.request().query('SELECT TOP 5 ...')
console.log(r.recordset); await pool.close()
```

`E2E_DB_CONNECTION` comes from the harness `.env` (built by `build-env.mjs` — see below; it targets the
ticket's target-environment DB). Sibling workspaces' `e2e/_scratch-*.mjs` files are proven one-off
drivers — copy one and adapt. SELECT-only is always fine; any write needs the `@destructive`
per-scenario approval.

**Stuck on env / connectivity / DB access in ANY step? Prior art FIRST, probing second:** read the
sibling workspaces' `e2e/fixtures/`, `_scratch-*.mjs`, and ticket journals
(`<ws>/.claude/tickets/*.journal.md`) before any firsthand probing spiral. **Two user-redirects on the
same stuck problem = you skipped this.**

## Reuse before authoring (cross-workspace, read-only)

Sibling workspaces accumulate specs + fixtures that are gold for similar ACs. Before writing from
scratch, glance at the others and **adapt** what fits into THIS workspace's `e2e/` (copy/adapt — never
depend on another workspace's files at runtime):
```bash
for d in "$WORKSPACE_ROOT"/../*/; do [ "$d" = "$WORKSPACE_ROOT/" ] && continue; [ -d "$d"e2e/tests ] && echo "has e2e: $d"; done
```

## Framework selection

Default to **Playwright** (this harness) for API/DB scenarios and UI. For **SPA UI**, two routes both
work — pick per scenario:
- **Playwright `fixtures/ui` (default).** Drives the SPA via `openRecord` / `authParam` / `selectFirstItem`,
  cross-checks against the API via `apiValues` (authoritative). Target-agnostic via `E2E_UI_URL`/`E2E_UI_PATH`
  — drives the UI dev server (default) or the host in Docker, whichever `start-stack` brought up, pointed at
  YOUR local API so working-tree changes are exercised. **Biggest win: the UI outcome and the API/DB
  mechanism land in ONE layered report.**
- **Your existing UI test suite** (the maintained feature set) — prefer when the grid interaction is heavy
  enough that the product's `data-test` selectors + built-in scroll handling beat the DOM-read approach.
  Local-capable (point its own env vars at your local API so it sees unmerged changes), auths via the
  same base64 `?auth=` param; fold its screenshots into the evidence.

Keep the API/DB **mechanism** as a Playwright spec either way (layered evidence). AUTO/MANUAL
classification and the evidence pack are framework-agnostic — they wrap whichever ran.

## 🔴 PRECONDITION #1 — point the SPA at your LOCAL API, or the UI test is meaningless

The SPA resolves its data host from `ENV_MAP[env].hostname` in `web/<ui>/client/utils.js` *(EXAMPLE —
replace with your app's specifics)*; the auth param's `env` key defaults to the **deployed** API host,
and **the dev server's own env vars do NOT redirect it.** So the dev-server SPA reads ALL data from a
deployed environment (no unmerged code) unless you override `ENV_MAP.<key>.hostname` →
`https://localhost:<api-port>` (debug-only; hot-reloads). **Symptom when wrong: a backend-populated
value renders BLANK while the API returns it.** See `start-stack` Option B step 2. Verify a request
actually hits `localhost:<api-port>` before trusting a blank.

## Reading the grid

Use **`readGrid`** (the proven technique): it reads the SELECTED item's console row, matching
header↔value by left-x, keyed by column **label** (e.g. `pairs['Actual Gross Cost']`). This correctly
reads backend-derived values. Run the dev server with `AUTOMATED_TEST=true` for semantic `data-test`
where helpful. **Do NOT rely on `readConsoleGrid`** for derived values — its base table cells read
BLANK for them (the value lives in the selection row); it's only useful for raw non-derived columns.
Precondition: the asserted columns must be **displayed in the record's grid view** (column config) — a
per-ticket data precondition.

## 🔴 Per-AC data STATE — never reuse one record to test everything

The product is state-dependent: the same column reads blank / read-only / populated depending on the
item's state (externally-actualized vs editable, single-vs-mix-combination, has-override, flag on/off,
source type). Forcing one "source of truth" record onto every AC produces false conclusions. For EACH
AC: (1) read the **source** to learn the exact state it needs (which model flag, `field.disabled`/
`isEditable`, override, source type, which view renders it); (2) **query the environment DB** for a
record genuinely in that state (discover the richest matching record — don't assume); (3) use a
DIFFERENT record per AC as needed; clone+seed only when no natural record exists; (4) if nothing is in
the needed state, that's a finding — surface it, don't fake the value.

## Assert contracts, not live values

Discover the record at runtime (shared QA data drifts in days) and assert the **relationship/mechanism**
(e.g. "standard actual == Σ the external source"), not a hard-coded number or a live record name.

## Self-seed, self-restore, and DB-write safety

Create state via UI/API in `beforeAll`/`beforeEach`; reset anything toggled in `afterEach`/`afterAll`.
SELECT-only DB reads are fine; **any write/DDL/save must be tagged `@destructive`** — verify-ticket runs
those under per-scenario approval (the DB-write-approval rule; a cross-skill safety contract — do not
drop the tag).

## Layer the evidence; prove green before persisting

For a user-facing AC, assert both the API **mechanism** and the user-visible **UI outcome**; cross-check
the UI value against the API (authoritative). Capture screenshots/traces (the shared config already does
`trace: 'on'`). **Prove green** (`npx playwright test tests/<ticket>/`) before persisting — never hand
verify-ticket red or never-run specs.

## Building `.env` (when `ensure-e2e.sh` reports `needsenv`)

- **Environment:** use `test_scope.environment`; if unset, search ticket → dependencies → epic → related
  tickets (QA comments often name it). **Never assume a default environment, and NEVER propose a
  production environment** (QA/test only; if a candidate looks like prod or you're guessing, ask).
- **Creds — privately:** run `build-env.mjs <environment>`; with no creds it prints `LOGIN_NEEDED` and
  scaffolds a gitignored `e2e/.login`. Open THAT file for the user, ask them to fill in `USERNAME` +
  `PASSWORD` (**a user with admin/impersonation access**), save, reply "done". **Never have the user
  paste a password in chat — it lands in the transcript. Never hand-write `.login` yourself. Never echo
  the password.** Re-run `build-env.mjs <environment> --with=<domain>` — it writes the gitignored `.env`
  and deletes `.login`.

## Verifying an SPA change — serving + reaching the data

The code under test is the **SPA** (working tree). Two things trip this up:

1. **Serve the SPA's own dev server; point data where the backend actually lives.**
   `cd web/<ui> && npm run dev` (see `start-stack`'s port table) compiles your working-tree bundle. If
   the ticket's **backend is already merged** (e.g. an increment refining a shipped feature), point the
   SPA at the **deployed environment** it normally targets — the data is real and only your FRONTEND is
   under test. `node_modules` is needed anyway (the push-time lint gate + this) — install it at
   implement time for a SPA ticket, don't defer.

2. **The e2e login may not be able to SEE the data — impersonate the owner via auth interception.** If
   your SPA does its **own** login/password re-authentication and ignores the harness's auth-param token
   (rather than trusting the token baked into `authParam`'s payload), the harness's own impersonation
   (`acquireToken` + `E2E_IMPERSONATE`) never reaches the SPA. When the target records are owned by /
   visible only to another user (your login lacks the "view all" grant and doesn't own the records),
   acquire an impersonation token out-of-band and inject it by intercepting the SPA's own auth call
   *(ADAPT — only needed if your SPA re-authenticates instead of trusting the auth param)*:
   ```js
   const imp = await acquireTokenFor(ownerLogin); // base login -> your auth API's impersonation endpoint
   await page.route('**/your-auth-endpoint', async (route) =>
     route.request().method() === 'POST'
       ? route.fulfill({ status: 200, contentType: 'application/json', body: JSON.stringify({ token: imp }) })
       : route.continue());
   ```
   The SPA then runs AS the owner — their "My Records" view lists it, no "view all" grant needed.
   Discover the owner at runtime (a join against the users table), don't hard-code. Read-only; QA/dev
   environments only.
