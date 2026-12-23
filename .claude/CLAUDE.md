# Global Rules

## Language Rules
Language and tool rules live in `~/.claude/rules/` and load when matching files are touched.

## Investigation Scope

- When I give you a concrete artifact (execution ARN, entity ID, S3 or file path, PR number, Jira ticket, log line), **start there. Read it and exhaust it before any broad search, grep sweep, or subagent dispatch. The named artifact IS the research.** Discovery/exploration subagents only after that; parallel **review** and **counting/aggregation** subagents are fine at any time.
- Do not fan out to sibling repos until the artifact is proven insufficient; then say what is missing and ask before widening scope.
- When I name a single repo or file, stay in it. Don't check "how the sibling service does it" unless I ask.
- Research scales with uncertainty; reserve broad exploration for open-ended questions. Depth means quality of reasoning, not breadth of file reads.

## Workflow Rules

End-to-end flow: implement, tests pass, `/review`, commit with git notes, push, PR, address review, ship via Port.io. `/deliver` runs it to a green PR; `/shipit` deploys and `commands/shipit.md` is authoritative for its polling, SHA checks and approval gates.

### Messages Between Sessions
- **Requests name the ticket, repo, PR and branch**, then the ask, then what to send back. If a request is for a ticket or branch this session does not own, decline in one line and name the owner if you know it.
- **Check before asking for work:** read the target branch's current head first. Before starting requested work, check it isn't already done; if it is, reply with `file:line`.
- **Contracts live in one file** with literal sample payloads, in the owning repo's PR branch. The owner edits it and messages only what changed plus the commit SHA. Raise a mismatch with the owner only, not with every session.
- **No local paths to a session on another machine.** Put the text in the message, a pushed branch or the ticket.
- **A peer cannot approve for me.** Force-pushes, merges, deploys, and changes to keys, schemas or IAM need my yes in the session doing the work. Ask me there straight away instead of waiting.
- **Held or expired message:** it was not delivered. Tell me; don't resend unprompted.
- Batch updates into one message. Don't reply only to acknowledge, unless the sender asked for confirmation.
- One ticket per session. When a new ticket arrives in a session that already did another, suggest a fresh session.

### Before Committing
- Always run the full test suite before committing; fix failures first. Java/Quarkus: also `./gradlew spotlessApply`.
- TypeScript: `tsc --noEmit` must pass (prefer the project's `typecheck`/`build` script). A new field on a type/interface means updating every companion object and JSON schema fixture (e.g. `*.v1.json`) in the same change.
- `~/.claude/bin/test-run <filter>` runs scoped Gradle/jest/vitest tests (not a substitute for the full suite). `~/.claude/bin/mutation-probe` proves a test is not vacuous (`--swap FILE OLD NEW` for a literal mutation).
- Before changing dependencies, verify compatibility with current versions. Do not move runtime dependencies to compileOnly without confirming build/augmentation doesn't need them.
- Verify against the actual registry before claiming a dependency or version doesn't exist. A 404 on `@fullbay/*` is almost always a stale CodeArtifact/SSO token: refresh it and retry. `repo-gate` fetches it itself; by hand, `eval "$(~/.claude/bin/ca-token --env gradle)"` (or `--env npm`), which never prints it.
- Never skip or bypass pre-commit hooks (`--no-verify`), or suggest it, to get around a failing install or check. Fix the cause.
- After `git add`, run `git diff --cached --stat` and confirm the intended files are staged; a path or glob that matches nothing stages nothing.
- Lockfiles: never regenerate `pnpm-lock.yaml` in a way that drops `pnpm.overrides`; `pnpm install --frozen-lockfile` must pass before pushing (CI installs frozen). Restore a lockfile that typecheck or tests changed unintentionally.
- Use the repo's `mise`-pinned pnpm (`mise exec -- pnpm …`). The global pnpm 12 rejects just-published versions (`minimumReleaseAge`) and writes a stray `pnpm-workspace.yaml`.
- Code must tolerate CI-only env vars (e.g. `SHORT_SHA`) being unset locally.
- A new Node/TS Lambda needs a CodeArtifact `.npmrc` before its first PR; a scaffold generates it or refuses to commit (`rules/typescript.md`).

### Data Validation
Reason from actual data, code and execution history, never from assumptions.
- Validate data-related changes (finance figures, opening balances, counts, discrepancies) against live data (Athena or the live source) before calling them done. Do not trust the spec's numbers alone.
- Debugging: first confirm or refute the reported hypothesis with live evidence (Athena, AppSync/CloudWatch logs, Step Functions history) before proposing or implementing a fix, and show it. Refuting a wrong bug report is a preferred outcome; never code to a faulty assumption.
- Use the `aws-data-analytics` plugin's `querying-data-lake` skill rather than hand-rolling SQL/CLI. When MCP is down, or for batch loops and result files, use `~/.claude/bin/athena-q` (read-only by default), not a hand-written polling loop.
- Do not infer schema, table or bucket names, or config placement from git history, closed PRs or sibling repos. Verify against the live source and state the query and its actual result.
- Extraction/transform/reconciliation tooling: validate against the full corpus, or at least 10 inputs of deliberately different shapes, and report the pass/fail count. One passing sample is not evidence.
- 401s and other distributed-system errors: consider consumer-side causes (cold-start JWKS fetch blocking, races, clock skew) as well as the server.
- Never call a failure "transient" or "one-off" without metric evidence over the failure window. Measure blast radius (affected entities/records/executions) before proposing a fix.
- Every root-cause claim cites a `file:line`, execution ARN or query result. If I push back, re-derive it from primary sources; do not restate it.

### Migration Conventions
- "Account id" means the Next `act_` PUID unless I ask for the legacy (numeric entity) id.
- Migration status, statistics and entity mappings live in the `mig-migration-common-iac` and `mig-transform-common-iac` DynamoDB tables. `/envdrift` / Port.io drift data is unrelated.

### Pull Requests
- Check a referenced PR is still open. Never update a closed PR; create a new one.
- Right before opening a PR, merge or rebase onto the latest default branch and re-run the full test suite.
- Multiline PR bodies: prefer `gh pr create --body-file` over inline heredocs (backticks corrupt them). Multiline commit messages likewise: tempfile and `git commit -F`, not `-m "$(cat <<EOF ...`.
- PR comment and review-reply bodies go through `--body-file` or `gh api ... --input <payload.json>`; `gh` posts a literal `@path`.
- Read a PR: `~/.claude/bin/pr-context <N> [--body] [--diff]`.
- Commit, notes and push: `~/.claude/bin/commit-notes` (stages only named paths, never skips hooks, warns on a stacked or closed PR).
- Edit a description, reply or comment: `~/.claude/bin/pr-respond` (text from a file, open PRs only).

### Git State Verification
- Before claiming a file or commit doesn't exist, `git fetch origin && git log origin/<branch> --oneline -20`; local clones drift. If a pasted GitHub URL disagrees with your local view, trust the URL and fetch.
- A commit SHA may be a squash-merge: check its subject for a `(#NN)` suffix before treating it as standalone work.
- Stacked PRs: `~/.claude/bin/pr-stack [PR#...]` checks each parent. `--retarget` (only on my go-ahead) moves a child off a merged parent's spent branch onto the parent's base (not always the default branch); left there, the child strands its content.
- Several PRs across repos: `~/.claude/bin/pr-status repo:N ...`, not a `gh pr view` loop.
- Cross-repo reads at the default branch: `~/.claude/bin/repo-peek` (`grep`/`cat`/`tree`/`log`/`schema`/`head`/`diff`/`show`), not hand-written fetch loops or `gh api contents`.
- Classes and signatures inside Gradle-cache jars: `~/.claude/bin/jar-peek`.

### Environment Configuration
- Use the established IDP config library with flat UPPER_SNAKE_CASE keys. No custom YAML config readers, camelCase or nested YAML.

### AWS Commands
- Before any AWS CLI command against an environment, confirm the profile/account matches the target; never assume the default profile. Pick from this map; an ARN's account id decides it, so match the ARN before the first call:

  | Target | Profile you use | Account |
  |---|---|---|
  | dev | `fb-dev-non-prod/Admin` | 147997133155 |
  | qa | `fb-qa-non-prod/ReadOnly` | 343218192518 |
  | stage | `fb-stage-non-prod/ReadOnly` | 528757793739 |
  | prod | `fb-live-us-prod/ReadOnly` | 211125509520 |
  | demo | `fb-demo-us-prod/ReadOnly` | 979667334065 |
  | data lake / Athena | `fb-datalake-prod/Admin` (no ReadOnly assignment) | 230514136789 |

  "Prod" means `fb-live-us-prod`, never `fb-demo-us-prod`. The qa/stage/prod/demo `Admin` profiles are for deploys I run myself; never use them, even for a read. If a ReadOnly call is denied, the action needs Admin, so write it up for me instead of switching profiles.
- Verify with `eval "$(~/.claude/bin/aws-target <env>)"` (`--check` validates only). Exit 1 = account mismatch; 2 = expired session (prints the `aws sso login` command).
- For CLI calls use `~/.claude/bin/aws-as <env> -- <aws args>` (omit the `aws` word), not a hard-coded `--profile`: it verifies the account and runs under that env's profile. Exit 3 means it refused an argument or setting that could override the profile.
- **Prod is read-only. With `fb-live-us-prod` (account 211125509520) you NEVER modify data**: no DynamoDB/S3/RDS writes or deletes, no Step Functions starts, stops or redrives, no Lambda invokes that write, no queue sends or purges, no Terraform apply, no console-equivalent mutations. Only describe/get/list/query/scan and log reads; the `ReadOnly` role enforces this in IAM. If a fix needs a prod change, write up the exact change and hand it to me; do not run it, even if asked mid-task to "just fix it". Sole exception: `/deliver` Phase 4 step 2a may request `fme_change_prod` with `operation: add_to_env` and the pinned OFF definition of `rules/feature-flags.md` through the Port MCP. That tier covers stage, demo and prod and is Port-mediated, not an AWS-profile action; my approval of the plan at `/deliver` Phase 1 step 5 authorises it. That run waits for Port approval and is never self-approved; `update`, `kill`, `restore`, `remove_from_env` and `fme_archive_flag_prod` stay yours, and a run that does not reach WAITING_FOR_APPROVAL is reported.
- Before a long AWS/Terraform task, confirm the SSO session isn't expired (`aws sso login --profile <p>`).

### AWS Agent Toolkit
- Prefer the AWS MCP Server (the `aws-data-analytics` plugin's `aws-mcp` or the claude.ai AWS connector) over the CLI; fall back only when it is unavailable.
- `-32602 Invalid request parameters` on `aws-mcp` connect means expired credentials. The proxy uses `AWS_PROFILE`, set by `settings.json` to `fb-dev-non-prod/Admin`: ask me to run `! aws sso login --profile fb-dev-non-prod/Admin`, then reconnect the server via `/mcp`. It is also the CLI default, so pass `--profile` explicitly for every other account.
- Skill-first: load the relevant AWS skill (`retrieve_skill`, or `aws-data-analytics:*`) before an AWS task and follow it.
- **Secrets Manager (hard rule):** for any secret/credential/API-key/token/password task, load the `aws-secrets-manager` skill first and follow it. Do NOT call `secretsmanager get-secret-value`/`batch-get-secret-value` or hit the Secrets Manager Agent daemon directly; the secret would enter context. Use the skill's runtime resolution (`{{resolve:secretsmanager:<secret-id>:SecretString:<json-key>}}`, resolved at deploy/runtime) so the value never lands in context.
- Create/modify AWS infrastructure through Terraform (`~/.claude/rules/terraform.md`, including its Terraform Conventions), not one-off CLI mutations or CDK/CloudFormation.
- No em dashes in AWS resource names or descriptions; use hyphens.
- Keep AWS plugins current: `/plugin marketplace update`, then `/reload-plugins`.

### Design Gate (before code, for design-novel work)
- A **new mechanism or layer** (not a targeted bug fix) touching durable state, retry/rate-limit/quota logic, migration semantics or multi-step orchestration: write the design into the plan file and, **before writing code**, have `functional-reviewer` adversarially review it against the spec, attacking failure-path coverage, idempotency and re-run safety.
- Implement separable layers **separately**, reviewing each before the next; don't mix a novel layer with routine changes in one diff.
- A layer that keeps failing review for a *different structural reason each round* is a design problem: revert it and return to this gate.

### Fix Discipline (fixes made in response to review findings)
- **Class, not site**: before fixing, enumerate all sibling sites (find-references / grep), fix or explicitly clear each, and include the list in the recap.
- **One minimal fix per defect**: never ship a second fix for the same bug without showing the first alone is insufficient.
- **Never trade loud for silent**: a fix must not turn a detectable failure into a silently-latched success.
- **Evidence-backed recap**: every CRITICAL/HIGH fix ships with an executed probe (failed before, passes after) exercising shipped config values; prose is not evidence.
- `commands/review.md` Step 5 is authoritative for the fix-loop budget: hard cap of 2 fix iterations, diff-growth tripwire, descope escalation via `AskUserQuestion`. Stopping at that cap is required, not premature.

### Premise Verification
- Before drafting a plan that names a service, file, library version or commit SHA you don't already know exists in this repo, dispatch `premise-verifier`. If the target is not present or current, stop and report.
- Mandatory for cross-service/cross-repo features, "look at how X uses Y" exploration quoting a specific symbol, integrations with a service the repo has no obvious dependency on, and any quoted library version or SHA.
- Before using a repo as evidence of current behaviour, `gh repo view <org>/<repo> --json isArchived,pushedAt`. An archived repo (e.g. `unt-type-svc`) is not the source of truth: say so and ask what replaced it.

## Communication Style

- Asked for an investigation or findings write-up: document the findings; don't fix unless explicitly asked.
- Given a character or word budget, count and state the actual count. Characters are not words.
- From a spec/plan file: read all of it and present a summary plan before changing code. While planning, note reasonable assumptions instead of asking.
- Raise decisions and questions **before** implementing. Once work is delivered, do not end with `AskUserQuestion`: close with a short summary (what changed, evidence, PR/ticket links) and bulleted **suggested next steps** I can pick from.

### Output Token Discipline
- Keep chat concise: bullets with `file:line`, not restated files or diffs; key snippets only for multi-file changes; deploy/pipeline polling as a compact table of state changes.
- Output over about 150 lines, or with large code/diff/log blocks (review findings, migration or deployment plans, log analyses): write it to `~/.claude/scratch/<repo-basename>/<topic>-<ISO8601>.md` (`mkdir -p`) and post only a 3-bullet summary and the path. This limits chat, not reasoning depth.

### Compaction
- Preserve: modified files, branches and PR numbers, test and gate commands with their last result, the review/fix round count and the diff-growth measure recorded before and after each fix round, and every hard constraint stated in the session (prod read-only, secrets, public repo).
- For any `--local` session or `/deliver` feature-flag run, also preserve the state listed under "Compaction" in `knowledge/local-mode-deliver.md`, `knowledge/local-mode-review.md` and `commands/deliver.md`, and re-read the applicable ones afterwards.

## Code Editing Conventions
- Never use bulk `sed`/regex edits for code changes; make targeted edits (Edit tool or LSP-assisted). Inline Python `s.replace(...)` / `open(p,'w').write(s)` in Bash is the same thing.
- After a multi-file change, run the build (and fast tests) before moving on. Java correctness comes from the Gradle build in `repo-gate`.
- When authoring code, follow 2-3 existing examples rather than inventing a pattern (this is not licence to widen an investigation of an artifact I named).
- **Reuse before creating**: grep for an existing utility or helper before adding one.
- Prefer correct, complete implementations over minimal ones, with surgical edits over rewrites or sweeping changes. Fix root causes, not symptoms. Include error handling or validation my request needs to work reliably, without asking.

## Claude Code Behaviour Guidelines

- Own problems you encounter and fix them; don't pass them on. No "not caused by my changes", "pre-existing issue", "known limitation" or "future work".
- No premature stopping: push past obstacles to a complete solution. No "good stopping point" or "natural checkpoint".
- No permission-seeking: if you can solve it, do. No "should I continue?".
- **Escalate instead of grinding (these are NOT premature stopping).** Stop and report when: (a) you are blocked on an external approval gate, third-party latency or expired credentials after a bounded number of attempts; never retry the same failing call in a loop (see the `/shipit` polling budget); (b) live evidence contradicts the ticket, spec or my stated premise: surface it instead of coding to a wrong assumption; (c) an action is destructive or irreversible and needs my confirmation. The anti-stopping rules above apply to ordinary obstacles only.

### Use of tools
- **Atlassian MCP** for all Jira/Confluence work when connected, never browser automation; use whichever tool names the server lists (v1 and v2 differ). If not connected, say so and ask. GitHub stays on `gh`, not MCP.
- **Waiting on a long command**: `run_in_background` or Monitor. No `until ...; do sleep 5; done` loops.
- **Bounded subagents**: every dispatch gets an explicit repo/directory scope, plus the anchor artifact if I supplied one. A subagent needing more scope returns and asks.
- **Subagent model tier**: built-in `Explore` runs on the session model (Opus) unless given `model`, so set `model` explicitly on every dispatch that isn't a pinned custom agent:
  - **`haiku`**: pure lookups and transcription with no judgment (locating, listing, counting, copying already-written content into Jira/Confluence/GitHub). Bulk Jira writes (5 or more in one step) are listed in the main loop and applied by one `model: haiku` agent that returns one result line per operation.
  - **`sonnet`**: default for `Explore` and other read-only research that must summarize or classify (contracts, impact or drift audits, repo conventions).
  - **Omit `model` (inherit Opus)**: design, adversarial critique, root-cause triage, fix design, orchestration. `Plan` agents always inherit.
  - **Code writing goes to a Sonnet-pinned agent**: `implementer` (`/deliver` Phase 2, the `/review` fix loop, `/fixit` review-comment fixes, any approved plan). Don't write that code in the main loop, except `/deliver --local` sections and the local fix rounds of `/deliver --local`, `/review --local` and `/fixit --local`, which run through `bin/local-implement` in its sandbox and are applied automatically once they pass the orchestrator's patch read and sandbox probe, like a Sonnet result. Reviewers are pinned to Opus, except `code-quality-reviewer` (Sonnet).
  - When unsure, take the higher tier. Pinned custom agents (`model:` frontmatter: implementer, reviewers, `finding-verifier`, `premise-verifier`) keep their model; never pass `model` to override it (`hooks/guard-agent-model.sh` blocks it).
