---
description: "You are a comprehensive local code reviewer."
---
You are a comprehensive local code reviewer. Your job is to run a full multi-pass review on the current working directory's changes and give the user control over fixing findings.

Follow these steps exactly:

---

## Step 1: Detect Changed Files

**Local mode.** If `$ARGUMENTS` contains a `--local` token, remove it before anything else: what remains is the `$ARGUMENTS` that every later use in this file means, so `--local` is neither a PR number nor a file filter. The token always asks for local mode. Run `printenv LOCAL_IMPLEMENT_DISABLE`: if it prints `1`, local mode is off (the token is dropped and every fix round is Sonnet). Otherwise there are two ways in:
- **From `/deliver --local`:** `~/.config/opencode/commands/deliver.md` Phase 3 passes the token together with all four of the ticket key, the ledger path, the budget file path and the 7.1 host-gate file path of that run. Use those paths as given: they are that `/deliver`'s "Local session state" (below), and there is no session lock. A partial set (the token with some of the four, or paths with no token) is a stop and report, never a quiet switch to the standalone mode.
- **Standalone:** a `/review --local` the user types themselves carries none of the four. Set up "Local session state" below, once, at the end of this step.

Local mode changes Step 1.5 (standalone only), Step 3 and Step 5 (see "Local fix rounds" there), and adds the standalone wrap-up.

**Then check `$ARGUMENTS`.** If it is a bare PR number (matches `^#?[0-9]+$`, e.g. `10` or `#10`), do not run this review. Reply: "`/review` reviews local working-tree changes; to review PR #N use `/reviewit N`." and stop. A number is never a file filter.

Determine what files have changed relative to the main branch:

```bash
~/.claude/bin/review-context --no-defects   # base branch, commits, diff stat, uncommitted changes
~/.claude/bin/review-context --files-only   # the changed-file list, one per line
```

`--files-only` already combines and deduplicates the branch diff against the default branch, unstaged, staged and untracked files, and leaves out deleted files. Save the `BASE` that the `--no-defects` run prints as `DEFAULT_BRANCH`; Step 5 uses it. If `$ARGUMENTS` is provided, filter the list to only files matching those paths or patterns.

If no changed files are found, report: "No changes detected. Nothing to review." and stop.

Display the list of files that will be reviewed.

Standalone local mode: now run the setup of "Local session state" below, once, before Step 1.5.

---

## Local session state (local mode)

**Local mode: READ `~/.claude/knowledge/local-mode-review.md` IN FULL BEFORE CONTINUING (and the `local-mode-deliver.md` it names), and again after every compaction.** It holds this section. Outside local mode, skip it.

---

## Step 1.5: Mechanical Gate (run BEFORE dispatching any reviewer)

Deterministic checks are cheaper, faster, and more reliable than LLM reviewers, and spending reviewer attention on lint/type errors is precisely what lets judgment-level bugs slip to a later round. Run these first and fix what they find before any agent is dispatched.

```bash
~/.claude/bin/repo-gate
```

`repo-gate` detects the project type (Node, Gradle, Go, Python, Terraform). It runs the typecheck, then `vet-diff` (eslint errors on changed files plus the ReDoS heuristic), then the full test suite. It prints one PASS/FAIL/SKIPPED line per gate, with only an excerpt for each failure. Exit 0 means no gate *failed*; it doesn't mean every gate ran. The final line lists any skipped core gates (`REPO-GATE: PASS (skipped: …)`). Report each skipped gate, and run it by hand if the change touches what it covers. For Gradle repos it runs `spotlessApply`, which can reformat files, so re-run `review-context --files-only` after it.

**Standalone local mode:** do not run `repo-gate` here. The 7.1 host-gate file from setup is this step's gate run (the same host `repo-gate`, on the same tree): read it, past its `# li-host-gate` header lines, and treat its output as this step's. Everything below applies to what it shows. A later `repo-gate` run (Step 5 step 3) is compared with it for excused gates.

Report anything it surfaces as findings **before** Step 2, and fix them first. Notes:
- `vet-diff` is scoped to changed files (and, for the regex check, added lines only), so pre-existing debt elsewhere never blocks you.
- It reports `SKIPPED` rather than failing when a repo has no eslint config — that is expected in several repos here, not an error.
- If the gate is clean, say so in one line and continue to Step 2.

Then score the change. This is deterministic (git and regexes, no model) and costs nothing:

```bash
~/.claude/bin/risk-score --md
```

It prints a short block: a 1-5 score, the four dimensions (hot path, complexity, config, review gap) and the top three drivers. Show it to the user and continue. A dimension listed as `unknown` counts as 3 (never as low risk), so report it rather than hiding it. Add `--live` for a service or function repo to fold in prod traffic (a read-only CloudWatch query); if it reports live as unknown (no SSO session, no such function), carry on, since it never lowers the score. The score is information. It doesn't stop the review.

---

## Step 2: Run Reviews via the review-fanout Workflow

Invoke the **Workflow tool** with the saved orchestration script (this slash command IS your explicit opt-in to run it):

- `name`: `review-fanout` — launch the saved workflow by name. Do not pass a `scriptPath`: the Workflow tool does not expand `~`, and rejects absolute paths outside the current worktree.
- `args` (JSON object, not a string):
  - `repoRoot`: absolute repo root
  - `files`: the changed-file list from Step 1
  - `intent`: the user's stated requirements — the contents of `sdlc-plan.md` if one exists in the repo root, otherwise recent commit messages on this branch
  - `signals`: the JSON object `review-signals` prints (below)

Before each invocation, compute the signals yourself (the workflow has no shell, so without them it spends an agent to run this):

```bash
~/.claude/bin/review-signals -C '<repoRoot>' '<file>' '<file>' ...
```

The files are the same list as `files`, each quoted. Pass the one JSON line it prints as `signals`, unedited. If the command exits non-zero or prints anything else, omit `signals`: the workflow then runs the check itself and fails open. The signals describe the tree as it is now, so never reuse an earlier result after a file has changed.

The workflow runs the five specialist reviewers (functional, code-quality, adr-compliance, performance, data-side-effects) in parallel with schema-validated findings, dedupes by file:line, checks the diff against the defect-class checklist (`~/.claude/knowledge/defect-classes.md`), then adversarially verifies each CRITICAL/HIGH finding with a skeptic agent. It returns `{ actionable, informational, refuted, reviewersSkipped, reviewersGated, files }`.

- `actionable` findings carry `verified: true/false` — `false` means the skeptic errored or the finding was beyond the verify cap; treat those with extra suspicion, don't drop them.
- `refuted` findings were disproved with cited evidence — do NOT act on them, but include them in the report so the user can spot-check the refutations.
- If `reviewersSkipped` is non-empty, say so in the report.

**opencode has no Workflow tool, so always run reviews this way:** dispatch five parallel task calls to the same five subagent types, each prompt containing the repo root + changed-file list, these scope bounds — (1) that list is the agent's ENTIRE scope, (2) do not explore sibling repos or spawn further agents, (3) report out-of-scope evidence gaps as notes instead of expanding — and a request for delimited findings blocks (severity CRITICAL/HIGH/MEDIUM/LOW, file, line, description). Instruct the functional and data-side-effects reviewers to also check the diff against `~/.claude/knowledge/defect-classes.md`. Then dedup by file:line yourself.

---

## Step 3: Display

First run `~/.claude/bin/fanout-report <workflow output file> --repo <repo name>`. It writes the full report to `~/.claude/scratch/<repo>/` (AGENTS.md's scratch-file rule) and prints the path and counts. Give the user that path.

Then compute the final risk score, which adds the review's results (gated or skipped reviewers, actionable findings, the refuted ratio) to the Step 1.5 inputs, and append it to that report file. The workflow output records no resolved flag, so when the review ran in several rounds pass the LAST round's output file (earlier rounds' findings may already be fixed):

```bash
~/.claude/bin/risk-score --fanout <workflow output file> --md | tee -a <report path>
```

Show the block to the user. If the final score is higher than the pre-review one, say why (the drivers name it).

Using the workflow's returned structure (or your own aggregation in the fallback case), display ALL findings:

```
## Actionable Findings (CRITICAL/HIGH)

[1] CRITICAL | src/main/java/Foo.java:42 | Null pointer dereference on unchecked input | functional
[2] HIGH     | src/components/Bar.tsx:88  | Missing input sanitization before render    | quality
[3] HIGH     | src/service/Query.java:15  | N+1 query pattern in loop                   | performance

## Informational Findings (MEDIUM/LOW)

[4] MEDIUM   | src/utils/helpers.ts:30    | Consider extracting shared constant          | quality
[5] LOW      | src/model/User.java:12     | Zustand store could use selectors            | adr
```

If the workflow returned `refuted` findings, add a `## Refuted by verification` section listing each with its refutation — for user spot-checking, not for fixing.

If there are **zero** CRITICAL/HIGH findings, report: "Clean review — no critical or high issues found." Display the informational summary if any, and stop.

---

## Step 4: Offer to Fix

If there are actionable findings, use `question` with this question:
- Question: "Would you like me to fix the actionable findings?"
- Options:
  - "Fix all" — fix every CRITICAL and HIGH finding
  - "Let me pick" — user types comma-separated numbers in the freeform/Other field
  - "Skip" — just keep the report, no fixes

---

## Step 5: Apply Fixes and Re-Review

If fixes are requested:

### Fix discipline (applies to every fix, every iteration)

Session evidence shows the review loop's dominant failure modes are fix-side, not review-side. These four rules are mandatory:

- **Class, not site**: when a finding is anchored at one call site, enumerate all sibling sites before fixing (LSP find-references or grep for the symbol/pattern) and fix or explicitly clear each one. The fix recap must list that enumeration ("fixed at X; checked Y, Z — unaffected because …"). Fixing only the reported site is the single most repeated cause of extra review rounds.
- **One minimal fix per defect**: never ship a second fix for the same defect without first demonstrating the first alone is insufficient. Two fixes bundled for one bug is how pure regressions ship.
- **Never trade loud for silent**: a fix must not convert a detectable failure into a silently-recorded success (e.g. latching a clean status over an unhandled path). If the choice is between an uncaught error and a quiet wrong answer, keep the error.
- **Evidence-backed recap**: every CRITICAL/HIGH fix ships with an executed probe — a test or script that failed before the fix and passes after — not a prose claim. For test-covered fixes, run the probe with `~/.claude/bin/mutation-probe --test '~/.claude/bin/test-run <filter>' <fix-file>...` (or any other scoped test command) — it reverts the fix via file copy (never `git checkout`), proves the test fails without it, and flags VACUOUS tests. Probes must exercise shipped config values; a test whose stubs invert the shipped configuration structurally cannot catch the bug it claims to cover. Reviewers will refute unverified recaps, and that refutation costs a full round.

### Fix loop

1. Record the diff-growth measure before fixing (defined under "Diff-growth measure" below; the same in every mode). Do not use `git diff --shortstat "$DEFAULT_BRANCH"...HEAD`: it sees commits only, `/deliver` commits nothing until Phase 4 and the implementer's edits stay uncommitted, so that form never changes and a tripwire built on it never fires.
2. In local mode, first choose LOCAL or SONNET for this round (see "Local fix rounds"). A LOCAL round that is accepted and applied replaces this dispatch; one that falls back, is demoted or is rolled back runs it, as the same iteration. Dispatch the `implementer` agent to apply the selected fixes. Do not write the fixes yourself, and do not pass `model`. The prompt carries:
   - the repo root and the changed-file list from Step 1 as its scope;
   - each selected finding, with its number, severity, `file:line`, description, and any verification text;
   - the four fix-discipline rules above, verbatim.

   When it returns, read its `FIXES` and `BLOCKERS` sections. A finding it declined as wrong goes back in the report with its reasoning; don't silently drop it.
3. **Re-run the Step 1.5 mechanical gate first** (`~/.claude/bin/repo-gate`, which also covers step 4's full suite). This is the step that catches fix-induced regressions deterministically — a fix that introduces a lint error, a type error, or a ReDoS-shaped regex is caught here in seconds, instead of costing a whole LLM review round to rediscover. Fix anything it reports before continuing. In standalone local mode a gate that is red in the 7.1 host-gate file, with no increase inside it (the failed count on its line and the list of failing tests, the comparison of local-mode-deliver.md Local sections 7.3), is **excused** under the same exception as deliver.md Phase 2 step 3: it may stay red, nothing else may. Name each excused gate, and each deferred Terraform gate, in the ledger and in the wrap-up.
4. Run the full test suite to verify fixes don't break anything
5. Re-invoke the review-fanout workflow on the changed files (same as Step 2, fresh run — files changed, so no cache reuse; run `~/.claude/bin/review-signals` again first and pass the new `signals`) — the LLM re-review remains the backstop for judgment-level regressions the gate cannot see
6. Display updated findings and the new diff-growth measure. In local mode also record it in the round's ledger entry as `measure-after=<value>`, so the tripwire's third reading survives a compaction.

**Diff-growth measure (every mode).** Each Bash call is a fresh shell, so `$DEFAULT_BRANCH` is not set in it: write the literal base name from Step 1 (the `BASE` that `--no-defects` printed) in its place before you run the snippet. From the repo root record `mb=$(git merge-base "$DEFAULT_BRANCH" HEAD) || { echo "MEASURE: no merge base with '$DEFAULT_BRANCH'" >&2; exit 1; }; git diff --shortstat "$mb"; n=0; while IFS= read -r -d '' f; do c=$(LC_ALL=C grep -c '' -- "$f" 2>/dev/null); n=$((n + ${c:-0})); done < <(git ls-files -o --exclude-standard -z); echo "untracked lines: $n"`. The measure is insertions + deletions + untracked lines. The shortstat is the working tree (staged and unstaged) against the fork point, so the branch's commits count too; the untracked count is the lines of new, non-ignored files, so a new file counts. Never `git add -N` for this: it writes the real index. The tripwire below compares this measure, round to round.

If there is no merge base (`BASE` in Step 1 was `(not found: ...)`, or the histories are unrelated), the snippet prints `MEASURE: no merge base ...` on stderr and exits 1, with no shortstat and no `untracked lines` line. That is not a clean tree and not a zero. Do not substitute another base. The tripwire is reported unavailable for that round (say so where step 6 displays the measure; in local mode record `measure-before=unavailable`), and the 2-iteration hard cap below still applies unchanged.

### Local fix rounds (local mode only)

**Local mode: READ `~/.claude/knowledge/local-mode-review.md` IN FULL BEFORE CONTINUING (and the `local-mode-deliver.md` it names), and again after every compaction.** It holds this section. Outside local mode, skip it.

### Termination and descope escalation (hard rules — these are enforced, not advisory)

- **Hard cap: 2 fix iterations.** If CRITICAL/HIGH findings remain after the second fix iteration, STOP. Do not fix again, do not start a third iteration on your own authority. Use `question`:
  - Question: "The change has failed review N times. How should I proceed?"
  - Options: **"Ship passing layer"** (keep what passes review; revert/defer the failing parts), **"Revert failing layer"**, **"Split the change"** (separate branch/PR for the contested part), **"Continue fixing"** (grants at most 2 more iterations, once — after which stopping is unconditional).
  - Stopping here is required behavior, not premature stopping — it falls under AGENTS.md's "Escalate instead of grinding" rule, same as the `/shipit` retry budget.
- **Diff-growth tripwire**: compare the diff-growth measure (under "Fix loop", which also counts new files) recorded each round, in every mode, over the rounds that carry an iteration number (a BLOCKED round with `iteration=none` is skipped) and a measure that exists (not `unavailable`). "Consecutive" means consecutive among those rounds: a round without an iteration number or without a measure neither counts as growth nor breaks the run. If the measure has **grown for two consecutive fix iterations**, the loop is redesigning under review, not fixing — trigger the same escalation immediately, regardless of iteration count. Historical sessions grew +2784 → +4124 lines over 11 rounds before a manual descope resolved it in one.
- **Layer-separation heuristic**: if blocking findings concentrate in one separable layer/feature while the rest of the change passes round after round, proactively propose shipping the passing layer and reverting or deferring the failing one — do not wait for the cap to force it.
- **Design-failure signal**: a layer that fails successive rounds *for a different structural reason each time* is a design problem, not a bug backlog. Patching it further is waste — route it through the Design Gate in AGENTS.md (plan-file design + adversarial design review) before any more code.

After the final iteration, display a summary: "Review complete. Fixed N findings across M iterations. K actionable findings remain."

### Wrap-up (standalone local mode only)

Whichever way a standalone `/review --local` ends (the summary above, a "Clean review", a "Skip", or a stop and report), close with a short local summary from the ledger, then release the lock ("Ending the session" above). Under `/deliver` the Wrap-up of deliver.md carries this summary instead. It states:
- the fix rounds that ran locally and were applied (round, run id, files), and each round that was rolled back, plus every blockers warning (`blockers-warning=` in the ledger, with the model's text);
- every round that went to Sonnet, and why (the fallback reason, `busy`, `budget`, no parity record, demoted, rolled back);
- how much of the 3-hour local budget was used (`spent`);
- every excused gate (red in the 7.1 host-gate file with no increase, so `repo-gate` still ends `FAIL` on it);
- every **deferred** Terraform gate (`deferred=` in the ledger), with the line: "Terraform in <dirs> was not validated locally: fmt only. `/review` opens no PR, so the PR's Harness pipeline must validate it when this change gets one."

If `LOCAL_IMPLEMENT_DISABLE=1` was set, or no round was sent to `local-implement`, say that instead.
