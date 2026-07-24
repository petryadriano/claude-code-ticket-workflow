#!/usr/bin/env node
// PreToolUse hook — the single authoritative gatekeeper for the lifecycle. The contract is
// "run everything end-to-end, stop ONLY at gates", so this is a DEFAULT-ALLOW + GATE-LIST model:
// it auto-approves the routine work and returns `permissionDecision: "ask"` ONLY for the genuine
// gates (destructive shell + OUTBOUND writes). A hook decision overrides the settings allow/ask
// lists, so it is robust where an allow-list is fragile — it does not depend on enumerating every
// tool, on the exact MCP server id, or on a workspace's settings being perfectly in sync.
//
// Matcher (settings): Bash|PowerShell|Read|Glob|Grep|LS|NotebookRead|WebFetch|WebSearch|mcp__.*  —
// note the `mcp__.*` is server-AGNOSTIC: it matches every MCP tool whatever the server is named, so
// a connector whose id differs from the one in the allow-list is still governed here. Dispatch:
//
//   • Bash/PowerShell — auto-allow, except the destructive/outbound DENYLIST below -> ASK. Both
//     shells get the SAME checks (git danger, process-kill, push-branch gate) plus a shell-specific
//     non-git check (rm/chmod/sudo for Bash; Remove-Item/disk-tool for PowerShell) — a command must
//     not be able to escape the denylist just by choosing the other shell tool. (Prior gap, fixed:
//     PowerShell was entirely absent from the matcher, and `settings.json` wildcard-allows
//     `PowerShell(git *)`/`PowerShell(Remove-Item *)`/`PowerShell(Stop-Process *)`, so every check
//     below had a zero-prompt bypass simply by asking for PowerShell instead of Bash.)
//
//   • Read/Glob/Grep/LS/NotebookRead — auto-allow inspection whose target (after resolving links)
//     is inside the workspace, the linked standards clone, OR a SIBLING workspace (one that
//     carries its own `.claude/standards-root` recording the SAME standards clone as this one),
//     else DEFER. WHY (standards clone): /setup links `.claude/skills` and `.claude/scripts` into
//     the workspace as a junction/symlink whose REAL target is the standards clone. Claude Code
//     resolves the link to its real path before its directory-scope gate, so reading a skill
//     support file (tracker-fetch-procedures.md, …) is an OUT-OF-WORKSPACE read that the
//     workspace-relative `Read(**)` rule cannot match and that `additionalDirectories` only grants
//     ACCESS to (not auto-approval) — so it would prompt "allow reading from <dir>" mid-flow.
//     WHY (sibling workspace): understand-ticket, implement-ticket, and complete-ticket all glance
//     at sibling workspaces by design — ticket state (`FOUND <ticket> in: $d`), sibling
//     journals, prior specs/fixtures (`e2e/tests`) — so this is routine data-gathering, not an
//     edge case, and prompting on it every time defeats the "stops only at gates" contract. The
//     `standards-root` marker is the SAME trust anchor already used for the standards-clone check,
//     so this only recognizes directories provisioned by the same `/setup` runs on this machine —
//     it does not open up arbitrary filesystem reads. Out-of-tree reads with no matching marker
//     (e.g. secrets under $HOME, an unrelated repo) still DEFER.
//
//   • WebFetch/WebSearch — auto-allow (read-only lookups against the tracker/Git host/wiki/docs).
//
//   • mcp__* — auto-allow READS/QUERIES (get*/search*/fetch/list*/lookup*/… — server-agnostic),
//     and DEFER everything else. The DEFER is deliberate: an outbound MCP WRITE (open an MR, create/
//     edit/transition a tracker issue, post a comment) is a real GATE, so it falls through to the
//     settings `ask` list / the default prompt and STOPS. Unknown/unclassified MCP tools also DEFER
//     (fail-closed) rather than auto-run, so a new write-shaped tool can never slip through allowed.
//
// FAIL-DANGER caveat (be honest): in default-allow mode the risky direction is a *missed* Bash
// denylist entry (a novel destructive command would auto-run). The denylist covers the common
// dangerous/external shapes; it is not a proof of safety. MCP is the safer direction — it fails
// CLOSED (unknown -> DEFER -> prompt). This is the trade-off the "stops only at gates" model accepts.
//
// The shape checks run on a QUOTE-MASKED copy of the command (see maskQuoted): the contents of a
// multi-word quoted span (a commit message, a journal note, an echo/Write-Output line) are DATA,
// not command tokens, so they no longer trip the denylist — this fixed a real class of spurious
// gates where a note that merely SAID "kill …"/"git push" was blocked. The only inspection this
// gives up is a whole command handed to a nested interpreter (`bash -c "rm -rf /"`), which was
// already the accepted lexical-matching ceiling below — masking widens nothing reliably covered.
//
// Denylisted -> ASK (still prompts, Bash AND PowerShell):
//   • git push (any, incl. --force)            • git reset --hard/--keep      • git clean
//   • git branch -m/-M/-f (rename/force; -d/-D DELETE allows) • git tag -d      • git filter-branch/-repo
//   • git stash drop/clear (discard work; pop/apply/push ALLOW) • git checkout . / -- . / -f • git restore . (whole tree)
//   • git remote add/remove/set-url/rename      • git gc --prune/--aggressive  • git worktree remove/add/prune
//   • git -c alias.*=... (inline alias def — the aliased token can expand to anything, incl.
//     `push --force`; no way to know what without reading git config, so it's flagged outright)
//   • rm -r/-rf, Remove-Item -Recurse (recursive delete) • sudo                • chmod/chown -R
//   • curl|wget|Invoke-WebRequest … | sh/bash/iex/Invoke-Expression or BARE node/python (stdin
//     executed; `node -e`/`python -c` inline-program data-parses are allowed)
//   • dd/mkfs/fdisk/diskpart, Format-Volume/Clear-Disk/Initialize-Disk  • writes to /dev/disk
//   • kill/taskkill/pkill/killall/Stop-Process targeted by NAME rather than a literal PID/-Id (a
//     name-based kill can hit the user's own running apps — this is the exact shape of a real past
//     incident, a broad Stop-Process closing the user's browser with unsaved work)
//   • shell writes to the safety config (lifecycle-autoapprove / .claude/settings) • forkbomb
// A `git`/wrapped-git segment is recognised through common wrapper prefixes (`env git …`,
// `command git …`, `(git …)`) — a NESTED shell invocation (`bash -c "git push --force"`,
// `powershell -Command "..."`) remains a structural ceiling of lexical matching, not caught here.
// Everything else (builds, tests, git status/log/diff/branch-list/add/commit/checkout-branch/
// merge/fetch/pull, targeted `git checkout <ref> -- <paths>` / `git checkout -- <path>` restores,
// targeted `git restore <path>`, a kill/Stop-Process by literal PID/-Id, state-file helpers, file
// ops) -> ALLOW.
//
// push-branch.sh GATE: a call to this wrapper script must reflect an implementation-complete
// ticket state (push-ticket's own REVIEW-mode lock: build_passed/tests_passed/self_review), and a
// --force call (an amend/rewrite past the first push) must additionally reflect a recorded
// review-push or evidence approval. This is the same discipline push-ticket's SKILL.md describes
// in prose; enforcing it here means hand-rolling push-branch.sh calls outside the skill's own
// steps can no longer silently skip it. Never a silent pass-through on failure: an unresolved
// ticket ID or an unreadable/missing state file -> ASK, with the reason named — see
// checkPushBranchGate below.

import process from 'process'
import fs from 'fs'
import os from 'os'
import path from 'path'
import { spawnSync } from 'child_process'
import { fileURLToPath } from 'url'

const READ_TOOLS = new Set(['Read', 'NotebookRead', 'Glob', 'Grep', 'LS'])

function readStdin () {
  return new Promise((resolve) => {
    let data = ''
    process.stdin.setEncoding('utf8')
    process.stdin.on('data', (chunk) => { data += chunk })
    process.stdin.on('end', () => resolve(data))
  })
}

const ASK = (reason) => {
  console.log(JSON.stringify({
    hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'ask', permissionDecisionReason: reason }
  }))
  process.exit(0)
}
const ALLOW = (reason) => {
  console.log(JSON.stringify({
    hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'allow', permissionDecisionReason: reason }
  }))
  process.exit(0)
}
// DEFER = emit nothing → normal permission handling (settings allow-list, then a prompt) applies.
const DEFER = () => process.exit(0)

// ── Mask the CONTENTS of multi-word quoted spans before the shape-based denylists run ──
// A quoted, multi-word span is DATA passed as a single argument — a commit message, a journal
// note, an echo/Write-Output progress line, a log message — NOT an executable command token. It
// must not trip the kill/git/rm/etc. shape checks: round-2 field reports had `append-journal.sh …
// NOTE "…MUST kill the actual :port owner…"` and `Write-Output "=== :5310 after kill ==="` both
// ASK because the literal text "kill " inside the quotes matched the bash-kill regex, and every
// real kill in that same command used a literal -Id. Masking replaces such spans with an empty
// placeholder ("_" / '_') so the shapes can only match ACTUAL command tokens.
//
// Only MULTI-WORD spans (those containing whitespace) are masked. Single-token quoted spans are
// left intact on purpose: that preserves the round-2 quoted-FLAG detections (`rm "-rf" dir`,
// `git … "--hard"`) and the `--branch "$B"` capture, none of which contain a space. The one thing
// this stops inspecting — a whole command handed to a nested interpreter, `bash -c "rm -rf /"` —
// is ALREADY the accepted lexical-matching ceiling documented in the header (a nested shell
// defeats every check in this file by construction), so masking widens nothing that was reliably
// covered before. As a bonus it also neutralises a `;`/`|`/`&&` sitting INSIDE a multi-word quoted
// string, which previously mis-split the command into bogus segments.
function maskQuoted (s) {
  const mask = (m) => (/\s/.test(m.slice(1, -1)) ? m[0] + '_' + m[0] : m)
  return s.replace(/"[^"]*"/g, mask).replace(/'[^']*'/g, mask)
}

// ── Mask heredoc BODIES — they are file CONTENT, not commands ──
// Round-4 field report: a coder sub-agent writing a probe program via `cat > f <<'EOF' … EOF` was
// gated with "disk tool" because the file body contained a date-format string like
// `"yyyy-mm-dd"` — the `dd` inside it. A heredoc body is data by definition; without masking,
// every script/program written through a heredoc feeds its whole body into the shape checks (and
// each body line becomes a bogus "segment" for the per-segment git/kill scans).
// The one executable thing inside a heredoc is expansion under an UNQUOTED delimiter
// (`<<EOF` — `$(…)`/backticks still run when the heredoc is fed to the command), so those spans
// are extracted and kept visible for the scanners; a QUOTED delimiter (`<<'EOF'`) expands
// nothing and masks fully. The delimiter's own line (e.g. a trailing `> file` redirect) is
// preserved — the settings-write guard must still see where the heredoc lands. An unterminated
// heredoc stays unmasked (fail toward a spurious ask, never toward hiding a real command).
function maskHeredocs (s) {
  return s.replace(/<<-?\s*(["']?)(\w+)\1([^\n]*)\n([\s\S]*?)\n\s*\2(?=[\s;)]|$)/g, (m, q, delim, rest, body) => {
    if (q) { return `<<${delim}${rest} __HEREDOC_DATA__` }
    // Unwrap each substitution and emit it on its OWN line so the per-segment scanners see it as
    // a command (an inline `$(…)` mid-segment is invisible to segment-leading checks — the known
    // lexical ceiling; here the extraction lets heredoc substitutions do better than that).
    const live = (body.match(/\$\([^)]*\)|`[^`]*`/g) || [])
      .map((x) => x.replace(/^\$\(|\)$/g, '').replace(/^`|`$/g, ''))
      .join('\n')
    return `<<${delim}${rest} __HEREDOC_DATA__${live ? '\n' + live : ''}`
  })
}

// ── Bash: whole-command non-git danger checks (operate on the normalised command string) ──
// The quoted-flag form (`rm "-rf" dir`) is caught below — round-2 audit found the original regex
// required the flag unquoted and adjacent. A flag hidden behind variable expansion
// (`FLAGS="-rf"; rm $FLAGS dir`) is NOT caught and can't be by lexical matching — the actual flag
// value isn't present in the command string at the point `rm` runs. Same accepted ceiling as
// nested shell invocation (see stripCommandWrapper) — named here rather than left unaddressed.
// Recursive rm of a KNOWN SCRATCH DIR is internal plumbing, not a gate (field report 2026-07-20:
// `rm -rf TestResults` before a fresh `<test command>` prompted mid-verify for zero protective
// value — the lifecycle must ASK only at destructive/outbound stops). ALLOW only when EVERY rm
// target is a RELATIVE path (no drive/root prefix, no '..', no glob, no $var) whose last segment
// is a rebuildable output dir. Anything else — absolute paths, parent escapes, wildcards,
// variables, real source dirs — still asks. (PowerShell's Remove-Item check stays strict; that
// asymmetry can only cause an extra prompt, never an escape.)
const SCRATCH_DIR = /^(?:TestResults|test-results(?:-[\w.-]+)?|testResults|playwright-report|allure-results|allure-report|test-reports?|testReports|bin|obj|dist|out|coverage|node_modules|build|\.next|\.turbo|tmp|temp|logs?)$/i
function rmScratchOnly (cmd) {
  // Two scratch shapes ALLOW: (a) a RELATIVE path whose last segment is a rebuildable output dir
  // (SCRATCH_DIR above); (b) an ABSOLUTE path inside the Claude temp zone (os.tmpdir()/claude —
  // the same trust zone handleRead uses): session scratchpads are BUILT to be recursively cleaned,
  // and gating `rm -rf "$SCRATCH/probe"` mid-implement is a spurious stop (round-4 field report).
  // A `$VAR`-prefixed target is resolved against a literal `VAR="value"` assignment in the SAME
  // command (same trick as checkPushBranchGate's --branch "$B"); unresolvable → not scratch → ask.
  const claudeTmp = norm(realResolve(path.join(os.tmpdir(), 'claude')))
  const resolveVar = (t) => {
    const m = t.match(/^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?(\/.*)?$/)
    if (!m) { return t }
    const assignRe = new RegExp(`(?:^|[\\s;&|(])${m[1]}=(?:"([^"]*)"|'([^']*)'|([^\\s;&|)]+))`)
    const a = cmd.match(assignRe)
    const val = a && (a[1] || a[2] || a[3])
    return val ? val + (m[2] || '') : t
  }
  // Match each `rm` invocation's argument span (bounded by ; & | and NEWLINE so a second command
  // never bleeds in). Flags may come BEFORE or AFTER operands (GNU getopt permutes), so we don't
  // assume flag-first — every non-flag token in the span must be a scratch target.
  const invocations = [...cmd.matchAll(/\brm\s+([^;&|\n]*)/gi)]
  if (invocations.length === 0) { return false }
  return invocations.every(([, rest]) => {
    const targets = (rest || '').trim().split(/\s+/)
      .filter(t => t && !/^["']?-/.test(t) && !/[<>]/.test(t))   // drop flags + redirections
    if (targets.length === 0) { return false }
    return targets.every(t => {
      const clean = resolveVar(t.replace(/^["']|["']$/g, '').replace(/[\\/]+$/, ''))
      if (!clean || clean.includes('..') || /[*?$]/.test(clean)) { return false }
      if (/^[A-Za-z]:/.test(clean) || /^[\\/]/.test(clean)) {
        // Absolute: scratch ONLY inside the Claude temp zone (canonicalized — 8.3 short names
        // like ADRIAN~1 must compare equal to their long form). Everything else still asks.
        try { return within(realResolve(clean), claudeTmp) } catch { return false }
      }
      return SCRATCH_DIR.test(clean.split(/[\\/]/).pop())
    })
  })
}
function dangerousNonGit (cmd) {
  // Detect a recursive-rm flag ANYWHERE in the rm's argument span, not just adjacent to `rm`.
  // `rm /etc -rf` / `rm ../src --recursive` are valid (getopt permutes) and must be caught too —
  // the adjacent-only form let operand-first recursive deletes fall through to ALLOW.
  if (/\brm\b[^;&|\n]*(?:\s-[a-z]*r[a-z]*\b|\s--recursive\b|["']-[a-z]*r[a-z]*["'])/i.test(cmd)) {
    if (!rmScratchOnly(cmd)) { return 'recursive rm' }
  }
  if (/(^|[\s;&|(])sudo\b/i.test(cmd)) { return 'sudo' }
  // Piping a download into an interpreter: bare `node`/`python` EXECUTE stdin (remote code), so
  // they ask — but `node -e '<prog>'` / `python -c '<prog>'` run a fixed inline program and read
  // stdin as DATA (e.g. `curl … | node -e 'JSON.parse(...)'`), which is a legitimate parse, so
  // those are allowed. sh/bash/zsh/iex/powershell always execute stdin → always ask.
  if (/\b(?:curl|wget|iwr|invoke-webrequest)\b[^\n]*\|\s*(?:sh|bash|zsh|iex|powershell|node(?!\s+(?:-e|--eval)\b)|python3?(?!\s+-c\b))\b/i.test(cmd)) { return 'pipe remote content to a shell' }
  if (/\bchmod\s+-[a-z]*R/i.test(cmd) || /\bchown\s+-[a-z]*R/i.test(cmd)) { return 'recursive chmod/chown' }
  // Command-POSITION only (start of string/segment) — `\bdd\b` matched the `dd` in any
  // date-format string (`"yyyy-mm-dd"`: single-token quoted spans stay unmasked by design).
  // Wrapper-prefixed forms (`env dd …`) share the already-accepted lexical ceiling.
  if (/(?:^|[;&|(\n]\s*)(?:dd|mkfs(?:\.\w+)?|fdisk|diskpart)\b(?=\s|$)/i.test(cmd)) { return 'disk tool' }
  if (/>\s*\/dev\/(?:sd|nvme|disk|hd)/i.test(cmd)) { return 'write to raw disk' }
  // Deletes whose TARGETS never appear in the command string (external-review finding): `find`'s
  // -delete/-exec rm act on whatever the traversal matches, and `xargs rm` reads its victims from
  // stdin — neither can be scope-checked the way the `rm` rule above scope-checks its literal
  // arguments. `truncate` destroys content in place with nothing recognisable to key on but the
  // command itself. All three ASK.
  if (/(?:^|[;&|(\n]\s*)find\b[^;&|\n]*\s-(?:delete\b|exec\s+(?:rm|shred)\b)/i.test(cmd)) { return 'find -delete / -exec rm (targets picked by traversal, not visible in the command)' }
  if (/\bxargs\b[^;&|\n]*\b(?:rm|shred)\b/i.test(cmd)) { return 'xargs rm (delete targets come from stdin, invisible to inspection)' }
  if (/(?:^|[;&|(\n]\s*)truncate\b/i.test(cmd)) { return 'truncate (in-place data destruction)' }
  if (/(?:>>?|\btee\b|\bsed\s+-i|\brm\b|\bmv\b|\bcp\b)[^\n]*(?:lifecycle-autoapprove|\.claude\/settings)/i.test(cmd)) { return 'modifies the safety config' }
  if (/\(\s*\)\s*\{\s*:\s*\|\s*:/.test(cmd)) { return 'forkbomb' }
  return null
}

// ── PowerShell: whole-command non-git danger checks (mirrors dangerousNonGit for the other shell) ──
// Round-2 adversarial audit found the first pass too narrow: it only matched the literal
// `Remove-Item`/`Set-Content`/etc. cmdlet names, not their built-in ALIASES (`rm`/`ri`/`rd`/`del`/
// `erase` all resolve to Remove-Item; `sc` to Set-Content) — and required a pipe before `iex`, which
// a fileless downloader (`iex (New-Object Net.WebClient).DownloadString(...)`) never uses.
function dangerousPowerShellNonGit (cmd) {
  if (/\b(?:Remove-Item|rm|ri|rd|del|erase)\b[^\n]*-(?:Recurse\b|r\b)/i.test(cmd)) { return 'recursive delete (Remove-Item or an alias)' }
  if (/\b(?:Format-Volume|Clear-Disk|Initialize-Disk|diskpart)\b/i.test(cmd)) { return 'disk tool' }
  if (/\b(?:Invoke-WebRequest|Invoke-RestMethod|curl|iwr|wget)\b[^\n]*\|\s*(?:iex|Invoke-Expression)\b/i.test(cmd)) { return 'pipe remote content to iex' }
  if (/\b(?:iex|Invoke-Expression)\b/i.test(cmd) && /\b(?:WebClient|DownloadString|Invoke-WebRequest|Invoke-RestMethod|wget|curl|iwr)\b/i.test(cmd)) { return 'fileless remote-content execution via iex (no pipe needed to be dangerous)' }
  if (/(?:>>?|Set-Content|Add-Content|Remove-Item|Out-File|Copy-Item|Move-Item|Rename-Item|\bsc\b|\bri\b|\brm\b)[^\n]*(?:lifecycle-autoapprove|\.claude[\\/]settings)/i.test(cmd)) { return 'modifies the safety config' }
  // PowerShell twins of the Bash invisible-target deletes: a pipeline feeds Remove-Item its
  // victims (no -Recurse needed to bulk-delete), and Clear-Content is truncate by another name.
  if (/\b(?:Get-ChildItem|gci|ls|dir)\b[^\n]*\|[^\n]*\b(?:Remove-Item|ri|rd|del|erase|rm)\b/i.test(cmd)) { return 'piped bulk delete (targets are pipeline output, invisible to inspection)' }
  if (/\bClear-Content\b/i.test(cmd)) { return 'Clear-Content (in-place truncate)' }
  return null
}

// ── Shell-agnostic: process kill by NAME (vs. by literal PID/-Id) ──
// A name-based kill can hit a process this session never spawned — the user's own browser, IDE,
// or anything else running under that name — with no way for this check to know it was scoped.
// Only a literal numeric PID (Bash `kill`/`taskkill /PID`) or `-Id` (PowerShell `Stop-Process`) is
// narrow enough to auto-allow. (Real incident: a broad Stop-Process by name closed the user's
// browser mid-session with unsaved work — see the `never-broad-kill-processes` memory.)
//
// MUST be called PER-SEGMENT, never on the whole command string — round-2 audit found that a
// whole-string check lets an unrelated `-Id`/`/PID` token in a LATER, unrelated chained command
// (`Stop-Process -Name chrome; Get-Process -Id 4`) neutralize the check for the actual name-based
// kill earlier in the string. Includes `spps` (PowerShell's built-in alias for Stop-Process).
function dangerousProcessKill (cmd) {
  if (/\b(?:pkill|killall)\b/i.test(cmd)) { return 'name-based process kill (pkill/killall)' }
  if (/\btaskkill\b/i.test(cmd) && !/\/pid\b/i.test(cmd)) { return 'taskkill without /PID (name/image-based)' }
  if (/\bkill\s+(?!(?:-\w+\s+)*-?\d+\b)/i.test(cmd)) { return 'kill without a literal numeric PID' }
  if (/\b(?:Stop-Process|spps)\b/i.test(cmd) && !/-Id\b/i.test(cmd)) { return 'Stop-Process without -Id (name-based)' }
  return null
}

// Strip common wrapper prefixes so `env git push --force`, `command git push --force`,
// `exec git push --force`, `GIT_EDITOR=true git push --force` (a prefix that is itself
// pre-allowed by name in settings.json's `Bash(GIT_EDITOR=true git *)` grant — round-2 audit
// confirmed this exact combination reached the final ALLOW uncaught), `\git push --force`
// (backslash disables alias lookup, a known bypass idiom), and `(git push --force)` are all still
// recognised as a git command. This is plain lexical unwrapping, not a subshell parser — a NESTED
// shell invocation (`bash -c "git push --force"`, `powershell -Command "..."`) defeats it and
// every other check in this file by construction; that is a named, accepted ceiling of lexical
// matching, not a gap specific to this function.
function stripCommandWrapper (seg) {
  let s = seg.trim()
  let changed = true
  while (changed) {
    changed = false
    const parenWrapped = s.match(/^\(\s*([\s\S]*)\)\s*$/)
    if (parenWrapped) { s = parenWrapped[1].trim(); changed = true; continue }
    const cmdWrapped = s.match(/^(?:env|command|exec)\s+([\s\S]*)$/i)
    if (cmdWrapped) { s = cmdWrapped[1].trim(); changed = true; continue }
    const envAssign = s.match(/^[A-Za-z_][A-Za-z0-9_]*=(?:"[^"]*"|'[^']*'|\S*)\s+([\s\S]*)$/)
    if (envAssign) { s = envAssign[1].trim(); changed = true; continue }
    const backslashEscape = s.match(/^\\(git\b[\s\S]*)$/i)
    if (backslashEscape) { s = backslashEscape[1].trim(); changed = true }
  }
  return s
}

// ── Per-segment git danger check (shell-agnostic — `git` reads the same from Bash or PowerShell) ──
function dangerousGit (seg) {
  const m = seg.match(/^git\b\s*([\s\S]*)$/)
  if (!m) { return false }
  // An inline alias definition (`git -c alias.x=...` OR git's attached-value form `-calias.x=...`
  // with no space — round-2 audit confirmed git accepts both) can make an arbitrary subcommand
  // token expand to anything — including `push --force` — with no way to know what without
  // reading git config. Flag it outright rather than trying to resolve what it expands to.
  if (/-c\s*["']?alias\./i.test(m[1])) { return true }
  const QUOTED_OR_BARE = '(?:"[^"]*"|\'[^\']*\'|\\S+)'
  const prefixRe = new RegExp(
    `^(?:-C\\s+${QUOTED_OR_BARE}\\s+|-c\\s+${QUOTED_OR_BARE}\\s+|--no-pager\\s+|--paginate\\s+|-p\\s+|--git-dir=${QUOTED_OR_BARE}\\s+|--work-tree=${QUOTED_OR_BARE}\\s+)*`
  )
  const rest = m[1].replace(prefixRe, '')
  // Strip punctuation from BOTH ends of each token. Trailing: round-2 audit found that a
  // paren-wrapped segment chained with `&&` (`(cd /tmp && git reset --hard)`) splits into
  // `git reset --hard)`, and the stray `)` makes `args.includes('--hard')` fail against the
  // literal `'--hard)'`, silently passing a real `reset --hard`. Leading: round-3 audit found the
  // symmetric bypass — a QUOTED token (`git "push"`, `git reset "--hard"`) kept its opening quote
  // (`"push` / `"--hard`), fell to `default: return false`, and the entire denylist auto-ALLOWed
  // on mere quoting. maskQuoted deliberately leaves single-token quoted spans intact (they carry
  // flags, not data — see its comment), so the unquoting must happen here, at token level.
  const parts = rest.split(/\s+/).filter(Boolean).map(p => p.replace(/^["'(]+/, '').replace(/[);"']+$/, ''))
  const sub = parts[0]
  const args = parts.slice(1)
  if (!sub) { return false }
  switch (sub) {
    case 'push': return true
    case 'clean': return true
    case 'filter-branch': case 'filter-repo': return true
    case 'reset': return args.includes('--hard') || args.includes('--keep')
    // Local-branch DELETION (`-d`/`-D`/`--delete`) is lifecycle plumbing — it drops only a local
    // pointer, never committed work that also lives on origin (the routine case: cleanup after a
    // detached `checkout origin/<ref>`), so it ALLOWs. Only rename (`-m`/`-M`/`--move`) and force
    // reset of a branch ref (`--force`/`-f`, e.g. `branch -f <name> <commit>`) still gate.
    case 'branch': return args.some(a => ['-m', '-M', '--move', '--force', '-f'].includes(a))
    case 'tag': return args.some(a => ['-d', '--delete'].includes(a))
    // Only drop/clear DISCARD stashed work (data loss) → gate. push/pop/apply/list/show are
    // non-destructive lifecycle plumbing: `stash push` saves, and `pop`/`apply` RESTORE — on a
    // conflict they abort and preserve the stash, never silently clobbering uncommitted work — so
    // they ALLOW (routine e.g. in a stash-measure-pop sequence used to compare a build/lint
    // baseline before and after a change).
    case 'stash': return ['drop', 'clear'].includes(args[0])
    // Targeted file restores — `git checkout <ref> -- <paths>` and `git checkout -- <path>` — are
    // lifecycle plumbing (set specific files to a known state), so they ALLOW. Only a whole-working-tree
    // discard (`git checkout .` / `git checkout -- .`) or a force checkout (`-f` / `--force`) still prompts.
    case 'checkout': return args.includes('.') || args.includes('-f') || args.includes('--force')
    case 'restore': return !args.includes('--staged') && args.includes('.') // targeted `git restore <path>` is plumbing; only whole-tree `git restore .` prompts
    case 'gc': return args.includes('--prune') || args.includes('--aggressive')
    case 'remote': return ['add', 'remove', 'rm', 'set-url', 'rename'].includes(args[0])
    case 'worktree': return ['remove', 'add', 'prune'].includes(args[0])
    case 'update-ref': return true
    default: return false
  }
}

// ── push-branch.sh gate: verify implementation-complete + (on --force) an approval record. ──
// Deliberately never returns null on a lookup FAILURE — an unresolved ticket ID or an unreadable
// state file returns a reason string (-> ASK), same as a real gate violation. Only a genuine,
// positive pass (state read fine, flags actually true) returns null (-> no objection from this
// check). This is what "never skip silently" means here: a lookup problem is itself a reason to
// ask, not a reason to let the command through unexamined.
function checkPushBranchGate (normalised, projectDir) {
  if (!/push-branch\.sh/i.test(normalised)) { return null }

  // Resolve the ticket from the --branch ARGUMENT specifically, never by scanning the whole
  // command string — an explanatory comment or an unrelated ticket ID mentioned anywhere earlier
  // in a multi-line invocation must never be picked up instead of the branch actually being
  // pushed (e.g. a comment referencing an old, already-approved ticket sitting above the real
  // push-branch.sh call for a brand-new, unapproved one). No --branch value at all is itself a
  // reason to ask, not a reason to fall back to a full-string scan that reintroduces this risk.
  const branchArgMatch = normalised.match(/--branch[=\s]+["']?([^\s"'\\]+)/i)
  if (!branchArgMatch) {
    return 'push-branch.sh called without a recognisable --branch argument — cannot resolve which ticket is being pushed to verify the review/evidence gate'
  }

  // The --branch value is frequently a shell variable (`B=feature/PROJ-123_…; for r in …; do
  // push-branch.sh --repo "$r" --branch "$B" --force; done`) — a batch loop over repos. A literal
  // `$B` has no ticket ID in it, so without this it would ASK "no ticket ID" even though the branch
  // is fully determined. Resolve a simple `$B` / `${B}` reference against a LITERAL `NAME=value`
  // assignment (no command substitution) in the SAME command. Anything we cannot resolve this way
  // stays as the raw `$…` token and falls through to the ASK below — never a silent pass.
  let branchValue = branchArgMatch[1]
  const varRef = branchValue.match(/^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?$/)
  if (varRef) {
    const assignRe = new RegExp(`(?:^|[\\s;&|(])${varRef[1]}=(?:"([^"]*)"|'([^']*)'|([^\\s;&|)]+))`)
    const assignMatch = normalised.match(assignRe)
    const resolved = assignMatch && (assignMatch[1] || assignMatch[2] || assignMatch[3])
    if (resolved) { branchValue = resolved }
  }

  // Anchor to the START of the branch's basename (after any feature/bugfix/ prefix segment) —
  // never search anywhere within it. Every ticket branch convention puts the ticket ID first
  // (feature/PROJ-123_Verb_Title, PROJ-123-desc, bugfix/PROJ-123_Fix_X); a bare `\bPROJ-\d+/`
  // search would happily match a SECOND ticket ID embedded later in a title (round-2 audit:
  // `--branch feature/PROJ-999_PROJ-123_new_change` resolving to the wrong, possibly-approved
  // PROJ-999). No trailing \b on the digits: `_` counts as a word character, so `\d+\b` fails to
  // match "PROJ-123_Verb" (the MOST common shape) while matching "PROJ-123-desc" — \d+ is greedy
  // and self-terminating against any non-digit, so dropping the trailing boundary loses no precision.
  const branchBasename = branchValue.split('/').pop()
  const ticketMatch = branchBasename.match(/^PROJ-\d+/i)
  if (!ticketMatch) {
    return `push-branch.sh --branch "${branchArgMatch[1]}" has no ticket ID (PROJ-NNNN) at its start — cannot verify the review/evidence gate`
  }
  const ticket = ticketMatch[0].toUpperCase()

  const statePath = path.join(projectDir, '.claude', 'tickets', `${ticket}.json`)
  let state
  try {
    state = JSON.parse(fs.readFileSync(statePath, 'utf8'))
  } catch (e) {
    return `push-branch.sh for ${ticket}, but its ticket state (${statePath}) could not be read/parsed (${e.code || e.message}) — cannot verify the review/evidence gate`
  }

  const impl = state.implementation || {}
  if (!(impl.build_passed && impl.tests_passed && impl.self_review)) {
    return `${ticket}: implementation not marked complete in ticket state (build_passed/tests_passed/self_review) — push-ticket's REVIEW-mode lock requires this before any push`
  }

  if (/--force\b/.test(normalised)) {
    const approved = (state.review_push && state.review_push.approved === true) || impl.test_approved === true
    if (!approved) {
      return `${ticket}: force-push (an amend/rewrite past the first push) but neither review_push.approved nor implementation.test_approved is recorded — this is the exact pattern that let unreviewed code reach a remote branch before`
    }
  }

  return null
}

function handleBash (input) {
  const command = (input.tool_input && input.tool_input.command) || ''
  const normalised = command.replace(/\\/g, '/')
  // Mask heredoc bodies FIRST (file content, not commands — see maskHeredocs; also keeps a
  // body full of quotes from mispairing maskQuoted), then multi-word quoted DATA (see
  // maskQuoted). The push-branch gate deliberately runs on the UN-masked string — it needs the
  // literal --branch value to resolve the ticket.
  const masked = maskQuoted(maskHeredocs(normalised))

  const nonGit = dangerousNonGit(masked)
  if (nonGit) { ASK(`Denylisted: ${nonGit} — confirm before running`) }

  // Per-segment, not whole-string: an unrelated -Id/PID/numeric token in a LATER chained command
  // must never neutralize a name-based kill earlier in the same line (round-2 audit finding).
  const segments = masked.split(/\|\||&&|;|\||\n/).map(s => s.trim()).filter(Boolean)
  for (const seg of segments) {
    const killIssue = dangerousProcessKill(seg)
    if (killIssue) { ASK(`Denylisted: ${killIssue} — confirm before running (a name-based kill can hit the user's own apps, not just this session's)`) }
    const gitSeg = stripCommandWrapper(seg)
    if (/^git\b/.test(gitSeg) && dangerousGit(gitSeg)) {
      ASK('Denylisted git operation (push / reset --hard / clean / branch rename / … ) — confirm before running')
    }
  }

  const pushGateIssue = checkPushBranchGate(normalised, process.env.CLAUDE_PROJECT_DIR || process.cwd())
  if (pushGateIssue) { ASK(pushGateIssue) }

  ALLOW('Lifecycle default-allow (builds/tests/local-git/file ops); destructive & external actions still prompt')
}

// ── PowerShell: same contract as handleBash, PowerShell-shaped checks. Kept as a separate
// function (rather than branching inside handleBash) because the non-git denylist is genuinely
// shell-specific (Remove-Item vs rm, Stop-Process vs kill) while git/kill/push-branch detection is
// shared — this mirrors the split already used for the non-git checks. ──
function handlePowerShell (input) {
  const command = (input.tool_input && input.tool_input.command) || ''
  const normalised = command.replace(/\\/g, '/')
  // Mask multi-word quoted DATA (Write-Output "=== after kill ===", note/message args) so the
  // shape checks see only real command tokens — see maskQuoted and handleBash.
  const masked = maskQuoted(normalised)

  const nonGit = dangerousPowerShellNonGit(masked)
  if (nonGit) { ASK(`Denylisted: ${nonGit} — confirm before running`) }

  // git works identically invoked from PowerShell — same per-segment checks as Bash (per-segment,
  // not whole-string, for the same reason: see handleBash). PS 5.1 has no &&/|| chain operators,
  // but splitting on them anyway is harmless if a newer pwsh uses this hook.
  const segments = masked.split(/\|\||&&|;|\||\n/).map(s => s.trim()).filter(Boolean)
  for (const seg of segments) {
    const killIssue = dangerousProcessKill(seg)
    if (killIssue) { ASK(`Denylisted: ${killIssue} — confirm before running (a name-based kill can hit the user's own apps, not just this session's)`) }
    const gitSeg = stripCommandWrapper(seg)
    if (/^git\b/.test(gitSeg) && dangerousGit(gitSeg)) {
      ASK('Denylisted git operation (push / reset --hard / clean / branch rename / … ) — confirm before running')
    }
  }

  const pushGateIssue = checkPushBranchGate(normalised, process.env.CLAUDE_PROJECT_DIR || process.cwd())
  if (pushGateIssue) { ASK(pushGateIssue) }

  ALLOW('Lifecycle default-allow (builds/tests/local-git/file ops); destructive & external actions still prompt')
}

// ── Read tools: containment helpers ──
// Normalise for comparison: absolute, forward slashes, lowercased on Windows (NTFS is case-insensitive).
function norm (p) {
  let s = path.resolve(p).replace(/\\/g, '/').replace(/\/+$/, '')
  if (process.platform === 'win32') { s = s.toLowerCase() }
  return s
}

// Resolve links so a path reached THROUGH the linked .claude/skills surfaces its real target. Walk
// up to the nearest existing ancestor when the leaf does not exist yet, so we still compare a real path.
function realResolve (p) {
  let abs = path.resolve(p)
  let suffix = ''
  for (let i = 0; i < 64; i++) {
    try {
      // Native realpath canonicalises platform-specific path aliases (e.g. Windows 8.3 short
      // names) so both sides of a containment check compare in the same long form.
      const real = (fs.realpathSync.native || fs.realpathSync)(abs)
      return suffix ? path.join(real, suffix) : real
    } catch {
      const parent = path.dirname(abs)
      if (parent === abs) { return path.resolve(p) } // hit the root; use as-is
      suffix = suffix ? path.join(path.basename(abs), suffix) : path.basename(abs)
      abs = parent
    }
  }
  return path.resolve(p)
}

function within (child, parent) {
  if (!parent) { return false }
  const c = norm(child)
  const p = norm(parent)
  return c === p || c.startsWith(p + '/')
}

function handleRead (input) {
  const ti = input.tool_input || {}
  // Path field differs per tool. Read→file_path; Notebook→notebook_path; Glob/Grep/LS→optional path
  // (absent ⇒ the search base is the workspace cwd, which is in-scope).
  const raw = ti.file_path || ti.notebook_path || ti.path || ''
  const projectDir = process.env.CLAUDE_PROJECT_DIR || process.cwd()

  if (!raw) {
    if (input.tool_name === 'Glob' || input.tool_name === 'Grep' || input.tool_name === 'LS') {
      ALLOW('Inspection scoped to the workspace root')
    }
    DEFER()
  }

  const workspace = realResolve(projectDir)
  // Standards clone = the link target recorded at provision time. Its files are reached through the
  // workspace's .claude/skills | .claude/scripts links, so resolve to their real location.
  let standards = ''
  try {
    const recorded = fs.readFileSync(path.join(projectDir, '.claude', 'standards-root'), 'utf8').trim()
    if (recorded) { standards = realResolve(recorded) }
  } catch { /* no standards-root (non-workspace session) — workspace check still applies */ }

  // Claude's own temp root (session scratchpads, downloaded review artifacts) — resolved per
  // user/OS at runtime, so the zone is agnostic to who runs the flow and where temp lives.
  const claudeTmp = realResolve(path.join(os.tmpdir(), 'claude'))

  const target = realResolve(raw)
  if (within(target, workspace)) { ALLOW('Inspection inside the workspace') }
  if (within(target, standards)) { ALLOW('Inspection inside the linked standards clone (skills/scripts)') }
  if (within(target, claudeTmp)) { ALLOW('Inspection inside the Claude temp/scratchpad directory') }

  // Sibling workspace — the header documented this zone from day one; round-3 audit found it
  // was never implemented, so every by-design sibling read (ticket state, journals, prior specs)
  // DEFERred into a mid-flow prompt. Walk up from the target to the NEAREST directory carrying its
  // own `.claude/standards-root`; ALLOW only when it records the SAME standards clone as this
  // workspace (the /setup-written trust anchor). Nearest-marker-wins, then stop: a marker that
  // points elsewhere is a foreign workspace, not a rung to keep climbing past. No marker anywhere,
  // an unreadable/unresolvable marker, or no standards root in THIS session → fall through to
  // DEFER (fail-closed; a crash anywhere is caught by main() and also DEFERs).
  if (standards) {
    let dir = target
    for (let i = 0; i < 64; i++) {
      let raw = null
      try { raw = fs.readFileSync(path.join(dir, '.claude', 'standards-root'), 'utf8') } catch { /* no marker at this level — keep walking up */ }
      if (raw !== null) {
        // A marker file was found — this level DECIDES (nearest-marker-wins; never climb past it,
        // even when it is empty/corrupt). Trust it only when the directory also LOOKS provisioned
        // (the /setup-linked `.claude/skills` beside the marker) AND it records this session's
        // standards clone — a bare marker file dropped above a sensitive tree must not convert
        // that whole tree into an auto-allowed inspection zone (round-3 adversarial finding).
        try {
          const marker = raw.trim()
          if (marker &&
              fs.existsSync(path.join(dir, '.claude', 'skills')) &&
              norm(realResolve(marker)) === norm(standards)) {
            ALLOW('Inspection inside a sibling workspace (same standards clone)')
          }
        } catch { /* unresolvable marker → treat as foreign */ }
        break
      }
      const parent = path.dirname(dir)
      if (parent === dir) { break }
      dir = parent
    }
  }
  DEFER()
}

// ── MCP: allow reads/queries, gate (DEFER) writes/actions ──
// The method is the segment after the LAST `__` (e.g. mcp__tracker__get_issue → get_issue;
// mcp__git_host__get_merge_request_diffs → get_merge_request_diffs). We classify by the verb so
// it is server-agnostic AND future-proof: any new get*/search* tool auto-allows; any create/edit/
// post/… (an outbound GATE) DEFERs to the settings `ask` list / default prompt. Anything we cannot
// positively classify as a read DEFERs too (fail-closed — a write must never slip through).
const READ_VERB = /^(get|search|fetch|list|read|lookup|find|view|show|describe|count|resolve|semantic|getaccessible|getvisible)/i
function handleMcp (input) {
  const method = String(input.tool_name || '').split('__').pop() || ''
  if (READ_VERB.test(method)) { ALLOW('Lifecycle default-allow: MCP read/query (outbound writes still gate)') }
  DEFER() // writes/actions (create/edit/add/transition/post/manage/…) → fall through to the gate
}

async function main () {
  let input
  try {
    input = JSON.parse(await readStdin())
  } catch {
    DEFER()
  }
  if (!input) { DEFER() }

  const tool = input.tool_name || ''
  if (tool === 'Bash') { handleBash(input) }
  if (tool === 'PowerShell') { handlePowerShell(input) }
  if (READ_TOOLS.has(tool)) { handleRead(input) }
  if (tool === 'WebFetch' || tool === 'WebSearch') { ALLOW('Lifecycle default-allow: web read/lookup') }
  if (tool.startsWith('mcp__')) { handleMcp(input) }
  DEFER()
}

// ── Selftest: spawn this file against canned payloads and assert every decision ──
// WHY: main() swallows every crash into a silent exit-0 (fail-closed for the hook itself), which
// means a dead or mis-wired hook degrades SILENTLY to settings.json's broad allow rules — the
// external review's single-control-plane finding. This makes that failure mode visible: /setup
// and the SessionStart wiring run `--selftest --quiet`, so a session whose gates are down says so
// out loud instead of auto-approving quietly. Covers the denylist additions AND both sides of the
// push-gate × fast-pass crossing (the combined "approve to ship" records review_push.approved +
// implementation.test_approved — the gate must honor exactly that record, nothing less).
function selftest () {
  const quiet = process.argv.includes('--quiet')
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'hook-selftest-'))
  fs.mkdirSync(path.join(tmp, '.claude', 'tickets'), { recursive: true })
  fs.writeFileSync(path.join(tmp, '.claude', 'tickets', 'PROJ-111.json'), JSON.stringify({
    implementation: { build_passed: true, tests_passed: true, self_review: true, test_approved: true },
    review_push: { approved: true }
  }))
  fs.writeFileSync(path.join(tmp, '.claude', 'tickets', 'PROJ-222.json'), JSON.stringify({
    implementation: { build_passed: true, tests_passed: false, self_review: true }
  }))

  const cases = [
    ['Bash', 'git status', 'allow'],
    ['Bash', 'rm -rf src', 'ask'],
    ['Bash', "find . -name '*.tmp' -delete", 'ask'],
    ['Bash', 'ls *.log | xargs rm', 'ask'],
    ['Bash', 'truncate -s 0 important.db', 'ask'],
    ['Bash', 'git push --force origin main', 'ask'],
    ['Bash', 'bash .claude/scripts/push-branch.sh --repo api --branch feature/PROJ-111_Fix --force', 'allow'],
    ['Bash', 'bash .claude/scripts/push-branch.sh --repo api --branch feature/PROJ-222_Fix', 'ask'],
    ['PowerShell', 'Get-ChildItem *.log | Remove-Item', 'ask'],
    ['PowerShell', 'Clear-Content important.log', 'ask']
  ]
  let fails = 0
  for (const [tool, command, expected] of cases) {
    const r = spawnSync(process.execPath, [fileURLToPath(import.meta.url)], {
      input: JSON.stringify({ tool_name: tool, tool_input: { command } }),
      encoding: 'utf8',
      env: { ...process.env, CLAUDE_PROJECT_DIR: tmp }
    })
    let decision = 'defer'
    try { decision = JSON.parse(r.stdout).hookSpecificOutput.permissionDecision } catch { /* no output = defer */ }
    if (decision !== expected) {
      fails++
      console.log(`FAIL ${tool}: ${command} -> ${decision} (expected ${expected})`)
    } else if (!quiet) {
      console.log(`ok   ${tool}: ${command} -> ${decision}`)
    }
  }
  try { fs.rmSync(tmp, { recursive: true, force: true }) } catch { /* temp cleanup best-effort */ }
  if (fails) {
    console.log(`WARNING: autoapprove hook selftest FAILED (${fails}/${cases.length}) — the auto-approve control plane is not working as designed; only settings.json rules stand. Fix before trusting any gate.`)
    process.exit(1)
  }
  console.log(`autoapprove hook selftest: OK (${cases.length} checks)`)
  process.exit(0)
}

if (process.argv.includes('--selftest')) { selftest() } else { main().catch(() => process.exit(0)) }
