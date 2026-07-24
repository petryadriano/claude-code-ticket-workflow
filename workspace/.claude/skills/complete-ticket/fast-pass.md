# Fast pass — opt-in compressed lifecycle for mechanical changes

The lifecycle charges every ticket the tax designed for a cross-repo, runtime-bearing feature: full
sync of all repos, plan-mode ceremony, a review-push code-review gate, verification, and a separate
evidence gate. For a **mechanical change** — a file move/rename, a comment/doc edit, a config value, a
string/constant — that is disproportionate (observed: ~1 hour of machinery for a two-file DB-script
folder move whose actual fix took seconds, most of it lost to a full multi-repo sync that dragged in
unrelated cross-session cleanup).

The fast pass compresses that machinery **without removing a single control point the user values** —
it is **opt-in per ticket, offered as a suggestion, never a default, never a flag to remember**. The
default (non-fast) flow is byte-for-byte unchanged. This is why it "can't affect anything else": a
ticket only runs fast if the assessment flagged it AND the user accepted the offer.

> **User decision on record:** the user wants the full gated
> flow by default and rejected an auto-detecting fast lane and a `--fast` flag. The fast pass is
> therefore an **assessed suggestion the user accepts or declines** — never automatic, never a flag.

---

## The `fast_pass` state field

`understand-ticket` writes `fast_pass` into `<ticket>.json` (default `false`). It is `true` only when
the change was assessed as mechanical AND the user accepted the offer. Every downstream phase reads it;
when absent or `false`, every phase behaves exactly as it does today.

```json
"fast_pass": true
```

---

## Assessment — the "zero step" (runs in understand-ticket, after the understanding/delta gate)

Assess the confirmed understanding (fresh ticket) or the reconciled delta (increment) against the
**mechanical-change predicate**. This is a classification of the *work*, not a quality judgement.

**Mechanical / small (fast-pass candidate) — ALL of:**
- Confined to a **single repo** (or a single repo plus its rollback sibling, as with a DB script).
- **No runtime surface and no logic:** a file move/rename, a comment/doc/whitespace edit, a config
  value, a string/constant, a DB-script *relocation* (not new DDL/DML logic). If a change adds or
  edits executable behavior (application logic, a new SQL statement, a new endpoint, a contract, a
  UI behavior), it is **not** mechanical.
- **No cross-repo contract** and **no new AC that requires runtime verification** (an increment whose
  delta is a pure relocation/wording fix qualifies; a QA bug-fix that changes behavior does not).

**Complex (NOT a candidate) — ANY of:** multiple repos · UI/runtime behavior · new endpoint/contract ·
DB logic beyond relocation · several ACs · anything whose correctness needs the running stack.

Judge by principle, not a fixed line count or a hardcoded value list.

### Offer or inform (never auto-run)

- **Candidate →** offer, don't assume:
  > _"This looks like a small, mechanical change (`<one-line what>`), confined to `<repo>`. I can run
  > the **fast pass**: sync only `<repo>`, an inline plan (no plan-mode), and a single
  > review-the-diff → approve-to-ship gate instead of the separate code-review and evidence gates. It
  > keeps a real branch, commit, MR, and your review of the diff. Reply **'fast pass'** to use it, or
  > **'full flow'** for the complete lifecycle."_

  Record the reply: `fast pass` → `fast_pass: true`; `full flow` (or anything else) → `fast_pass: false`.

- **Complex →** don't offer; state it in one line and continue full flow (no prompt):
  > _"Full flow will run — fast pass isn't recommended here (`<reason: touches runtime logic / N repos / needs stack verification>`)."_
  Set `fast_pass: false`.

Record the choice in the journal (`DECISION: fast_pass <true|false> — <reason>`).

---

## What each phase does when `fast_pass == true`

Each phase reads `fast_pass` and, if true, applies its compression below. Everything not listed is
unchanged (real branch, real commit, real MR, the fresh-context pre-push review when there is
reviewable code, all state/journal writes).

| Phase | Full flow | Fast pass |
|---|---|---|
| **sync** (understand increment / plan-ticket Step 2) | `sync-repos.sh` (all repos) | `sync-repos.sh --repos "<the single touched repo>"` — scoped; avoids dragging unrelated repos' state into a mechanical fix |
| **plan-ticket** (Step 7) | `EnterPlanMode` + full plan file + AC-by-AC gate | **Skip `EnterPlanMode`.** Present an **inline ≤5-line plan** (what moves/changes, branch, MR target, the delta AC coverage) and take the AC sign-off inline. No plan file, no plan-mode. |
| **push-ticket review** | review push opens the diff | unchanged — review push opens the diff |
| **code-review gate + evidence gate** | two separate stops | **one merged gate** (below) |

### The merged ship gate (replaces the code-review gate + the evidence gate)

Because a mechanical change has no runtime surface, its diff **is** its evidence — the two gates would
ask the user to approve the same artifact twice. In fast pass they collapse into one stop, presented at
the normal code-review-gate point (after the review push opens the diff):

> _"Fast pass — this mechanical change's diff is its evidence (opened in your browser). Reply
> **'approve to ship'** to run verification and hand over the MR in one step, or tell me what to change."_

On **"approve to ship"**: set `review_push.approved: true`, then auto-advance to `verify-ticket` (which
takes its zero-AUTO fast path for a no-runtime change and emits the structural evidence page), then set
`implementation.test_approved: true` and auto-advance to `push-ticket handover` — **no second stop.**

**Routing note for complete-ticket:** only the evidence-gate row changes under fast pass — it
**auto-advances to handover** instead of stopping, because the merged gate already collected the
approval. Every other routing row is unchanged. If `verify-ticket` ever returns a real FAIL (it should
not, for a mechanical change), fall back to the normal evidence gate and stop.

On any reply other than "approve to ship" (a requested change): fix → re-push review → re-present the
merged gate, exactly as the code-review gate does today.

---

## Safety — fast pass can be revoked, never forced

- The assessment is conservative: **when in doubt, treat the change as complex** and run full flow.
- If a later phase discovers the change is **not** actually mechanical (plan-ticket exploration finds
  it touches logic/multiple repos; implement adds real code), **revoke it** — set `fast_pass: false`,
  tell the user _"This turned out larger than a mechanical change — reverting to the full flow"_, and
  continue on the normal path (re-plan under plan mode if needed). Never carry a fast pass onto a
  change that grew.
- The fast pass **never** skips: the diff review, a real MR, the fresh-context pre-push review (when
  there is reviewable code), or any state/journal write. It compresses ceremony and merges two
  same-artifact gates — it does not remove the user's look at the code.

## Coverage & gaps (this doc's own mindset)

This doc is read by `understand-ticket` (assessment), `plan-ticket` (inline plan + scoped sync), and
`complete-ticket` (merged gate routing). If a reader can't resolve `fast_pass` from the state file,
treat it as `false` (full flow) — never infer a fast pass from context; the field must be explicitly
`true`, written after an accepted offer.
