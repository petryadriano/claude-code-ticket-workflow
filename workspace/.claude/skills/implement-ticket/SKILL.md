---
description: Step 3 of 5 — Implement, build, test, and self-review a ticket via coder/reviewer sub-agents per repo, then author its verification — automated specs for what can be automated (run by /verify-ticket) plus a manual guide for the rest, with a coverage matrix. Reads the plan saved by /plan-ticket and saves implementation state to disk. Usage: /implement-ticket PROJ-XXX
arguments:
  - name: ticket
    description: Tracker ticket ID (e.g. PROJ-123) or full tracker URL
    required: true
allowed-tools:
  - Bash
  - Read
  - Edit
  - Write
  - Glob
  - Grep
  - Agent
  - Skill
---

> **$WORKSPACE_ROOT** = parent of `.claude/` = current workspace root (e.g. `C:/source/ws1`, `C:/source/ws2`). All paths below resolve from this root.

Step 3 of 5 in the ticket lifecycle. You are the **orchestrator**: dispatch, gates, state. The reading
and writing happen in sub-agents so code is written in a clean, craft-focused context — you never load
full file bodies here.

Extract the ticket ID from `$ticket` (strip URL if needed).

State file: `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`

> **Persist this file via the helper — never the Write/Edit tool.** Write the full JSON to a temp
> non-dot path (`$WORKSPACE_ROOT/<ticket>.state.json`, Write tool), then run the plain command
> `bash "$WORKSPACE_ROOT/.claude/scripts/save-state.sh" <ticket> "$WORKSPACE_ROOT/<ticket>.state.json"` —
> it validates, stamps `saved_at`, writes atomically, deletes the temp, and is auto-approved.
> No heredocs / `<` redirects / `&&` chains, and never Write/Edit `.claude/tickets/*.json`
> directly — both re-introduce the approval prompt (full rationale: complete-ticket conventions).

## Required disciplines (Superpowers substrate)

This skill is the **domain** layer. The generic engineering discipline is delegated to Superpowers
skills — do not re-derive it here. Load and follow each at the point marked below:

- **REQUIRED: superpowers:test-driven-development** — the RED-GREEN-REFACTOR cycle for all code, applied *inside* the Step 2 coder sub-agent per [code-craft-brief.md](code-craft-brief.md). Per the test-timing decision, code is written **test-first**: failing test → watch it fail → minimal code → refactor.
- **REQUIRED: superpowers:systematic-debugging** — root cause before *any* fix, whenever a build/test fails (Step 3) or an implementation approach dead-ends (Step 2). Read the complete error output first; never patch symptoms. For a genuinely hard case (a multi-component bug, mock hell), its boundary-instrumentation / backward-tracing refs are on demand.
- **REQUIRED: superpowers:verification-before-completion** — evidence before *any* "done / passing / fixed / works" claim (every step, and every visual check). Local instances: cite the grep/read behind any "this is the only X", "there's no Y", or "follows the existing pattern" claim; render the view before any visual claim.
- **superpowers:brainstorming** (on demand) — for a genuinely hard design fork surfaced mid-implementation (Step 2), not a routine choice.

Domain-specific mindsets these do **not** cover, active throughout:
- **Security by default**: every new endpoint needs authorization, every input needs validation, no sensitive data in logs.
- **Correctness over cleverness**: null guards, cancellation/timeout handling, async done right — always.
- **No surprises**: if something not in the plan needs to change (e.g. DI/service registration, app config), note it explicitly and add it to `files_changed` before doing it.

**NEVER assume — every load-bearing claim comes from the source itself.** Which surface serves a
feature, which method computes a value, whether an approach works: from reading the actual code/tracker
— never from memory, inference, or plausibility. **A sub-agent digest is NOT the source** — it is
testimony; before a digest claim shapes the design or reaches the user, it must carry file:line evidence
**you spot-Read yourself**. No citation = an assumption. **Circuit-breaker: two contradictory digests on
one question, or the user correcting the same fact twice → stop dispatching agents and Read the decisive
source yourself** (observed in practice: several spike round-trips on the same investigation, each wrong
differently — a few direct Reads settled it).

**Stuck on env / DB / connectivity (any step — incl. reproducing a defect)?** Prior art FIRST: sibling
workspaces' `e2e/fixtures/` + scratch DB-probe scripts (direct-environment DB access via your DB client
package + `E2E_DB_CONNECTION` — SQL auth; **never** an integrated-auth database client, which fails
off-domain) and their ticket journals — recipe in [e2e-authoring.md](e2e-authoring.md). Two
user-redirects on the same stuck problem = you skipped this. And **do the work yourself** — the user owns
only irreducible inputs (creds, external flags), never query-running or exports you can script.

> ⚠ **No git in this step at all** — no `git add`/`commit`/`stash`/branch-create/`checkout -b`.
> Implementation lives on the working tree; **all** git happens in push-ticket after the test gate.

---

> **Journal in the moment.** The instant something journal-worthy happens, append one line via
> `append-journal.sh` — don't save it for later, because `/compact` can fire mid-step and only what's
> already on disk survives. On this step the common cases are: a build/test failure that forces a
> different shape (`DEADEND`, with cause + replacement), a deviation from the plan (`DECISION`, with
> *why*), and constraints the user states in passing. A short ticket may produce zero entries; that's
> correct, not a miss. See the journal note in `complete-ticket`.

## Step 0 — Flow resume check

Read `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`. Check `state.flow`:

- If `state.flow.active_skill == "implement-ticket"`: first read `$WORKSPACE_ROOT/.claude/tickets/<ticket>.journal.md` if it exists — on this step it is especially load-bearing: it records which implementation approaches already failed (`DEADEND`) so a resume does not burn time retrying them. Honor every `DEADEND`; surface unresolved `QUESTION`s. Then print `"↩ Resuming implement-ticket from: <step_label>"` and jump directly to that step. Use `implementation.repos_done` alongside `flow.step` to know which repos are already complete.
- If `state.flow.active_skill` is set to a **different** skill: stop — `"⚠ <ticket> shows <other-skill> was mid-execution (step: <step_label>). Run /<other-skill> <ticket> to complete it first."`
- If `state.flow` is absent or null: continue to Step 1.

---

## Step 1 — Load state

Read `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`.

If file does not exist → stop: _"No state found for <ticket>. Run /understand-ticket then /plan-ticket first."_

If `phase` is not `planned` → stop: _"State is '<phase>' — expected 'planned'. Run /plan-ticket <ticket> first."_

Load into context — all of these are required:
- `acs` — all acceptance criteria
- `plan.branch`, `plan.commit`, `plan.repos` (in order — producers first), `plan.changes`
- `plan.ac_coverage`
- `plan.authorization` — the auth approach decided at plan time; implement exactly this
- `plan.contracts` — cross-repo DTO/endpoint/message schemas; implement exactly these
- `plan.observability` — the logging plan; implement these logging statements
- `plan.failure_modes`
- `labels`
- `dependencies`

**Fresh entry (`flow` was null in Step 0): reset `implementation.repos_done` to `[]` before Step 2** — it
is per-RUN resume scratch, not a cross-run ledger; a stale list from a prior increment would silently
skip re-implementing a repo the new plan targets (the cross-run done-ledger is `ac_validation`/`files_changed`).

**If `plan.authorization` is null or missing:** warn — _"No authorization approach was recorded in the plan. Is this intentional (e.g. DB-only change, internal background service)? Reply 'yes, no auth needed' to continue, or run /plan-ticket again to define it."_ Wait for confirmation before proceeding.

**If `repos_done` exists in `implementation`:** resume from there — skip repos already listed in `repos_done` for both implementation and tests.

---

## Step 2 — Implement — one coder sub-agent per repo

For each repo in `plan.repos` order (producers first; skip those already in `repos_done`):

1. **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> implement-ticket 2 implementing_<repo>`
2. **Dispatch a coder sub-agent (Agent tool).** Its prompt contains **only**:
   - "Read `$WORKSPACE_ROOT/.claude/skills/implement-ticket/code-craft-brief.md` and obey it literally."
   - The **concrete change list for this repo** — the `plan.changes` rows (file, action, what, ACs) + the repo's `authorization`/`contracts`/`observability` slice + the ticket's relevant `labels`. Not the whole plan. **If `Configuration` label: update every relevant per-environment config file.**
   - "Read the repo `CLAUDE.md` and the exact files you'll touch (+ nearest analogues) with Read/Grep/Glob. Write test-first. Return the digest the brief defines — **not file contents.**"
3. **From the returned digest:** append dead-ends/decisions to the journal (`append-journal.sh <ticket> DEADEND|DECISION "<one line>"`); add every touched file (planned + out-of-plan, incl. DI/service registrations and config files) to `implementation.files_changed`; mark the repo in `repos_done`. Print a one-line summary of what changed in the repo (incl. out-of-plan additions).
4. **If the coder stopped on a deviation or ambiguity → surface it to the user and resolve before continuing.** Scope changes are the user's call, not the coder's.
5. **A gate written INTO the plan is a real gate — and approvals are scoped to what was just presented.** If the approved plan defines its own decision point ("evidence gate", "with you", "user decides"), STOP there and present the evidence/options — plan approval authorized *reaching* that gate, never *passing* it. A user reply approves exactly the thing last shown; a reply to an earlier, different question never carries forward as this gate's approval, and a challenging mid-flow question from the user halts advancement until answered and acknowledged. (Observed in practice: an "evidence gate satisfied → continuing" declared from the model's own results, riding on a stale "excellent just continue".)

Implementation lives on the working tree only — do not run `git add`, `git commit`, `git stash`, or
create any branch here. All git operations happen in push-ticket, after the test gate.

**After all repos are done → go directly to Step 3.**

---

## Step 3 — Build + existing tests

> **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> implement-ticket 3 build_check`

Run for each repo (skip repos already in `repos_done` before this run).

**Backend repos:**
```bash
<build command>   2>&1 | tee build.log   # capture the FULL log (don't pipe through `| tail`), then scan for real compile errors
```
Build is clean when it reports zero real compile errors.

**UI / frontend (if in plan.repos):**
```bash
<type-check command>   2>&1 | tail -20
```
Type errors are caught here — do not skip even if no new component file was created (existing types may have been broken). If the change touched a UI module, also run your **linter** (`<lint command>`), and your **style-linter** (`<style-lint command>`) if any styles changed — the type-check does not cover those rules.

> **When build / type-check / lint output is ambiguous, read [build-diagnostics.md](build-diagnostics.md)** — the guide to telling real compile failures from environmental noise (file-locks, stale incremental-build caches, transient error counts with no detail, a broken-at-baseline test harness, pre-existing upstream breaks, LSP false positives), the `--fix` scoping rule, and the "UI change not appearing" protocol.

**Existing tests — universal gate, never skipped:** run each changed repo's own suite (`<test command>`); identify and flag any heavy end-to-end suite as MUST-RUN. **Behaviour change? Grep the suite for the old behaviour and update every test asserting it, as part of this ticket.**

If any build or test fails: **REQUIRED: superpowers:systematic-debugging** — read the complete error output and understand the root cause before writing any fix. Fix errors before proceeding. Don't proceed until everything is green.

**After all builds and tests pass → go directly to Step 4.**

---

## Step 4 — Validate ACs

For each AC from the state file (skip any listed in `plan.acs_out_of_scope` — show those as `out of scope (accepted at plan gate)`, never as a gap):

```
AC 1: <full text> → ✓ DONE / ~ PARTIAL / ✗ NOT ADDRESSED
```

For any PARTIAL or NOT ADDRESSED: explain what's missing and fix it before moving on.

**Visual verification (UI changes).** A passing type-check and lint do not prove a UI change *looks* right — padding, icon size/alignment, wrapping, disabled/empty states, and layout regressions only surface when rendered. For any **visual** AC, render the changed view (use the `start-stack` skill to launch it, or `verify-ticket` to drive it) and capture a screenshot before marking that AC ✓ DONE — this is the visual instance of **REQUIRED: superpowers:verification-before-completion**. If it genuinely can't be rendered locally, say so and mark the AC visually-unverified — never treat a green build as visual proof.

**After all ACs validated → go directly to Step 5.**

---

## Step 5 — Self-review — reviewer sub-agent

> **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> implement-ticket 5 self_review`

Dispatch a **fresh** reviewer sub-agent (Agent tool): "Read the diff (`git -C $WORKSPACE_ROOT/<repo> diff` per changed repo) **and each changed file in full**, then work through **every** checklist in [self-review-checklists.md](self-review-checklists.md) — **Depth checks (run FIRST — data-access patterns, one-helper-verified, insertion-order, consumer-trace)**, then Security, Performance, Correctness, Style conformance, Code quality, Frontend/React (UI only), Blast-radius, and Cross-artifact consistency. Return findings HIGH/MEDIUM/LOW, each with file+line, each backed by a grep/read — no clean claim without it."

The **Depth checks** are correctness-critical and non-negotiable: they catch shallow execution a green build and a passing happy-path test hide (a missing soft-delete filter, duplicated precedence, an override a code-read calls safe but a runtime path clears). A green gate is not the verdict — the grep/trace/run is.

- **HIGH** → auto-fix (dispatch a coder sub-agent for the fix), then re-run the build check (Step 3) **and re-run the Depth checks on the fix itself** — not just the original code. An auto-fix is fresh code written mid-review: a re-routed control flow can drop a sibling output, a new query can miss the soft-delete filter, a moved block can duplicate logic — the exact defects the Depth checks exist to catch. A HIGH fix is not done until it passes the Depth checks too. List every fix with file, line, and reason.
- **MEDIUM** → **decide it yourself**: fix now (same coder-then-re-review path as HIGH) or defer with a one-line journaled reason — either way it surfaces at the review gate; **never a mid-flow ask** (user rule on record: findings are Claude's to decide, the flow stops only at lifecycle gates).
- **LOW** → list only, do not fix.

**After self-review → go directly to Step 6.**

---

## Step 6 — Verification scenarios (automate what you can, guide the rest)

> **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> implement-ticket 6 test_guide`

> **Resume guard:** if you are RESUMING at this step (after compaction) and `$WORKSPACE_ROOT/.claude/tickets/<ticket>.test-guide.md` already exists **and** the AUTO specs under `$WORKSPACE_ROOT/e2e/tests/<ticket>/` are present, do **not** re-author them — they were written with the full implementation context, and a post-compaction rewrite would be weaker. Present the existing guide + spec list and go to Step 7. (On a fresh re-implementation after a scope change, author anew; it overwrites the stale set.)

**Trivial fast-path:** if every AC is already proven by a GREEN unit test, set `scenarios: []`, mark every coverage-matrix row `unit-covered`, say so, and go to Step 7.

Otherwise, **tiered automation (the verify-hybrid):** the **unit/API/DB layer is always automated** —
cheap, deterministic, and where correctness lives; one scenario per AC + a negative case for every
filter/exclusion AC. For **UI-behavior ACs**: give the UI spec (Playwright on `$WORKSPACE_ROOT/e2e`, or
your existing UI test suite for heavy grid UI) **one honest attempt**; if it isn't green within that
attempt, **stop grinding** — emit a precise human-evidence request (exact steps + the data/flow to use +
expected result) and mark the scenario **HUMAN-EVIDENCE**. The user performs it and screenshots; that is
**first-class evidence** for the AC (an independent verifier — stronger against self-grading than a
flaky self-run spec), not "blocked" or "partial". Verification effort must scale to the ticket, never
consume it. **MANUAL (no-evidence checklist) remains a separate category** — only by the user's explicit
say-so. **Logic YOU authored is never MANUAL-only** — prove it with a unit test or an AUTO spec that
executes it. For hard ACs, name the exact data/flag/flow you need and build it *with* the user.
**Present the plan (ready-to-automate / unit-covered / need-your-input rows) and wait for the reply** —
offer to discover the data yourself in the `test_scope` environment.

**🥇 REUSE-FIRST is MANDATORY and RECORDED — do it BEFORE authoring any UI spec (not optional
guidance).** For **every UI-behavior AC**, first search the QA team's `qa-automation` suite and record
the decision in the test guide; you may not hand a UI scenario to the tiered logic above without this
field set:
- Run `bash "$WORKSPACE_ROOT/.claude/scripts/run-qa-scenario.sh" --search '<feature/keyword>'` (the SKILL runs this — never the user).
- Set `qa_reuse` on the scenario entry to exactly one of: **`@<Tag>`** (an existing qa-automation scenario that covers this AC — the UI-layer verification is now RUNNING that tag in verify-ticket, NOT a new local spec) · **`none (searched "<terms>")`** (nothing covers it — author the local spec per the tiered rule).
- **The flow only CONSUMES qa-automation (runs existing scenarios) — it NEVER creates or edits scenarios there.** If an existing scenario *almost* covers the AC (a small tweak or a brand-new scenario would help the suite), record `none` **plus a `note` flagging it for the QA team**, and author a local spec to verify THIS ticket now. Do not branch/commit/MR `qa-automation` from the lifecycle — that's the QA team's repo.
- The unit/API/DB **mechanism** spec is still authored regardless (layered evidence). Reuse-first governs the **UI layer only**. Full craft: [e2e-authoring.md](e2e-authoring.md).
- **A UI scenario with no `qa_reuse` field is an incomplete test guide** — verify-ticket's Step 1 reuse-first enforcement bounces it straight back here.

**Harness:** `ensure-e2e.sh` → `ready`/`installed` → author; `needsenv` → build `.env` (see
e2e-authoring); `noscaffold`/`failed` → MANUAL with the reason. **Authoring craft + the LOCAL-API
precondition + `.env`/environment/password safety: [e2e-authoring.md](e2e-authoring.md)** (read before
authoring or building `.env`).

**MANUAL guide** (only for scenarios the user explicitly exempted): author per
**[manual-guide-levels.md](manual-guide-levels.md)** (negative item per filter/exclusion AC, data-loss
guard for sweeps/bulk-deletes, concrete expected results, the closing "evidence reviewed and approved"
line). Persist via `save-test-guide.sh`. **Do not ask for test approval here** — that gate is
complete-ticket's evidence gate, followed by push-ticket for the git work.

**Coverage matrix:** enumerate variation dimensions → minimal cases; query the `test_scope` environment
for the **richest** case (don't settle for the first; DB writes only with approval); if data for a
dimension can't be found, that's a finding — **don't fabricate**. Name any uncovered dimension.

**After the verification plan is authored → go directly to Step 7.**

---

## Step 7 — Save state

> **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> implement-ticket 7 saving_state`

Update `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`. Set `flow` to `null` — this skill is complete. Preserve all existing fields, update `phase` to `implemented`, and add:

```json
{
  "phase": "implemented",
  "implementation": {
    "repos_done": ["api", "web"],
    "files_changed": ["api/src/path/File", "api/src/startup", "web/src/Component"],
    "tests_passed": true,
    "build_passed": true,
    "ac_validation": [
      { "ac": "<AC 1 full text>", "status": "DONE" },
      { "ac": "<AC 2 full text>", "status": "DONE" }
    ],
    "self_review": {
      "auto_fixed": ["<description>"],
      "medium": ["<description>"],
      "low": ["<description>"]
    },
    "test_guide": {
      "manual_level": "basic | standard | full | none",
      "path": ".claude/tickets/<ticket>.test-guide.md",
      "scenarios": [
        { "id": "ac1-mechanism", "ac": "<AC text>", "mode": "AUTO", "spec": "e2e/tests/<ticket>/<name>.spec.ts", "qa_reuse": "none (searched \"<terms>\")" },
        { "id": "ac2-ui", "ac": "<AC text>", "mode": "AUTO", "qa_reuse": "@<Tag>" },
        { "id": "ac3-hard", "ac": "<AC text>", "mode": "HUMAN-EVIDENCE" },
        { "id": "ac4-negative", "ac": "<AC text>", "mode": "MANUAL" }
      ],
      "coverage_matrix": [
        { "dimension": "<variation dimension>", "covered_by": "<spec path or unit test>", "status": "covered | unit-covered | uncovered" }
      ]
    },
    "test_approved": false
  },
  "saved_at": "auto"
}
```

`test_approved` is **always written as `false` here — including on a re-implementation** where a
previous round's state had it `true` (the old approval covered code that no longer exists). **Delete any
existing `verification` block AND any existing `review_push` block** — both cover code that no longer
exists; a stale `review_push.approved` would make complete-ticket's router skip the code-review gate for
the new code. "Preserve all existing fields" applies to every other top-level field, never to these three.

`files_changed` must include every file touched — planned files AND out-of-plan files (DI/service
registrations, config files, etc.). Push-ticket uses this list to stage exactly the right files.

Then tell the user:

```
✓ Implementation complete for PROJ-XXX.

AC validation:
  AC 1 → ✓ DONE
  AC 2 → ✓ DONE

Self-review: <N auto-fixed, M medium findings shown above>
Verification scenarios: <A> automated (<R> reused from qa-automation, <L> local specs under e2e/tests/PROJ-XXX/), <H> human-evidence, <M> manual (guide shown above)
Coverage matrix: <K> dimensions — <all covered | list uncovered>

Next step: run /verify-ticket PROJ-XXX to run the specs + collect evidence, then review the
evidence and any manual items and reply "evidence reviewed and approved" (via /complete-ticket).
```
