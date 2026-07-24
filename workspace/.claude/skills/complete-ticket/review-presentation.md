# Review-presentation menu (shared engine)

> How code changes and verification evidence are handed to the user for review. One engine, two menus —
> referenced by **push-ticket** (review push / re-push) and **complete-ticket** (code review gate +
> evidence gate). It replaces the old "always auto-open the browser" behaviour with a choice.

## The engine

When you hand the user something to REVIEW — a pushed diff, or a verification report — do **not**
unconditionally open the browser. Offer a short numbered menu, then **STOP and wait for the reply**.

- **Present, then wait — the browser opens only AFTER a reply.** Opening anything before the user
  answers is the exact failure this engine exists to remove (observed in practice: the compare URL was
  auto-opened and the menu skipped; bounced at the gate). There is no "I know they'll pick 1" shortcut.
- **Option 1 is always the default.** If the user replies "go" / "ok" / a bare confirmation / nothing
  specific, do option 1 (open in browser). The browser hand-off is still the default path — it is
  skippable, not removed.
- Present the menu **once per hand-off**, as the numbered list plus the one decision ask — nothing else.
- A free-text ("type something else") reply is handled as itself: answer it / show what they asked, then
  re-offer the menu if the review still needs a decision.

## Menu A — code changes (push / re-push)

```
How do you want to see the changes?
  1) Open the compare diff in your browser (default)
  2) Show the diff here in the conversation
  3) Show the diff here + a quick explanation of what changed and why
  4) Type something else
```

- **1** → open the compare URL (PowerShell `Start-Process '<url>'`, single-quoted; never the
  MR-creation URL — an MR must not be created mid-review).
- **2** → print the diff inline (`git -C "$WORKSPACE_ROOT/<repo>" diff <target>...<branch>`), no browser.
- **3** → the inline diff plus a 2–4 line plain-English summary per repo (what changed and why).
- **Re-push / adjustment** (changes were requested, then amended + force-pushed): do **not** re-show the
  whole review. If the user picks **1**, just re-open the browser (the standing "every push, I see it in
  my browser" instruction). If they pick **2/3**, show only the **DELTA** — what changed since the last
  push (`git -C "$WORKSPACE_ROOT/<repo>" diff <prev-tip>..<new-tip>`), not the full branch diff again.

## Menu B — verification evidence

```
How do you want to see the verification report?
  1) Open the verification report in your browser (default — full fidelity: screenshots + traces)
  2) Render the report summary here (text: per-AC verdicts + coverage; images/traces stay in the browser)
  3) Type something else
```

- **1** → open `verification.evidence_path` / `.report` in the browser (`Start-Process '<path>'`). Full
  visual fidelity — the report's screenshots and replayable Playwright traces live here only.
- **2** → render the per-AC verdict table + coverage matrix (uncovered dimensions called out) + each
  verdict's reasoning/counts inline, read from the report file. **Text only** — the chat is a terminal
  rendering markdown, so it CANNOT show screenshots inline and CANNOT open Playwright traces
  (interactive; browser / `npx playwright show-trace` only). List each image/trace artifact with its
  path; on request surface a specific screenshot via `SendUserFile` (it renders for the user), and point
  to option 1 for the full picture. Never imply a rendered-here summary equals the HTML when the report
  carries screenshots or traces.
