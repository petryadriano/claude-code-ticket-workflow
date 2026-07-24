---
description: Provision one or more workspaces from this standards repo. Prompts for a root directory and a workspace count, then creates each workspace (junctioned skills/scripts, CLAUDE.md, settings) and clones + syncs all repos — the first workspace from the Git host with parallel clones inside the script, later workspaces borrowing git objects locally from the first — closing with one row-count-checked branch table per workspace. Auto-approved (no per-command prompts) and idempotent; never touches a workspace that already has work. Usage: /setup
allowed-tools:
  - Bash
  - Read
  - Write
---

# /setup — provision workspaces

Bootstraps the workspace(s) described in this repo. Run it from inside a clone
of the **standards repo**. It is **idempotent** and **never overwrites a
workspace that already contains work** (your other sessions are safe).

> **$STD_ROOT** = this standards repo's root = the parent of the `.claude/` folder
> that holds this skill (e.g. `C:/source/standards-repo`).
> Resolve it before anything else; every path below is relative to it.

**How this skill is wired (so it runs hands-off):**
- All shell work lives in scripts under `$STD_ROOT/workspace/.claude/scripts/`
  (`check-token.sh`, `ensure-superpowers.sh`, `provision-workspaces.sh`), so the only command you
  ever run is `bash <script>`. The repo's checked-in `.claude/settings.json` pre-approves
  `Bash(bash *)`, so the user is **not** prompted to approve each step.
- Provisioning is **structure first, then clones** (Step 2): all workspaces' structure at once
  (seconds), then a small number of foreground clone calls whose concurrency lives INSIDE
  `sync-repos.sh` (`--clone-parallel`, submodule `--jobs`). The harness executes foreground Bash
  calls **sequentially** even when issued in one message (measured 2026-07: ten "parallel" batch
  calls ran strictly back-to-back — 26 min), so never design for multi-call parallelism.
  Workspaces after the first borrow git objects locally from the first (`--ref-root`) instead of
  re-downloading everything. One row-count-checked table per workspace is rendered from the
  combined output.
- The scripts are **OS-agnostic**: they detect the platform and use a directory
  *junction* on Windows (Git Bash, no admin) or a *symlink* on macOS/Linux.

**Narration style — the whole run, not just the cloning.** Open your very first message with one
sentence on what `/setup` is about to do overall (check prerequisites → ask two questions →
create the workspaces and clone everything). Then, before EVERY step, one or two plain sentences
on what happens next and why the user should care ("Checking your Git host token first — a bad one
would only surface later as a wave of cryptic clone failures"); after it, a one-line result ("Token OK ·
Superpowers installed machine-wide · ffmpeg present"). Plain language only — say "checking that
your Git host token works", never script names or internal jargon. The user must be able to follow
the entire run without expanding a single collapsed tool call.

---

## Step 0 — Git host credentials (check + validate before anything else)

Cloning every repo per workspace (the `ALL_REPOS` list) and the MR-related skills both need a Git host token. Handle it here so a bad/missing token fails fast instead of as a wave of cryptic clone errors later.

Run the check — it reads `~/.claude/git-token` locally and prints **only** a status word, so the secret never enters this chat:

```bash
bash "<STD_ROOT>/workspace/.claude/scripts/check-token.sh"
```

Branch on the single word it prints:

- **`OK`** → token is valid; continue to Step 1.
- **`MISSING`** → ask the user to create it, **and tell them to enter it with the `!` prefix so the secret runs locally and never enters this chat:**

  ```
  !printf '%s' 'your-token-here' > ~/.claude/git-token
  ```

  It needs `api` scope (so MR-creating skills work) and the **shortest workable expiry** (30–90 days, not the max). Wait for them, then re-run the check.
- **`INVALID`** → the token is present but expired / wrong scope / revoked. Stop and have the user re-issue it (as above), then re-run the check. Do not clone with a known-bad token.

> Secure alternative (recommended for new machines): if your Git host's CLI supports storing the token in the OS keyring (no plaintext) and auto-configuring the git credential helper for clones, prefer that. The MR skills still read `~/.claude/git-token` today, so for now also set that file — until the skills are migrated to the CLI.

---

## Step 0b — Superpowers plugin (the engineering substrate)

The lifecycle skills delegate their generic engineering discipline (test-first, verify-before-claim,
systematic debugging, code review, plan-writing, …) to the **Superpowers** plugin via
`REQUIRED: superpowers:*` references. `/setup`'s job here is to guarantee the plugin is **installed at
user (machine-wide) scope**, so the **workspace** sessions you'll open next can load it (each workspace's
`settings.json` enables it).

> **Do NOT gate on whether `superpowers:*` is loaded in *this* session — that is the wrong signal, and
> was the cause of a real bug.** The plugin can look "loaded" here yet be **absent in every workspace**:
> a `local`-scope install belongs to one project only, so it satisfies a setup-session check while the
> workspaces (separate projects) get nothing. Only a **user-scope** install reaches the workspaces. So
> **always run the installer below** — never skip it because the setup session happens to show `superpowers:*`.

Run the installer (idempotent — `claude plugin install … --scope user`; a no-op if already user-scoped):

```bash
bash "<STD_ROOT>/workspace/.claude/scripts/ensure-superpowers.sh"
```

Branch on its final stdout line:

- **`SUPERPOWERS|installed`** → ✓ Superpowers is on disk at **user scope**. The workspaces will load it
  on first session start (their `settings.json` enables it). Nothing to reload here — `/setup` itself
  doesn't use it. Continue to Step 1.
- **`SUPERPOWERS|nocli` or `SUPERPOWERS|failed|…`** → 🛑 **GATE — do NOT continue to Step 1.** Auto-install
  couldn't run (`claude` not on PATH, or it errored). Ask the user to install it at **user scope**
  themselves, then message you back (slash commands don't give you a turn):

  > Install Superpowers machine-wide, then send me any message (e.g. "done"):
  > ```
  > claude plugin install superpowers@claude-plugins-official --scope user
  > ```
  > Make sure it's **user** scope (not a single project), or the workspaces won't see it.

  When they reply, re-run `ensure-superpowers.sh` and branch again. **Only skip if the user explicitly
  says to** (e.g. "skip" / "continue without it") — never on your own. If they skip, the workspaces still
  provision (each one's `settings.json` enables the plugin for later), but the ticket flow won't apply the
  substrate disciplines until it's installed; `/complete-ticket` re-checks at entry.

---

## Step 0c — ffmpeg (for reading video-attachment content in understand-ticket)

Tickets with a defect/bug shape often carry screen-recording (`.mp4`) repro attachments.
`understand-ticket` can extract frames from these with `ffmpeg` and `Read` them as images — real
visual verification instead of treating every video as an unavoidable gap. This is a **nice-to-have,
not a hard requirement** — unlike Step 0b, nothing here gates continuing to Step 1. If it's absent,
`understand-ticket` still runs fine; it just falls back to gap-reporting with a criticality
evaluation for video content (see its Step 3d).

Run the installer (idempotent — skips if already present):

```bash
bash "<STD_ROOT>/workspace/.claude/scripts/ensure-ffmpeg.sh"
```

Branch on its final stdout line:

- **`FFMPEG|present`** or **`FFMPEG|installed|<mgr>`** → ✓ on disk. On Windows via winget, the PATH
  update needs a **new shell** to take effect — this setup session won't see it immediately, but the
  workspace session you hand off to next (a fresh `claude` process) will. Nothing more to do.
- **`FFMPEG|failed|<reason>`** or **`FFMPEG|nomanager`** → not blocking — continue to Step 1
  regardless. Mention it once in the final summary (Step 3): _"ffmpeg wasn't installed automatically
  (`<reason>`) — video attachments in tickets will show as gaps until you install it yourself, e.g.
  (Windows) `winget install --id Gyan.FFmpeg -e --source winget`, (macOS) `brew install ffmpeg`,
  (Linux) `apt-get install ffmpeg`."_

---

## Step 1 — Ask the user (wait for answers)

Ask both, offering the defaults, and wait:

1. _"Where should the workspaces be created? (root directory) — default `<parent of $STD_ROOT>` (the folder that holds this standards repo, so the workspaces sit beside it). Alternative: `C:\source` (Windows) / `~/source` (macOS/Linux)."_
2. _"How many workspaces? — default `3`. Each workspace is a complete, independent checkout of all the repos, which lets you work several tickets **in parallel** — run one Claude Code session per workspace, each on its own branches, with no WIP or branch collisions between them. Two or three (`ws1`, `ws2`, `ws3`) is typical."_

When you present the root-directory choices, list `<parent of $STD_ROOT>` **first** as the recommended default and `C:\source` / `~/source` second — never `C:\source` first.

Then derive:
- `ROOT` = the answer to (1), trailing slashes stripped.
- `COUNT` = the answer to (2).
- **Names:** the first workspace is `ws1`, then `ws2`, `ws3`, … `ws<COUNT>`. Join them space-separated into `NAMES` (e.g. `ws1 ws2 ws3`).

Show the resolved plan so the user sees exactly what's about to happen, then **go straight to Step 2 — no second confirmation** (the root + count they chose above are the go-ahead; `provision-workspaces.sh` is idempotent and never clobbers an existing workspace, so there's nothing to guard):

```
Standards repo: <STD_ROOT>
Workspaces to create under <ROOT>:
  - <ROOT>\ws1
  - <ROOT>\ws2
  - <ROOT>\ws3
Each gets: linked skills + scripts (junction on Windows, symlink on macOS/Linux), a CLAUDE.md that imports <STD_ROOT>\CLAUDE.md,
settings.json from the template, then every repo cloned + synced.
```

(The token was already verified in Step 0 — if you skipped it, do it now: a bad token surfaces as a wave of clone failures otherwise.)

---

## Step 2 — Provision structure, then clone (parallelism lives INSIDE the script)

**The harness executes foreground Bash calls sequentially — even when issued together in one
"parallel" message** (measured 2026-07: ten batch calls issued in a single message ran strictly
back-to-back and setup took 26 min). Never design for multi-call concurrency here; the
concurrency comes from `sync-repos.sh` flags (`--clone-parallel N`, and submodule fetches always
run with `--jobs 8`). Keep every call **foreground** (never background one; if a call is ever
auto-backgrounded, poll and report its output immediately rather than waiting silently) and
**under the 10-minute tool timeout** — the single Wave-2 call is normally comfortably inside it on
a small repo set; only if a run ever hits the cap (very slow link, or a repo set that has grown a
lot) re-run it as two calls (split `--repos` in half) — idempotent, already-cloned repos are
skipped and half-clones are cleaned up.

Resolve the arguments first:
- `STD`   = `<STD_ROOT>`
- `ROOT`  = the confirmed root from Step 1
- `NAMES` = the space-separated workspace names (e.g. `ws1 ws2 ws3`)
- `REPOS` = the repo list from the single source of truth: **Read** (the Read tool — never `sed`/`grep`
  via shell; a shell command touching a `.claude/scripts` path trips the sensitive-file permission
  prompt) `<STD>/workspace/.claude/scripts/lib-branches.sh` and take the space-separated list from its
  `ALL_REPOS="…"` line.

**Your text between calls is the user's ONLY progress display.** Most UIs collapse shell output
into "Ran N shell commands" — the user never sees the scripts' `::` progress lines, only what YOU
write. So: announce the plan before Wave 1, number every wave (`Wave k/3`) when you start it, and
post a one-line digest after every clone call. Never mention a wave you didn't introduce.

Open with this plan block — a TEMPLATE: substitute the real workspace names from NAMES and the
real repo count from `ALL_REPOS`, and scale the ETAs to COUNT (Wave 3 runs once per additional
workspace, ~1–3 min each — e.g. COUNT=5 → `ws2 … ws5`, several min for the wave; with COUNT=1
drop the Wave 3 line):

```
Provisioning plan (~<total from COUNT> min):
  Wave 1/3 — structure for <every NAME, comma-separated> (seconds)
  Wave 2/3 — clone every repo in ALL_REPOS (<repo-count today>) into <first NAME> from the Git host, concurrently
  Wave 3/3 — clone every repo into <each remaining NAME>, borrowing <first NAME>'s git objects locally
(Tip: the collapsed "Ran N shell commands" entries hold the live clone log — Ctrl+O toggles the verbose view.)
```

**Message sequence — follow it LITERALLY.** The TEXT items are as mandatory as the commands
(skipping one is a broken run, not a shortcut): a `sync-repos.sh` call must NEVER share a message
with any other tool call, and must NEVER appear without its narration text in front of it.
Batching calls buys nothing — they execute sequentially regardless — and it deletes the user's
entire progress display. (Observed failure: a session bundled the Read + Wave 1 + the first-workspace
clone into one silent message; the user saw nothing for minutes.)

| # | Message |
|---|---|
| 1 | TEXT (the plan block above) + Read `lib-branches.sh` + ONE Wave-1 `provision-workspaces.sh` call carrying ALL names — text streams before the calls run, so this narration costs zero turns |
| 2 | TEXT: Wave-1 digest (one line) + `Wave 2/3 — cloning every repo into <first NAME> from the Git host, concurrently` → then the single Wave-2 call, ALONE |
| 3+ | TEXT: digest (`<first NAME> <n>/<n> in <time> — now <NAME> from local objects`) + `Wave 3/3` → that workspace's call, ALONE (one message per extra workspace) |
| last | TEXT ONLY: the Step 3 summary tables |

This is the minimum turn count that still narrates: every message boundary above is forced by a
call whose output the next step needs — none exists only for narration.

Keep every TEXT item to 1–2 lines and write it IMMEDIATELY from the previous call's `::` lines —
no analysis between calls; every measured second of dead air between calls is pure slowdown
(one observed 31s narration gap cost more than the split it introduced saved). And never
"optimize" narration away by batching calls: that deletes the progress display (the observed
silent-run failure) and saves nothing, since calls serialize anyway.

The wave details:

1. **Wave 1 — structure for ALL workspaces, ONE call (seconds).** The script loops over the
   whole list itself:
   ```bash
   bash "<STD>/workspace/.claude/scripts/provision-workspaces.sh" --std "<STD>" --root "<ROOT>" --names "<ALL NAMES, space-separated>" --skip-sync 2>&1
   ```
   Digest its `WS|` + `WARN|` lines in ONE line at the top of the next message.
2. **Wave 2 — FIRST workspace, ONE call, EVERY repo in `REPOS`** (`timeout` 600000). Announce
   `Wave 2/3 — cloning every repo into <first NAME> from the Git host, concurrently`, then:
   ```bash
   bash "<STD>/workspace/.claude/scripts/sync-repos.sh" --root "<ROOT>/<first NAME>" --repos "<ALL REPOS>" --clone-parallel 4 2>&1
   ```
   A concurrent pool overlaps the slower, submodule-carrying repo's clone behind the rest instead
   of paying for it sequentially — every between-call narration turn avoided also saves 10–30s of
   model latency. Digest the result in ONE line at the top of the next message. **Timeout
   fallback:** if this call is ever killed at the 10-min cap (very slow link, or a much larger
   `ALL_REPOS`), re-run as two calls splitting `--repos` roughly in half — both idempotent (present
   repos are skipped; half-clones are cleaned up by the script).
3. **Wave 3 — every OTHER workspace, one call each, only AFTER Wave 2 completes** (`timeout`
   600000 per call; skip this wave entirely when COUNT = 1). Announce `Wave 3/3 — cloning <names>
   from <first NAME>'s local objects (no re-download)`, run the calls one at a time, and post a
   one-line digest as each workspace lands:
   ```bash
   bash "<STD>/workspace/.claude/scripts/sync-repos.sh" --root "<ROOT>/<NAME>" --repos "<all REPOS>" --clone-parallel 4 --ref-root "<ROOT>/<first NAME>" 2>&1
   ```
   `--ref-root` borrows git objects from the first workspace (`--reference-if-able`; the script then
   repacks and drops the alternates so the workspaces stay fully independent) — near-zero download.
   A repo that is missing from the first workspace, or whose borrow races with git maintenance
   there, automatically falls back to a plain network clone, so Wave 3 cannot be corrupted by
   Wave 2 problems. If a `WARN|<repo>|still borrowing objects …` line ever appears, surface it
   verbatim in the summary — it means that workspace must not be deleted out from under this one.
4. **Summary turn — one table per workspace, mechanically complete.** From the accumulated outputs
   render, per `NAME`, ONE table (`Repo | Status | Branch | Latest commit`, submodules as `↳` rows) and
   verify **exactly one row per repo in `REPOS` (count them against `ALL_REPOS`)**; each
   workspace's rows come from its single clone call. Fewer rows = a call's output was dropped — recover it
   from that call's result (or re-run it; idempotent) before presenting.
   Never present a partial table as a workspace summary.

If a single call fails or times out, the others are unaffected — re-run just that call (idempotent)
in the next turn, then complete the tables.

A failed clone (`ERROR|` lines) doesn't stop the sequence — report it per the sync-repos skill's
error rules, continue with the remaining calls, and list stale/absent repos at the end.
**Recovery for a partially-provisioned workspace:** re-run the SAME sequence — both scripts are
idempotent (`--skip-sync` never clobbers; sync-repos skips present repos and clones missing ones).

**Keep every call's output** — the accumulated `WS|`, `CLONE|`, `OK|`, `SUB|`, `WARN|`,
`ERROR|`, `CONFLICT|` lines are what Step 3 parses to build the branch table.

---

## Step 3 — Summary (after the runs complete)

Use the **combined output of the Step 2 calls** (two calls for the first workspace, one per
additional workspace) — you already
streamed and captured it, so no log file is involved. Across the runs, each emits a
`WS|<name>|created|…` or `WS|<name>|skipped|…` header, followed by that workspace's result lines:

| Line | Meaning | Branch field |
|---|---|---|
| `CLONE\|<repo>\|…` | repo freshly cloned | — |
| `OK\|<repo>\|<branch>\|<commit> <msg>` | repo synced | field 3 |
| `SUB\|<parent>\|<name>\|<branch>\|<commit> <msg>` | submodule synced | field 4 |
| `WARN\|…` / `ERROR\|…` / `CONFLICT\|…` | problem | — |

Group every result line under the most recent `WS|` header. For each workspace, render a tree
of **every repo and submodule with its current branch** — the user wants this explicitly, and
the data is already in the `OK|` / `SUB|` lines, so **do not re-run git** to get it. Indent each
submodule under its parent repo; a nested submodule (parent like `web/<ui>`) indents
one level further.

**Render it inside a fenced code block with space-aligned columns — NOT a Markdown table.**
Markdown table cells trim leading whitespace, so the `└` indentation collapses and the
parent/child structure is lost. Do **not** try to fake the indent with `&nbsp;` or other HTML
entities — the terminal prints them as literal text. A fenced code block is monospace and
preserves leading spaces exactly, so the tree lines up:

```
Setup complete.

Created:   <workspaces with a WS|…|created header>
Skipped:   <workspaces with a WS|…|skipped header — untouched>

=== <workspace name> ===
Repo / submodule                Branch         Commit
─────────────────────────────   ────────────   ────────────────
auth                            develop        f6d16ff v1.0
  └ shared                      develop        933f295
api                             develop        267653dac v1.0
  └ shared                      develop        933f295
…                               …              …
web                             develop        d896825bd v1.0
  └ shared                      develop        933f295
  └ <ui>                        dev            4730ae26d
      └ <ui-core>               main           5420bc5
…                               …              …
→ <n CLONE> cloned, <n OK> synced, <n WARN> warnings, <n ERROR> errors

(repeat the tree block for each workspace)

Next — start your ticket in a WORKSPACE, in a separate session (not here):
  - Open a NEW Claude Code session in one of the workspaces above — e.g. <ROOT>\ws1 — and run /complete-ticket PROJ-XXX there.
  - Do NOT run /complete-ticket in this standards-repo session: it isn't a workspace (no cloned product repos), so the lifecycle can't run here.
```

Keep the **Branch** column — it is the point of the tree. Add a short commit column too if it
adds clarity. If two workspaces resolved identically (the normal case), you may still show both
trees, or show one and note the other matched it — but never drop the branch detail. A submodule
in detached-HEAD state reports `HEAD` instead of a branch name in its `SUB|` line — show it as
e.g. `(detached @ <commit>)` rather than the literal `HEAD`.

If any repo reported `ERROR|...clone failed`, call it out and remind the user to check
their Git host token / credentials, then they can re-run `/setup` (it will only top up
what's missing). If any `CONFLICT|` lines appear, surface them — a stash pop hit conflicts and
the user's changes are preserved in the stash. The full streamed output is still in this
conversation, so point the user at it if they want the unabridged detail behind any error.

---

> **Hand off — never start the ticket here.** `/setup` runs in the **standards repo**, which is **not**
> a workspace: the ticket-lifecycle skills resolve `$WORKSPACE_ROOT` to a *workspace* (the cloned product repos
> live there, not here). So once the summary is shown, **do not run or offer to run `/complete-ticket` —
> or any lifecycle skill — in this session.** Your closing instruction is always: open a **separate**
> Claude Code session **in one of the provisioned workspaces** (name the concrete path, e.g. `<ROOT>\ws1`)
> and run `/complete-ticket PROJ-XXX` there. One session per workspace.
