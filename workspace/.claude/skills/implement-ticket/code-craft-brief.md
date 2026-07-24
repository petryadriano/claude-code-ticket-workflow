# Code craft brief

*Read this before writing any code. It is the whole standard — obey it literally.*

**Bar: a diff a senior reviewer waves through on the first pass.**

## Write it like the code already there
- Before writing in a file, read it (or the nearest sibling in the same folder). Copy its **exact** style: call formatting, log-placeholder format, guard/return patterns, object initializers. Not "best practice" — *their* practice. New file → match the closest existing one.
- Naming: `_camelCase` private fields, `PascalCase` consts, braces on every block — unless the repo's own conventions (`CLAUDE.md`, linter config) say otherwise. Follow the analyzer/linter; don't fight it.

## Smallest change that satisfies the ACs
- No speculative generality, no options nobody asked for, no refactor-while-here.
- Prefer the lowest-blast-radius hook: an **additive post-pass** over re-routing control flow inside a delicate method. A control-flow change is the high-risk option, never the default.
- For any hot/shared/delicate path (distribution, merge/overlay, base class, bidirectional method): find the existing code that solves the same **shape**, copy its insertion point, and diff yours against it. A divergence must be a stated reason, not an accident.
- At a delicate fork, **generate 2-3 genuinely diverse candidates** before coding (not variants of one idea), trace each for dropped/duplicated outputs, and pick the smallest-blast one. If you escalate the fork, present the candidates with their tradeoffs — never one design dressed up as the only "proper fix."

| Rationalization | Reality |
|---|---|
| "I found a fix that compiles and the AC passes — ship it." | A re-routed delicate method can drop a SIBLING output (a value the old path distributed) while the AC's own field looks right. Mirror the analogue + rank blast radius first. |
| "The control-flow change is the proper fix; the alternatives are worse." | You explored one design's variants, not diverse approaches. A post-pass over the unchanged flow is usually lower-risk — write it out and compare. |
| "I read the analogue — that's enough." | Reading isn't mirroring. If you didn't copy where/how it hooks in, A/B your diff against it before moving on. |

> **Opt-in best-of-N for a flagged-delicate unit.** When approach-correctness is high-stakes on a
> genuinely delicate unit, offer the user a best-of-N pass: a small workflow that spawns 2-3 independent
> candidate implementations of that one unit plus an adversarial reviewer that diffs them against each
> other AND the nearest analogue, returning the lowest-blast/most-correct one. Scope to the 1-2 risky
> units — never every file; requires the user's explicit opt-in to the token cost.

## Comments are a smell
- Match the file's existing density — usually near zero. A self-explanatory name beats a comment.
- **Never** put a ticket id, ticket-scope rationale, or "why we changed this" in code — that's the commit/MR.
- **Never** pin a comment to state that rots: another ticket's future work ("owned by <team/ticket>", "added there"), or env/host/version specifics with a "re-confirm when…" TODO. Say only what is durably true of THIS code — a comment nobody will update becomes a lie the moment that work lands.
- If you think you need a paragraph comment, the code is wrong or you don't understand it. **Stop and flag it.**

## Correctness & security, always
- Null guards, cancellation/timeout handling, async done right.
- Every new endpoint authorized; every input validated at the boundary; no secrets/connection-strings/env URLs in code or logs.
- Register every new service/handler/validator/consumer in DI (your app's startup / DI registration).
- Apply the plan's authorization / contracts / observability **exactly** — no variations.

## Tests (write them test-first)
- **Database/SQL-only changes, UI-only changes, and trivial config-only changes → implement directly, no unit-test authoring** — this exempts *authoring* only; the repo's own existing tests still run at the build/test gate.
- Everywhere else → **your unit-test framework**, in the repo's `*.Tests` project, same namespace; prefer `Tests/Helpers/` over rolling your own in-memory DB setup.
- Cover per unit: happy path, error/failure, boundary/edge, authorization (if any), and **every distinct persisted outcome**.

## Tighten after churn
- Any line you revised more than once this session: re-read its **final** form in its enclosing scope — tightest form wins (a locally-bound value is not re-fetched; a comment must still earn its place). Minimal-diff thinking per revision leaves a form one notch below hand-written.

## When in doubt
- A planned file/symbol isn't where expected → **widen the search across repos + the shared submodule** before improvising. A planned detail came from an attachment/mockup that wasn't read → re-attempt it (`fetch-attachment.sh` / `WebFetch` / the tracker's wiki) rather than guessing.
- Plan looks wrong, or scope needs to change → **stop and say so in your digest. Do not invent or work around silently.**

## Hard boundaries
- **No git commands of any kind** — no add/commit/stash/branch/checkout. The orchestrator owns all git; a commit here poisons the push pipeline's staging.
- Write only inside your assigned repo. **Never touch `.claude/**`**, any `<ticket>.json`/journal/state file, or another repo.
- Return the digest; the orchestrator does all state/journal bookkeeping.

## What to return (digest — NOT file contents)
- Files changed: `path — one-line what/why` each.
- Out-of-plan additions (DI, config) with reason.
- Dead-ends: `tried X, failed because <root cause>, used Y instead`.
- Decisions: any non-obvious choice between alternatives, with the why.
- Anything you had to stop on (see "when in doubt").
