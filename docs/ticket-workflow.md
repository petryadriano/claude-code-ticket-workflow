# Ticket workflow — how the skills drive a ticket

The skills form a guided, **gated** lifecycle that takes a tracker ticket from "just assigned" to a
review-ready MR you open yourself — then through the review loop to merge. **`/complete-ticket`** is
the entry point: it orchestrates the other skills, pauses at a confirmation gate before each step,
and resumes safely after a `/compact`.

> Throughout, `$WORKSPACE_ROOT` = your workspace root (the parent of `.claude/`), e.g. `C:/source/ws1`.
> All state and scripts resolve from there.

---

## The lifecycle

> **Operating model: one fresh session per work-cycle; `/complete-ticket` is the only entry point.**
> Run it in a **new session** every time — first start, QA bounce, reviewer changes, added scope. Work
> to the natural stop (a gate waiting on you, or pushed-and-waiting), then end the session; the next
> feedback starts a new session with the same command. The on-disk state file + journal carry
> everything across, so a fresh session is cheap — **fresh session ≠ fresh ticket**: a 99%-done ticket
> re-enters proportionally (only the delta is re-done; every untouched AC and its verification is
> reused).

`/complete-ticket PROJ-123` is a **situation-aware dispatcher**. At **Step 0** it refreshes the shared
skills (a fast-forward pull of the shared clone if you're behind — so every ticket runs the latest
workflow), then — **before trusting any cached phase** — fetches current tracker reality and runs the
**mechanical increment detector** (`detect-increment.mjs`): the state file is a cache of a past
conclusion, and `shipped` is never terminal. New comments/attachments/scope after `saved_at` → the
**increment path**: full-rigor incremental understanding (every new comment, every attachment —
**video attachments via frame extraction** — linked-doc/epic deltas), then plan → implement → verify →
push for **the delta only**, with every gate intact. No increment → it routes by `phase` as below.

Every step is **gated** — each skill stops at its own hard gate before its result is saved (full list
at the bottom of this doc), and `/complete-ticket` adds three explicit stops of its own: the **code
review gate** (your review of the pushed diffs, before verification), the **evidence gate** (after
verification, before the MR handover), and the **yes/no offer** before the terminal `improve-skills`
pass. The issue type (Story/Defect/Task vs. Spike) only chooses *which* branch runs, not whether a
gate fires.

```mermaid
flowchart LR
    CT([📋 /complete-ticket]) --> U{understand}
    U -->|✋ confirm understanding| P[plan]
    P -->|✋ approve plan| I["implement + tests<br/>+ specs + guide"]
    I --> RP["review push<br/>(branches + diff URLs<br/>opened — no MR)"]
    RP -->|✋ code review,<br/>align & amend| V["verify<br/>(final code → evidence)"]
    V -->|✋ review evidence,<br/>then approved| PU["MR handover"]
    PU --> MR([🔀 MR ready<br/>to open])
    U -->|✋ Spike| SR["research<br/>+ proposal"]
    SR -->|✋ approve proposal| PUB([📝 proposal published])
    MR --> IM[🧠 improve-skills]
    PUB --> IM
    IM -->|✋ open MR to share| STD([📤 shared-repo MR])

    classDef done fill:#d4edda,stroke:#28a745,color:#155724;
    class MR,PUB done;
```

### Implementation lifecycle — Story / Defect / Task

Each step keeps its full domain behaviour; the **Delegates to** column names the [Superpowers](https://github.com/obra/superpowers) discipline (the *substrate*) it leans on for the generic engineering work, instead of re-deriving it inline. See [Engineering substrate](#engineering-substrate-superpowers) below for the why.

| Phase reached | Skill | What it does | Delegates to (substrate) | Gate |
|---|---|---|---|---|
| `understood` | **understand-ticket** | Fetches the ticket; reads **all** ACs, comments, attachments, and the full epic; resolves dependencies (hard-stops on blockers); captures the test scope (environment · identity · data); saves a summary. | `brainstorming` (surface requirement/ambiguity before planning) · `verification-before-completion` (mark a source read only with the evidence) · `systematic-debugging` (root-cause a failed fetch) · `dispatching-parallel-agents` (fan out related-ticket reads) | You confirm the understanding. |
| `planned` | **plan-ticket** | Syncs repos, explores the codebase guided by the ticket context, checks for reusable code, traces whether the change is even needed (if a layer already produces the result, it isn't planned), builds a file-by-file plan with an AC-coverage map. | `writing-plans` (plan construction) · `brainstorming` (design exploration) · `verification-before-completion` (every contract bound to real code) | You sign off AC coverage **AC-by-AC**, then approve the plan — before any code is written. |
| `implemented` | **implement-ticket** | Orchestrates: dispatches a **coder sub-agent per repo** (clean context, loads only `code-craft-brief.md` + that repo's change slice — code is written where craft is the loudest signal, never in the bloated main window) and a **fresh reviewer sub-agent** for the self-review; runs a build check + the repo's existing tests; validates every AC — then authors the **verification**. **Reuse-first (mandatory, recorded):** for every UI-behavior AC it first searches the **qa-automation** regression suite via `run-qa-scenario.sh --search` and sets a `qa_reuse` field — `@<Tag>` (run an existing scenario) or `none (searched "…")` (author a local spec) — the flow **consumes** qa-automation, never writes to it. Then classifies the rest **AUTO** (an end-to-end spec covering every AC + a negative case per filter/exclusion AC), **HUMAN-EVIDENCE** (one honest automation attempt, then a human-performed, screenshotted request — first-class evidence, never "blocked"), or **MANUAL** (a guide item for what truly can't be automated), and builds a **coverage matrix**. | `test-driven-development` (RED-GREEN-REFACTOR, **test-first**, inside the coder sub-agent) · `systematic-debugging` (build/test failures) · `verification-before-completion` (no "done" without evidence) | Auto-advances to the review push. |
| `implemented` (+`review_push`) | **push-ticket (review)** | Before touching git: dispatches a **fresh-context review** (independent sub-agents, no memory of writing the code) per repo, auto-fixes what it finds (bounded, 2 rounds), and only then branches, stages the changed files, commits, pushes, and **opens the Git host's diff URLs — no MR is created.** Review feedback loops as fix → amend → force-push → re-review (re-running the fresh review each time too). | `verification-before-completion` (a review push carries only built + tested code) · `systematic-debugging` (sync/rebase failures) · `requesting-code-review` (the fresh-context review's severity triage and concrete-fix rigor) | **Code review gate:** you review the real diffs on the Git host (plus any carried-forward minor notes from the fresh review); only your **"code reviewed"** continues to verification. |
| `implemented` (verified) | **verify-ticket** | Runs the AUTO specs against your running local stack **on the review-aligned final code** — including any `qa_reuse: @<Tag>` scenarios, executed against the local stack via `run-qa-scenario.sh` (reused qa-automation scenarios; bounces a UI AC back to implement-ticket if its `qa_reuse` field is missing) — exercises destructive cases under per-scenario approval, checks the coverage matrix, and emits the **evidence pack** (report + replayable traces + per-AC verdicts). A PASS only counts when reverting the change turns the spec **red** (a negative control). | `verification-before-completion` (the honesty principle behind the evidence engine) · `systematic-debugging` (spec failures) | **Evidence gate:** `/complete-ticket` shows the evidence pack + remaining manual items — you reply **"evidence reviewed and approved"**. |
| `shipped` | **push-ticket (handover)** | Confirms the evidence approval, re-checks the branches are current with their targets (rebase + retest + force-push if behind), then outputs + **opens the MR-creation URLs** and a paste-ready description. You create the MRs. | `verification-before-completion` (the handover lock) · `systematic-debugging` (rebase failures) | No MR handover and no "shipped" without "evidence reviewed and approved". |
| (after) | **improve-skills** | Reflects on the session and proposes improvements to the skills/scripts — and can open a gated MR to share them with the team. | `writing-skills` (governs every skill edit — an edit needs a failing baseline first) · `systematic-debugging` · `verification-before-completion` | "open MR" to share. |

### Spike lifecycle — Spike issue type

When `understand-ticket` sees the issue type is a Spike, the deliverable is a **researched proposal**,
not code or an MR:

| Phase reached | Skill | What it does | Delegates to (substrate) |
|---|---|---|---|
| `understood` | **understand-ticket** | Spike-aware: captures the **research question** from the description + parent epic (ACs not required). | Same as the implementation lifecycle. |
| `researched` | **spike-ticket** (Phase A) | Syncs repos, researches the codebase grounded in the epic, verifies each load-bearing fact against real code, and produces a structured proposal (goal · current state · recommended approach · proposed child tickets · coverage · open questions · risks · estimates). | `brainstorming` (research/design — minus its code-implementation tail; a spike ends at the proposal) · `systematic-debugging` · `verification-before-completion` (each fact bound to real code). |
| `published` | **spike-ticket** (Phase B) | Helps publish the proposal — as a tracker comment, a wiki page, and/or draft child tickets. Default is "you paste it"; auto-create via the tracker's MCP is opt-in, **per item** (every tracker write needs its own yes). | (publish handoff — keeps the per-item tracker-write safety contract). |
| (after) | **improve-skills** | Same reflection step. | `writing-skills` · `systematic-debugging` · `verification-before-completion`. |

---

### Engineering substrate (Superpowers)

The flow above is unchanged — same steps, same gates, same domain machinery. What changed underneath
is *where the generic engineering discipline lives*: each skill **delegates** it to a matching
[Superpowers](https://github.com/obra/superpowers) skill (the *substrate*) rather than re-deriving it
inline. The skill keeps the domain-specific layer (the plan schema, the AC-by-AC gate, the evidence
pack, the git/branch/MR procedure); the substrate supplies the underlying discipline. Each skill
records exactly what it leans on in its own **"## Required disciplines (Superpowers substrate)"** block.

| Step | Substrate skill(s) it delegates to | Domain layer it keeps |
|---|---|---|
| **understand-ticket** | `brainstorming`, `verification-before-completion`, `systematic-debugging`, `dispatching-parallel-agents` | Multi-source fetch, dependency rules, test-scope capture, the understanding gate. |
| **plan-ticket** | `writing-plans`, `brainstorming`, `verification-before-completion` | AC-by-AC gate, plan schema, the "is the change even needed?" trace. |
| **implement-ticket** | `test-driven-development` (**test-first**), `systematic-debugging`, `verification-before-completion` | Security-by-default, the AUTO/MANUAL + coverage-matrix authoring. |
| **verify-ticket** | `verification-before-completion`, `systematic-debugging` | Evidence pack/portal, negative control, destructive/DB-write approval. |
| **push-ticket (review · handover)** | `verification-before-completion`, `systematic-debugging`, `requesting-code-review` | The fresh-context pre-push review + auto-fix loop, the review-push/handover split, approval gate/lock, branch + MR plumbing. |
| **review · address-review** | `requesting-`/`receiving-code-review`, `verification-before-completion`, `systematic-debugging` | MR-vs-AC mapping, conventions checklist, additive/squash re-push. |
| **improve-skills** | `writing-skills`, `systematic-debugging`, `verification-before-completion` | Linkage/freshen checks, the share gate. |

Two principles travel with the substrate and are worth lifting on their own:

- **A green gate is necessary, not sufficient.** Before approving completed work, confirm the depth
  checks actually *ran* (produced output, not a ticked box) — and when a known-good reference exists,
  **diff the produced work against it.** A passing gate over an unexamined diff is process theatre.
- **Progressive disclosure.** Skills keep their bodies lean by pushing heavy reference material (long
  checklists, exact API params, error-vs-noise tables) into sibling docs read on demand — so the
  always-loaded prompt carries only its gates and control flow, never the lookup tables.

> **The git model is unchanged.** The flow stays **branch-per-repo + MR, with no git worktrees** —
> Superpowers' worktree and branch-finishing skills were deliberately **not** adopted. The delegation
> is about *engineering discipline*, not git topology.

---

## After you open the MR

Re-running `/complete-ticket` on a `shipped` ticket runs an **MR health check** instead of jumping
to `improve-skills`. It finds the MR(s) across all affected repos, reads conflict + unresolved-comment
state, and routes you — **conflicts always first**:

```mermaid
flowchart TD
    S(["re-run /complete-ticket on a shipped ticket"]) --> H{"MR health?"}
    H -->|conflicts| RC["/resolve-conflicts"]
    H -->|unresolved comments| AR["/address-review"]
    H -->|open · no feedback yet| W["offer /improve-skills while you wait"]
    H -->|all merged| D(["✅ done → /improve-skills"])

    classDef done fill:#d4edda,stroke:#28a745,color:#155724;
    class D done;
```

---

## How improvements travel (the loop)

Two steps bookend every ticket and keep the whole team's workflow improving:

- **Start (pull):** Step 0 of `/complete-ticket` and `/review` fast-forwards the shared clone
  if it's behind — one pull updates every workspace at once (the skills are linked in).
- **End (push):** `improve-skills` proposes skill/script edits and, on your explicit **"open MR"**,
  opens a gated MR to the shared repo. The flow's owner reviews every such MR — reconciling conflicting
  edits from different devs and holding back changes that would shift the flow drastically — and once
  merged, the next Step 0 pull distributes it to everyone.

---

## Standalone skills (run directly, outside the lifecycle)

| Skill | Usage | What it does | Delegates to (substrate) |
|---|---|---|---|
| **sync-repos** | `/sync-repos [api web …]` | Clones any missing repo, then syncs all to their default branch. Dirty changes are auto-stashed and restored. Reports a per-repo status table. | Light: `verification-before-completion` (never "all synced" without the script's own output) · `systematic-debugging`. |
| **start-stack** | `/start-stack [PROJ-123]` | The **stack bring-up layer** (script: `bring-up-local.sh`). Brings up the right topology for the change under test via **four scenarios** — `backend` (local API, UI → local API), `frontend` (UI only → deployed QA-comparison API), `view` (local view-service + host), `admin` (server-rendered host) — over **Docker _or_ local processes** (dev-server default), then reports readiness + local/QA-comparison URLs. Lifecycle controls: `--status` / `--restart <svc>` / `--doctor` / `--down [--clean]` / `--revert <id>` / `--guard`. An **idle watchdog auto-stops** services (default 60 min, `--ttl` to tune/disable), and local debug bypasses are **kept across tickets** (guarded so none rides into an MR). `verify-ticket` invokes it before running specs. | `systematic-debugging` (root-cause a service that won't come up) · `verification-before-completion` (no "ready" without a green probe). |
| **new-branch** | `/new-branch …` | Creates the feature/bugfix branch across the affected repos, following the naming convention. | Light: `verification-before-completion` (report "branched" only from the script's own output). |
| **review** | `/review <MR URL \| PROJ-123>` | Reviews MR(s) against the ticket's ACs: AC-coverage table, findings by severity, team-conventions checklist; writes a review entry to the ticket JSON. | `requesting-code-review` (review rigor) · `receiving-code-review` (reconcile prior reviewers) · `verification-before-completion` (every "covered"/"approve" backed by the diff hunk). |
| **address-review** | `/address-review PROJ-123` | Reads MR review threads, implements the required changes, verifies the build, then commits per your chosen strategy — an **additive second commit** (plain push) or a **squash into the original commit** (force-push with lease). Gated three times: before touching code, before committing, and before the push. | `receiving-code-review` (challenge feedback, don't blindly comply) · `systematic-debugging` · `verification-before-completion`. |
| **resolve-conflicts** | `/resolve-conflicts PROJ-123` | Rebases an MR branch onto its fresh target and works through the conflicts. | `systematic-debugging` (root-cause the conflict) · `verification-before-completion` (no markers / dropped lines; push actually landed). |
| **prepare-mr** | `/prepare-mr …` | Runs the MR format/convention checks before pushing. | Light: `verification-before-completion` (call a check PASS only on the script's own PASS lines). |
| **spike-ticket** | `/spike-ticket PROJ-123` | The two-phase spike research → publish flow (above). | `brainstorming` · `systematic-debugging` · `verification-before-completion`. |
| **improve-skills** | `/improve-skills` | Reflects on the session, improves the skills/scripts, and can open a gated MR to share them. | `writing-skills` (governs every skill edit) · `systematic-debugging` · `verification-before-completion`. |

---

## Ticket state & the context journal

This pair of files is what makes the flow **resumable** — pick a ticket back up days later, or after
a context reset, exactly where you left off. Both live under `$WORKSPACE_ROOT/.claude/tickets/` and are
**per-developer runtime state**: git-ignored, never part of the shared repo.

### `<ticket>.json` — the structured state machine

The source of truth for *where the ticket is and what was decided*. Each skill reads it at its start
and writes it at its end, advancing the `phase`:

```mermaid
stateDiagram-v2
    direction LR
    [*] --> understood : understand-ticket
    understood --> planned : plan-ticket
    planned --> implemented : implement-ticket
    implemented --> implemented : verify-ticket (evidence)
    implemented --> shipped : push-ticket (evidence approved)
    shipped --> [*] : improve-skills
    understood --> researched : spike · research
    researched --> published : spike · publish
    published --> [*] : improve-skills
```

A trimmed shape (the real file also carries `acs`, `epic`, `dependencies`, `labels`, …):

```jsonc
{
  "ticket": "PROJ-123",
  "phase": "planned",              // drives /complete-ticket routing
  "issuetype": "Story", "is_spike": false,
  "plan": {                        // the approved contract
    "branch": "feature/PROJ-123_Verb_Title",
    "repos": ["api", "web"],
    "changes": [
      { "repo": "api", "file": "src/…/Handler", "reason": "…", "acs": [1, 2] }
    ],
    "ac_coverage": { "AC 1 full text": ["api/src/…/Handler"] }   // every AC → the files that cover it
  },
  "reviews": [ { "mr_url": "…", "verdict": "needs_work", "open_comments": 3 } ],
  "flow": null                     // non-null = a skill was mid-step (the resume anchor)
}
```

- **`phase`** lets `/complete-ticket` resume routing at any time — even on a different day.
- **`plan`** is the approved file-by-file contract plus an **AC → files** coverage map, so nothing slips.
- **`reviews`** accumulates each `/review` / `/address-review`, so resolved findings aren't re-raised.

### `<ticket>.journal.md` — the *why* the JSON can't hold

The JSON holds *state*; the journal holds *reasoning*. It's a dense, append-only log written **as
things happen** via `append-journal.sh`, one line per entry — `- [timestamp] TYPE: text`:

```text
- [2026-05-29T14:02Z] DECISION: Persist the new record via the existing OrderRepository — precedent confirmed in InvoiceRepository.
- [2026-05-29T14:18Z] DEADEND:  Added a navigation property on Order → ORM cyclic-ref on save. Reverted; use an explicit join instead.
- [2026-05-29T14:31Z] QUESTION: Which transaction scope does the finally-block persist run in?
- [2026-05-29T15:05Z] RESOLVED: Reuse the outer unit-of-work (per the product owner).
```

| Type | Captures |
|---|---|
| `DECISION` | a choice **and its why** |
| `DEADEND` | an approach that failed **+ the cause** — so it's never retried |
| `QUESTION` → `RESOLVED` | an open question, then its answer |
| `NOTE` | a constraint mentioned in passing |

A short ticket may produce **zero** entries — that's correct, not a miss.

### Why it's powerful: surviving `/compact`

Long tickets outlast the context window. When `/compact` fires (often mid-step) everything in the
model's head is summarized away — but both files are **already on disk**, so the next turn rebuilds
from them:

```mermaid
flowchart LR
    A["/compact fires mid-ticket"] --> B[context summarized away]
    B --> C["skill Step 0 re-reads<br/>.json + .journal.md"]
    C --> D["resume at flow.step<br/>honor DEADENDs · surface QUESTIONs"]

    classDef hot fill:#e7e0ff,stroke:#8A2BE2,color:#3b0a6b;
    class C,D hot;
```

The result: the workflow **never re-derives a decision, never retries a dead-end, and never drops an
open question** — however long the ticket runs, however many times context resets. That's what turns
`/complete-ticket` into a durable, resumable state machine instead of a one-shot prompt.

---

## Helper scripts

The skills shell out to these rather than embedding long command sequences:

| Script | Used by | Purpose |
|---|---|---|
| `sync-repos.sh` | sync-repos | Clone-if-missing, then sync each repo to its default branch; auto-stash/restore; emit a pipe-delimited status. |
| `bring-up-local.sh` | start-stack | The local-stack engine (4 scenarios, `--restart`/`--down`/`--guard`/`--doctor`, idle watchdog). |
| `run-qa-scenario.sh` | implement-ticket, verify-ticket | Provision + run a reused **qa-automation** scenario against the local stack (the reuse-first executor; consume-only). |
| `update-standards.sh` | complete-ticket, review | At ticket start, fetch the shared clone and fast-forward if behind — distributes skill/script updates to every workspace. |
| `create-branch.sh` | new-branch | Create the feature/bugfix branch across repos. |
| `detect-wip.sh` | complete-ticket, understand-ticket, resolve-conflicts, address-review | Detect in-progress branches when state is missing. |
| `prepare-mr.sh` | push-ticket, prepare-mr, address-review | Run MR format/convention checks. |
| `push-branch.sh` | push-ticket | Push the branch to origin. |
| `rebase-branch.sh` | resolve-conflicts | Rebase a branch onto its fresh target. |
| `append-journal.sh` | all lifecycle skills | Append a line to `<ticket>.journal.md`. |
| `save-state.sh` | all lifecycle skills | Persist `<ticket>.json` (validated, atomic, no approval prompt). |
| `save-test-guide.sh` | implement-ticket | Persist the manual guide for scenarios that can't be automated. |
| `ensure-superpowers.sh` | setup | Make the Superpowers substrate plugin present on the machine (user scope, idempotent). |
| `ensure-e2e.sh` | implement-ticket, verify-ticket | Provision the e2e verification harness into the workspace on first use. |
| `lib-protected.sh` | scripts | Shared guard helpers (protected-branch / safety checks). |
| `title-hook.mjs` | (hook — wired by `settings.template.json`, not invoked by skills) | Keeps the conversation title synced to the active ticket by reading the state file on session start and after tool use. |
| `detect-increment.mjs` | complete-ticket | The mechanical increment detector Step 0 routes on — one deterministic verdict line from state + fresh tracker JSON (+ optional MR notes). |

---

## Gates & safety (consistent across the flow)

The workflow gates at **every step**, not just at plan and push. In short: nothing is saved until you
confirm the understanding, no code until you approve the plan, nothing verified until you've code-reviewed
the pushed diffs and said *"code reviewed"*, and no MR handover until you review the evidence and say
*"evidence reviewed and approved"* — and it never creates the MR or writes to the tracker for you. There
are two kinds: **mandatory** gates fire on every happy-path run; **conditional** gates fire only when a
specific situation arises. One sanctioned variation: the opt-in **fast pass** (assessed and offered per
ticket, accepted by you, never automatic — see complete-ticket's `fast-pass.md`) merges the code-review
and evidence gates into a single combined stop; every other gate below still fires.

> **What's guaranteed vs. best-effort — read this before trusting any single layer.** The
> enforcement layers are deliberately unequal. The **semantic gates** are guarantees: the push gate
> reads the ticket's state file and verifies recorded facts (implementation complete, review/evidence
> approval), and any failed lookup fails **closed** — it prompts, never passes. The **lexical
> denylist** (dangerous-command detection by inspecting the command string) is best-effort *by
> construction*: string inspection is defeatable through indirection — `eval`, encoded payloads,
> nested shells (`bash -c "…"`) — a ceiling the hook names in its own comments. Read the denylist as
> a seatbelt, not a guarantee. And the hook is a single control plane: if it fails to run, only your
> `settings.json` rules stand. Two mitigations ship in the template: the irreversible boundary
> (`git push`, `push-branch.sh`) sits on the settings **ask** list too (a live hook's gate-approved
> `allow` still bypasses the prompt; a dead hook means you get asked instead of silently allowed),
> and a **session-start selftest** (`lifecycle-autoapprove.mjs --selftest`) makes a dead or mis-wired
> hook announce itself instead of degrading silently.

### Mandatory gates (fire on every run)

| Gate | Where | Rule |
|---|---|---|
| **Understand** | understand-ticket | Understanding is not saved to disk until you confirm it ("yes" / "looks good" / "correct"). A question or a correction does **not** count as confirmation. |
| **Step routing** | complete-ticket | `understood → plan → implement → review push` and `code-reviewed → verify` auto-advance (each previous gate already authorized continuing). The orchestrator adds three explicit stops of its own: the **code review** gate (your review of the pushed diffs; "code reviewed"), the **evidence** gate (the evidence pack + remaining manual items; "evidence reviewed and approved"), and the yes/no offer before the terminal `improve-skills`. |
| **Plan** | plan-ticket | No code is written until you approve the plan — an **AC-by-AC coverage sign-off**, not a blanket "ok". Any `[partial]`/`[not covered]` AC blocks approval until it's covered or explicitly accepted as out of scope. |
| **Fresh-context review** | push-ticket (review) | Before ANY push or browser-open: an independent agent per repo (no memory of writing the code) reviews the diff; blockers/should-fix findings are auto-fixed and re-checked (bounded, 2 rounds) before the branch/commit/push ever runs. The diff you see on the Git host has already passed this — your review time is never spent on something about to be found wrong. |
| **Code review** | push-ticket (review) → complete-ticket | The review push carries only built + tested + self-reviewed **and fresh-reviewed** code, opens the diff URLs on the Git host, and creates **no MR**. Verification does not run until you reply "code reviewed"; requested changes loop as fix → amend → force-push → re-review (fresh review re-runs too). |
| **Verify & evidence** | verify-ticket → complete-ticket → push-ticket (handover) | `verify-ticket` runs the specs on the review-aligned final code and emits the evidence pack; no MR handover and no "shipped" until you reply "evidence reviewed and approved" at the evidence gate. Destructive specs need **per-scenario approval** before they run; the handover re-gates if no approval is recorded. Any post-approval fix voids the code-review approval **and** the evidence — delta re-review + re-verify. These locks hold even on a resume after `/compact`. |
| **Green gates ≠ done** | complete-ticket | Passing checks don't authorize approval on their own: the review gate confirms the depth checks actually *ran*, and — when a known-good reference exists — **A/B's the produced code against it**. A passing gate over an unexamined diff is process theatre. |
| **MR creation** | push-ticket (handover) | The skill outputs + opens the MR-creation URLs — **you** create the MRs. It never calls the Git host's create-MR API. |
| **Proposal** (spike) | spike-ticket A | The researched proposal is not saved until you approve it. |
| **Tracker writes** (spike) | spike-ticket B | Publishing needs a separate yes **per item**; a generic "go ahead" approves only the item currently shown. Default is "you paste it". |
| **Share skills** | improve-skills | Local skill/script edits are applied for you, but an MR to the shared repo opens only on an explicit "open MR". |
| **Address review** | address-review | Gated **three times**: before touching code ("go ahead" + commit strategy: additive or squash), before committing, and before the push ("push" — plain push for additive, force-push for squash). |
| **Resolve conflicts** | resolve-conflicts | The force-push is gated on an explicit "push"; force-push is always `--force-with-lease`. |
| **Submodules** | all git skills | Submodule pointers are never auto-staged. |

### Conditional gates (fire when the situation arises)

| Gate | Where | Fires when |
|---|---|---|
| **Existing state / WIP** | understand-ticket | Re-running on an already-started ticket, or detached WIP is detected — asks before overwriting or resuming. |
| **Corrupt state file** | complete-ticket | `<ticket>.json` exists but fails to parse (an interrupted write) — never treated as "no ticket found"; stops and asks whether a branch/MR already exists before doing anything. |
| **Unrecognized phase** | complete-ticket | `phase` doesn't match any known step (typo, hand-edited, a future value) — stops and asks what state the ticket is actually in, rather than guessing. |
| **Missing ticket state** | start-stack | A `<ticket>` was given but its state file doesn't exist or has no `plan.repos` yet — stops and asks instead of silently falling back to ad-hoc bring-up. |
| **Blocker** | understand-ticket | A dependency is not Done/Closed — hard stop until you decide. |
| **Clarity** | understand-ticket | The ticket has 🔴 blockers or 🟡 assumptions — questions asked and answered before the understanding is saved. |
| **Sync failure** | plan-ticket, spike-ticket | A planned repo fails to sync — asks whether to continue without it. |
| **Auth unclear** | plan-ticket, implement-ticket | No authorization approach is recorded — asks before proceeding. |
| **Reference divergence** | plan-ticket | A regression fix would diverge from the known-good reference behaviour — confirms first. |
| **Out-of-scope change** | implement-ticket | A change outside the approved plan is needed — stops and tells you before doing it. |
| **Self-review (MEDIUM)** | implement-ticket, address-review | MEDIUM findings need your call (HIGH are auto-fixed, LOW are listed only). |
| **Unexpected / WIP files** | push-ticket | Working-tree files not in the plan, or WIP commits to squash — confirms each before staging. |
| **Branch verb** | push-ticket | The branch verb is not in the approved list — stops to confirm a corrected name. |
| **Sync conflict** | sync-repos | A stash restore conflicts — asks keep-conflicts vs. discard, per repo. |
| **Dropped commit** | resolve-conflicts | A rebase silently dropped a commit — requires you to confirm each drop was intentional. |
| **Baseline unavailable** | resolve-conflicts | The pre-rebase commit-count baseline can't be established (needed to detect a dropped commit) — stops and asks rather than substituting an arbitrary window. |
| **Semantic conflict** | resolve-conflicts | A conflict can't be safely auto-resolved — escalates with both sides shown. |
