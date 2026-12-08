---
name: impl-plan
description: Build, publish and refresh a phased implementation plan as a claude artifact with live PR-status colours (green completed, yellow PR out, orange design gate, red not started), from a claude artifact URL, an apex TDS path, or the current session's design. Use when the user asks for an ordered or phased implementation plan, a plan "in plain english", or to "review the PRs, update the plan and colour code it". Args: `<source> [--ticket <EPIC-KEY|PROJECT>]` to build, or `--refresh <artifact-url>` to re-score and republish.
argument-hint: "<artifact-url | apex TDS path> [--ticket <EPIC-KEY|PROJECT>]  |  --refresh <artifact-url>"
---

# /impl-plan

The plan is **data**: you write `plan.json` once (schema: `~/.claude/skills/impl-plan/plan.schema.json`). Two scripts do the rest at no model cost:

- `~/.claude/bin/impl-plan-status plan.json [--discover] [--write]` validates, reads PR states from GitHub, and writes each step's `status` and `statusWhy`. Never write those two fields (or `stale`, `prStates`, `warnings`) yourself.
- `~/.claude/bin/impl-plan-render plan.json > index.html` renders the one fixed page template (an HTML fragment; the Artifact publisher adds the doctype/head/body). Don't hand-write or hand-edit HTML.

Status rules (script, in order): orange design gate (required and not approved, even with PRs) > green (`doneWhen: merged` with every PR merged, or `doneWhen: manual` with `done: true`) > yellow (any PR open, or a manual step with PRs not marked done) > red (no PRs). Merged means green, so a deploy or live check is its own `doneWhen: manual` step.

Parse `$ARGUMENTS`: `--refresh <url>` goes to step 7; otherwise `<source>` (optional) and `--ticket <key>`.

## Workflow

1. **Read the source in full.** The named artifact is the research: don't fan out to other repos or sources.
   - Claude artifact URL: `Artifact action:read`. If it has a `plan.json`, this is a refresh: go to step 7.
   - Apex TDS: apex's default branch is `main`. Run `git -C ~/git/apex fetch && git -C ~/git/apex log origin/HEAD -1` first, and read the TDS from `origin/HEAD` with `git -C ~/git/apex show origin/HEAD:<path>` so a stale local checkout doesn't matter (don't pull or modify the user's checkout). TDSs live at `domains/<domain>/design/<slug>/design.md`; locate one with `git -C ~/git/apex ls-tree -r --name-only origin/HEAD domains | grep -E '/design/[^/]+/design\.md$'`. The old path `domains/<domain>/tds/<slug>.md` may hold a "# Moved" stub pointing at the new path: follow it. Component and Service Design and Data Models and API Contracts become the work, Acceptance Criteria become each step's done-when, Applicable ADRs become step notes.
   - No argument: the design in the current session.
2. **Premise-check the repos.** For every repo named, run `gh repo view fullbay/<repo> --json isArchived,pushedAt`. Set `exists: true` or `exists: false` (new repo). If a repo is archived, stop and ask which repo replaced it.
   - Repos may live outside `fullbay` (e.g. `fb-shared-infra/OpenSearchIndexer`): use `owner/repo` as the repo name in that case.
   - If the source names a repo that doesn't exist but an obviously equivalent one does (search `gh search repos <keyword> --owner fullbay`), use the real one, say so in the step's `work`, and add an open question to correct the source.
   - When the source and the built code disagree (check the repos' merged PRs), record the disagreement as an open question. Don't silently follow either.
3. **Draft `plan.json`.**
   - Steps are ticket-sized, one PR per repo where possible, grouped into phases by dependency. `plain` is the plain-English summary: what the step does, no jargon.
   - Set `designGate.required` by CLAUDE.md's Design Gate criteria: a new mechanism touching durable state, retry or quota logic, migration semantics or orchestration. Give a one-line `reason`. `approved` is the approval date or `null`.
   - Gaps and ambiguities in the source become `questions`, each with the step ids it `blocks`. Don't ask them interactively.
   - `plan.title` is a 2-4 word name. `plan.slug` names the scratch directory.
4. **Validate and score:** `~/.claude/bin/impl-plan-status plan.json --discover --write`. Exit 2 names the bad field: fix the plan and rerun. `--discover` only prints suggested PRs; confirm each against its ticket before adding it to a step's `prs`, then rerun. Exit 1 means gh failed: the steps that need it are marked stale (never green unless every readable PR is merged and every unreadable PR was last seen merged) and each unreadable PR is a "PR state unknown" warning: report it, don't paper over it. Exit 2 can also mean `plan.json` changed while it was being scored: nothing was written, rerun.
5. **Render:** `~/.claude/bin/impl-plan-render plan.json > index.html`. The page opens with a dependency graph built from each step's `dependsOn`, so keep those accurate.
6. **Publish** with the Artifact tool. Include `plan.json` as a supporting file next to `index.html`, so a later session can refresh from the URL alone. Keep a local copy of both at `~/.claude/scratch/plans/<slug>/` (`mkdir -p`). Load `artifact-design` once, as the tool requires; the template is fixed, so no new design pass is needed.
7. **`--refresh <url>`:**
   - `Artifact read path:"plan.json"` and save it to `~/.claude/scratch/plans/<slug>/plan.json`;
   - run `impl-plan-status plan.json --discover --write`, then `impl-plan-render`;
   - republish to the same URL;
   - report only the changes, as a compact table: step, old -> new status, why. If nothing changed, say "no changes".
   - Step in only for what the script flags: a suggested PR it couldn't place, or a `manual` step (ask whether it is done, then set `done`). Everything else is script output.
8. **`--ticket <key>`** (an epic key or a project): this is outward-facing, so confirm first. A plan can span several Jira boards; the repo-to-board map is `~/.claude/knowledge/repo-boards.json`, and `impl-plan-boards` does the grouping, not you.
   - **8a. Group.** Run `~/.claude/bin/impl-plan-boards plan.json`. It prints `repos`, `unmapped`, `boards` (most stories first), `stories` (one per step and board, in plan order, each with that board's `repos`, `existing` and `otherTickets`), `mixedSteps`, `epics` (`plan.epics`) and `crossBoard`. `existing` is the step's tickets already on that story's board; `otherTickets` is the step's tickets on a board that has no story for the step (an older single-board run ticketed it there). Exit 0 means every repo is mapped, 1 means some are not (the list is still printed; a missing map counts as an empty one), 2 means an invalid plan or map. A non-empty `mixedSteps` (steps with both mapped and unmapped repos) means stop and map the repos (8b): never ticket while it is non-empty.
   - **8b. Unmapped repos.** Ask once, in one `AskUserQuestion` that lists every repo in `unmapped` and asks for each one's Jira board (project) key. Take the options from the Atlassian MCP's project list so they are real. Save the answers with `~/.claude/bin/impl-plan-boards --set REPO=KEY ...` (a repo name ending in `-` maps every repo with that prefix), then rerun 8a until it exits 0, so every repo is mapped. There are no "intended unmapped" repos: a repo that should not be ticketed is not a `--ticket` concern, so ask the user which board it belongs to anyway. Never overwrite an existing mapping without the user's say-so (`--replace`). Once it exits 0 a board-`null` story exists only for a step with no repos at all; put that single story on the epic's board.
   - **8c. One board** (`crossBoard` false): as before. `--ticket` is an epic key or a project.
   - **8d. More than one board.** Ask which board hosts the epic, or whether to use an existing epic key; offer the first of `boards` (the board with the most stories) as the default. If `--ticket` already names an epic or a project, use it and don't ask. A `--ticket` value that disagrees with the map never moves a story: the value only supplies the epic (an epic key) or the epic's home board (a project), every story still goes to its mapped board, and each mismatch (an epic or project that is none of the plan's `boards`, or a key that differs from an entry already in `epics`) is shown in the confirmation list in 8f.
   - **8e. Preflight, read-only.** For each board, confirm through the Atlassian MCP that the Story and Epic issue types exist and that a story there can take a parent from another project (company-managed Jira allows it; a team-managed project does not). If any board fails, stop and report the board and the reason. Nothing is created.
   - **8f. Build the list in the main loop.**
     - Epic: if `--ticket` named an epic key, use it; else if `epics` is non-empty, reuse its entry (ask which when there are several) and do not create another; else one new Epic: title `plan.title`, description the plan summary plus the artifact link.
     - Stories, one per entry in `stories`, except that an entry whose `existing` is non-empty is skipped (a re-run must not duplicate it). A board-null entry (a step with no repos) is placed on the epic's board, and is likewise skipped when its step already has a ticket on that board. Show every skipped story in the list as "already ticketed" with its keys. An entry with non-empty `otherTickets` and empty `existing` (a step ticketed under the old single-board flow, or a board-null step with any ticket) is shown as "ticketed on another board (<keys>)" and defaults to SKIP; create it only if the user opts in on the confirmation list.
     - Each created story: titled `[<step id>] <title>`, with `parent = <epic>`, the step's work and plain English in the description, and "is blocked by" links from `dependsOn`. The target of a dependency is the step's tickets, new or existing. A story that depends on a split step (one with stories on more than one board) is blocked by EVERY story of that step, and every story of a split step carries that step's own `dependsOn` links.
     - "Relates" links between the sibling stories of a split step (the same step id on more than one board).
     Show the list grouped by board, with the cross-board steps and any `--ticket` mismatch marked, and wait for the user's confirmation. Don't create anything before then.
   - **8g. Create.** After confirmation, one `model: haiku` agent (CLAUDE.md bulk-Jira rule) creates the epic first (only if it is new), then the stories, through the Atlassian MCP, and returns every key it created, INCLUDING when something fails: one line per created issue (the epic, then each story: step id, board, key), plus the failing issue's error. If the epic fails, it creates nothing else.
   - **8h. Record.** Write each new key into its step's `tickets` (a split step gets one key per board) and add the epic key to `plan.epics` if it is not there, then rerun steps 4-6 (re-score, re-render, republish). On a partial failure do the same recording first, before reporting anything: write the epic key into `plan.epics` and every story key the agent returned into its step's `tickets` in `plan.json`, then report the failure. The next run's `existing` and `epics` then see them, so a re-run skips what was created and creates only the rest.

## Rules

- `plan.json` is the source of truth; the HTML is disposable. To change content, edit `plan.json` and re-render.
- Fixtures, examples and tests in the dotfiles mirror use made-up repos and ticket keys only.
- The repo-to-board map lives in `knowledge/repo-boards.json` (write it only with `impl-plan-boards --set`); fixtures and tests use made-up boards only. The map is machine-local and never synced: `dotfiles-sync` skips it, and the dotfiles copy is only an empty mirror. To share mappings between machines, back-port by hand (copy the live file into the dotfiles mirror).
- Don't create Jira tickets, or publish anywhere but the claude artifact, unless the user asked for it in this run.
