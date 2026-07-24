#!/usr/bin/env node
// sync-workspace-settings.mjs <settings.json> <standards-root>
//
// Idempotently brings a workspace's .claude/settings.json up to the standard the lifecycle needs,
// WITHOUT clobbering a developer's own grants. Safe to run on a freshly-copied template OR on a
// settings.json provisioned by an older /setup — it only ADDS what is missing. Used by
// provision-workspaces.sh for every workspace (new and existing), so re-running /setup repairs
// workspaces created before these fixes existed.
//
// Ensures:
//   1. permissions.additionalDirectories includes the standards clone (so the linked
//      .claude/skills | .claude/scripts, whose real target is that clone, are in read scope) AND the
//      workspaces root (the parent that holds ws1, ws2, ws3, …) so any workspace can read — and,
//      under the template's acceptEdits default, edit — its siblings during a cross-workspace task.
//   2. The PreToolUse default-allow hook (lifecycle-autoapprove.mjs) is wired with the matcher that
//      covers shell, inspection, web AND MCP tools — so the lifecycle stops only at gates, never on a
//      routine command or an internal skill read. Workspaces made before reads/MCP were covered have a
//      narrower matcher; this widens it in place.
//   2b. permissions.allow grants Skill invocation via a single bare `Skill` (collapsing any enumerated
//      `Skill(...)` entries). A skill INVOCATION is never itself a gate — the real gates (push, MR/tracker
//      writes, destructive shell) are enforced at the Bash/MCP layer by the hook — so enumerating each
//      lifecycle skill only created a recurring failure mode: add a new one (e.g. start-stack), forget
//      its allow entry, and the flow prompts mid-lifecycle instead of stopping only at gates. Bare
//      `Skill` removes that class and repairs workspaces provisioned before start-stack was added.
//   3. The read-only MCP tools allowed in settings.json are MIRRORED into settings.local.json.
//      WHY: for the claude.ai MCP connectors (tracker/Git host), a read rule sitting in the PROJECT
//      settings.json is NOT reliably honored — the same string only suppresses the prompt once it is
//      in settings.local.json (proven: Claude Code writes that exact form there on "don't ask again").
//      So we mirror the READ entries (never the writes — MR/tracker creation must keep gating) into the
//      local file, non-destructively. This is belt-and-suspenders with the hook's mcp__.* coverage.
//
// Prints a short status word to stdout; exits non-zero only on a real failure so the caller can WARN.

import fs from 'fs'
import path from 'path'

const [file, stdRoot] = process.argv.slice(2)
if (!file || !stdRoot) {
  console.error('usage: sync-workspace-settings.mjs <settings.json> <standards-root>')
  process.exit(2)
}

let json
try {
  json = JSON.parse(fs.readFileSync(file, 'utf8'))
} catch (e) {
  console.error(`cannot read/parse ${file}: ${e.message}`)
  process.exit(1)
}

let changed = false

// 1 — additionalDirectories: the standards clone (linked skills/scripts read scope) PLUS the
//     workspaces root, DERIVED from the settings path (<root>/<ws>/.claude/settings.json → <root>) so
//     it stays portable and never hardcodes an absolute path into the shared template. The root puts
//     every sibling workspace in scope (read + acceptEdits) for cross-workspace / submodule tasks.
const perms = (json.permissions = json.permissions || {})
const dirs = (perms.additionalDirectories = perms.additionalDirectories || [])
const wsRoot = path.dirname(path.dirname(path.dirname(path.resolve(file)))).replace(/\\/g, '/')
for (const scope of [stdRoot, wsRoot]) {
  if (scope && !dirs.includes(scope)) {
    dirs.push(scope)
    changed = true
  }
}

// 2 — PreToolUse hook (idempotent: keyed by the script basename in the command string)
// PowerShell is included: lifecycle-autoapprove.mjs's git/kill/push-branch-gate checks are
// shell-agnostic, and settings.json wildcard-allows PowerShell(git *)/Remove-Item */Stop-Process *
// — without this, every one of those checks had a zero-prompt bypass via the other shell tool.
const MATCHER = 'Bash|PowerShell|Read|Glob|Grep|LS|NotebookRead|WebFetch|WebSearch|mcp__.*'
const hooks = (json.hooks = json.hooks || {})
const pre = (hooks.PreToolUse = hooks.PreToolUse || [])
const entry = pre.find((e) =>
  (e.hooks || []).some((h) => typeof h.command === 'string' && h.command.includes('lifecycle-autoapprove')))

if (!entry) {
  pre.push({
    matcher: MATCHER,
    hooks: [{ type: 'command', command: 'node "$CLAUDE_PROJECT_DIR/.claude/scripts/lifecycle-autoapprove.mjs"' }]
  })
  changed = true
} else if (entry.matcher !== MATCHER) {
  // Older workspaces wired the hook for Bash only — widen it so inspection reads are covered too.
  entry.matcher = MATCHER
  changed = true
}

// 2b — collapse Skill(...) grants to a single bare `Skill` (see header). Idempotent: a no-op once the
// allow list already has exactly a bare `Skill` and no enumerated Skill(...) entries.
const allowList = Array.isArray(perms.allow) ? perms.allow : []
const filtered = allowList.filter((r) => typeof r !== 'string' || !/^Skill\(/.test(r))
if (!filtered.includes('Skill')) { filtered.push('Skill') }
if (filtered.length !== allowList.length || !allowList.includes('Skill')) {
  perms.allow = filtered
  changed = true
}

// 2c — e2e/.env + e2e/.login need EXPLICIT Edit/Write rules: `**` never matches a dot-prefixed
// path segment (the same trap that forced the .att rules), and the PreToolUse hook has no
// Edit/Write handler to rescue them — without these, the routine per-ticket `.env` edit
// (E2E_IMPERSONATE etc.) prompts mid-flow. Idempotent + additive, and it repairs workspaces
// provisioned before the template carried the rules (the template only stamps NEW workspaces).
const E2E_DOTFILE_RULES = ['Edit(e2e/.env)', 'Write(e2e/.env)', 'Edit(e2e/.login)', 'Write(e2e/.login)']
const allowNow = (perms.allow = Array.isArray(perms.allow) ? perms.allow : [])
for (const r of E2E_DOTFILE_RULES) {
  if (!allowNow.includes(r)) { allowNow.push(r); changed = true }
}

if (changed) {
  try {
    fs.writeFileSync(file, JSON.stringify(json, null, 2) + '\n')
  } catch (e) {
    console.error(`cannot write ${file}: ${e.message}`)
    process.exit(1)
  }
}

// 3 — mirror the READ-only MCP allow rules into settings.local.json (the file Claude Code reliably
// honors for claude.ai connectors). Reads only: settings.json's `allow` holds only read MCP tools
// (writes live in `ask`), so mirroring `allow`'s mcp__ entries copies reads and leaves writes gated.
//
// 3b — mirror SKILL grants into settings.local.json the same way, ENUMERATED per skill. Field
// report: a bare `Skill` in the PROJECT settings.json did NOT suppress the per-skill consent
// prompt ("Use skill start-stack?…") — the CLI records "don't ask again" as
// `Skill(<name>)` in settings.local.json, the same only-local-is-honored behavior already proven
// for the MCP connectors above. Enumerating from the workspace's ACTUAL .claude/skills directory
// (plus the stable superpowers set) means a newly added skill self-repairs on the next sync — no
// forgotten-grant class. A skill invocation is never itself a gate; the real gates stay at the
// Bash/MCP layer.
const SUPERPOWERS_SKILLS = [
  'superpowers:systematic-debugging', 'superpowers:verification-before-completion',
  'superpowers:writing-plans', 'superpowers:brainstorming', 'superpowers:test-driven-development',
  'superpowers:requesting-code-review', 'superpowers:receiving-code-review',
  'superpowers:executing-plans', 'superpowers:writing-skills',
  'superpowers:finishing-a-development-branch', 'superpowers:using-git-worktrees',
  'superpowers:subagent-driven-development', 'superpowers:dispatching-parallel-agents',
  'superpowers:using-superpowers'
]
function workspaceSkillGrants () {
  const grants = ['Skill']
  try {
    const skillsDir = path.join(path.dirname(path.resolve(file)), 'skills')
    for (const d of fs.readdirSync(skillsDir, { withFileTypes: true })) {
      if ((d.isDirectory() || d.isSymbolicLink()) && !d.name.startsWith('_') && !d.name.startsWith('.')) {
        grants.push(`Skill(${d.name})`)
      }
    }
  } catch { /* no skills dir → just the bare grant */ }
  for (const s of SUPERPOWERS_SKILLS) { grants.push(`Skill(${s})`) }
  return grants
}
const allow = Array.isArray(perms.allow) ? perms.allow : []
const mcpReads = allow.filter((r) => typeof r === 'string' && r.startsWith('mcp__'))
const localMirror = [...mcpReads, ...workspaceSkillGrants()]
let localChanged = false
const localFile = file.replace(/settings\.json$/, 'settings.local.json')
if (localMirror.length && localFile !== file) {
  let local = { permissions: { allow: [] } }
  try {
    local = JSON.parse(fs.readFileSync(localFile, 'utf8'))
  } catch { /* absent or unparseable → start fresh (we only ever ADD) */ }
  local.permissions = local.permissions || {}
  const la = (local.permissions.allow = Array.isArray(local.permissions.allow) ? local.permissions.allow : [])
  for (const r of localMirror) {
    if (!la.includes(r)) { la.push(r); localChanged = true }
  }
  if (localChanged) {
    try {
      fs.writeFileSync(localFile, JSON.stringify(local, null, 2) + '\n')
    } catch (e) {
      console.error(`cannot write ${localFile}: ${e.message}`)
      // settings.json may already be updated; report partial success rather than hard-failing.
    }
  }
}

console.log(changed || localChanged ? 'updated' : 'current')
