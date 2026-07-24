---
description: Steps 3.2 + 4 of the lifecycle, two modes — `review` runs a fresh-context adversarial review and auto-fixes what it finds BEFORE pushing, then pushes branches and opens the Git host's diff URLs for the user's code review (BEFORE verification; no MR); `handover` (after "evidence reviewed and approved") re-checks branch currency and opens the MR-creation URLs. Usage: /push-ticket PROJ-XXX [review|handover]
arguments:
  - name: ticket
    description: Tracker ticket ID (e.g. PROJ-123) or full tracker URL
    required: true
  - name: mode
    description: review (default when evidence approval is not recorded) or handover
    required: false
allowed-tools:
  - Bash
  - Read
  - Write
  - Glob
  - Grep
  - Agent
  - Skill
  - mcp__git_host__search
  - mcp__git_host__get_merge_request
---

> **$WORKSPACE_ROOT** = parent of `.claude/` = current workspace root (e.g. `C:/source/ws1`, `C:/source/ws2`). All paths below resolve from this root.

Steps 3.2 (review push) and 4 (MR handover) of the ticket lifecycle.

Extract the ticket ID from `$ticket` (strip URL if needed).

**Mode** (second argument; standalone runs infer it): `implementation.test_approved == true` →
`handover`, otherwise `review`.
- **review** — branch, commit, push, and **open the Git host's compare/diff URLs** so the user code-reviews
  on the real diff **before** verification runs (review churn is cheap here; it never invalidates
  evidence). No MR is created, nothing is called shipped.
- **handover** — after complete-ticket's evidence gate: confirm the approval, re-check branch currency
  (amends/rebases force-push), then output + **open the MR-creation URLs** and mark shipped.

State file: `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`

> **Persist this file via the helper — never the Write/Edit tool.** Write the full JSON to a temp
> non-dot path (`$WORKSPACE_ROOT/<ticket>.state.json`, Write tool), then run the plain command
> `bash "$WORKSPACE_ROOT/.claude/scripts/save-state.sh" <ticket> "$WORKSPACE_ROOT/<ticket>.state.json"` —
> it validates, stamps `saved_at`, writes atomically, deletes the temp, and is auto-approved.
> No heredocs / `<` redirects / `&&` chains, and never Write/Edit `.claude/tickets/*.json`
> directly — both re-introduce the approval prompt (full rationale: complete-ticket conventions).

## Required disciplines (Superpowers substrate)

This skill is the **domain** layer for verifying, branching, committing, pushing, and handing
over MR links. The generic engineering discipline is delegated to Superpowers skills — do not
re-derive it here. Load and follow each at the point marked below:

- **REQUIRED: superpowers:verification-before-completion** — evidence before *any* "done / passing /
  pushed / shipped" claim. This is the discipline behind the **verification approval gate** (Step 2)
  and behind every build/push success claim (the failure re-build in Step 2, the current-with-target
  gate and push in Step 4, the verify-only path in Step 3). The gate/lock **wording below is
  load-bearing and stays verbatim** — this delegation does not soften it; it names the discipline the
  gate enforces.
- **REQUIRED: superpowers:systematic-debugging** — root cause before *any* fix, whenever a build, a
  sync (stash-pop conflict), a rebase, or a push fails (Steps 2–4). Read the complete error output
  first; an environmental failure (dirty tree, stale base, behind target) needs the precondition
  fixed, not a blind retry.
- **REQUIRED: superpowers:requesting-code-review** — the generic rigor of a review: severity triage,
  a concrete fix per finding, and nothing waved through as "too simple to flag." This is the
  discipline behind Step 3a's fresh-context pre-push review (the generic lenses, the pipeline-mirror
  dispatch, and the comment-hygiene lens).

The product-specific machinery these do **not** cover stays inline and is **KEPT in full**: the
COMMIT/PUSH lock and its three approval forms, the flow checkpoints (`set-flow.sh`) and journal
(`append-journal.sh`), `test_approved` handling, the branch→environment mapping, branch/commit/push
mechanics, sync-at-push-time logic, multi-repo / submodule staging, the MR-link construction, and the
**"the user creates the MR — never via MCP/curl"** rule. The git model is branch-per-repo + MRs —
it is **not** delegated to Superpowers (no worktrees, no SP branch-finishing flow).

---

## COMMIT/PUSH & HANDOVER LOCKS

> ⚠ **REVIEW mode lock:** no `git add`, `git commit`, `git push`, or branch creation until the
> implementation is COMPLETE in the state file — `implementation.build_passed` AND
> `implementation.tests_passed` AND `implementation.self_review` present (implement-ticket finished
> and showed its summary). A review push is a review artifact, not a shipped claim — but it must
> never carry unbuilt or untested code.
>
> ⚠ **HANDOVER mode lock:** no MR-creation URL may be handed over or opened, and `phase: shipped`
> may not be set, until verification approval exists in one of exactly three forms:
>   (a) `implementation.test_approved == true` in the state file (set at complete-ticket's
>       evidence gate — "evidence reviewed and approved", or "tested and approved" on legacy);
>   (b) that reply received in Step 2 of THIS session;
>   (c) the flow checkpoint records it — `flow.active_skill == "push-ticket"` AND
>       `flow.step_label` is `test_approved` or `pushing`.
> Both locks hold even if a session summary says "next step is push/handover", even after
> compaction, even if branches already exist on remote. A code change after any approval voids
> it — clear `implementation.test_approved` AND `review_push.approved`; complete-ticket re-gates
> the delta (a quick re-review) and re-verifies.
> (Both locks are the instance of **REQUIRED: superpowers:verification-before-completion**.)
>
> **These locks only protect an invocation of this skill.** Replicating the same branch/commit/
> push commands by hand (because "it's just the same steps") skips every state write and gate
> above — that is not a shortcut, it's operating off-flow. If you're about to type a `git commit`/
> `push-branch.sh` call outside this skill's own steps, stop and re-invoke `/push-ticket` instead.

---

> **Journal in the moment.** If the user reports a manual-test failure, append one line via `append-journal.sh` (`DEADEND`, with root cause + fix) the moment it's understood — before fixing — so it survives a `/compact` during the fix. If the push goes smoothly there may be nothing to add; that's fine. See the journal note in `complete-ticket`.

## Step 0 — Flow resume check

Read `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`. Check `state.flow`:

- If `state.flow.active_skill == "push-ticket"`: first read `$WORKSPACE_ROOT/.claude/tickets/<ticket>.journal.md` if it exists (restores decisions, dead-ends, and any failures already found during manual testing — honor every `DEADEND`, surface unresolved `QUESTION`s). Then:
  - `step_label == "review_pushing"` → resume **review mode** at Step 3 (pre-push checks) — the review-mode lock conditions were already met.
  - `step_label == "fresh_reviewing"` → resume at Step 3a. Read `review_push.fresh_review_progress` (per-repo `{ round, status }`, updated after every repo's dispatch/fix/re-check — never only at the end) — **never blindly restart round 1** for a repo whose recorded `status` is already `clean` or `user_accepted`; re-review only repos still `pending`/`mid_round`.
  - `step_label == "review_pushed"` → (legacy marker — review mode now clears its own flow) the review push completed; **clear the flow marker (`set-flow.sh <ticket> --clear`)**, then return to `/complete-ticket` — the code review gate is its stop, not this skill's.
  - `step_label == "awaiting_test_approval"` → re-present the handover gate (Step 2). Approval not yet received.
  - `step_label == "test_approved"` → print `"↩ Approval already recorded. Resuming handover checks."` and jump to Step 3 (handover mode). **Do not re-present the gate.**
  - `step_label == "pushing"` → print `"↩ Resuming from Step 4."` and jump to Step 4 (in the recorded mode).
- If `state.flow.active_skill` is set to a **different** skill: stop — `"⚠ <ticket> shows <other-skill> was mid-execution (step: <step_label>). Run /<other-skill> <ticket> to complete it first."`
- If `state.flow` is absent or null: continue to Step 1.

---

## Step 1 — Load state

Read `$WORKSPACE_ROOT/.claude/tickets/<ticket>.json`.

If file does not exist → **do not strand the push** (observed failure: a QA-bounce fix with no state was hand-rolled with the raw scripts, silently skipping the fresh-context review — the below-bar diff reached the human reviewer). Say: _"No state found for <ticket> — this looks like off-cycle work (QA bounce / hotfix). Route it through /complete-ticket so it gets a clean lifecycle entry (with no state it starts from understand-ticket; found WIP is context for that run, not a re-route)."_ **If the user insists on pushing now anyway: the Step 3a fresh-context review is NON-NEGOTIABLE — run it standalone on the working-tree diff (per repo, same verdict rules), auto-fix blockers, and only then branch/commit/push.** No push path — on-flow, off-flow, or hand-rolled — ever skips the fresh review.

If `phase` is not `implemented` → stop: _"State is '<phase>' — expected 'implemented'. Run /implement-ticket <ticket> first."_

Load into context: `plan.branch`, `plan.branches` (per-repo override map, optional), `plan.commit`, `plan.repos`, `plan.mr_labels`, `implementation.files_changed`, `implementation.ac_validation`, `implementation.self_review`, `implementation.test_guide`, `implementation.test_approved`, `labels`.

**Branch resolution:** for each repo in `plan.repos`, use `plan.branches[repo]` if present, otherwise fall back to `plan.branch`.

**Branch verb check:** extract the verb segment from `plan.branch` (e.g. `feature/PROJ-123_Add_Title` → `Add`). Confirm it is one of: `Implement|Add|Update|Refactor|Remove|Migrate|Enable|Disable|Expose|Extract|Rename|Move|Replace` (feature) or `Fix` (bugfix). (Code-enforced by `FEATURE_VERBS` in `prepare-mr.sh` — the single authority; this and the other restated copies are self-correcting on drift, since a stale copy is caught and rejected by `prepare-mr.sh`'s own `CHECK|FAIL` at push time, not silently allowed through.)

If the verb is NOT in the list → **stop immediately** before Step 2:
_"⚠ `plan.branch` uses an unapproved verb: '<verb>'. Suggest: `feature/PROJ-XXX_<ApprovedVerb>_Title`. Please confirm the corrected branch name and I will update the state file before continuing."_

Wait for user confirmation, update `plan.branch` and `plan.commit` in the state file, then proceed to Step 2.

Also load `review_push` (if present): the review-push record — `{ branches: { <repo>: { branch, commit, target, compare_url } }, approved: bool, fresh_review: { rounds_run, blockers_found, blockers_fixed, notes_carried }, fresh_review_notes: [{ repo, finding }], fresh_review_progress: { <repo>: { round, status: "pending"|"mid_round"|"clean"|"user_accepted" } } }`. The `fresh_review*` fields are written fresh by Step 3a on every review-mode run (never accumulated across pushes) — a resume or re-push always recomputes them against the current diff, never trusts a stale prior result. `fresh_review_progress` is the ONE field updated incrementally, per repo, DURING the step (not just at the end) — it's what Step 0's resume check reads.

> **Exception — UI submodule repos.** UI / shared-library submodules use the `PROJ-XXX-short-description` convention (no `feature/`/`bugfix/` prefix, no verb). **Skip this verb check** for those repos — see [`submodule-and-shared-repos.md`](submodule-and-shared-repos.md).

---

## Step 2 — Mode gate

### Review mode

Confirm the implementation is complete in the state: `implementation.build_passed` AND
`implementation.tests_passed` AND `implementation.self_review` present. Missing → stop:
_"Implementation isn't complete — run /implement-ticket <ticket> first."_ Nothing else gates a review
push (that's the point — the user reviews the code BEFORE the expensive verification). Run
`bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> push-ticket 3 review_pushing` and go to Step 3,
then Step 3a (fresh-context review) before Step 4 ever pushes or opens a browser URL.

### Handover mode

**Approval already recorded?** If `implementation.test_approved == true` (set at complete-ticket's
evidence gate), print `"✓ Evidence approved — proceeding to handover checks."`, run
`bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> push-ticket 3 test_approved`, and jump to
Step 3. (If the user mentions anything changed since approval, void it — clear the flag — and gate
below instead.)

Otherwise — **🛑 GATE, FULL STOP (safety net for direct `/push-ticket <ticket> handover` runs).** Flow
checkpoint first: `set-flow.sh <ticket> push-ticket 2 awaiting_test_approval`. Then:
- **(a) AUTO specs exist but no `verification` block** → verification hasn't run; route to
  **`/verify-ticket <ticket>`** first, then the evidence gets reviewed and approved via complete-ticket's
  evidence gate. Present the MANUAL scenarios (`test_guide.scenarios`, `mode == MANUAL`) so they're not missed.
- **(b) Legacy ticket (no specs, no `verification`)** → present the persisted
  `.claude/tickets/<ticket>.test-guide.md` in full and gate on **"tested and approved"**. No guide file
  either → author one now per implement-ticket's [manual-guide-levels.md](../implement-ticket/manual-guide-levels.md) rules (persist via
  `save-test-guide.sh`), note the implementation context is gone (weaker guide), and present it. The flow
  stays `push-ticket 2 awaiting_test_approval` throughout.

**Only "evidence reviewed and approved" / "tested and approved" (or clear equivalent) proceeds.** On
approval: `set-flow.sh <ticket> push-ticket 3 test_approved`, then Step 3.

**On a reported failure** (root-cause first — **REQUIRED: superpowers:systematic-debugging**): journal it
(`append-journal.sh <ticket> DEADEND "Manual test failed: <seen>. Root cause: <cause>. Fix: <change>"`),
fix, re-run the build check and affected tests, update `implementation.ac_validation`, clear
`implementation.test_approved` and `review_push.approved` (a fix voids both), update the persisted guide
if expected results changed — then back through the code-review delta + re-verify before re-gating here.

---

## Step 3 — Pre-push checks

**Handover mode with a `review_push` record:** the branches were already created, committed, and pushed
by the review push — skip this step's sync/branch work entirely and go straight to Step 4's
current-with-target gate (3b) + MR links. Only a handover with **no** review push (legacy direct run)
executes this step in full.

**Repo-set reconciliation (run FIRST — the push set comes from what was actually touched, not from trust in the plan):**

Derive the touched-repo set from `implementation.files_changed` (first path segment of each file; map UI SPA/submodule paths to their real repos per the submodule block below). Compare it with `plan.repos`:
- A repo in `files_changed` but **NOT** in `plan.repos` → 🛑 stop: _"⚠ Implementation touched repos outside the plan: <list>. These were never gated at the plan step. Reply 'include' to add them to the push set (I'll update `plan.repos` in the state file), or run /plan-ticket <ticket> to re-gate the expanded scope."_ On 'include', update `plan.repos` (and `plan.branches` if per-repo names are needed) via the state helper before continuing. Without this check, an unplanned repo silently misses the branch, commit, push, and MR — the work stays stranded on the working tree.
- A repo in `plan.repos` with **no** entry in `files_changed` → warn (planned but untouched) and ask whether to drop it from the push set.

**All later steps — sync, branch, commit, push, MR — use the reconciled set wherever they say `plan.repos`.**

Then run these checks for each repo in the reconciled set:

**Submodule & shared repos.** If the reconciled set includes any UI SPA / nested submodule
(`repo-ui`, `repo-ui-app`, `ui-core`, `common-ui`) or a consumer's shared submodule (`api/shared`, …),
read **[submodule-and-shared-repos.md](submodule-and-shared-repos.md)** — it holds the per-repo bases,
the `PROJ-XXX-short-description` branch-naming exception (Step 1 verb check skipped), the producer→consumer
ordering, the "freshen via `create-branch.sh --from <base>` not `sync-repos.sh`" rule, the shared-first
ordering, and the **never stage the shared submodule pointer** rule. Apply it before the base-freshness check below.

**Base branch freshness check:**

If `plan.mr_target_branch` is set (stacked MR — this ticket's MR targets another feature branch, not the integration branch):
```bash
# Do NOT run sync-repos — it syncs to the integration branch and would put you on the wrong branch.
# Instead, ensure the target branch itself is up to date:
git -C "$WORKSPACE_ROOT/<repo>" fetch origin -q
git -C "$WORKSPACE_ROOT/<repo>" checkout <plan.mr_target_branch>
git -C "$WORKSPACE_ROOT/<repo>" pull
```
If checkout or pull fails, stop and report — the target branch must exist and be current before branching from it.

If `plan.mr_target_branch` is NOT set (normal MR targeting the integration branch):
```bash
bash "$WORKSPACE_ROOT/.claude/scripts/sync-repos.sh" --repos "<plan.repos space-separated>"
```
This pulls the latest base for each affected repo (stash/restore handled automatically). If any repo fails to sync, stop and report before branching — branching from a stale base will create MR conflicts. On a `CONFLICT|` result (stash pop conflicted), root-cause it before acting (**REQUIRED: superpowers:systematic-debugging** — read the conflict, don't blindly resolve), then follow sync-repos' conflict handling — including **proving the stash is redundant (`git stash show -p` vs the working tree + passing build/tests) before any `git stash drop`** (the evidence rule, **REQUIRED: superpowers:verification-before-completion**), stated in the same message as the drop.

**Scoped on purpose — do NOT full-sync here.** The "sync ALL repos" rule belongs to plan-ticket (exploration is cross-repo); at push time implementation is finished and only the repos receiving MRs need a fresh base. Always pass `--repos` exactly as shown — a bare `sync-repos.sh` here wastes minutes and churns repos this ticket never touches.

If the branch **already exists on remote with this ticket's commits AND open MRs already exist** (e.g. the user pushed and opened the MRs manually before this step), do **not** re-create anything — switch to **verify-only**: confirm the committed file set matches `implementation.files_changed`, the commit message matches `plan.commit`, and each MR is mergeable with no conflicts (one `search`/`get_merge_request` call to the Git host's MCP). If all check out, skip Steps 3–4's branch/commit/push entirely and go to Step 6 (mark shipped), recording the MR URLs in the state. If the committed set diverges from the plan (wrong files, `.md`/shared pointer staged, extra noise), surface the difference and stop.

If you are pushing a branch that **already exists** (e.g. the MR is open and the branch is behind target), do not sync — instead, stop and tell the user: _"Your branch is behind origin. Run `/resolve-conflicts <ticket>` to rebase before pushing."_

**Unexpected changes check:**
```bash
git -C "$WORKSPACE_ROOT/<repo>" status --short
```
Compare the working tree against `implementation.files_changed` from the state file.
- Files in `files_changed` but not in working tree changes → warn: "Expected changes to <file> but found none."
- Files in working tree changes but NOT in `files_changed` → surface them: "Found unexpected changes in <file> — should this be staged?"
  Wait for user to confirm yes/no for each unexpected file before staging.

  **Common noise files that are almost always excluded** (group them and offer "exclude all" rather than asking one-by-one): local run/launch configs, environment/app settings files, lock files (e.g. `package-lock.json`), local certs. Only ask individually for real source files (your code, markup, or SQL) not in the plan.

**DB script check** (database repo only):
For each DB script file in `implementation.files_changed`, open it with the **Read tool** and confirm it has real content — not an empty file or a leftover stub.
If empty or missing → stop: _"⚠ DB script <file> has no content. Write the script before pushing."_
Do not proceed until the DB script has content.

---

## Step 3a — Fresh-context pre-push review (REVIEW mode only)

> **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> push-ticket 3 fresh_reviewing`

**Why this exists, and why it runs HERE, before ANY push or browser open:** the human's code review
must not be the FIRST independent look at the code. `implement-ticket`'s self-review is the same
session that wrote it, so it reliably misses what it just wrote (the same reason `verify-ticket` runs
fresh). Run this, fix what it finds, and only THEN push and open the URLs — never the reverse.
**Handover** mode skips it: the human already code-reviewed, so re-running here would just re-litigate
an approved diff.

**Skip entirely if the reconciled push set has no AUTO-reviewable code change** (e.g. a pure
`database/` DML-only ticket) — note why, skip to Step 4.

**Before dispatching anything**, initialize `review_push.fresh_review_progress[<repo>] = { round: 1,
status: "pending" }` for every repo (state helper) — without it written incrementally, a compaction
mid-step leaves the Step 0 resume check nothing real to read.

For each repo in the reconciled set, dispatch one fresh `Agent` (general-purpose, genuinely no shared
context with this session — it must not know or infer that it wrote this code). Give each agent:
- The ticket's ACs relevant to that repo (from state) and that repo's slice of `plan.ac_coverage`.
- That repo's approved `plan.changes` (what was supposed to change, and why).
- **The repo's own review pipeline — mirror the HARNESS when present, never just its rules.** If
  a CI-hosted review pipeline directory exists for the repo (e.g. `<repo>/.gitlab/claude-review/` or
  your Git host's equivalent), do NOT fold its prompts into this generic pass (observed in practice:
  the merged pass was bounced at the review gate; the faithful mirror was the accepted evidence).
  Read its runner script live to see how the real job runs, then reproduce it: **one ISOLATED
  sub-agent per agent prompt file** (glob the prompts directory — never hardcode which exist), each
  given the same inputs the runner template substitutes (the diff, any known-false-positives doc, the
  repo CLAUDE.md when the template includes it, the ticket's tracker context) and the same tool
  grants; when the agents return findings > 0, run the pipeline's confidence-scorer prompt over them
  at the pipeline's own threshold before treating them as real. A literal run of the CI runner script
  cannot run pre-MR (it needs CI MR variables and posts MR comments) — the mirror reproduces its
  VERDICTS, not its plumbing. This runs IN ADDITION to the generic lenses above (ACs/plan/blast-radius/
  comment-hygiene), and it is the only review the **stacked** shared-submodule MR gets, since its
  pipeline job doesn't fire on a feature-branch target. Record
  `review_push.fresh_review.pipeline_parity = { repo, method, findings, scorer }` alongside
  `agents_applied` so a skip is visible, never silent. Fix 🔴/🟡 and re-run until the mirror (and
  thus the pipeline) has nothing to say. Repos with no review-pipeline dir: generic lenses only
  (`agents_applied: "standard-lenses"`).
- **Comment-hygiene lens (every repo, prompts or not).** The repo prompts govern conventions/bugs, not
  comment CONTENT — so flag here any comment carrying a ticket id, another ticket's scope/future
  rationale ("owned by another story", "added there"), or state that rots when other work lands (env/host/version
  specifics, a "re-confirm when…" TODO). Comments state only what is durably true of THIS code — see
  implement-ticket's "Comments are a smell".
- Instruction: read the actual diff (`git -C <path> diff origin/<target>...HEAD` if committed this
  round, else the working-tree diff vs the same base) **and** the full content of each changed file —
  blast radius isn't visible from a hunk alone. Findings use `/review`'s severity format: 🔴 **Bug/
  Blocker** · 🟡 **Should fix** · ⚪ **Minor/style**, each with a concrete fix, not just a description
  (**REQUIRED: superpowers:requesting-code-review** — nothing waved as "too simple to flag").
- The agent is **read-only** — it reports findings, it does not edit files. Fixing stays with this
  session, the same separation `/review` itself uses for the same reason: a reviewer that edits its
  own findings isn't an independent check anymore.

After dispatch, set that repo's `fresh_review_progress[<repo>].status = "mid_round"` before acting on
the findings (so a compaction between dispatch and fix/re-check resumes knowing a round is in flight,
not silently re-dispatching from scratch).

**Auto-fix 🔴 and 🟡 findings** — same discipline as `implement-ticket`'s self-review HIGH-auto-fix:
apply the fix, re-run the affected repo's build/test check, then dispatch **one** more round for that
repo (`round: 2`) to confirm clean. **Bounded at 2 rounds per repo** — if 🔴/🟡 remain after round 2,
do not loop again and do not silently proceed: **STOP**, show the user exactly what remains, and ask
how to proceed (fix and re-run, or explicitly accept the residual — set `status: "user_accepted"` for
the human to weigh at the review gate; never a silent pass-through). A repo that comes back clean →
set `status: "clean"` immediately, don't wait for the others.

**⚪ Minor/style findings never block.** Carry them forward: save
`review_push.fresh_review_notes: [{ repo, finding }]` in the state, so they surface at the code review
gate alongside the opened diff as context, not a blocker.

Before Step 4: record `review_push.fresh_review: { rounds_run, blockers_found, blockers_fixed,
notes_carried, agents_applied, pipeline_parity }` (`agents_applied` = the repo prompt files each pass
applied, or `"standard-lenses"` where a repo has none; `pipeline_parity` = the harness-mirror record —
a missing/empty value on a repo that HAS a review-pipeline dir is a skipped mandatory mirror). Journal
any fix that deviated from the plan's stated approach
(`append-journal.sh <ticket> DECISION "fresh-review caught <X>, fixed by <Y>"`).

**Only once clean (or explicitly accepted by the user) does Step 4 run** — the branch, commit, push,
and browser-open sequence below never runs on a diff this step hasn't cleared.

---

## Step 4 — Branch, commit, push, MR links

> **Flow checkpoint:** `bash "$WORKSPACE_ROOT/.claude/scripts/set-flow.sh" <ticket> push-ticket 4 pushing`

**Runs only after all pre-push checks pass.**

**UI lint gate (before any commit).** If `implementation.files_changed` includes any file under a UI SPA (`web/repo-ui` or `web/repo-ui-app`), run the linter on that SPA — and the style linter if any stylesheet changed — and require a clean result before committing (the build/type-check does not cover these; review/CI enforces them):
```bash
(cd "$WORKSPACE_ROOT/web/repo-ui" && npm run lint)    # or .../repo-ui-app
(cd "$WORKSPACE_ROOT/web/repo-ui" && npm run slint)   # only if a stylesheet changed
```
If either reports violations, fix them (keep any `--fix` scoped to your changed lines) and re-run before committing.

For each repo in `plan.repos`, run in sequence:

```bash
# 1. Create branch
# Replacing an authorized stale remote branch: if the plan/state records that an existing remote
# branch is to be REPLACED (stale work the user explicitly authorized replacing at a gate),
# create-branch.sh will refuse with "ERROR|branch already exists on remote" — delete it first:
#   git -C "$WORKSPACE_ROOT/<repo>" push origin --delete <branch>
# Never delete a remote branch without that recorded authorization.
# If plan.mr_target_branch is set, pass --from so the branch starts from the right base:
bash "$WORKSPACE_ROOT/.claude/scripts/create-branch.sh" --repo <repo> --branch <plan.branch> [--from <plan.mr_target_branch>]

# 2. WIP commit check — now that the branch exists, check its history
# git -C "$WORKSPACE_ROOT/<repo>" log --oneline | head -5
# If any commit message contains "WIP": warn "⚠ <repo> has WIP commits that will appear in the MR.
# Squash them before pushing? (recommended)" — wait for user confirmation.

# 3. Stage specific files only — use implementation.files_changed list
# git -C "$WORKSPACE_ROOT/<repo>" add <file1> <file2> ...
# Submodule pointers — test: "did YOU change this submodule's content THIS ticket?"
#   YES (e.g. you committed ui-core on its own branch) → you MUST `git add <submodule>` in the parent so
#       the parent references your submodule commit (a stacked MR). Omitting it points the parent at the OLD
#       submodule → broken build.
#   NO (pointer shows modified only from `npm install` / pre-existing drift — e.g. common-ui,
#       ui-collaboration-core) → leave it UNSTAGED (noise).
#   A shared submodule / vendored dependency pointer is NEVER staged, regardless.
# git -C "$WORKSPACE_ROOT/<repo>" commit -m "<plan.commit>"  ← use the EXACT plan.commit: ONE line, "PROJ-XXX Verb …".
#    Do NOT append a "Co-Authored-By:" trailer or any body. Commits are single-line — this OVERRIDES the
#    global Claude Code default. prepare-mr.sh filters Co-Authored-By out of its no-body check, so a PASS
#    there does NOT mean the trailer is wanted (team uses it 0× on the integration/main branches).

# 3b. CURRENT-WITH-TARGET GATE — NEVER push (or share an MR link for) a branch behind its MR target.
#     The target advances while you work, so Step-3's base-freshness check is NOT enough — re-verify at
#     the LAST moment, right before push:
#       TARGET = plan.mr_target_branch if set, else the repo's default integration branch (what prepare-mr resolves)
#       git -C "$WORKSPACE_ROOT/<repo>" fetch origin -q
#       behind=$(git -C "$WORKSPACE_ROOT/<repo>" rev-list --count <branch>..origin/<TARGET>)
#     If behind != 0, bring the branch current BEFORE pushing (never push a behind branch):
#       git -C "$WORKSPACE_ROOT/<repo>" rebase origin/<TARGET>          # stash launch/noise configs first if it blocks
#       git -C "$WORKSPACE_ROOT/<repo>" submodule update --init shared  # a moved target can move the shared submodule pointer
#       rebuild + rerun the affected tests (the rebase replays your commit onto new code) → re-confirm green
#       (fresh output — REQUIRED: superpowers:verification-before-completion; a rebase conflict/break is
#        root-caused via REQUIRED: superpowers:systematic-debugging, not "retried until it passes")
#     then push (step 4). Passing --target to push-branch.sh is the MECHANICAL BACKSTOP for this gate —
#     it refuses a behind-target push — so it holds even for ad-hoc/hand-rolled shipping. Re-check behind == 0.

# 4. Push — via the script so the sanctioned push is auto-approved (the gate was the verification
#    approval in Step 2; the push itself is plumbing). NO --force flag: push-branch.sh decides force
#    internally — a normal push first, auto-retried with --force-with-lease only if the tip was
#    rewritten this run (rebased at the 3b gate, or amended/reworded). Keeping the Claude-visible
#    command flag-free is what stops the harness force-push guard from prompting on a re-push.
#    ALWAYS pass --target <TARGET> (the SAME target resolved at 3b): push-branch.sh then REFUSES a
#    behind-target push. NEVER chain the 3b behind-check into this push command — read behind==0
#    first, THEN push. (Raw `git push --force` stays denylist-caught.)
bash "$WORKSPACE_ROOT/.claude/scripts/push-branch.sh" --repo <repo> --branch <plan.branch> --target <TARGET>

# 5. Get MR URL — pass --target if plan.mr_target_branch is set (stacked MRs)
#    Otherwise omit --target and the script resolves the default integration branch.
if plan.mr_target_branch is set:
  bash "$WORKSPACE_ROOT/.claude/scripts/prepare-mr.sh" --repo <repo> --branch <plan.branch> --target <plan.mr_target_branch>
else:
  bash "$WORKSPACE_ROOT/.claude/scripts/prepare-mr.sh" --repo <repo> --branch <plan.branch>

# ⛔ NEVER use the Git host's MCP tool (create_merge_request) to open the MR.
# Your job is ONLY to output the URL from prepare-mr.sh for the user to open themselves.
# Creating the MR is the user's action — it notifies reviewers and is visible to the whole team.
```

**Then branch by mode:**

**Review mode → record + hand over the DIFF, stop.** From prepare-mr.sh's URL derive the **compare URL**
(`<repo-web-url>/-/compare/<target>...<url-encoded-branch>`), then hand the diff to the user via **Menu A**
([../complete-ticket/review-presentation.md](../complete-ticket/review-presentation.md)) — default
(option 1) opens THAT compare URL in the browser (PowerShell `Start-Process '<url>'`, single-quoted), never
the MR-creation URL, so an MR isn't created by accident mid-review. Save `review_push` to the state (helper): `{ branches: { <repo>: { branch, commit, target,
compare_url } }, approved: false }`, **clear the flow marker** (`set-flow.sh <ticket> --clear` — the
review push is COMPLETE, not mid-execution; the `review_push` block + complete-ticket's routing row
`implemented + review_push !approved` own the gate stop, and a lingering `review_pushed` marker would
make the next session's detector report MID-FLOW and mask new QA/review feedback), print the
pushed-branch summary, and **return — complete-ticket owns the code review gate.**

> **Every successful `push-branch.sh` call hands the diff over via Menu A** (the first push, a re-push
> after feedback, a handover re-push because the target moved) — PRESENT the menu and **wait**; the
> browser opens only on the user's option-1 / bare-confirmation reply, **never before** (observed in
> practice: auto-opening with the menu skipped was bounced at the gate). On that reply, re-open on
> every push — the standing instruction: "any time we push code I'll know in my browser about the
> changes"; never skip the re-open on a browser-default because "it's just a re-push." If the user
> chose inline review (2/3), show only the DELTA on a re-push, not the full diff. Same rule wherever
> `push-branch.sh` is called (`address-review`, `resolve-conflicts`).

Re-runs after review feedback: amend the existing commit (keep the exact `plan.commit` message),
re-run the 3b currency gate, push (the script auto-force-with-leases the rewritten tip), refresh `review_push`, and
**re-hand the diff via Menu A** (per the rule above).

**Handover mode → MR links.** Re-run the 3b current-with-target gate on each branch (the target moved
while the user reviewed/verified; rebase + retest + re-push via push-branch.sh if behind — it
force-with-leases a rewritten tip internally; never hand-roll a `--force`), then run prepare-mr.sh per
repo and continue to Step 5.

---

## Step 5 — Final output (handover mode only)

**Open each MR-creation URL in the user's browser as you present it** (Windows: PowerShell
`Start-Process '<url>'` — single-quote it; `cmd start` breaks on the `&` in the query string).
The user still creates the MR themselves — you only open the page.

```
✓ PROJ-XXX complete — open these MRs:

  api       → <URL>
  web       → <URL>
  database  → <URL>

If `plan.mr_target_branch` is set, note it clearly:
> ⚠ Stacked MR — target is `<plan.mr_target_branch>`. The URL above already uses the correct target.

Labels to add on each MR: <from plan.mr_labels>

---
MR description (copy-paste):

## Summary
<One-sentence summary of what this MR does and why>

## Changes
- <key change 1>
- <key change 2>
- <key change 3>

## How to test
- <step-by-step test instruction for AC 1>
- <step-by-step test instruction for AC 2>

## Notes
<Only include relevant sections below — omit the rest>
- **DB migration:** <is it additive/safe, any manual steps needed?>
- **Breaking change:** <what breaks, what other repos/teams need to update>
- **Config change:** <which app settings keys were added/changed>
```

---

## Step 6 — Mark shipped

Update state file: set `phase` to `shipped` and `flow` to `null` (save-state.sh stamps `saved_at`) — this skill is complete.

Then tell the user:

```
✓ Ticket shipped.
```

Do not prompt for /improve-skills here — /complete-ticket handles that as Step 5.
