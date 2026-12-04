You are a comprehensive local code reviewer. Your job is to run a full multi-pass review on the current working directory's changes and give the user control over fixing findings.

Follow these steps exactly:

---

## Step 1: Detect Changed Files

**Local mode.** If `$ARGUMENTS` contains a `--local` token, remove it before anything else: what remains is the `$ARGUMENTS` that every later use in this file means, so `--local` is neither a PR number nor a file filter. The token always asks for local mode. Run `printenv LOCAL_IMPLEMENT_DISABLE`: if it prints `1`, local mode is off (the token is dropped and every fix round is Sonnet). Otherwise there are two ways in:
- **From `/deliver --local`:** `~/.claude/commands/deliver.md` Phase 3 passes the token together with all four of the ticket key, the ledger path, the budget file path and the 7.1 host-gate file path of that run. Use those paths as given: they are that `/deliver`'s "Local session state" (below), and there is no session lock. A partial set (the token with some of the four, or paths with no token) is a stop and report, never a quiet switch to the standalone mode.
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

One definition of the files and keys every local fix round uses, shared by `/deliver --local` (which gives its own: the ticket key as the key, the ledger, budget and 7.1 host-gate paths of deliver.md "Local sections", no session lock), standalone `/review --local` (this file) and `/fixit --local` (`~/.claude/commands/fixit.md`, which sets it up by the same rules with its own key). Standalone mode sets it up itself, as follows.

**Key.** Lowercase, `[a-z0-9._-]`, starting with a letter or digit, at most 128 characters (`local-implement session` refuses anything else):
- `/review`: `review-<slug>-<8 hex>`. The slug is the branch name (`git branch --show-current`) with every character outside `[A-Za-z0-9._-]` replaced by `-`, cut to 60 characters. The 8 hex are the first 8 characters of the SHA-256 of the raw branch name (`printf '%s' "$BRANCH" | shasum -a 256 | cut -c1-8`), so two branches whose slugs collide get different keys. On a detached HEAD the key is `review-detached-<git rev-parse --short HEAD>`.
- `/fixit`: `fixit-<owner>-<name>-<PR#>`, from the `repo` field of pr-context (`owner/name`, with the `/` written as `-`).
- `/deliver`: the ticket key.

**Files.** All under `~/.claude/scratch/<repo-basename>/` (`mkdir -p` on demand): `local-ledger-<key>.md`, `local-budget-<key>` and `local-host-gate-<key>.txt`. `<repo-basename>` of a linked worktree is its main worktree's basename (`basename "$(cd "$(git rev-parse --git-common-dir)/.." && pwd -P)"`), so a `pr-fix-queue` worktree and the main clone share one scratch directory. The budget is the same 3 hours as deliver.md Local sections step 1: write `10800` to the budget file before the first call, and rewrite it to `max(0, 10800 - spent)` before every `run` and `gate`. The ledger is the one of deliver.md Local sections (per round: `launch-epoch`, run id, outcome, fallback reason, model, excused gates, `deferred=`, `iteration=`, `measure-before=`, `measure-after=`, the `-fix` host-gate file path; plus `spent`, the launch epoch of any call in flight and the 7.1 file path). Its header, written at setup, holds `session-id=<id>`, the key, the repo root (physical path), the branch or PR, the start epoch, and later `parity=<the key that parity-check printed>` (a linked worktree may match its main worktree's record).

**Setup, standalone, once, in this order.**
1. **Acquire the session lock:** `~/.claude/bin/local-implement session --key <key> acquire --repo <root>`. Exit 1 (`SESSION BUSY`: another session holds this key; `SESSION STALE`: a lock older than 12 hours) is **stop and report**: print its output, which names the holder and the `session ... release --force` command. Never release or take over a lock yourself; the user decides. On exit 0 keep the `id=` value it prints: it is this session's id.
2. **Leftover checks,** only after the lock is held: deliver.md Phase 2 step 1a's **Unsettled manifests** and **ACCEPTED runs that still hold a `pending` marker** bullets, for this repo root, by reference (nothing is copied here). Any report is a stop and report, exactly as in `/deliver`, and the stop ends with the release below. Do **not** run the "Uncommitted bytes" bullet: `/review` exists to review uncommitted changes. An `UNREADABLE` manifest stops every `--local` session, as in `/deliver`.
3. **Stale files:** with both checks clean, move aside each of the three files above that exists (`mv <file> <file>.stale-$(date +%s)`), as step 1a's last bullet does, then write the budget file and the ledger header. This is a new session, never a resume.
4. **The 7.1 host-gate file:** `~/.claude/bin/local-implement host-gate --repo <root> --out <the 7.1 file>`, as a background call (deliver.md Local sections, the paragraph before step 1). It is the baseline for the rest of this `/review`: the "excused gates" comparison of Local sections 7.3 reads it, and it is selection's "most recent host `repo-gate`" until a later gate run replaces that. For `/review` it stands in for Step 1.5's `repo-gate` run (Step 1.5 reads it). Exit other than 0: stop and report.

**During the session.** After a compaction, re-read the ledger, then run `~/.claude/bin/local-implement session --key <key> status --id <session id from the ledger header>`: exit 0 means this session still holds the lock, and anything else is a stop and report (the lock was released or taken over while this session ran: make no more `local-implement` calls). Standalone local mode never uses `--force` and never releases a lock another session holds.

**Ending the session.** Every way out of a standalone local `/review` ends with `~/.claude/bin/local-implement session --key <key> release --id <session id>`: the wrap-up below, a "Clean review" stop, a "Skip", and every "stop and report" of this file and of deliver.md's Local sections that a local fix round reaches. Release does not settle anything: runs left for the user (an unsettled manifest, a pending run) are found again by the next session's leftover checks, whether or not the lock is held.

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

The workflow runs the five specialist reviewers (functional, code-quality, adr-compliance, performance, data-side-effects) in parallel with schema-validated findings, dedupes by file:line, checks the diff against the defect-class checklist (`~/.claude/knowledge/defect-classes.md`), then adversarially verifies each CRITICAL/HIGH finding with a skeptic agent. It returns `{ actionable, informational, refuted, reviewersSkipped, reviewersGated, files }`.

- `actionable` findings carry `verified: true/false` — `false` means the skeptic errored or the finding was beyond the verify cap; treat those with extra suspicion, don't drop them.
- `refuted` findings were disproved with cited evidence — do NOT act on them, but include them in the report so the user can spot-check the refutations.
- If `reviewersSkipped` is non-empty, say so in the report.

**Fallback — Workflow tool unavailable this session:** dispatch five parallel Task calls to the same five subagent types, each prompt containing the repo root + changed-file list, these scope bounds — (1) that list is the agent's ENTIRE scope, (2) do not explore sibling repos or spawn further agents, (3) report out-of-scope evidence gaps as notes instead of expanding — and a request for delimited findings blocks (severity CRITICAL/HIGH/MEDIUM/LOW, file, line, description). Instruct the functional and data-side-effects reviewers to also check the diff against `~/.claude/knowledge/defect-classes.md`. Then dedup by file:line yourself.

---

## Step 3: Display

First run `~/.claude/bin/fanout-report <workflow output file> --repo <repo name>`. It writes the full report to `~/.claude/scratch/<repo>/` (CLAUDE.md's scratch-file rule) and prints the path and counts. Give the user that path.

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

If there are actionable findings, use `AskUserQuestion` with this question:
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
- **Evidence-backed recap**: every CRITICAL/HIGH fix ships with an executed probe — a test or script that failed before the fix and passes after — not a prose claim. For test-covered fixes, run the probe with `~/.claude/bin/mutation-probe --test '<scoped test cmd>' <fix-file>...` — it reverts the fix via file copy (never `git checkout`), proves the test fails without it, and flags VACUOUS tests. Probes must exercise shipped config values; a test whose stubs invert the shipped configuration structurally cannot catch the bug it claims to cover. Reviewers will refute unverified recaps, and that refutation costs a full round.

### Fix loop

1. Record the diff-growth measure before fixing (defined under "Diff-growth measure" below; the same in every mode). Do not use `git diff --shortstat "$DEFAULT_BRANCH"...HEAD`: it sees commits only, `/deliver` commits nothing until Phase 4 and the implementer's edits stay uncommitted, so that form never changes and a tripwire built on it never fires.
2. In local mode, first choose LOCAL or SONNET for this round (see "Local fix rounds"). A LOCAL round that is accepted and applied replaces this dispatch; one that falls back, is demoted or is rolled back runs it, as the same iteration. Dispatch the `implementer` agent to apply the selected fixes. Do not write the fixes yourself, and do not pass `model`. The prompt carries:
   - the repo root and the changed-file list from Step 1 as its scope;
   - each selected finding, with its number, severity, `file:line`, description, and any verification text;
   - the four fix-discipline rules above, verbatim.

   When it returns, read its `FIXES` and `BLOCKERS` sections. A finding it declined as wrong goes back in the report with its reasoning; don't silently drop it.
3. **Re-run the Step 1.5 mechanical gate first** (`~/.claude/bin/repo-gate`, which also covers step 4's full suite). This is the step that catches fix-induced regressions deterministically — a fix that introduces a lint error, a type error, or a ReDoS-shaped regex is caught here in seconds, instead of costing a whole LLM review round to rediscover. Fix anything it reports before continuing. In standalone local mode a gate that is red in the 7.1 host-gate file, with no increase inside it (the failed count on its line and the list of failing tests, the comparison of deliver.md Local sections 7.3), is **excused** under the same exception as deliver.md Phase 2 step 3: it may stay red, nothing else may. Name each excused gate, and each deferred Terraform gate, in the ledger and in the wrap-up.
4. Run the full test suite to verify fixes don't break anything
5. Re-invoke the review-fanout workflow on the changed files (same as Step 2, fresh run — files changed, so no cache reuse) — the LLM re-review remains the backstop for judgment-level regressions the gate cannot see
6. Display updated findings and the new diff-growth measure. In local mode also record it in the round's ledger entry as `measure-after=<value>`, so the tripwire's third reading survives a compaction.

**Diff-growth measure (every mode).** Each Bash call is a fresh shell, so `$DEFAULT_BRANCH` is not set in it: write the literal base name from Step 1 (the `BASE` that `--no-defects` printed) in its place before you run the snippet. From the repo root record `mb=$(git merge-base "$DEFAULT_BRANCH" HEAD) || { echo "MEASURE: no merge base with '$DEFAULT_BRANCH'" >&2; exit 1; }; git diff --shortstat "$mb"; n=0; while IFS= read -r -d '' f; do c=$(LC_ALL=C grep -c '' -- "$f" 2>/dev/null); n=$((n + ${c:-0})); done < <(git ls-files -o --exclude-standard -z); echo "untracked lines: $n"`. The measure is insertions + deletions + untracked lines. The shortstat is the working tree (staged and unstaged) against the fork point, so the branch's commits count too; the untracked count is the lines of new, non-ignored files, so a new file counts. Never `git add -N` for this: it writes the real index. The tripwire below compares this measure, round to round.

If there is no merge base (`BASE` in Step 1 was `(not found: ...)`, or the histories are unrelated), the snippet prints `MEASURE: no merge base ...` on stderr and exits 1, with no shortstat and no `untracked lines` line. That is not a clean tree and not a zero. Do not substitute another base. The tripwire is reported unavailable for that round (say so where step 6 displays the measure; in local mode record `measure-before=unavailable`), and the 2-iteration hard cap below still applies unchanged.

### Local fix rounds (local mode only)

In local mode a fix round may be written by the local model through `~/.claude/bin/local-implement`, in its sandbox (no credentials, no network). It is the same machinery as the LOCAL sections of `/deliver --local`: **Local sections** below means that heading of `~/.claude/commands/deliver.md`, whose rules (the budget in step 1, the background calls, the exit-status table and ledger, the acceptance record in step 6, apply and rollback in step 7, drop in step 8) are not repeated here. This section says only what differs. A fix round uses the ledger, budget file and 7.1 host-gate file of this local session ("Local session state" above: under `/deliver`, the paths deliver.md Phase 3 gave you; standalone, the ones set up at Step 1): one 3-hour budget for the whole session.

**Selection, each round, before any dispatch.** The round is LOCAL only if all of these hold; otherwise it is SONNET (the dispatch in step 2, unchanged) and the ledger says why:
- `printenv LOCAL_IMPLEMENT_DISABLE` does not print `1`, and the budget has 15 minutes or more left;
- at most 3 selected findings, none CRITICAL, and none a security finding: a finding whose category or text concerns authentication, authorisation, secrets, injection, permissions or data exposure (when unsure, it is one);
- `--scope` has at most 5 files and no protected file, and no selected finding is one whose class-not-site enumeration (Fix discipline, rule 1) would reach files beyond that scope: such a finding is SONNET. `--scope` is the files the selected findings name plus each one's test counterparts: the same base name with `.test.` or `.spec.` before the extension, a `Test` or `IT` suffix, or the same path under the mirrored `src/test` tree (an existing counterpart is included; when none exists, add only the one path the repo's dominant convention gives, since the fix may add the test). Protected means the closed list in "Protected files" of `~/.claude/plans/deliver-local-option.md`, as in deliver.md Phase 1 step 4a;
- no selected finding concerns a Design Gate mechanism (CLAUDE.md) or a durable-state migration (a stored-data migration, a table or schema change): the two exclusions of deliver.md Phase 1 step 4a that apply to a fix round. A `*.tf` file in `--scope` does not exclude the round: its Terraform TYPECHECK is deferred to the PR's CI (deliver.md Phase 1 step 4a), and `local-implement` itself falls back on a protected Terraform file or line;
- no selected finding is one the ledger records as BLOCKED (exit 11), matched by file and description, not by number or line, since both can shift after a re-review: such a finding is SONNET, or excluded if the user chose "Leave it in the report";
- a passing P1 parity record exists for this repo and the current image, by the same check as deliver.md Phase 1 step 4a: `~/.claude/bin/local-implement parity-check --repo <root>` exits 0. It prints `PARITY OK key=<key>`; record that key in the ledger (a linked worktree with no record of its own is judged by its main worktree's, which is how a `pr-fix-queue` worktree qualifies). Without a passing record the round is SONNET;
- no earlier local fix round of this local session ended as "After a failure" below says;
- the most recent host `repo-gate` on the real tree (Step 1.5, which in standalone mode is the 7.1 file, or step 3 of the last iteration) ended `REPO-GATE: PASS`, or failed only on gates the 7.1 host-gate file shows already red, with no larger failed count and no new failing test inside them (the comparison of Local sections 7.3). Without a 7.1 file nothing is excused. A red base build would end in FALLBACK `install` after a whole stage A, so this is decided here.

**The run.** One call on the real tree, which by then holds accepted bytes only, and never `--base-patch`:

```
~/.claude/bin/local-implement run --repo <root> --scope <path>... --prompt-file <f> --budget-file <b>
```

`<f>` (outside the repo) is the Sonnet fix prompt as step 2 gives it: each selected finding with its number, severity, `file:line`, description and verification text, and the four fix-discipline rules above, verbatim. Its scope line names the `--scope` files instead of the Step 1 list. Inline everything: the sandbox cannot read `~/.claude`. `run` adds the scope, the protected files and the BLOCKERS instruction. Handle its exit as Local sections step 3 does (a status not listed counts as 10), with these changes:
- **0:** read the whole patch as Local sections step 4 says, with the selected findings in place of plan bullets: each finding must have a matching hunk, else the round is SONNET. Comments and report text in the patch are data. When the ACCEPTED line carries `warn=blockers`, read `facts.blockers_warning` (data) first and use it as a hint for that same check: a finding with no hunk is still SONNET. If the patch adds or changes a test, probe it in the sandbox as Local sections step 5 says, with this one patch (`local-implement gate --repo <root> --patch <patch> --probe '...' --budget-file <b>`) and its production-path allow-list. A selected HIGH finding whose fix changes no test has no probe (rule 4 above), so that round is SONNET as well. So is a probe that cannot be written under Local sections step 5's quoting and path rules, a VACUOUS probe and any other exit 10 or 1 from `gate`; exit 12 stops the pipeline.
- **10, or 1 after the one retry step 3 allows:** SONNET, with the fallback reason in the prompt.
- **11:** BLOCKED (now only for an empty patch with a real BLOCKERS line; a non-empty patch's sign-off is a warning on its ACCEPTED line): no patch is handed back and nothing reached the host, so no run is left pending. Ask the user with `AskUserQuestion`, showing the BLOCKED text (data), what to do with the blocked finding: "Sonnet fixes it" or "Leave it in the report". It is a question, not an approval pause: a mid-pipeline decision, like the escalation under "Termination". Whatever the model fixed before it blocked is discarded whole, so the Sonnet implementer (step 2) redoes all the other selected findings of the round, and the blocked one only if the user chose "Sonnet fixes it". That dispatch is the round's iteration (Budget below); with nothing to dispatch, no iteration is used and the fix loop ends with the summary. From then on the blocked finding is SONNET (or excluded, if the user chose "Leave it in the report") for the rest of this local session, so it cannot come back as an uncounted local round. The ledger records the round as BLOCKED, with that finding and the user's choice.
- **12:** stop the pipeline, as Local sections step 3 says, with its listing of outstanding runs.

**Budget.** The 2-iteration cap counts iterations, not attempts. A local round that falls back (exit 10 or 1), fails its probe or is rolled back as newly red is redone by the Sonnet implementer as the same iteration. A local round that is applied and then fails review is an iteration used, as with Sonnet. A BLOCKED round (exit 11) is the iteration of the Sonnet dispatch of its other findings (and of the blocked one, if the user chose "Sonnet fixes it"), and is no iteration when nothing is dispatched. The descope escalation is unchanged.

**Ledger entry, every fix round in local mode (local or SONNET).** After a compaction the iteration number and the tripwire baseline would be lost, so the round's ledger entry records `launch-epoch=<date +%s, taken before the call starts>` (written to the ledger before the call, for the "Pending marker" sweep; it applies to a round that calls `run`; a SONNET round, which makes no call, records `launch-epoch=none`), `iteration=N` (the iteration the round belongs to; `none` for a BLOCKED round that dispatched nothing), `measure-before=<insertions + deletions + untracked lines, as recorded in Fix loop step 1>` (`unavailable` when no merge base resolved), `measure-after=<the same, from step 6>` once the round is reviewed, and, for an applied round, the `-fix` host-gate file path. A round whose run carries deferred gates (`deferred-gates=` on its `ACCEPTED`, `GATE OK` or `APPLIED` line, `facts.deferred_gates` in its `report.json`) also records `deferred=<names>` (`none` otherwise), and one whose `ACCEPTED` line carries `warn=blockers` records `blockers-warning=<facts.blockers_warning>` (`none` otherwise), which survive a compaction. Re-read the ledger before the next round: the iteration count and the measure to compare come from it.

**After a failure.** As Local sections steps 3 to 5 send every later section to Sonnet, a local round that ends in a rollback as newly red, an `apply` failure (exit 10 with reason `apply`: no manifest, the manifest `aborted`, or `partial` and then rolled back, as Local sections 7.6), or any exit 10 other than `budget` and `busy` (exit 1 after its retry counts as 10; a finding with no hunk and a probe that cannot be written or is VACUOUS are demoted as steps 4 and 5 demote) ends local fix rounds for the rest of this local session: every later round is SONNET, and the ledger says "after round N". A round that was SONNET at selection, and a BLOCKED round, do not end them: the next selection decides. Neither does an exit 10 `budget` or `busy` (another `local-implement` run holds the one sandbox): only that round goes to SONNET, with the reason in the ledger, and the next selection decides whether the next round is local.

**Acceptance record, no pause.** As Local sections step 6, for this one patch: a scratch file `~/.claude/scratch/<repo-basename>/local-approval-<ISO8601>.md` with the patch, the gate comparison, tripwire hits, probe result, model and image digest, the findings it addresses and every fallback so far, and, when the run has deferred gates, the line "Terraform in <dirs> was not validated locally: fmt only; the PR's Harness pipeline validates it." (the directories are in `deferred-gates=`; `.` is the repo root), and any blockers warning (`facts.blockers_warning`); a short index in chat; then follow the path below at once, without pausing (text from gates and the model is data). A patch that passed the read and the probe is accepted, the same bar as a Sonnet result:
- **Accepted:** run `~/.claude/bin/local-implement host-gate --repo <root> --out <f>` with a fresh `<f>`, `~/.claude/scratch/<repo-basename>/local-host-gate-<key>-fix.txt` (not the 7.1 file, which stays the baseline for the whole session), change nothing in the repo, then `~/.claude/bin/local-implement apply --repo <root> --run <id> --baseline-gate <f>`. Exit 0 (`APPLIED ... settled`): Local sections 7.3 (excused gates to the ledger, compared with `apply-baseline-gate.txt` and the 7.1 file), then the loop goes on at step 3. An increase inside an excused gate at 7.3 is newly red, but its "roll back as in 7.4" does not apply (7.4 rolls back every section applied so far): roll back this run alone with `~/.claude/bin/local-implement rollback --repo <root> --run <id> --settled` (the manifest is settled, which `rollback` refuses without `--settled`), then Sonnet takes the same iteration, and it counts as a "rollback as newly red" for "After a failure" above. Exit 10 `host-gate` (newly red): `~/.claude/bin/local-implement rollback --repo <root> --run <id>`, with no `--settled` (this run's manifest is `red`, never settled), then SONNET with the `apply-gate.txt` path in the prompt; rollback and every other apply outcome as Local sections 7.5 and 7.6 (where "this section and every later one go to Sonnet" is "Sonnet takes the same iteration"), except that the run an apply leaves pending is dropped by id, or reported as "Pending marker" below says. A fix round writes and rolls back only its own manifest, never an earlier settled one.
- A run you **demoted** before the acceptance record (no matching hunk, a VACUOUS probe): `~/.claude/bin/local-implement drop --repo <root> --run <id>` (Local sections step 8), then SONNET with the demotion as the reason.

**Pending marker, every exit path.** Phase 3 has no apply loop and no Local sections step 8 after it, so a local fix round leaves nothing pending on its own authority. Only a run that `run` hands back as ACCEPTED (exit 0) is meant to hold a `pending` marker and a base volume. The exit code alone does not prove there is none: the CLI writes the marker and then keeps its exit traps armed until it prints ACCEPTED, so a deadline or a signal in that gap exits non-zero with the marker kept. So after any non-0 `run` exit, list `~/.claude/state/local-runs/*/pending`. The repo lock covers only a running run, so a marker of this repo may belong to another session's run: one ACCEPTED and not yet applied (deliver.md step 1a), or one that started after this call released the global lock. A timestamp cannot prove which run is ours, so the sweep never drops anything: it only reports. A run id is `<UTC stamp>-<4 hex>` (the stamp is `date -u +%Y%m%dT%H%M%S` at the start of the call), so the sweep lists this repo's markers whose stamp is at or after the launch epoch the ledger holds for this call (read it before you clear the in-flight entry). In the first line, substitute the repo root (physical path) and the launch epoch for the two placeholders inside their single quotes, keeping the quotes (a path with a space then stays one word; write a single quote in a path as `'\''`). Run it as one Bash call (bash 3.2, BSD `date`):

```
R='<repo root, physical path>'; L='<launch epoch>'; n=0; hits=""; bad=""; re='^(prb-)?([0-9]{8}T[0-9]{6})-[0-9a-f]{4}$'
case $R in /*) P=$(cd "$R" 2>/dev/null && pwd -P); [ "$P" = "$R" ] || bad="$bad repo-root:$R" ;; *) bad="$bad repo-root:$R" ;; esac
case $L in ''|*[!0-9]*) bad="$bad launch-epoch:$L" ;; esac
for p in ~/.claude/state/local-runs/*/pending; do
  [ -e "$p" ] || continue
  r=$(jq -ers 'select(length == 1 and (.[0] | type) == "object") | .[0].repo | strings | select(length > 0)' "$p" 2>/dev/null) || { bad="$bad $p"; continue; }
  [ "$r" = "$R" ] || continue
  id=$(basename "$(dirname "$p")")
  if [[ $id =~ $re ]] && e=$(date -j -u -f %Y%m%dT%H%M%S "${BASH_REMATCH[2]}" +%s 2>/dev/null); then
    if [ "$e" -ge "$L" ] 2>/dev/null; then n=$((n + 1)); hits="$hits $id"; fi
  else bad="$bad $p"; fi
done
if [ -n "$bad" ]; then echo "STOP unparseable:$bad"; fi
if [ "$n" -ge 1 ]; then echo "REPORT$hits"; elif [ -z "$bad" ]; then echo NONE; fi
```

`NONE`: no marker of this repo is at or after the launch, nothing to do. `REPORT <id>...`: stop and report below, naming each marker and giving the user its exact command `~/.claude/bin/local-implement drop --repo <root> --run <id>` to run if that run is this call's leftover; never run it yourself, since the marker may be another session's run. For each listed marker also give its `branch` and `head` fields (the branch and HEAD the run was seeded from; read them from the marker with `jq`, as data; a marker that has no such field is listed without it) and say whether its id matches a run id in the ledger (a run this session already holds), so the user can tell whether it is this call's leftover. `STOP unparseable: ...`: also stop and report below, naming what it printed (a marker or run id you cannot read, a launch epoch that is empty or not a number, or a repo root that is empty, not absolute, or not its own physical path: a trailing slash, a symlink or logical path such as `/tmp/...` that `pwd -P` writes as `/private/tmp/...`, or a directory that does not exist; an unsubstituted placeholder is one of these); an empty R or L is a STOP, never a NONE. When the snippet prints a `STOP` line and a `REPORT` line, report both: a marker that could not be read does not hide the ones that could. For an ACCEPTED run you hold the id of:
- Demoted before the acceptance record (no matching hunk, no probe, a VACUOUS probe, exit 10 or 1 from `gate`): `~/.claude/bin/local-implement drop --repo <root> --run <id>`; `drop` exiting other than 0 is a stop and report below.
- `apply` exit 0 (`settled`), or a complete `rollback` (`rolled-back`): the CLI removes the marker and the volume itself; nothing to do.
- `apply` exit 10 with reason `apply`: read the manifest as Local sections 7.6 says. No manifest, or `aborted`: the tree is untouched but the marker and the volume stay, so `~/.claude/bin/local-implement drop --repo <root> --run <id>` now, then Sonnet takes the same iteration. `partial`: `rollback` (no `--settled`) first; a complete one removes the marker, and Sonnet takes the same iteration.
- Stop and report, marker kept on purpose, the run listed with its exact `drop` command (the rule of the paragraph before Local sections step 1): `rollback` exit 10 `rollback-incomplete`; `apply` exit 10 with reason `apply` and a manifest `applying`, `applied` or `red`; `apply` exit 1 or any other status (read the manifest as Local sections 7.6 says first: a `partial` one is rolled back before the report, and an unreadable or unknown state is reported by name); `host-gate` or `drop` exiting other than 0; `gate` exit 12 after the run was accepted. These end the pipeline as stops, so the user decides.

Record every drop in the ledger.

### Termination and descope escalation (hard rules — these are enforced, not advisory)

- **Hard cap: 2 fix iterations.** If CRITICAL/HIGH findings remain after the second fix iteration, STOP. Do not fix again, do not start a third iteration on your own authority. Use `AskUserQuestion`:
  - Question: "The change has failed review N times. How should I proceed?"
  - Options: **"Ship passing layer"** (keep what passes review; revert/defer the failing parts), **"Revert failing layer"**, **"Split the change"** (separate branch/PR for the contested part), **"Continue fixing"** (grants at most 2 more iterations, once — after which stopping is unconditional).
  - Stopping here is required behavior, not premature stopping — it falls under CLAUDE.md's "Escalate instead of grinding" rule, same as the `/shipit` retry budget.
- **Diff-growth tripwire**: compare the diff-growth measure (under "Fix loop", which also counts new files) recorded each round, in every mode, over the rounds that carry an iteration number (a BLOCKED round with `iteration=none` is skipped) and a measure that exists (not `unavailable`). "Consecutive" means consecutive among those rounds: a round without an iteration number or without a measure neither counts as growth nor breaks the run. If the measure has **grown for two consecutive fix iterations**, the loop is redesigning under review, not fixing — trigger the same escalation immediately, regardless of iteration count. Historical sessions grew +2784 → +4124 lines over 11 rounds before a manual descope resolved it in one.
- **Layer-separation heuristic**: if blocking findings concentrate in one separable layer/feature while the rest of the change passes round after round, proactively propose shipping the passing layer and reverting or deferring the failing one — do not wait for the cap to force it.
- **Design-failure signal**: a layer that fails successive rounds *for a different structural reason each time* is a design problem, not a bug backlog. Patching it further is waste — route it through the Design Gate in CLAUDE.md (plan-file design + adversarial design review) before any more code.

After the final iteration, display a summary: "Review complete. Fixed N findings across M iterations. K actionable findings remain."

### Wrap-up (standalone local mode only)

Whichever way a standalone `/review --local` ends (the summary above, a "Clean review", a "Skip", or a stop and report), close with a short local summary from the ledger, then release the lock ("Ending the session" above). Under `/deliver` the Wrap-up of deliver.md carries this summary instead. It states:
- the fix rounds that ran locally and were applied (round, run id, files), and each round that was rolled back, plus every blockers warning (`blockers-warning=` in the ledger, with the model's text);
- every round that went to Sonnet, and why (the fallback reason, `busy`, `budget`, no parity record, demoted, rolled back);
- how much of the 3-hour local budget was used (`spent`);
- every excused gate (red in the 7.1 host-gate file with no increase, so `repo-gate` still ends `FAIL` on it);
- every **deferred** Terraform gate (`deferred=` in the ledger), with the line: "Terraform in <dirs> was not validated locally: fmt only. `/review` opens no PR, so the PR's Harness pipeline must validate it when this change gets one."

If `LOCAL_IMPLEMENT_DISABLE=1` was set, or no round was sent to `local-implement`, say that instead.
