#!/bin/bash
#
# Tests for workflows/review-fanout.js: where the reviewer signals come from and which
# reviewers they gate. The script is run under node with agent/parallel/phase/log
# stubbed, so no model, no network. FANOUT_UNDER_TEST=<path> runs the suite against
# another copy.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WF="${FANOUT_UNDER_TEST:-$HERE/../../workflows/review-fanout.js}"
command -v node >/dev/null 2>&1 || { echo "review-fanout: node not found" >&2; exit 1; }

node - "$WF" <<'EOF'
'use strict'
const fs = require('fs')
const source = fs.readFileSync(process.argv[2], 'utf8').replace(/^export const meta/m, 'const meta')
const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor
// Compiling the script is the syntax check: a workflow body has top-level await and return.
const workflow = new AsyncFunction('args', 'agent', 'parallel', 'pipeline', 'log', 'phase', source)

let pass = 0
let fail = 0
function eq(name, want, got) {
  const w = JSON.stringify(want)
  const g = JSON.stringify(got)
  if (w === g) { pass++; console.log(`PASS  ${name}`) } else { fail++; console.log(`FAIL  ${name}\n      expected ${w} got ${g}`) }
}

// signalsAgent: what the stubbed signals agent resolves to. Every reviewer returns no findings.
async function run(args, signalsAgent = null) {
  const calls = []
  const logs = []
  const result = await workflow(
    args,
    async (prompt, opts) => {
      calls.push({ label: opts.label, prompt })
      return opts.label === 'signals' ? signalsAgent : { findings: [] }
    },
    thunks => Promise.all(thunks.map(t => t())),
    () => { throw new Error('pipeline is not used') },
    m => logs.push(m),
    () => {},
  )
  return {
    signalsCalls: calls.filter(c => c.label === 'signals'),
    reviewers: calls.filter(c => c.label.startsWith('review:')).map(c => c.label.slice(7)),
    gated: result.reviewersGated.map(g => g.key),
    logs,
  }
}

const BASE = { repoRoot: '/r', files: ['src/a.ts'], intent: 'do it' }
const ALWAYS = ['functional', 'quality', 'adr']
const ALL = [...ALWAYS, 'performance', 'data-side-effects']
const OFF = { perf: false, persistence: false, perfMatches: [], persistenceMatches: [] }

async function main() {
  let r = await run({ ...BASE, signals: OFF })
  eq('valid signals object: no signals agent', 0, r.signalsCalls.length)
  eq('valid signals object, both false: only the ungated reviewers', ALWAYS, r.reviewers)
  eq('valid signals object, both false: both are reported gated', ['performance', 'data-side-effects'], r.gated)

  r = await run({ ...BASE, signals: { perf: true, persistence: false } })
  eq('perf only: performance runs, data-side-effects is gated', [...ALWAYS, 'performance'], r.reviewers)
  r = await run({ ...BASE, signals: { perf: false, persistence: true } })
  eq('persistence only: data-side-effects runs, performance is gated', [...ALWAYS, 'data-side-effects'], r.reviewers)

  r = await run(JSON.stringify({ ...BASE, signals: OFF }))
  eq('JSON-string args: no signals agent', 0, r.signalsCalls.length)
  eq('JSON-string args: same gating', ALWAYS, r.reviewers)

  r = await run({ ...BASE, signals: OFF, perf: true })
  eq('perf: true forces performance over a false signal', [...ALWAYS, 'performance'], r.reviewers)
  r = await run({ ...BASE, signals: OFF, dataSideEffects: true })
  eq('dataSideEffects: true forces data-side-effects over a false signal', [...ALWAYS, 'data-side-effects'], r.reviewers)

  r = await run({ ...BASE, signals: { perf: true, persistence: true, error: 'git merge-base failed' } })
  eq('signals with an error field: no agent, every reviewer', [0, ALL], [r.signalsCalls.length, r.reviewers])
  eq('signals with an error field: it is logged', true, r.logs.some(l => l.includes('git merge-base failed')))

  r = await run(BASE, OFF)
  eq('missing signals: the agent is asked once', 1, r.signalsCalls.length)
  eq('missing signals: the agent runs review-signals on the repo and files', true,
    r.signalsCalls[0].prompt.includes('~/.claude/bin/review-signals -C "/r" "src/a.ts"'))
  eq("missing signals: the agent's answer gates", ALWAYS, r.reviewers)

  const malformed = [
    ['a string', JSON.stringify(OFF)],
    ['null', null],
    ['an empty object', {}],
    ['a missing persistence', { perf: false }],
    ['a missing perf', { persistence: false }],
    ['string booleans', { perf: 'false', persistence: 'false' }],
  ]
  for (const [name, signals] of malformed) {
    r = await run({ ...BASE, signals }, { perf: true, persistence: false })
    eq(`malformed signals (${name}): the agent is asked and its answer gates`, [1, [...ALWAYS, 'performance']],
      [r.signalsCalls.length, r.reviewers])
  }

  r = await run(BASE, null)
  eq('agent returns null: every reviewer runs', ALL, r.reviewers)
  eq('agent returns null: nothing gated', [], r.gated)
  r = await run({ ...BASE, signals: { perf: 1 } }, { perf: false })
  eq('malformed signals and a malformed agent answer: every reviewer runs', ALL, r.reviewers)

  console.log(`\nreview-fanout: ${pass} passed, ${fail} failed`)
  process.exit(fail ? 1 : 0)
}
main().catch(e => { console.error(e); process.exit(1) })
EOF
