#!/usr/bin/env node
// Mechanical increment detector for /complete-ticket re-entry.
//
// Usage: node detect-increment.mjs <ticket> <ticket.json> [--root <WORKSPACE_ROOT>] [--mr <mr-notes.json>]
//   --mr: optional JSON of MR feedback — an array (or {notes:[...]}) of MR notes/discussions
//         ({created_at, resolved?, system?, author}). Feedback often lands ONLY in the MR, never
//         in the tracker — without this input a reviewer's change request is invisible to the detector.
//
// Reads the on-disk state (the "done-ledger") and a freshly-fetched tracker ticket JSON, and prints
// ONE verdict line the dispatcher routes on — so "is there new work since we last saved?" is a
// DETERMINISTIC check, never a judgment the model can skip (the exact miss that mishandled a
// shipped-ticket scope change and let a QA bounce be read as "just the last comment").
//
// Honesty rule: any lookup that fails (corrupt state, unreadable ticket JSON, missing saved_at)
// is an ERROR verdict — never a silent DONE/CONTINUE. Exit is always 0; the verdict is on stdout.
import fs from 'fs'
import path from 'path'

const argv = process.argv.slice(2)
const ticket = argv[0]
const ticketJsonPath = argv[1]
const rootIdx = argv.indexOf('--root')
const root = rootIdx > -1 ? argv[rootIdx + 1] : (process.env.WORKSPACE_ROOT || '.')
if (!ticket) { console.log('ERROR|missing <ticket> arg'); process.exit(0) }

const statePath = path.join(root, '.claude', 'tickets', `${ticket}.json`)
let state = null
if (fs.existsSync(statePath)) {
  try { state = JSON.parse(fs.readFileSync(statePath, 'utf8')) } catch (e) {
    // Corrupt state = interrupted write, NOT a fresh ticket — the dispatcher's corrupt-JSON
    // hard-stop owns this; a FRESH verdict here would silently restart an in-flight ticket.
    console.log(`ERROR|state file exists but is not valid JSON (${e.message}) — interrupted write; do NOT restart from scratch`)
    process.exit(0)
  }
}

if (!state) {
  console.log('FRESH|no state file — run the full lifecycle from understand-ticket')
  process.exit(0)
}

// ── Signals are computed UNCONDITIONALLY (even mid-flow): a resume must not mask new material. ──
let ticketJson = null
try { ticketJson = JSON.parse(fs.readFileSync(ticketJsonPath, 'utf8')) } catch {}
// Accept a raw issue object, the connector's nested shape, or a single-issue wrapper.
const issue = ticketJson && (ticketJson.fields ? ticketJson : (ticketJson.issues?.nodes?.[0] || ticketJson.issue || null))
const fields = issue?.fields || null
if (!fields) {
  console.log('ERROR|ticket json missing or unparseable (no issue.fields) — re-fetch before routing; never assume "no updates" from a failed lookup')
  process.exit(0)
}

const savedAt = state.saved_at && !isNaN(Date.parse(state.saved_at)) ? Date.parse(state.saved_at) : null
const phase = state.phase || 'unknown'
if (!savedAt && phase !== 'unknown') {
  console.log(`ERROR|state has phase "${phase}" but no valid saved_at — cannot compute what is new; inspect the state file`)
  process.exit(0)
}
const done = phase === 'shipped'   // "merged" is recorded inside the state when known
const signals = []

// 1. New comments / attachments since we last saved — the robust QA-bounce / added-scope signal.
if (savedAt && Array.isArray(fields.comment?.comments)) {
  const fresh = fields.comment.comments.filter(c => Date.parse(c.updated || c.created) > savedAt)
  if (fresh.length) {
    signals.push(`${fresh.length} new comment(s) since saved_at (latest: ${fresh[fresh.length - 1].author?.displayName || '?'})`)
  }
}
if (savedAt && Array.isArray(fields.attachment)) {
  const fresh = fields.attachment.filter(a => Date.parse(a.created) > savedAt)
  const vids = fresh.filter(a => (a.mimeType || '').startsWith('video/'))
  if (fresh.length) {
    signals.push(`${fresh.length} new attachment(s)${vids.length ? ` incl. ${vids.length} video(s) — MUST extract frames + read` : ''}`)
  }
}
// 2. Silent field edits (description / ACs edited with no comment): the tracker's own `updated` stamp.
//    Comments also bump `updated`, so only signal this when nothing above already fired.
if (savedAt && fields.updated && Date.parse(fields.updated) > savedAt && signals.length === 0) {
  signals.push(`tracker issue edited at ${fields.updated} with no new comment — diff description/ACs against the cached state`)
}
// 3. Tracker status regressed out of a done-state while we think it's shipped.
const status = (fields.status?.name || '')
if (done && status && !/(done|closed|shipped|merged|qa|review|dev complete)/i.test(status)) {
  signals.push(`tracker status regressed to "${status}" while local phase is ${phase}`)
}
// 4. MR-only feedback (optional --mr input) — reviewer notes never mirrored to the tracker.
const mrIdx = argv.indexOf('--mr')
if (mrIdx > -1) {
  let mr = null
  // Same honesty rule as the ticket read above: --mr was passed because MR-only feedback matters
  // (reviewer notes never mirrored to the tracker), so a missing/corrupt file is an ERROR verdict —
  // silently treating it as "no notes" could route a ticket to DONE with threads still open.
  try { mr = JSON.parse(fs.readFileSync(argv[mrIdx + 1], 'utf8')) } catch {
    console.log('ERROR|mr json missing or unparseable — re-fetch MR notes before routing; never assume "no feedback" from a failed lookup')
    process.exit(0)
  }
  const notes = Array.isArray(mr) ? mr : (mr?.notes || mr?.discussions?.flatMap(d => d.notes || []) || [])
  const human = notes.filter(n => n && !n.system)
  const fresh = savedAt ? human.filter(n => Date.parse(n.created_at || n.created) > savedAt) : []
  const unresolved = human.filter(n => n.resolvable && n.resolved === false)
  if (fresh.length) { signals.push(`${fresh.length} new MR note(s) since saved_at`) }
  if (unresolved.length) { signals.push(`${unresolved.length} unresolved MR thread(s)`) }
}

// ── Verdict. MID-FLOW carries the increment signals with it — resume first, then surface them. ──
if (state.flow && state.flow.active_skill) {
  const inc = signals.length ? `|+INCREMENT: ${signals.join(' ; ')}` : ''
  console.log(`MID-FLOW|${state.flow.active_skill}|${state.flow.step_label || state.flow.step || ''}${inc}`)
  if (signals.length) {
    console.log('ACTION|resume the mid-flow skill FIRST, then surface the +INCREMENT material to the user before advancing — new feedback must not be silently absorbed into a stale resume.')
  }
  process.exit(0)
}

if (signals.length) {
  console.log(`INCREMENT|${phase}|${signals.join(' ; ')}`)
  console.log('ACTION|fully acquire ALL new material (every new comment + attachment incl. video frames + linked docs) via incremental understand-ticket — never just the last comment — then plan+implement+verify+push ONLY the delta; reuse every untouched AC and its verification.')
  process.exit(0)
}

if (done) {
  console.log(`DONE|${phase}|no new material since saved_at — MR health check only`)
} else {
  console.log(`CONTINUE|${phase}|no increment — route by phase per the routing table`)
}
process.exit(0)
