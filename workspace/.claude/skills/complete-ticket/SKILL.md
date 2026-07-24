---
description: Entry point for the ticket lifecycle — guides you through all 5 steps in sequence with confirmation at each gate. Usage: /complete-ticket PROJ-XXX
arguments:
  - name: ticket
    description: Tracker ticket ID (e.g. PROJ-123) or full tracker URL
    required: true
allowed-tools:
  - Read
  - Write
  - Grep
  - Glob
  - Skill
  - Bash
  - mcp__git_host__get_merge_request_notes
  - mcp__tracker__get_issue
---

> **$WORKSPACE_ROOT** = parent of `.claude/` = current workspace root (e.g. `C:/source/ws1`, `C:/source/ws2`). All paths below resolve from this root.

> **Workspace conventions every step follows:**
> 1. **Persist state via the helper, never the Write/Edit tool.** Write the full JSON to a temp
>    file (Write tool, a NON-dot path like `$WORKSPACE_ROOT/<ticket>.state.json`), then run the plain
>    command `bash "$WORKSPACE_ROOT/.claude/scripts/save-state.sh" <ticket> "$WORKSPACE_ROOT/<ticket>.state.json"`
>    — the helper validates the JSON, writes `.claude/tickets/<ticket>.json`, stamps timestamps,
>    and deletes the temp. Do NOT feed JSON via a heredoc / `<` redirect / `&&` chain (they make the
>    command compound, which Claude Code prompts on every time) and do NOT Write/Edit
>    `.claude/tickets/*.json` directly (its dot-dir path prompts on Windows). Both re-introduce the
>    approval prompt the helper exists to avoid. **Flow checkpoints are the exception:** when only
>    the `flow` field changes (the per-step "Flow checkpoint" notes), do NOT rewrite the whole
>    document — run the plain command `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket>
>    <active_skill> <step> <step_label>` (or `… <ticket> --clear` for `flow: null`). It patches just
>    the `flow` field in place, stamps `updated_at`, and is auto-approved — avoiding the
>    full-document regeneration (and its latency / token cost) on every checkpoint.
> 2. **Parse tool-result JSON with `node -e`, never `jq`, and prefer it over PowerShell** — `jq` is
>    not installed in Git Bash on Windows dev machines. PowerShell `ConvertFrom-Json` works too, but
>    drilling into nested fields needs property-chain indexing and `$()` string-interpolation
>    subexpressions, both of which Claude Code's PowerShell classifier always prompts for regardless
>    of `permissions.allow` rules — `node -e` via Bash avoids that entirely. For API responses, prefer fetching to a
>    **file** then parsing it (`curl -sf … -o <tmpfile>`, then `node -e '…' <tmpfile>`) over a
>    `curl | node` pipe — and never pipe a download into a **bare** interpreter (`| node`, `| bash`):
>    that executes the remote bytes and the safety hook will stop it. (`curl … | node -e '…'` is
>    allowed — stdin is data there — but the file form is still cleaner to quote and debug.)
>    On Windows write the temp file under `$WORKSPACE_ROOT` (e.g. `$WORKSPACE_ROOT/<name>.json`), never `/tmp`
>    — git-bash's `/tmp` is invisible to Windows `node`; delete it after parsing.
> 3. **Explore with the Grep / Glob / Read tools — not raw shell (Bash *or* PowerShell).** Use Grep
>    (content), Glob (file names), and Read (file contents) to explore code. Avoid `cd … &&
>    grep/find/cat/ls/head` and `Get-ChildItem -Recurse | … | ForEach-Object {…}` pipelines: a
>    compound shell command auto-runs only if *every* segment is pre-approved (and PowerShell script
>    blocks are flagged "arbitrary code"), so raw-shell exploration triggers an approval prompt each
>    time — the dedicated tools never do, and are faster.
>    **The same applies to CREATING files: write scratch scripts/pages/temp files with the Write tool
>    (a non-dot path under `$WORKSPACE_ROOT` or the scratchpad), NEVER `cat > file << 'EOF'` heredocs** — a
>    heredoc is a compound command the allowlist can't statically approve, so it prompts every time
>    (the observed failure: several scratch-script heredocs in one session, each interrupting the
>    user outside any gate). Then run it with a plain `node <path>` / `bash <path>` (both allowlisted).
>    The user should be stopped by GATES, not by plumbing.
> 4. **Git HTTPS auth failure → self-heal.** On `HTTP Basic: Access denied` from any git command,
>    re-seed the credential manager from the PAT and retry once:
>    `TOKEN=$(tr -d '\r\n' < "$HOME/.claude/git-token"); printf "protocol=https\nhost=<git-host>\nusername=oauth2\npassword=%s\n\n" "$TOKEN" | git credential approve`
>    Still failing → run `check-token.sh`; on `MISSING`/`INVALID` have the user re-issue the token (/setup Step 0).
>    But when a REST/API call returns `401` with body `Token is expired` (the stored PAT itself is dead, not a transport hiccup), the re-seed is futile — go straight to `check-token.sh` → have the user re-issue. Git transport (push/pull) uses the OS credential manager, not this file, so it is unaffected by an expired PAT.
> 5. **Connector first, token second.** When both can do the job, prefer the tracker's / Git host's MCP tools
>    over raw `curl`+PAT REST calls; use the REST/token path only as the fallback when a tool is
>    missing, fails, or returns thinner data than needed. (Git transport — clone/fetch/push — and
>    tracker attachment binaries have no connector equivalent; those legitimately stay on the token.
>    MR **creation** is excluded entirely: never via MCP or curl — the user opens MRs.)

## Required disciplines (Superpowers substrate)

This skill is the **lifecycle orchestrator** — the 5-step sequencing, the gates, the routing
table, and the state-machine handoffs to the sub-skills are all product-specific and stay here. The generic
discipline behind the *gates* is delegated to a Superpowers skill — do not re-derive it:

- **REQUIRED: superpowers:verification-before-completion** — evidence before *any* "advance / clean /
  done / merged" claim. This orchestrator never asserts a state it has not re-read from disk. Instances:
  re-read `<ticket>.json` to confirm the phase actually advanced before announcing the next
  step (a sub-skill returning is not proof its state saved); at the **evidence gate**,
  the evidence pack — not the implementer's word — is what authorizes push; in the **MR health check**,
  never report a clean check when a lookup actually failed (surface the gap with a route to the fix).

Orchestration mechanics these do **not** cover stay inline at their points of use: the
`is_spike` routing table, the auto-advance-vs-stop transitions, the MANDATORY evidence gate and its
approval-lock wording, the flow-resume / `flow.active_skill` checks, the journal protocol, and every
state-machine handoff to a sub-skill (`/understand-ticket`, `/plan-ticket`, …).

> (The orchestration itself is deliberately NOT delegated to `superpowers:executing-plans`-style skills —
> they finish a single branch with worktrees; this lifecycle drives a tracker ticket through five gated
> sub-skills with a branch-per-repo + MR model.)

---

Extract the ticket ID from `$ticket` (strip URL if needed).

> **Session title is automatic — nothing to run here.** The `title-hook` (a SessionStart +
> UserPromptSubmit hook wired in `.claude/settings.json`) sees the `/complete-ticket PROJ-XXX`
> submission and titles the session `PROJ-XXX` immediately. It upgrades to
> `PROJ-XXX — <tracker title>` once `understand-ticket` caches the title, and re-asserts it every
> turn so it never drifts. See `title-hook.mjs`.

**Standards freshness check (run once, here at the top — never mid-flow).** Refresh the shared
skills/scripts before routing, so the whole ticket runs the latest version. This is the *only*
place the lifecycle pulls updates, so nothing changes mid-flow:

```bash
bash "$WORKSPACE_ROOT/.claude/scripts/update-standards.sh"
```
- `BEHIND|<n>|<branch>` → tell the user: _"Your team skills/scripts are `<n>` commit(s) behind. Pull now? It updates every workspace at once. (recommended)"_ On yes → `bash "$WORKSPACE_ROOT/.claude/scripts/update-standards.sh" --pull`, report the result, then continue.
- `UPTODATE|...` → continue silently.
- `DIRTY|...` → the clone has uncommitted local changes (likely `improve-skills` edits awaiting an MR); skip the pull, continue.
- `NOMARKER|...` → workspace not linked to a standards clone (not provisioned by `/setup`); skip silently.

**Superpowers substrate check (run once, here at the top).** This flow's skills delegate engineering
discipline to the Superpowers plugin (`REQUIRED: superpowers:*`). Confirm those skills are available to
you now (e.g. `superpowers:verification-before-completion`, `superpowers:test-driven-development`). If
they are **not** loaded, warn before routing: _"⚠ The Superpowers plugin isn't loaded, so the
engineering-discipline delegations won't apply. Install it once with `/plugin install
superpowers@claude-plugins-official` then `/reload-plugins` (or restart). Continue anyway? The flow
still works — every gate and check is intact — but without the substrate disciplines."_ Honor the
user's choice; if they continue, proceed normally.

State file: `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`

Read the state file if it exists. **If it exists but fails to parse as JSON** (a plausible result of
an interrupted write — a kill/crash mid-save), do NOT treat this the same as "no state found" and
silently restart the lifecycle from `understand-ticket` — that would discard an in-flight branch,
plan, or MR with no warning. Stop and tell the user exactly this, naming the parse error: _"⚠
`<ticket>.json` exists but isn't valid JSON (`<error>`) — this looks like an interrupted write, not a
fresh ticket. I won't restart from scratch without checking first: does a branch/MR already exist
for this ticket? If so, tell me what's true and I'll help reconstruct the state; otherwise confirm
starting fresh is safe."_ This is the same "never skip silently on a lookup failure — always ask with
the reason" rule the push-branch gate and journal helpers already apply to ticket state. **This is a
hard stop — do not read `state.flow` or anything else below until the JSON has actually parsed.**

## Entry — ground truth first (MANDATORY, before ANY routing)

**The state file is a cache of a past conclusion, never the present truth — `phase: shipped` is NOT
terminal.** Do not conclude anything from `phase` until this check runs:

1. **Fetch current tracker reality**: `mcp__tracker__get_issue` with fields `status, comment, attachment, description, labels` → Write the raw JSON to `$WORKSPACE_ROOT/<ticket>.tracker.json` (non-dot temp; token/REST fallback if the connector is down).
   **Feedback often lands ONLY in the MR, never in the tracker.** If `phase` is `shipped` (MRs may exist): resolve the MR(s) first — from `mrs` in the state if recorded, else via [mr-health-check.md](mr-health-check.md) Step A's search — then fetch each MR's notes (`mcp__git_host__get_merge_request_notes`) → Write to `$WORKSPACE_ROOT/<ticket>.mr.json` and pass `--mr` below. (A `review_push` has no MR yet — reviewer feedback at that stage arrives in chat/the tracker, not Git-host notes.)
2. **Run the mechanical increment detector** (never rely on noticing):
   ```bash
   node "$WORKSPACE_ROOT/.claude/scripts/detect-increment.mjs" <ticket> "$WORKSPACE_ROOT/<ticket>.tracker.json" --root "$WORKSPACE_ROOT" [--mr "$WORKSPACE_ROOT/<ticket>.mr.json"]
   ```
   Delete the temp file after. Route on the verdict line:
   - `FRESH|` → `understand-ticket` (full lifecycle).
   - `MID-FLOW|<skill>` → the flow-resume rules below.
   - `INCREMENT|` → **the increment path.** New material exists (QA bounce, added scope, review feedback). NEVER report "ticket is done/shipped" when this fires, and NEVER act from just the last comment: run `understand-ticket <ticket> --increment` — it fully acquires ALL material newer than `saved_at` (every new comment, **every new attachment — videos via the ffmpeg frame procedure**, linked docs/epic deltas), reconciles against the cached understanding, and produces the **delta ACs**. Then route the delta by kind: **pure reviewer change-requests on a still-OPEN MR → `/address-review`** (targeted fix + re-push, no re-plan); scope/AC changes with MRs still open → "Shipped-phase scope-change realignment" below; prior increment already merged → "fresh increment" below; QA bug → incremental understand (the repro evidence) → root-cause → targeted fix through the normal gates. **Proportionality:** the state file is the done-ledger — reuse every untouched AC and its verification; re-do only what the delta touches; every gate (plan sign-off for new ACs, fresh-context review before any push, evidence) still applies to the delta.
   - `DONE|` → MR health check (below).
   - `CONTINUE|<phase>` → the phase routing table below.
   - `ERROR|` → say exactly what failed and ask; never guess a route.
3. **Temp-edit hygiene** (local-verify bypasses **persist across tickets by design** — they speed up
   bring-up): run `bash "$WORKSPACE_ROOT/.claude/scripts/bring-up-local.sh" --guard`. If edits are present,
   KEEP them unless one conflicts with THIS ticket's scope — then revert just that one
   (`--revert <id>`). Conflict = the ticket touches the behavior the edit masks:

   | Temp edit | Revert when the ticket's scope touches |
   |---|---|
   | `featureflag` (async/background-processing feature forced off) | async/background-processing feature-flag behavior |
   | `view_sync` / `view_nocache` | the `<view-service>`'s sync-generation or cache-bypass behavior |
   | `spa_host` (SPA → local API) | UI verification that must read DEPLOYED QA data (frontend-only tickets) |
   | `host_overrides` (host URLs) | the `<web-host>`'s config/routing, or the ticket edits its per-environment settings file |

   Kept edits: one journal NOTE line. Never stage/commit these files' bypass hunks
   (`push-branch.sh` hard-blocks a committed bypass regardless).

> **Operating model:** one fresh session per work-cycle; `/complete-ticket` is the only entry point. At a
> natural stop (a gate awaiting an external human, or pushed-and-waiting), tell the user to end the
> session; the next feedback starts a new session with `/complete-ticket`. The disk state + journal
> carry everything across — fresh session ≠ fresh ticket.

**Flow resume check (before phase routing, and only once the state above parsed cleanly):** If `state.flow.active_skill` is set, a skill was mid-execution when context was last compacted. Before re-invoking it, read the context journal if it exists — `$WORKSPACE_ROOT/.claude/tickets/<ticket>.journal.md` — to restore the decisions, dead-ends, and open questions that the JSON does not hold. Honor every `DEADEND` entry (do not retry a recorded failed approach) and surface any unresolved `QUESTION`. Then re-invoke the mid-execution skill — it will read `flow` from the state file and resume from the saved step. Do not apply the normal phase routing table until that skill completes and clears `flow`.

> **Context journal — the one rule:** the moment something happens that you'd be annoyed to re-derive after a context reset, append one dense line to `<ticket>.journal.md` via `append-journal.sh`. That's it. Append *as it happens*, not batched at the end — `/compact` fires asynchronously (often mid-step), so only what's already on disk survives it. The journal holds only what the structured JSON cannot: *why* a choice was made, what was tried and failed, and open questions. Never duplicate task state, plan, or file lists (those live in `<ticket>.json`).
>
> **What's worth a line:** a non-obvious choice between alternatives (`DECISION`, with the *why*); an approach abandoned (`DEADEND`, with cause + replacement); a question raised, then its answer (`QUESTION` → `RESOLVED`); a constraint or preference the user states in passing (`DECISION`/`NOTE`).
>
> **It's proportional — that's the point:** journaling is tied to decisions, not to ceremony. A short ticket with no real decisions produces **zero entries, and that's correct** — not a missed step. A long ticket (the kind that actually hits `/compact`) accumulates lines as decisions pile up, so the protection is there exactly when it's needed. No flush step, no per-turn checklist — just append when a real decision happens.
>
> **Recovery after `/compact`:** the journal is on disk, so it always survives. Each skill's Step 0 (and the flow-resume check above) reads `<ticket>.json` + `<ticket>.journal.md` before doing anything — so resuming the ticket restores the decisions, dead-ends, and open questions. There is no background process; recovery happens because the skill reads the file. **The skill BODIES shown at session-init or after `/compact` are TRUNCATED — never apply a skill's detailed rules from that copy.** Before acting on a specific policy (e.g. implement-ticket's comment rules in `code-craft-brief.md`, a style/convention rule), re-read the full `SKILL.md` from disk.

Then run each pending step in sequence by invoking the corresponding skill. Waiting happens at GATES only — a skill's own confirmation, plus the two gates this orchestrator adds: the **code review gate** (after the review push, before verification) and the **evidence gate** (after verification, before the MR handover). Between gates, transitions auto-advance without asking. The routing table below is the source of truth for which transitions auto-advance and which stop.

> **Fast pass (opt-in, `state.fast_pass == true`):** for a mechanical change the user accepted at
> understand-ticket's Step 8b offer, the **code review gate and the evidence gate merge into one**
> "review the diff → approve to ship" stop, and phases scope their sync to the touched repo. The
> assessment, the merged-gate mechanics, and the one routing change (the evidence-gate row
> auto-advances to handover instead of stopping) are in **[fast-pass.md](fast-pass.md)** — read it when
> `fast_pass` is true. When `fast_pass` is absent/false, every gate and row below is exactly as written.

---

## Output discipline — short, decision-first, source-of-truth (applies to EVERY step + gate)

A long gate is an **unread** gate — developers rubber-stamp walls of text, which defeats the gate. Every message to the user (summaries, gates, findings) must be short and scannable:

- **Lead with the decision** the user must make — put it first, make it obvious.
- **Tables / bullets over prose.** One idea per line. A few lines max; detail only on request.
- **Cut** recaps, caveats, and reasoning unless asked. Surface only what the user must know to decide.
- **Long content goes to a FILE/PAGE, never the chat message.** Evidence, reports, full guides, multi-section write-ups: write them to a file (or the evidence page) and hand over the link/one-line pointer — the chat carries only the decision ask + a minimal table. (Observed failure: multi-screen gate messages made the user "skip important things" and ask for objective, straightforward points — twice in one ticket.)
- **Source of truth, never assumptions.** Every claim about scope, contracts, behavior, environments, or data must come from reading **the tracker / the wiki / the actual source code** — not memory or inference. Haven't read it? Say so; don't guess. (Assumptions here have shipped a wrong environment and an unnecessary code change.)

## What each step does

There are **two lifecycles** depending on the tracker `issuetype` captured by `understand-ticket`:

### Implementation lifecycle (Story / Defect / Task / …)

| Step | Skill | What happens |
|---|---|---|
| 1 | `understand-ticket` | Fetches the tracker ticket, reads all ACs, comments, attachments, and the full epic. Resolves dependencies — hard-stops on blockers, finds how done deps were implemented. Saves a summary to disk. **Gate: you confirm the understanding before proceeding.** |
| 2 | `plan-ticket` | Syncs all repos, explores the codebase guided by the tracker context, checks for existing code to reuse, builds a file-by-file plan with AC coverage map. **Gate: you sign off AC coverage AC-by-AC, then approve the plan — before any code is written.** |
| 3 | `implement-ticket` | Implements every file change from the approved plan, writes or updates unit tests (your unit-test framework), runs a build check, validates every AC, does an AI self-review (auto-fixes HIGH issues, surfaces MEDIUM ones), and authors the **verification**: automated UI specs (run next by `verify-ticket`) for everything an assertion can reach, plus a short manual guide for the rest, plus a **coverage matrix**. **Auto-advances to step 3.5.** |
| 3.2 | `push-ticket` (review push) | Branches, stages only the changed files, commits, pushes, and **opens the Git host's diff URLs in your browser — no MR is created.** **Gate: you review the code on the real diff and align the approach (changes = fix → amend → force-push → re-review); only your "code reviewed" continues.** This is deliberately BEFORE verification, so review churn never invalidates evidence. |
| 3.5 | `verify-ticket` | Runs the AUTO specs against the running local stack (fresh-context verifier) **on the review-aligned final code**, exercises `@destructive` cases under per-scenario approval, checks the coverage matrix, and emits an **evidence pack** (HTML report + replayable traces + per-AC verdicts). **Gate: review the evidence + run remaining MANUAL items, then reply "evidence reviewed and approved".** |
| 4 | `push-ticket` (MR handover) | Confirms the evidence approval, re-checks the branches are current with their targets, then outputs + **opens the MR-creation URLs** and a ready-to-paste MR description. You create the MRs. |
| 5 | `improve-skills` | Reflects on the full session — what went smoothly, what caused friction, what required rework. Proposes and applies concrete improvements to the skills and scripts so the next ticket runs better. **This is the most important step: the workflow gets smarter after every ticket.** |

When the ticket is already in the `shipped` phase (MR is open), running `/complete-ticket` triggers an **MR health check** instead of immediately asking about `/improve-skills`. See the MR health check section below. **If instead the user brings a new question or code change for a shipped ticket, refresh first and route as a fresh increment — see "Re-entry on a shipped/closed ticket" in Step sequence.**

### Spike lifecycle (Spike issuetype)

A spike's deliverable is a researched proposal + draft child tickets — not code, not an MR. After `understand-ticket` detects `issuetype.name == "Spike"` and writes `is_spike: true` to the state file, this lifecycle runs instead:

| Step | Skill | What happens |
|---|---|---|
| 1 | `understand-ticket` | Same as above, but spike-aware: ACs are not required (a Spike rarely has them); the **research question** is captured from the description + parent epic. Persists `issuetype` and `is_spike: true`. **Gate: you confirm the understanding.** |
| 2 | `spike-ticket` (Phase A) | Syncs repos, then performs codebase research grounded in the parent epic. Verifies each load-bearing fact against the actual code. Produces a structured proposal (goal · current state · recommended approach · proposed child tickets · coverage map · open product questions · risks · estimates). **Gate: you approve the proposal.** |
| 3 | `spike-ticket` (Phase B) | Helps publish the proposal: a paste-ready tracker comment + each child-story draft. Default is "you paste it"; auto-create via the tracker's MCP is an opt-in alternative with **per-item approval** — every tracker write needs its own explicit yes. |
| 4 | `improve-skills` | Same as above. |

---


## Step sequence

Routing keys off the current `phase` and the `is_spike` flag in the state file (set by `understand-ticket`):

| Phase before step | `is_spike` | Skill to invoke | Confirm before invoking? |
|---|---|---|---|
| (none — file missing) | unknown | `understand-ticket` | No — start immediately |
| `understood` | `false` (or missing) | `plan-ticket` | **No — auto-advance.** understand-ticket's confirmation gate already authorized continuing; print a one-line "Understanding confirmed → planning" and invoke `plan-ticket`. |
| `understood` | `true` | **`spike-ticket`** (Phase A — research) | **No — auto-advance.** The understanding gate authorized it; print "Understanding confirmed → research" and invoke `spike-ticket`. |
| `planned` | any | `implement-ticket` | **No — auto-advance.** plan-ticket's AC sign-off already authorized it; print "Plan approved → implementing" and invoke `implement-ticket`. |
| `implemented`, no `review_push` block | any | **`push-ticket` (review push)** | **No — auto-advance.** Implement's own completion (build + tests + self-review, shown in its summary) authorizes a REVIEW push — a fresh-context independent review runs first (auto-fixing what it finds, bounded), and only once clean does it branch, commit, push, and open the diff URLs in the browser — **no MR, no shipped claim**. Print "Implementation complete → pushing review branches" and invoke `push-ticket` with args `<ticket> review`. It records `review_push` in the state — then this orchestrator stops at the **code review gate** below. |
| `implemented`, `review_push` present but not `review_push.approved` | any | **STOP → code review gate** | **YES — stop.** The user reviews the pushed diffs on the Git host (their natural review surface — this is where design/pattern/comment feedback is cheapest). Changes requested → fix → re-invoke `push-ticket <ticket> review` (amend + force-push) → re-present. Only an explicit **"code reviewed"** sets `review_push.approved: true` and continues. See "Code review gate" below. |
| `implemented`, `review_push.approved`, no `verification` block | any | **`verify-ticket`** | **No — auto-advance** into verification (it has its own stack/destructive asks) — now running against the **review-aligned final code**, once. Print "Code review approved → verifying" and invoke `verify-ticket`. It keeps `phase: implemented` and adds the `verification` block — then this orchestrator stops at the evidence gate below. |
| `implemented`, `verification` present | any | **STOP → evidence gate → `push-ticket` (MR handover)** | **YES — stop and ask.** Present the evidence pack + remaining MANUAL scenarios, wait for **"evidence reviewed and approved"**, then invoke `push-ticket` with args `<ticket> handover` — it re-checks branch currency, hands over + opens the MR-creation URLs, and marks shipped. See "Evidence gate" below. |
| `shipped` | any | MR health check (automatic, no confirmation) | **Do not ask — run the MR health check immediately. See section below** (its own Rule 4, all MRs merged, is where the "run /improve-skills?" ask for a shipped ticket actually happens — not a separate `phase` value, so it has no row of its own here). |
| `researched` | `true` | **`spike-ticket`** (Phase B — publish) | **No — auto-advance.** The proposal was approved at the `researched` gate; invoke `spike-ticket` (its per-item publish approvals are the next stops). |
| `published` | `true` | `improve-skills` | Ask: "Spike published. Run /improve-skills to reflect?" → invoke on yes → stop |
| *(anything else)* | any | **STOP → ASK** | `phase` doesn't match any row above (typo, a future value, hand-edited state) — never guess which row was "probably meant" and never fall through silently. Say exactly what was found: _"⚠ `<ticket>.json` has `phase: "<value>"`, which doesn't match any known step. Tell me what state this ticket is actually in, or I can re-derive it from the branch/MR history if one exists."_ |

- If the ticket is not started, invoke `understand-ticket` immediately without asking.
- For every subsequent step, display a brief summary of what that step produced — read it from the state file so the user can see what is advancing (the previous step's own gate already showed the full detail). The summary shape depends on `is_spike`:
  - After `understood` (`is_spike == false`): title, goal, ACs (numbered list), proposed repos, dependencies, epic constraints
  - After `understood` (`is_spike == true`): title, **research question**, parent epic + goal, deliverable note ("proposal posted to the tracker + draft child tickets — no code, no MR"), attachments listed, any unverified content not yet shared
  - After `planned`: branch name, repos affected, file-by-file change list, AC coverage, authorization approach
  - After `implemented`: AC validation results, self-review findings (auto-fixed + medium)
  - After `researched` (Spike only): proposed ticket count + titles, coverage map status, any open product questions, then ask whether to help publish
  - After `published` (Spike only): publish mode used (manual or MCP), child tickets created (with keys) or handed off for manual creation
- Then show the status line and a one-line transition, and **invoke the next skill directly — do not add a separate confirmation asking whether to run the next step.** Each step carries its own internal gate (understand: confirm the understanding; plan: AC sign-off; verify-ticket: its destructive/stack asks) — that is where the user retains control and can say "stop" to pause the lifecycle. **Three transitions are deliberately NOT auto-advanced and require an explicit user OK: (1) after the review push → `verify-ticket` — the code review gate ("code reviewed"); (2) after `verify-ticket` → the MR handover — the evidence gate ("evidence reviewed and approved"); (3) the terminal `improve-skills` step (offered yes/no).** `implement-ticket` → review push and code-review-approved → `verify-ticket` DO auto-advance. **A sub-skill's own terminal "Next step: run /X" message is boilerplate for standalone runs — it is NEVER a stopping point for an auto-advance transition.** After the sub-skill returns, re-read the state; if the phase advanced and the routing table says auto-advance, invoke the next skill **in the same turn**, regardless of what the sub-skill printed. ("The sub-skill told the user the next command, so I'll wait" is the observed failure mode — the user already approved at the sub-skill's gate; stopping again makes them approve twice.)
- When invoking a sub-skill, always pass the ticket ID as the argument: e.g. invoke `understand-ticket` with args `<ticket>`, invoke `plan-ticket` with args `<ticket>`, etc. `improve-skills` takes no ticket argument.
- After each skill completes, re-read the state file to confirm progress, then show the brief summary — a sub-skill returning is **not** proof its state saved, so the phase is verified from disk before any "→ next step" claim (**REQUIRED: superpowers:verification-before-completion**). Auto-advance per the routing table, stopping only at the code review gate (after the review push) and the evidence gate (after `verify-ticket`).
- If the phase did not advance after a skill ran (e.g. user aborted mid-step or didn't confirm the gate), explain specifically what happened and what to do:
  - After `understand-ticket`: _"The state file was not saved — this means the understanding gate didn't receive explicit confirmation. Re-run /understand-ticket <ticket>, review the summary, and reply 'yes' to save it."_
  - After `plan-ticket`: _"The plan was not saved. Re-run /plan-ticket <ticket> and reply 'go ahead' to approve the plan."_
  - After `implement-ticket`: _"Implementation state was not saved. Re-run /implement-ticket <ticket> to resume."_
  - After `push-ticket`: _"Push did not complete. Re-run /push-ticket <ticket>."_
  - After `verify-ticket`: success does NOT advance the phase (it stays `implemented` and adds the `verification` block) — check for that block, not a phase change; if it is absent, re-run /verify-ticket <ticket>.
  - After `spike-ticket` Phase A: _"The proposal was not saved. Re-run /spike-ticket <ticket> and reply 'approved' to save it."_
  - After `spike-ticket` Phase B: _"Publish did not complete. Re-run /spike-ticket <ticket> to resume — it will skip already-published items."_
- **Scope-change re-plan rule.** If, after the `planned` gate, the scope materially expands — new ACs, a new repo, or a product decision that changes the design (not just a clarification) — **stop and re-run `/plan-ticket <ticket>`** to re-gate AC coverage and refresh `plan.repos`/`plan.changes`. Do **not** absorb new scope ad-hoc inside `implement-ticket` or `push-ticket`; the AC-by-AC sign-off gate must see the new scope. A pure clarification that changes neither files nor ACs does not require re-planning.
- **Shipped-phase scope-change realignment** *(a destination of the entry sequence's INCREMENT verdict — never a procedure you enter from a hunch; the detector decides)*. When the ticket/scope changed **after** MRs are open ("the ticket was updated, align the MRs"), do NOT start adjusting code from the first partial picture — each early conclusion tends to be invalidated by the next source. Gather **all** evidence first, in this order: (1) **sync ALL repos** (`sync-repos.sh`, no `--repos`) — sibling/producer merges frequently changed the very contract mid-flight; (2) re-fetch the ticket **and its changelog** (who edited description/ACs, when) and diff against the cached state; (3) read what merged in producer repos since the state's `saved_at` (commits + MR diffs around the contract); (4) ask the user for any team conversation (chat) that motivated the change. Only then present one consolidated scope diff with decision points, get the user's choices, and route: code changes → re-plan or targeted edits per the user's call; conflicts → after scope is settled (rebuilding a branch on the current target often beats rebasing code that's about to be deleted).
  - **Prior increment already MERGED → fresh increment (not realignment).** The rule above is for MRs still *open*. If the earlier work's MRs are already **merged** when new scope lands, do **not** reuse or force-push the merged branch: run `understand-ticket <ticket> --increment` (the entry sequence's route — full rigor on the new material, delta ACs, done-ledger preserved), then plan → implement → verify → push **the delta**, cutting a **NEW** scope-specific branch (new approved verb, e.g. the merged `…_Implement_X` becomes `…_Add_Y`) and opening **NEW** MRs on top of the merged code. The merged MRs stay as-is; the increment's `increments[]` entry records the merged work (`{date, trigger, summary, delta_acs, branch, commit, mrs}`) so no later step mistakes it for unshipped work.
- **Re-entry on a shipped/closed ticket — the entry sequence owns it.** A bare `/complete-ticket` on a `shipped` ticket already ran the ground-truth fetch + increment detector at the top; the verdict routed it (INCREMENT → the increment path; DONE → MR health check). If the user brings a **new question or change mid-session** (no fresh entry ran), re-run the entry sequence first — never answer or edit from cached session state (stale branches/ACs are how wrong-base branches happen). Then:
  - **Pure question / "understand X"** → answer from the refreshed ticket + the **current** code (read it now, don't trust session memory); no branch/commit work.
  - **Code change / adjustment** → it is an **increment**: `understand-ticket <ticket> --increment`, then the delta cycle per the rules above — every gate. **Never hand-roll the change ad-hoc, and never do it inside/after `improve-skills`.**
- `improve-skills` does not update the state file — it always runs after `shipped` regardless of whether it has run before.

### Code review gate (phase: `implemented`, after the review push)

> **Fast pass:** if `state.fast_pass == true`, present the **merged ship gate** from
> [fast-pass.md](fast-pass.md) here instead of this two-stop sequence — one "approve to ship" reply runs
> verification and hands over the MR without a second stop. The rest of this section applies to the
> normal (full-flow) code review gate.

The review push put the branches on the Git host and opened the diff URLs — **the user's code review
happens there, on the real diff, before any expensive verification runs.** This is where design, pattern,
comment-style, and minimal-diff feedback is cheapest (observed: a full ticket's worth of verification
was re-run 4× because review feedback arrived only after evidence was built). Present:
- The opened **diff URL per repo** (from `review_push.branches`) + the changed-file list grouped by repo.
- **Self-review findings** — AUTO-FIXED (HIGH) list, undecided **MEDIUM** "your call" items, LOW notes.
- **Fresh-context review notes** — from `review_push.fresh_review_notes`, if any: the ⚪ minor/style findings a pre-push independent review carried forward (blockers were already auto-fixed before this push ever happened — see push-ticket's own internal Step 3a, not to be confused with this lifecycle's Step 3.5 = `verify-ticket`). Present as context alongside the diff, not as something requiring a response.
- **AC validation** — each AC → ✓ DONE / ~ PARTIAL / ✗ (from `implementation.ac_validation`).

The review push handed the diffs over via **Menu A** ([review-presentation.md](review-presentation.md) —
browser by default). Then stop with:
_"Review the diffs (shown per the option you picked — a Git-host **compare view for review, not the MR.
Do NOT create the MR yet**: the MR-creation link comes only at the final handover, after verification.
Clicking the Git host's 'Create merge request' button here opens it prematurely — mid-flow changes then
land on an already-open MR). Reply **'code reviewed'** to run verification on this final code, or tell me
what to change — I'll fix, amend, and force-push for another look."_

**On requested changes:** fix → clear any lingering flow marker (`set-flow.sh <ticket> --clear`, so
push-ticket's Step 0 can't short-circuit the re-push) → re-invoke `push-ticket <ticket> review` (amend +
force-push, re-opens the diff) → re-present this gate. **On "code reviewed":** set `review_push.approved: true` (state helper),
**clear any lingering `push-ticket` flow marker (`set-flow.sh <ticket> --clear` — the review push clears
its own marker now, but a pre-refactor state file may still carry one, which `verify-ticket`'s Step 0
would misread as a skill mid-execution; the clear is an idempotent no-op otherwise)** — then
auto-advance to `verify-ticket`. A code change after "code reviewed" voids
it — clear the flag and re-gate on the new diff (a delta review is quick).

### Evidence gate (phase: `implemented`, `verification` present)

**Before presenting anything, confirm the `verification` block points at real artifacts —
existence, not just presence of the key.** Check (via `Read`/a `Test-Path`-style probe) that
`verification.evidence_path` and `.report` actually exist on disk and are non-empty, and `.verdicts`
too when it is non-null. **Zero-AUTO fast path is a valid shape** (verify-ticket Step 7):
`evidence_path` points at `e2e/tickets/<ticket>/evidence.html` and `verdicts` is `null` — accept it;
never bounce an all-unit-covered ticket back to re-run specs that don't exist.
The block existing at all is not evidence the run happened correctly — `verify-ticket`'s own Step 6
cross-checks its counts against the machine-generated `report.json` before writing this block, but a
missing/emptied file here (moved, cleaned, or from a stale prior run) is this gate's own independent
catch. If anything's missing, don't present a broken gate — say so and re-run `/verify-ticket <ticket>`.

Verification ran on the review-aligned final code. The evidence pack — per-AC verdicts + coverage matrix,
not the implementer's "it works" — is what authorizes the MR handover (**REQUIRED:
superpowers:verification-before-completion**). Present:
- **The evidence pack** (from `verification`): the per-AC verdict table (PASS / **PASS (human evidence)** — the user performed the steps, screenshot attached / FAIL / BLOCKED / SKIP), the
  **coverage matrix with any uncovered dimensions called out**, and the evidence link/page (traces
  replayable). **Lead with any FAIL or uncovered dimension; never bury it under the passes.**
- **Remaining MANUAL scenarios** (from `test_guide.scenarios` where `mode == MANUAL`), in full.

Hand the report over via **Menu B** ([review-presentation.md](review-presentation.md) — browser by
default), then stop with:
_"Verification run on the reviewed code. Review the evidence (shown per the option you picked) and run the
manual items, then reply **'evidence reviewed and approved'** to hand over the MRs. Or tell me which check
failed."_

**On "evidence reviewed and approved"** (or "tested and approved" on a legacy ticket): set
`implementation.test_approved: true` (state helper), then invoke `push-ticket <ticket> handover`.
**Approval already recorded** (`test_approved == true`, handover never completed): don't re-demand —
note it and ask _"Reply 'proceed' to hand over the MRs, or tell me if anything changed."_

**On a reported failure:** journal it (`append-journal.sh <ticket> DEADEND "Verification failed: …"`),
**any fix voids the evidence AND the code-review approval** — clear both flags, fix, amend + force-push
(delta re-review at the code review gate is quick), then re-run `/verify-ticket` before re-presenting.

**Backward-compat (older tickets, no specs and no `verification` block):** gate on the persisted
`.test-guide.md` + **"tested and approved"** instead; push-ticket's handover mode re-gates if unrecorded.
**A bare 'proceed' without approval:** invoke the handover WITHOUT setting `test_approved` — push-ticket
holds its own gate. Never set `test_approved` on anything weaker than explicit approval.

---

## MR health check (phase: shipped)

When phase is `shipped`, a bare `/complete-ticket` runs an **MR health check** — automatically, no
user confirmation needed before starting. It finds the ticket's MR(s), classifies each
(merged / closed / conflicts / change-requests / under-review), shows a health dashboard, and routes
by priority: conflicts → `/resolve-conflicts`; unresolved comments → `/address-review`;
all-merged or under-review → offer `/improve-skills`. **Honesty property to preserve:** never report a
clean health check when a lookup actually failed — surface every failed lookup (not found, conflicts,
unfetchable notes) with a route to the fix (**REQUIRED: superpowers:verification-before-completion**).

The full procedure — the `plan.repos`/`plan.branch` fallback, Steps A/B/C, the Git host MCP param-name
caveat, the destructive-MR audit, the classification table, and routing Rules 1–6 — is in
[mr-health-check.md](mr-health-check.md). Read it before running this check.

---


## Status line format (show before each confirmation prompt)

```
<ticket> — understood [✓/·]  |  planned [✓/·]  |  implemented [✓/·]  |  shipped [✓/·]
```
