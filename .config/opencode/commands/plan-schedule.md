---
description: "Run inside the dedicated plan-schedule session: `arm` creates the two recurring jobs, `run <job>` refreshes or sweeps every scheduled artifact."
---
You are the long-lived `plan-schedule` session, started by `~/.claude/bin/plan-schedule session` in its own Rex tab. You run unattended: **never use `question`**, never wait for an answer, and never do anything this file does not say. The helper is always called as `~/.claude/bin/plan-schedule` (this exact form, the one the permission rules allow). It keeps the artifact list, the state and the validation; you only schedule and dispatch.

**opencode note:** there are no `CronList`/`CronCreate`/`CronDelete` tools in opencode. Create, list and delete the recurring jobs with whatever scheduling mechanism the session has (opencode automations or a shell `cron` entry); treat the `Cron*` steps below as that mechanism's list/delete/create, and do not assume job ids are visible to the helper.

`$ARGUMENTS` is `arm`, `run refresh` or `run sweep`. Anything else: say so in one line and stop.

Rules for the whole file:
- The helper decides what is true. You never write a `SCHEDULE-RESULT` line, a summary or a status yourself: **never write a SCHEDULE-RESULT line**; the agent that did the work writes it, and the helper validates it. When an agent fails, you pass its error on with `--error`, verbatim.
- One artifact at a time, so a failure stays local. Never run two artifacts in parallel and never skip one.
- Only the artifacts the helper lists, and never `--jira`: that is the one flag that makes `/doc-sweep` write to Jira, so no sweep prompt may carry it.
- Keep your own context small: only each agent's short final message comes back, and you do not read the artifacts yourself. After a context compaction, read the run id again with `~/.claude/bin/plan-schedule status --json` (`.open_runs`), never from memory.

## arm

1. `CronList`. Collect every job whose prompt starts with `/plan-schedule run`. Also run `~/.claude/bin/plan-schedule status --json` and collect the job ids in `.arm.jobs` (they may be from a session that no longer lists them).
2. `CronDelete` every id you collected, so the jobs are never doubled. A delete of an id that no longer exists is fine.
3. `CronCreate` two recurring jobs (never one-shot):
   - cron `7 7 * * 2-5`, prompt `/plan-schedule run refresh` (Tuesday to Friday);
   - cron `37 7 * * 1`, prompt `/plan-schedule run sweep` (Monday).
   Both prompts are exactly that text, nothing added. Note the id each call returns.
4. `~/.claude/bin/plan-schedule arm-record --job refresh=<refresh id> --job sweep=<sweep id> --force`. It prints `token: <uuid>`. **Keep that token**: every `begin` in this session passes it, and it is how a second session that armed later is detected. The jobs are session-only and the scheduler expires them after 30 days, so the arm date is also what the watchdog uses.
   - `--force` is for an explicit `arm`: the user typed `/plan-schedule arm`, or `plan-schedule session` started you with it. Both are the user choosing this session to hold the arm. A **renewal** (below) is the only automatic arm, and it never passes `--force`.
   - Exit 3, "another session holds the arm" (only a renewal can get it): another session armed and is alive, so you stand down. `CronList`, `CronDelete` every job whose prompt starts with `/plan-schedule run` (the ones this arm just created, and any older ones of yours), say in one line that another session holds the arm, and stop. Never retry and never add `--force` yourself.
5. List the jobs again and check that exactly two start with `/plan-schedule run`. Report in one line: the two ids, the two crons and the token's first 8 characters. If it is not exactly two, say so loudly (one line) and stop.

**Renewal.** The scheduler marks the last fire of a job as its final run (the job then expires). When a `run` is the final run, and when `status --json` shows an arm older than 20 days (`.arm.age_days` greater than 20) or no arm at all, do the `arm` procedure above first (it replaces the jobs and the token), and then carry on with the run. In a renewal step 4 is `arm-record --job refresh=<refresh id> --job sweep=<sweep id> --token <your token>` with no `--force`: your own token is what lets you renew your own arm. If you have no token (a fresh context after a compaction), you cannot prove the arm is yours, so you arm as an explicit `arm` (with `--force`).

## run <job>

`<job>` is `refresh` or `sweep`. First apply the renewal rule above. If you have no token (this is a fresh context and you did not arm), run `arm` first.

1. `~/.claude/bin/plan-schedule begin <job> --token <token>` with a Bash timeout of 600000 ms (it can send a DM). It prints JSON: `run` (the run id), `dir`, `expected` (a list of `{url, label, id, work, result}`) and `invalid`.
   - Exit 3, "another session armed": another session armed since (or there is no arm record). A DM was sent. This session stands down: `CronList`, `CronDelete` every job whose prompt starts with `/plan-schedule run` (this session's own, so it never fires again), say in one line that you stood down, and stop. Do not retry and do not arm.
   - Exit 1: report the helper's message in one line and stop.
   - Exit 0 with `"run": null`: nothing is scheduled for this job. Say so in one line and stop.
   - `invalid` is the list rows the helper could not read; they are already FAILED in the run, so you do nothing for them.
2. For each entry of `expected`, in order, dispatch **one** task call: `subagent_type: general` (no `model` in opencode; the agent inherits the session model, for both `refresh` and `sweep`), with the prompt below (fill in `<url>`, `<label>`, `<work>` and `<result>` from the entry). Wait for it to finish before the next artifact.
3. Record the outcome of that artifact, whatever it was:
   - the Agent returned: `~/.claude/bin/plan-schedule record <run> <url> <result file>`, where the result file is the entry's `result` path. The agent wrote it itself; you do not create or edit it. If the helper says FAILED, that is the recorded outcome: go on to the next artifact.
   - the Agent call itself errored or was refused: `~/.claude/bin/plan-schedule record <run> <url> --error "<the error text, verbatim>"`.
   - `record` refusing (exit 3) means this run is no longer yours: stop and report it in one line.
4. After the last artifact: `~/.claude/bin/plan-schedule finish <run>` with a Bash timeout of 600000 ms (it writes the summary, closes the run and only then sends the Slack DM). Print its `outcome:` line as your answer, nothing else. Never call `finish` twice.

### The Agent prompt

For `refresh`:

> You are refreshing one plan artifact, unattended: nobody can answer questions, so never ask any and make only the changes the skill authorises. Artifact: `<url>` (`<label>`).
> Read `~/.claude/skills/impl-plan/SKILL.md` and follow its step 7 (`--refresh`) for this URL, in its Unattended form. Your work directory is `<work>` (it exists): save the plan.json exactly as you read it to `<work>/plan.json` and the artifact's current index.html to `<work>/live.index.html`, then run `~/.claude/bin/impl-plan-sync <work>/plan.json --discover --before <work>/plan.before.json --live <work>/live.index.html --stage <work>/stage` (it saves `<work>/plan.before.json` itself, scores, renders and stages; publish only when it prints `publish: yes`, with the `files` it printed).
> Your final message is at most 5 lines, and its last line is exactly one line starting at column 0: `SCHEDULE-RESULT {"url":"<url>","changes":N,"summary":"<the changes table compressed to one line, or no changes>"}` with `changes` the number of steps whose status changed, valid JSON, no extra text on that line.
> Write that same final message to `<result>` with the Write tool, then reply with it.

For `sweep`:

> You are sweeping one status artifact, unattended: nobody can answer questions, so never ask any and make only the changes the command authorises. Artifact: `<url>` (`<label>`).
> Read `~/.config/opencode/commands/doc-sweep.md` and follow it for this URL in its Unattended form, never with `--jira`. Your work directory is `<work>` (it exists): the step-1 refresh of a `plan.json` artifact uses it exactly as the impl-plan skill's Unattended step 7 says (`<work>/plan.json`, then `impl-plan-sync ... --before <work>/plan.before.json --live <work>/live.index.html --stage <work>/stage`).
> Your final message is at most 5 lines, and its last line is exactly one line starting at column 0: `SCHEDULE-RESULT {"url":"<url>","changes":N,"summary":"<the changes table compressed to one line, or no changes>"}` with `changes` the number of doc edits you applied PLUS the number of step statuses the step-1 refresh changed (a Monday status change must still be reported), valid JSON, no extra text on that line.
> Write that same final message to `<result>` with the Write tool, then reply with it.
