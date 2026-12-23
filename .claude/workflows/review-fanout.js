export const meta = {
  name: 'review-fanout',
  description: 'Specialist reviewers in parallel (performance and data-side-effects only when the diff has a perf or persistence signal), dedup, then adversarial verification of CRITICAL/HIGH findings. args: { repoRoot, files, intent, scopeNote?, perf?, dataSideEffects?, signals? } as an object or a JSON string; perf/dataSideEffects: true force those reviewers on; signals is the JSON bin/review-signals prints',
  phases: [
    { title: 'Review', detail: 'the signals (from the caller, else a cheap agent), then the specialist reviewers over the changed files' },
    { title: 'Verify', detail: 'one skeptic per CRITICAL/HIGH finding tries to refute it' },
  ],
}

// args: { repoRoot: string, files: string[], intent: string, scopeNote?: string, perf?: boolean, dataSideEffects?: boolean,
//         signals?: { perf: boolean, persistence: boolean, ... } }
// signals is the JSON line bin/review-signals prints, run by the caller for the current tree. Missing or malformed
// (perf or persistence not a boolean): an agent runs the script instead.
// Either a JSON object or a JSON string of that object (callers have passed the string form).
// Functional, quality and adr always run. performance runs only when the diff has a perf signal
// (or perf: true); data-side-effects only when it has a persistence signal (or dataSideEffects: true).
// Invoked by ~/.claude/commands/review.md and reviewit.md (Step 2).
const ARGS_SHAPE = '{ repoRoot: string, files: string[], intent: string, scopeNote?: string, perf?: boolean, dataSideEffects?: boolean, signals?: object }'
let parsedArgs = args
if (typeof parsedArgs === 'string') {
  try {
    parsedArgs = JSON.parse(parsedArgs)
  } catch (e) {
    throw new Error(`review-fanout: args was a string but not valid JSON (${e.message}). Expected ${ARGS_SHAPE}`)
  }
}
if (!parsedArgs || typeof parsedArgs !== 'object' || Array.isArray(parsedArgs)) {
  throw new Error(`review-fanout: args must be an object or a JSON string of one. Expected ${ARGS_SHAPE}`)
}
const argProblems = []
if (typeof parsedArgs.repoRoot !== 'string' || !parsedArgs.repoRoot) argProblems.push('repoRoot (non-empty string)')
if (!Array.isArray(parsedArgs.files) || parsedArgs.files.length === 0) argProblems.push('files (non-empty array of paths)')
if (typeof parsedArgs.intent !== 'string' || !parsedArgs.intent) argProblems.push('intent (non-empty string)')
if (argProblems.length) {
  throw new Error(`review-fanout: missing or invalid args: ${argProblems.join(', ')}. Expected ${ARGS_SHAPE}`)
}
const { repoRoot, files, intent } = parsedArgs
const scopeNote = parsedArgs.scopeNote ||
  'SCOPE BOUNDS: (1) the repo root and the changed-file list above are your ENTIRE scope; ' +
  '(2) do not explore sibling repos or spawn further agents; ' +
  '(3) if evidence outside that scope seems needed, report the gap as a LOW finding instead of expanding scope.'

// Reviews and verification run on Opus, whatever the session model is, except a reviewer that sets its own
// `model` in REVIEWERS (code quality runs on Sonnet). The verifier always uses REVIEW_MODEL.
// Hooks don't see agent() calls inside a workflow, so the model is set here rather than left to frontmatter.
const REVIEW_MODEL = 'opus'

const FINDINGS_SCHEMA = {
  type: 'object',
  required: ['findings'],
  properties: {
    findings: {
      type: 'array',
      items: {
        type: 'object',
        required: ['severity', 'file', 'line', 'description'],
        properties: {
          severity: { type: 'string', enum: ['CRITICAL', 'HIGH', 'MEDIUM', 'LOW'] },
          file: { type: 'string', description: 'path relative to the repo root' },
          line: { type: 'integer' },
          description: { type: 'string', description: "what's wrong and how to fix it" },
        },
      },
    },
  },
}

const VERDICT_SCHEMA = {
  type: 'object',
  required: ['refuted', 'reason'],
  properties: {
    refuted: { type: 'boolean', description: 'true if the finding is wrong or not a real CRITICAL/HIGH issue' },
    reason: { type: 'string', description: 'evidence from the code (file:line) supporting the verdict' },
  },
}

// Shared severity calibration; part of `header`, so every review prompt gets it (the verify prompt does not).
const severityNote =
  'Rate a finding CRITICAL or HIGH only if it breaks correctness, data safety, security, or a stated requirement. ' +
  'Style, extra abstraction, and defensive hardening are MEDIUM or LOW at most.'

const diffNote =
  'To see the change with line numbers, run `~/.claude/bin/review-context --diff [FILE...]` instead of `git diff` plus `grep -n`.'

const header =
  `Repo root: ${repoRoot}\n` +
  `Changed files (your ENTIRE review scope):\n${files.map(f => `- ${f}`).join('\n')}\n\n` +
  `${scopeNote}\n\n` +
  `${diffNote}\n\n` +
  `${severityNote}\n\n`

const checklistNote =
  'Additionally check the diff against EVERY defect class in ~/.claude/knowledge/defect-classes.md ' +
  '(`~/.claude/bin/review-context -C <repo root>` prints it together with the branch commits and diff stat) ' +
  '— these are historically recurring fix-round defects.\n\n'

const REVIEWERS = [
  {
    key: 'functional',
    agentType: 'functional-reviewer',
    prompt: header +
      `The user's stated requirements / intent:\n${intent}\n\n` + checklistNote +
      'Review ONLY the changed files listed above for functional correctness against the stated intent.',
  },
  {
    key: 'quality',
    agentType: 'code-quality-reviewer',
    model: 'sonnet',
    prompt: header + 'Review ONLY the changed files listed above for code quality issues.',
  },
  {
    key: 'adr',
    agentType: 'adr-compliance-reviewer',
    prompt: header +
      'Analyze ONLY the changed files listed above for compliance with Fullbay\'s accepted ADRs. ' +
      'Load ADRs dynamically from ~/git/architecture-decisions (this KB read is in scope). ' +
      'In each description, name which ADR is violated and how to fix it.',
  },
  {
    key: 'performance',
    agentType: 'performance-reviewer',
    prompt: header +
      'Review ONLY the changed files listed above for performance bottlenecks, inefficient algorithms, and optimization opportunities.',
  },
  {
    key: 'data-side-effects',
    agentType: 'data-side-effects-reviewer',
    prompt: header + checklistNote +
      'Review ONLY the changed files listed above for blast radius on already-persisted data: ' +
      'hash/sourceHash/checksum/idempotency-key/dedup-key/ID-derivation changes that would re-key or re-flag ' +
      'already-migrated records; unguarded status or flag overwrites; schema or version bumps whose companion ' +
      'artifacts (JSON schema files, fixtures, contracts) were not updated in the same change; and re-run/backfill ' +
      'safety. If the change touches no persistence, identity, status, or schema surface, return zero findings.',
  },
]

// Workflow scripts have no shell. The caller normally runs bin/review-signals and passes its JSON as `signals`;
// without a usable one a cheap agent runs the script and relays it.
const SIGNALS_SCHEMA = {
  type: 'object',
  required: ['perf', 'persistence'],
  properties: {
    perf: { type: 'boolean', description: "the script's perf field, verbatim" },
    persistence: { type: 'boolean', description: "the script's persistence field, verbatim" },
    perfMatches: { type: 'array', items: { type: 'string' } },
    persistenceMatches: { type: 'array', items: { type: 'string' } },
    error: { type: 'string', description: "the script's error field, if present" },
  },
}

const isSignals = s => !!s && typeof s.perf === 'boolean' && typeof s.persistence === 'boolean'

phase('Review')
const signalsRaw = isSignals(parsedArgs.signals) ? parsedArgs.signals : await agent(
  'Run exactly this one command and nothing else, then return its JSON fields verbatim (do not interpret, edit or re-derive them):\n' +
  `~/.claude/bin/review-signals -C ${JSON.stringify(repoRoot)} ${files.map(f => JSON.stringify(f)).join(' ')}\n` +
  'It prints one JSON line with perf, persistence, perfMatches, persistenceMatches (and error, if it failed). ' +
  'If the command fails or prints something that is not that JSON, return perf: true and persistence: true.',
  { label: 'signals', phase: 'Review', model: 'haiku', schema: SIGNALS_SCHEMA }
)
// Fail open: a missing or malformed signal runs every reviewer.
const signalsValid = isSignals(signalsRaw)
const signals = signalsValid ? signalsRaw : { perf: true, persistence: true }
if (!signalsValid) log('signals agent returned nothing usable; running every reviewer')
else if (signals.error) log(`review-signals reported an error (${signals.error}); it fails open, so no reviewer is gated`)

const GATES = {
  performance: {
    on: signals.perf || parsedArgs.perf === true,
    reason: 'no perf signal in diff (pass perf: true to force)',
  },
  'data-side-effects': {
    on: signals.persistence || parsedArgs.dataSideEffects === true,
    reason: 'no persistence signal in diff (pass dataSideEffects: true to force)',
  },
}
const reviewersGated = []
const selected = REVIEWERS.filter(r => {
  const gate = GATES[r.key]
  if (!gate || gate.on) return true
  reviewersGated.push({ key: r.key, reason: gate.reason })
  log(`${r.key} skipped: ${gate.reason}`)
  return false
})

// Barrier is intentional: dedup below needs the full finding set from all selected reviewers.
const reviews = await parallel(selected.map(r => () =>
  agent(r.prompt, { label: `review:${r.key}`, phase: 'Review', agentType: r.agentType, model: r.model || REVIEW_MODEL, schema: FINDINGS_SCHEMA })
    .then(res => res && res.findings.map(f => ({ ...f, source: r.key })))
))
const skipped = selected.filter((r, i) => !reviews[i]).map(r => r.key)
if (skipped.length) log(`reviewers returned nothing (skipped or errored): ${skipped.join(', ')}`)

// Dedup by file:line, merging sources; keep the highest severity and longest description.
const RANK = { CRITICAL: 0, HIGH: 1, MEDIUM: 2, LOW: 3 }
const byKey = new Map()
for (const f of reviews.filter(Boolean).flat()) {
  const k = `${f.file}:${f.line}`
  const prev = byKey.get(k)
  if (!prev) { byKey.set(k, { ...f, source: [f.source] }); continue }
  prev.source.push(f.source)
  if (RANK[f.severity] < RANK[prev.severity]) prev.severity = f.severity
  if (f.description.length > prev.description.length) prev.description = f.description
}
const deduped = [...byKey.values()].map(f => ({ ...f, source: [...new Set(f.source)].join('+') }))

const candidateActionable = deduped
  .filter(f => f.severity === 'CRITICAL' || f.severity === 'HIGH')
  .sort((a, b) => RANK[a.severity] - RANK[b.severity])
const informational = deduped.filter(f => f.severity === 'MEDIUM' || f.severity === 'LOW')

const VERIFY_CAP = 10
const toVerify = candidateActionable.slice(0, VERIFY_CAP)
const unverified = candidateActionable.slice(VERIFY_CAP)
if (unverified.length) log(`verify cap: ${unverified.length} CRITICAL/HIGH finding(s) beyond ${VERIFY_CAP} pass through UNVERIFIED`)

phase('Verify')
const verified = await parallel(toVerify.map(f => () =>
  agent(
    `Repo root: ${repoRoot}\n` +
    `A code reviewer (${f.source}) reported this ${f.severity} finding:\n` +
    `  ${f.file}:${f.line} — ${f.description}\n\n` +
    'Your job is to REFUTE it. Read the actual code (and its callers/config as needed within this repo only) ' +
    'and determine whether this is a real, reachable ' + f.severity + '-level defect. ' +
    'Reviewers over-report: a finding that is unreachable, already guarded elsewhere, based on a misread of the ' +
    'code, or real-but-minor should be refuted (real-but-minor: say so in the reason). ' +
    'Cite file:line evidence either way. If you cannot decide from the code, refuted=false.',
    { label: `verify:${f.file}:${f.line}`, phase: 'Verify', agentType: 'finding-verifier', model: REVIEW_MODEL, schema: VERDICT_SCHEMA }
  ).then(v => ({ finding: f, verdict: v }))
))

const actionable = []
const refuted = []
for (let i = 0; i < toVerify.length; i++) {
  const f = toVerify[i]
  const verdict = verified[i] && verified[i].verdict
  if (verdict && verdict.refuted) {
    refuted.push({ ...f, refutation: verdict.reason })
  } else if (verdict) {
    actionable.push({ ...f, verified: true, verification: verdict.reason })
  } else {
    // skeptic skipped or errored — keep the finding, flagged unverified
    actionable.push({ ...f, verified: false })
  }
}
for (const f of unverified) actionable.push({ ...f, verified: false })

log(`${actionable.length} actionable, ${refuted.length} refuted, ${informational.length} informational`)
// files: the reviewed list, so risk-score can flag diff files the review never covered.
return { actionable, informational, refuted, reviewersSkipped: skipped, reviewersGated, files }
