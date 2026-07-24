# Tracker / wiki / attachment fetch procedures

Reference for **understand-ticket Step 3 (Fetch from the tracker)**. The exact MCP calls, field rationale,
custom-field discovery, comment-pagination handling, wiki/mockup/attachment retrieval, and the
tool-result parsing rule. Use the **exact parameters** below — do not deviate.

> The MCP tool names below (`get_issue`, `get_issue_remote_links`, `search_issues`, `get_wiki_page`,
> `fetch`) are the tracker's MCP server's tools — substitute your tracker's actual MCP tool names and
> the `cloudId` / workspace identifier it expects. Keep the call *shape*, parameters, and ordering as
> written.

> Apply the acquisition principle from **[source-acquisition.md](source-acquisition.md)** to every
> fetch here (attempt best method first, fall back in order, never silently skip, guide the user
> through any auth gate, retry). The honesty layer under it — only mark a source "read" with
> evidence — is **REQUIRED: superpowers:verification-before-completion**.

## Step 3 — Fetch from the tracker (all in parallel)

Fire all three calls in one message batch.

**Call 1 — Main ticket:**
```
mcp__tracker__get_issue
  cloudId:               "<your-tracker-cloud-id>"
  issueIdOrKey:          "<ticket>"
  responseContentFormat: "markdown"
  fields:                ["summary", "description", "issuetype", "status", "assignee",
                          "labels", "parent", "subtasks", "components", "fixVersions",
                          "comment", "attachment", "issuelinks", "priority",
                          "customfield_ac", "customfield_epiclink", "customfield_sprint"]
```

> **Why these fields:**
> - `customfield_ac` — the PRIMARY Acceptance Criteria field in this tracker instance. Missing it usually means missing every AC. (Step 4 also checks the description's AC / Expected-Result sections — both sources count.)
> - `customfield_epiclink` (Epic Link) and `parent` — both point at the epic; use whichever is set.
> - `customfield_sprint` (Sprint), `subtasks`, `components` — downward/scheduling context the curated list used to drop. `subtasks` are child issues to read like dependencies; `components` can route repos.

> **Custom-field discovery (don't assume the curated list is complete).** The curated list above
> can still miss a project-specific field (design link, QA notes, dev estimate, a second AC field).
> Once per ticket, do **one** discovery fetch with `fields: ["*all"]`, parse it with `node`/PowerShell
> (it will likely save to a tool-result file — that's fine), and scan for any **non-null `customfield_*`**
> not already covered. If one holds real context (a URL, a spec, a note), read it and fold it into the
> understanding. List any you intentionally ignore so the omission is visible.

**Call 2 — Remote links (wiki pages, MRs, external deps):**
```
mcp__tracker__get_issue_remote_links
  cloudId:      "<your-tracker-cloud-id>"
  issueIdOrKey: "<ticket>"
```

**Call 3 — Epic/parent** (only if `parent.key` exists — skip entirely if no parent):
```
mcp__tracker__get_issue
  cloudId:               "<your-tracker-cloud-id>"
  issueIdOrKey:          "<parent.key>"
  responseContentFormat: "markdown"
  fields:                ["summary", "description", "comment", "attachment", "issuelinks",
                          "status", "labels"]
```

**Comment pagination check:** after receiving the main ticket response, check if `comment.total > comment.comments.length`. If so, the comment list was truncated — log a warning and fetch the remaining comments via the tracker's REST comments endpoint (paged with `startAt`; the MCP issue fetch has no comment-paging parameter, and a re-fetch via the tracker's query language returns the same truncated list):
```bash
# creds: same $HOME/.tracker-creds used by fetch-attachment.sh (email=/token=/host=)
EMAIL=$(sed -n 's/^email=//p' "$HOME/.tracker-creds" | tr -d '\r'); TOKEN=$(sed -n 's/^token=//p' "$HOME/.tracker-creds" | tr -d '\r')
HOST=$(sed -n 's/^host=//p' "$HOME/.tracker-creds" | tr -d '\r')
curl -sf -u "$EMAIL:$TOKEN" "https://$HOST/rest/api/3/issue/<ticket>/comment?startAt=<N>&maxResults=50" -o "$WORKSPACE_ROOT/<ticket>.comments.json"
# then parse with node -e (never jq) and delete the temp file
```

**After fetching, immediately read and record:**
- Every comment on the main ticket — author, date, full text. Do not summarise or skip any.
- Every attachment — name, type, and full description of content (for images: describe every visible element; for documents: note filename and what they specify).

Decisions, scope changes, and AC refinements are often in the **last few comments**, not the description. Missing a comment means missing context that will cause wrong implementation.

## Step 3b — Fetch linked wiki pages (do this — they are readable)

Wiki pages **can** be read directly — unlike attachment binaries — so do not leave them as an
"unverified" gap. After the batch above, scan **three** places for wiki links and fetch each one:

1. **Remote links** (Call 2) — entries whose URL contains `/wiki/`.
2. **The main ticket `description`** — inline links and `smartlink` nodes pointing at `.../wiki/spaces/.../pages/<id>/...`.
3. **The epic `description` + comments** (Call 3) — the spec page is most often linked from the epic, not the child ticket.

For each unique wiki URL, extract the page id and fetch the body:

```
mcp__tracker__get_wiki_page
  cloudId:       "<your-tracker-cloud-id>"
  pageId:        "<id>"          # the numeric id in /wiki/spaces/<SPACE>/pages/<id>/<slug>,
                                 # OR the tiny-link code from /wiki/x/<code> URLs
  contentFormat: "markdown"
```

- **pageId extraction:** from `https://…/wiki/spaces/<SPACE>/pages/3716284420/Title` the id is `3716284420`. For `…/wiki/x/Fc1bBw` pass the tiny code `Fc1bBw` as `pageId`.
- Read the page body in full — these pages routinely hold the **field/validation contract** (required fields, error codes, KPI/cost mappings) that the ACs only allude to. Treat anything load-bearing as part of the spec.
- If a page genuinely can't be fetched (permission error / deleted), THEN it becomes a Step 7b gap — but only after you tried.
- Record per page: "Read wiki page '<title>' (id <id>)." in the reading audit.

## Step 3c — External design / mockup links

Scan the ticket + epic for **external** links that carry design intent — design tools, prototype apps,
screen recordings, whiteboards, cloud docs/drives, etc. For a **UI ticket the interactive mockup is the primary visual
spec**, so it must not pass unexamined:

- Try `WebFetch` on the URL. For a static doc this may work.
- **Set expectations honestly:** most design tools / prototype apps / whiteboards are JavaScript SPAs — `WebFetch` returns an empty
  app shell, not the rendered design, and many are auth/token-gated. When the fetch yields nothing
  usable, **say so** and ask the user to share screenshots of the relevant screens (or walk you
  through them). Do not silently treat an unreadable mockup as "covered."
- Record the outcome (`read` / `SPA — not renderable` / `auth-gated`) and carry any unreadable mockup
  into the Step 7b.2 gap list.

## Step 3d — Read attachments (attempt the authenticated download, then Read the bytes)

Attachment **metadata** comes back in the `attachment` field (filename, mimeType, id, author, date).
Attachment **binaries** are auth-gated — but "auth-gated" is not "give up." Per the acquisition
principle, **attempt the download first**; only ask the user if every method fails.

For **each** attachment whose content matters (images/mockups/specs — i.e. nearly all), in order:

1. **Authenticated download** via the helper (uses an API token; the token is read from env/file and
   never printed). Save into the ticket's tmp dir, then **Read the file** so the image is actually seen:
   ```bash
   bash "$WORKSPACE_ROOT/.claude/scripts/fetch-attachment.sh" <attachmentId> "$WORKSPACE_ROOT/.claude/tickets/.att/<ticket>/<filename>"
   ```
   - `OK|<path>` →
     - **`mimeType` starts with `video/`** → the Read tool always fails on video binaries ("cannot
       read binary files") — don't attempt it. Check for `ffmpeg` first:
       ```bash
       command -v ffmpeg
       ```
       - **Present** → extract frames at a fixed interval and Read each as an image:
         ```bash
         mkdir -p "$WORKSPACE_ROOT/.claude/tickets/.att/<ticket>/frames"
         ffmpeg -i "<path>" -vf "fps=1/3,scale=1280:-1" \
           "$WORKSPACE_ROOT/.claude/tickets/.att/<ticket>/frames/t_%03d.png" -hide_banner -loglevel error
         ```
         (3-second spacing keeps a typical <2min screen recording to a reviewable frame count; widen
         the interval for a longer recording so the total stays roughly under 20 frames.) **Read every
         frame in order** and describe the UI state changes chronologically, noting which frame
         evidences which repro step. Frames only capture *visual* state at sampled instants — not
         motion between them, not audio, and if the interval undersamples a specific moment the video
         may still leave a gap. In particular, **check whether the last frame actually reaches the
         outcome the ticket text describes**: a short recording can end mid-repro (e.g. right after
         the setup steps, before the step that shows the actual bug) — if the last frame's timestamp
         is close to the video's total duration (`ffmpeg -i <path>` reports `Duration:`) and still
         hasn't shown the described outcome, say so explicitly rather than assuming the video covers
         it. Mark the attachment **read** (cite which frames support which claims) and drop it from
         the gap list unless that duration check found a real hole — in which case it's a **gap**, not
         a read: log it under 7b.2 with the specific detail the video didn't reach. Delete the
         extracted frames afterward (`rm -rf` the `frames/` dir) — `.att/` is scratch.
       - **Absent** → this is the one-time setup case, same shape as the `NOAUTH` case below: tell the
         user _"I can read video attachments if `ffmpeg` is installed — this is normally handled once
         per machine by `/setup`; if that was skipped, run `winget install --id Gyan.FFmpeg -e
         --source winget` (Windows) / `brew install ffmpeg` (macOS) / `apt-get install ffmpeg` (Linux)
         yourself, then let me know and I'll retry."_ If they install it, retry this attachment. If
         they decline or it's not feasible right now, fall through to the gap path: mark **NOT READ ✗**
         with reason "video binary, ffmpeg not available", then per
         **[coverage-and-gaps.md](coverage-and-gaps.md)** evaluate whether the ticket's own text
         (repro steps, Actual/Expected Result, comments) already narrates the same content, and
         record the resulting criticality (LOW if fully redundant with text already read, HIGH if the
         video is the only source for some claim) so the gap list in 7b.2 carries a real
         recommendation, not just a flat "unread."
     - **Otherwise** (image/PDF/etc.) → **Read `<path>`** with the Read tool (it renders images / reads
       PDFs). Describe every visible UI element, label, and value. Mark the attachment **read** and
       drop it from the gap list.
   - `NOAUTH|…` → no token configured yet → **run the one-time setup, then retry the download.** Walk
     the user through it (this enables auto-reading of attachments for *every* future ticket):
     1. Create a token in your tracker's account security / API-tokens settings.
     2. Store + validate it. The user runs this **themselves via the `!` prefix** so the secret stays
        in their shell, not in a tool call (the script writes `~/.tracker-creds` `chmod 600` and
        never echoes the token):
        ```
        !  TRACKER_EMAIL=<you@example.com> TRACKER_API_TOKEN=<token> bash "$WORKSPACE_ROOT/.claude/scripts/setup-tracker-token.sh"
        ```
        - `OK|<name>|<host>` → token works → **re-run `fetch-attachment.sh`** for every attachment, then Read each.
        - `BADAUTH|<code>|…` → tell the user the validation code and have them recheck the token, then rerun.
     3. If the user declines setup, fall back to step 2 (paste).
   - `HTTP_<code>|…` → creds present but refused (401 bad/expired token, 403 no access to that issue).
     Report the code, then fall back to step 2.
2. **Ask the user** (fallback only): list `filename · mimeType · author · date`, give the browse URL
   `https://<your-tracker-host>/browse/<ticket>`, and ask them to **paste the image** (or
   `! start "<browse-url>"`). If they paste it, Read it and drop it from the gap list.

> The `.att/` download dir is scratch — it lives under `.claude/tickets/`, which is outside any git
> repo. Do not commit downloaded binaries.

## Parsing tool-result JSON — prefer `node -e`, not `jq`, not PowerShell property chains

When a large MCP response (e.g. a tracker issue) is saved to a tool-result file and you need to pull
fields out of it, parse it with `node -e` (via the Bash tool). **`jq` is not installed** in Git Bash
on Windows dev machines and fails with `command not found`.

**Prefer `node -e` over PowerShell for this.** PowerShell `ConvertFrom-Json` works, but drilling into
nested fields needs property-chain indexing (`$json.issues.nodes[0].fields...`) and often string
interpolation with subexpressions (`"Total: $($comments.Count)"`) — Claude Code's PowerShell command
classifier flags both ("Command invokes .NET methods", "Command contains subexpressions $()") as
their own always-ask categories, independent of any `permissions.allow` rule, the same way Bash's
exec-wrapper commands (`watch`, `find -exec`) can't be auto-approved by a prefix rule either. So a
one-liner drilling into 2-3 fields can prompt 2-3 separate times. `node -e` runs through the Bash
tool instead, which the lifecycle's default-allow hook already covers end-to-end — no per-field
prompts. Only fall back to PowerShell if `node` is somehow unavailable (it should always be present).

**Parse to stdout — never write into `.claude/**` from inline node.** The parse exists to bring
fields into context, so print them. Do **not** `fs.writeFileSync`/`mkdir -p` into `.claude/…`
(e.g. saving a parsed epic description under `.att/`) — a dot-dir write target visible in a Bash
command trips Claude Code's sensitive-file guard and prompts, the exact prompt the bash helpers
exist to avoid. Durable content has designated homes: structured facts → state file via
`save-state.sh`; decisions → `append-journal.sh`; attachment binaries → `fetch-attachment.sh`
(the only writer of `.att/`). Parsed tracker text needs no file at all — it lives in context.
