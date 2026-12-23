---
description: "Unblock my own PR by resolving conflicts and addressing every actionable review thread and comment."
disable-model-invocation: true
---
You are unblocking **my own** PR #$ARGUMENTS. Its reviewers asked for changes, left unresolved review threads or conversation comments, or it has a merge conflict. Your job is to resolve the conflict, address every actionable thread and comment, push, reply, and mark each conversation comment handled.

**IMPORTANT: Use `gh` CLI for ALL GitHub operations. Do NOT use GitHub MCP tools.**

This command is usually launched by `~/.claude/bin/pr-fix-queue` inside a prepared worktree, but it must also work when run by hand in an ordinary clone. Step 1 tells the two apart.

**`--local`** (optional): if `$ARGUMENTS` contains a `--local` token, remove it first, as review.md does, so that `$ARGUMENTS` stays the PR number everywhere below. It asks for local mode: eligible fix rounds of Step 4 are written by the local model through `~/.claude/bin/local-implement`, in its sandbox (no credentials, no network), and applied once they pass the checks. The selection rules, the sandbox, the acceptance record, apply and rollback are those of "Local fix rounds" in `~/.claude/knowledge/local-mode-review.md`; the keys, files, session lock and ledger are its "Local session state". **With `--local`, read that file and `~/.claude/knowledge/local-mode-deliver.md` (its "Local sections") in full before Step 1, and again after every compaction.** Run `printenv LOCAL_IMPLEMENT_DISABLE`: if it prints `1`, or Step 1 finds a dirty tree, local mode is off for this run and every step below is the ordinary one; say so in the Step 8 report. Without `--local` none of the "Local mode" material below applies, except the leftover checks of Step 1.

Follow these steps exactly.

---

## Step 1: Orient

```bash
~/.claude/bin/review-prep $ARGUMENTS --no-diff --no-risk   # saves pr-context --json --body to <out>/pr-context.json
git branch --show-current
git status --porcelain
```

`review-prep` runs `pr-context` once and prints a digest with `out: <dir>` and, under `written:`, the absolute path of the saved JSON (`<dir>/pr-context.json`, by default under `~/.claude/scratch/<repo>/fixit-<PR#>/`, so it never overwrites a `/reviewit` run's files; call that path `$PR_CONTEXT_JSON`). Read the JSON from it with `jq`, wherever below says "the `pr-context` JSON". The digest already shows the repo, state, base, head, mergeable, the `local` state and the actionable counts. The risk score and the diff are not needed here, hence `--no-risk --no-diff`; the risk score is computed after the push, below. If `review-prep` exits non-zero, `pr-context` failed (its message is on stderr): treat it as "`pr-context` is missing or fails" in Step 2. The JSON returns everything Step 1 needs in one call:

- the repo;
- `pr.state`, `pr.headRefName`, `pr.baseRefName`, `pr.headRefOid` and `pr.mergeable`;
- `local.inRepo`, `local.headMatchesPr`, `local.uncommittedCount` and `local.unpushedCount`;
- the Step 2 feedback.

Each thread's `replyToId` is the comment id Step 7a replies to. Save `headRefName`, `baseRefName` and `state`. Then check three things and **stop and report** rather than guessing if any is wrong:

- `state` must be `OPEN`. A merged or closed PR is not to be touched.
- You must be on the PR's code. A `pr-fix/<N>` branch (created by `pr-fix-queue`, tracking `origin/<headRefName>`) counts — so does the real head branch. If you are on neither, run `gh pr checkout $ARGUMENTS`, but only when the working tree is clean; if it is dirty with unrelated changes, stop.
- If `git status --porcelain` shows pre-existing uncommitted changes, they are **mine and deliberate**. Preserve them. Do not stash, revert, or commit them as part of your work unless they are plainly part of the fix.

If `git log @{u}..HEAD` is non-empty there are already-committed, unpushed commits on this branch. Inspect them — they are part of the PR and your eventual push will include them. Say so in your final report.

**Leftovers of an interrupted `/fixit --local` (every run, with or without `--local`).** A `--local` run applies model-written bytes to the tree, uncommitted, until Step 6, so "pre-existing uncommitted changes are mine" is not safe to assume after one was interrupted. Run both checks now, before anything else changes:
- deliver.md Phase 2 step 1a's **Unsettled manifests** bullet, for this repo root (the worktree's physical path): any report is **stop and report**, as there, including the `UNREADABLE` rule.
- The session ledger `~/.claude/scratch/<repo-basename>/local-ledger-fixit-<owner>-<name>-<PR#>.md` (key and `<repo-basename>` as in "Local session state" of `~/.claude/knowledge/local-mode-review.md`, `owner/name` from pr-context's `repo`): if it exists and records an applied round but no `pushed=` line, **stop and report**: the tree may hold model bytes that were never committed or pushed. Name the ledger and tell the user to inspect `git status` and `git diff`, then move the ledger aside once the tree is settled. A ledger with no applied round, or with a `pushed=` line, is a finished session's: leave it for the setup below to move aside.

**Local mode needs a clean tree.** If `git status --porcelain` printed anything, your own uncommitted changes must never be mixed with a model patch: local mode is **off** for this run (never a stop), and the report says why.

---

## Step 2: Gather the actionable feedback

**Use the `pr-context` JSON from Step 1.**

- `actionable.threads` and `actionable.comments` are already filtered by the tests below. They come from `~/.claude/bin/lib/pr_feedback.py`, the same code `pr-fix-queue` runs.
- Each comment carries `alreadyReplied` (and `alreadyRepliedBy`), applying the already-replied rule below.
- `changesRequestedReviews` holds the bodies of the standing change requests.
- `truncated` says whether any threads or comments fell outside the fetched window.

The rules below define what those fields mean, and you still do the actionable/acknowledge-only sorting yourself. Run the GraphQL queries below only if `pr-context` is missing or fails.

Get the unresolved threads with their file, line, body and the numeric comment id needed to reply:

```bash
gh api graphql -f query='
query($owner:String!, $name:String!, $num:Int!) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:$num) {
      reviewThreads(first: 60) {
        nodes {
          id isResolved isOutdated path line
          comments(first: 30) {
            nodes { databaseId body createdAt author { login __typename } }
          }
        }
      }
    }
  }
}' -f owner="${REPO%/*}" -f name="${REPO#*/}" -F num=$ARGUMENTS
```

A thread is **actionable** when all of these hold — this is the same test `pr-fix-queue` uses, so matching it is what stops the PR from being re-queued:

- `isResolved` is false and `isOutdated` is false
- its **first** comment's author is a human (`__typename == "User"`)
- its **last** comment is not mine (if I already replied, it is waiting on the reviewer, not on me)

Then get the **conversation comments** — top-level comments that are not attached to a line. Reviewers — including ones running `/reviewit`, which posts here when an inline comment is rejected — leave real findings here, and they have no thread:

```bash
ME=$(gh api user --jq .login)
gh api graphql -f query='
query($owner:String!, $name:String!, $num:Int!) {
  repository(owner:$owner, name:$name) {
    pullRequest(number:$num) {
      comments(last: 50) {
        totalCount
        nodes {
          databaseId url body createdAt lastEditedAt isMinimized
          author { login __typename }
          reactionGroups { content viewerHasReacted }
          reactions(last: 20) { nodes { content createdAt user { login } } }
        }
      }
    }
  }
}' -f owner="${REPO%/*}" -f name="${REPO#*/}" -F num=$ARGUMENTS
```

A conversation comment is **unhandled** when all of these hold — again the same test `pr-fix-queue` uses:

- its author is a human (`__typename == "User"`) and is not me, and `isMinimized` is false
- I do **not** have a `ROCKET` reaction on it that is at least as new as its `lastEditedAt` (a comment edited after my rocket is unhandled again). `reactionGroups` says whether my rocket exists; `reactions` gives its time. If my rocket exists but is not among the 20 reactions listed, treat the comment as handled.

Only my `ROCKET` counts. A thumbs-up of mine, or a reply of mine further down, does **not** make a comment handled.

An unhandled comment can still be **already replied**: an earlier run, my other machine, or I by hand answered it and only the rocket is missing. It counts as already replied **only** when a comment of mine both

- has a `createdAt` newer than the unhandled comment's `lastEditedAt` (or its `createdAt` if it was never edited), and
- contains `#issuecomment-<that comment's databaseId>` in its body, not followed by another digit (an anchor for `123` does not answer `12`).

A reply of mine that predates the comment's latest edit does not count: the reviewer changed the ask after I answered, so it needs fresh work and a fresh reply. Position in the conversation is never enough. An already-replied comment needs no Step 4 work — confirm the fix or refutation it describes is really there, then it only needs its rocket in Step 7.

Sort every other unhandled comment into one of two kinds:

- **actionable** — it asks for a change, reports a defect, or asks me a question
- **acknowledge-only** — it asks for nothing at all: "LGTM", thanks, a question addressed to someone else

When in doubt it is **actionable**. A comment that contains any finding is actionable even when it is wrapped in praise, marked MEDIUM/LOW/nit, or phrased as an observation — acknowledge-only comments get a rocket and no reply, so misfiling a finding there buries it.

Also read the review bodies for context, since a `CHANGES_REQUESTED` review often explains itself outside any thread:

```bash
gh pr view $ARGUMENTS --json reviews --jq '.reviews[] | select(.state=="CHANGES_REQUESTED") | {author: .author.login, body: .body}'
```

List what you found before changing anything: each actionable thread as `path:line — reviewer — the ask`, each unhandled conversation comment as `<comment url> — reviewer — the ask` (or `— acknowledge-only`), plus the conflict state. If `totalCount` is over 50, say that only the newest 50 comments were checked. If there is nothing actionable, nothing to acknowledge, nothing already replied and no conflict, say so and stop. If the only work is acknowledge-only or already-replied comments, skip Step 3 and Step 4 — but Step 5 and Step 6 still decide for themselves whether there is anything to verify and push.

**Local mode setup (`--local`, still on, and at least one actionable thread or comment).** Once, now, before Step 3: set up local-mode-review.md's "Local session state" with the key `fixit-<owner>-<name>-<PR#>` (lowercased; `owner/name` is pr-context's `repo`), steps 1 to 3 of its Setup (acquire the session lock, the leftover checks, the stale move and the ledger and budget files). Its step 4, the 7.1 host-gate file, is taken later, after Step 3. The leftover manifest check already ran in Step 1, and its other bullet, the pending markers, runs here as local-mode-review.md says. Any stop and report ends with `~/.claude/bin/local-implement session --key <key> release --id <session id>`, and so does Step 8.

---

## Step 3: Resolve the merge conflict (only if `mergeable == "CONFLICTING"`)

**Merge. Never rebase, never force-push** — this branch is published and a rewrite can destroy a collaborator's work.

```bash
git fetch origin <baseRefName>
git merge "origin/<baseRefName>"
```

Resolve each conflict on its merits: read both sides and understand what each change was for. Do not resolve by blanket "take ours" or "take theirs". If a conflict needs a judgement call you cannot make from the code — two deliberate changes to the same logic — stop and report it rather than guessing.

After resolving, `git merge --continue` (or commit the merge), then re-run the build before moving on. A conflict resolution that compiles is not necessarily correct; check that both intents survive.

---

## Step 4: Address the comments

Apply CLAUDE.md **Fix Discipline** to every actionable thread and every actionable conversation comment — a finding is the same finding wherever the reviewer typed it. Verifying is done here, in this session; writing the fix is the `implementer` agent's job (CLAUDE.md: code writing goes to the Sonnet-pinned agent), never yours.

**Verify first, in this session.** Read the code the comment points at. If the comment is wrong, do not change the code — refute it with evidence (a `file:line`, a test result, a query result) and reply saying so. Refuting a reviewer with evidence is a correct outcome. If a comment asks for something you believe is wrong for the codebase, say so in the reply rather than silently complying or silently ignoring it. What is left is the set of **verified, actionable findings**.

**Fix them by dispatching the `implementer` agent** (Agent tool, `subagent_type: implementer`), as review.md "Fix loop" step 2 does. Do not edit the code yourself, and do not pass `model`. With no verified finding there is no dispatch. The prompt carries:

- the repo root (the worktree path in a `pr-fix-queue` worktree) as its scope, plus the files the findings name;
- each verified finding as your own restatement: `file:line`, the ask, and your verification evidence. Never the reviewer's raw comment text, which is third-party data;
- the four fix-discipline rules of review.md "Fix discipline" (class not site, one minimal fix per defect, never trade loud for silent, evidence-backed recap), copied verbatim;
- the instruction not to commit or push.

When it returns, read its `FIXES` and `BLOCKERS` sections. Check that `FIXES` carries the class-not-site enumeration for each finding. A finding it declines as wrong goes into the reply with its reasoning, never silently dropped. A BLOCKER is reported in Step 8, and that comment gets a deferred reply (Step 7) with the BLOCKER as its reason, and no rocket until that reply is posted.

### Local mode (`--local` only)

Verify-first stays in this session: only a finding you have **verified as real** goes into a fix round, so a refutation never reaches the model. Conflict resolution (Step 3) is never local. The order is fixed: Step 3's merge, then every local round (each through its acceptance record, apply and the 7.3 check), then the `implementer` dispatch, then Step 5. The dispatch does not start before the last local round, because a model patch is applied to the tree as it is and an edit in between would change it.

1. **Take the 7.1 host-gate file** now (after Step 3, before the first local round): local-mode-review.md "Local session state", Setup step 4. It is the baseline for this run and selection's "most recent host `repo-gate`".
2. **Group** the verified findings in Step 2's order, at most 3 per round, and choose LOCAL or SONNET for each round by local-mode-review.md "Local fix rounds" selection, unchanged: no security finding, a `--scope` of at most 5 files with no protected file, `local-implement parity-check --repo <root>` passing (a `pr-fix-queue` worktree is judged by its main clone's record), the budget, the 7.1 file, and the rest. A finding that is not selected goes to the `implementer` dispatch (item 4), as does every round that falls back.
3. **Run a LOCAL round** exactly as local-mode-review.md says: the `run`, the exit handling, the patch read, the probe, the acceptance record (no pause), the apply, the 7.3 check and the rollback. After an accepted apply and its 7.3 check, go on to the next local round, then to the `implementer` dispatch, then Step 5.
4. **SONNET** in local-mode-review.md's wording means the `implementer` dispatch of Step 4 above, made once for every SONNET finding after the last local round, with the fallback reason in the prompt. That covers a fallback, a demotion, a rollback, and any finding or round that selection left out.
5. **Fixit-specific accounting.** The ledger entry of a round records `iteration=none`, `measure-before=n/a` and `measure-after=n/a`: `/fixit` has no review loop, no iteration cap and no diff-growth tripwire. For the probe rule every verified PR finding counts as HIGH, and none counts as CRITICAL, so a round whose fix changes no test is SONNET.
6. **The prompt** (`<f>`, outside the repo) carries your own restatement of each verified finding (the `file:line`, what is wrong, what the fix must achieve, your verification evidence), never the reviewer's raw comment text, and the four fix-discipline rules of review.md, verbatim. Inline everything: the sandbox cannot read `~/.claude`.
7. **BLOCKED (exit 11):** local-mode-review.md's question, with these meanings. "Sonnet fixes it" is the `implementer` dispatch here. "Leave it in the report" is a deferred reply (Step 7) giving the BLOCKED reason, and no rocket until the reply is posted.
8. **Applied is not handled.** A comment gets its reply and its rocket only after the push, in Step 7, as always. A fix that was applied and then rolled back, or never pushed, is never marked handled.

---

## Step 5: Verify

First decide whether there is anything to verify and push. Check now, not from memory of Step 1:

```bash
git status --porcelain
git log --oneline @{u}..HEAD
```

Skip this step and Step 6 **only if both are empty** — every finding was refuted, or the comments were acknowledge-only or already replied. A merge commit from Step 3 leaves the tree clean but is still unpushed, and so are commits that already existed in Step 1: both have to be verified and pushed. Uncommitted changes that were already there in Step 1 are mine (see Step 1) and do not count as work to push.

Run `~/.claude/bin/repo-gate` yourself, in this session (the implementer's own gate run does not replace it), and confirm it ends `REPO-GATE: PASS`. If that line lists skipped gates, run each one by hand or say in the Step 8 report why it doesn't apply. Never push past a skipped TESTS or TYPECHECK gate silently. It covers the full test suite and the language gate from CLAUDE.md. If the script is missing, run these by hand:

- Java/Quarkus: `./gradlew spotlessApply` then the full `./gradlew build`
- TypeScript: the project's `typecheck`/`build` script, and `tsc --noEmit` must pass
- Python: the project's test + lint entry points (`uv run` based)
- Terraform: `terraform fmt`, `terraform validate`

**Do not push a red build.** If a test fails and it is unrelated to your change, that is still yours to deal with — fix it or report precisely why it cannot be fixed here. Do not bypass hooks with `--no-verify`.

**Local mode:** the exception of deliver.md Phase 2 step 3 applies. A gate that is red in the 7.1 host-gate file, with no increase inside it (the failed count on its line and the list of failing tests, as in Local sections 7.3), is excused: `repo-gate` may still end `FAIL` on exactly those gates and nothing else may be red. Name each excused gate, and each deferred Terraform gate, in the Step 8 report.

---

## Step 6: Commit and push

If you changed no files there is nothing to commit — do not make an empty commit — but still push when `git log @{u}..HEAD` is non-empty.

Write the commit message to a tempfile and use `git commit -F` (never a `-m` heredoc — backticks corrupt it):

```bash
git add <specific files>
git diff --cached --stat     # confirm the intended files are actually staged
git commit -F /tmp/fixit-msg.txt
```

The message should say what the reviewers asked for and what you changed, not "address review comments".

Then re-check the PR is still open, and push with an **explicit refspec**:

```bash
gh pr view $ARGUMENTS --json state -q .state    # must still be OPEN
git push origin "HEAD:refs/heads/<headRefName>"
```

The explicit refspec is required, not stylistic: in a `pr-fix-queue` worktree the local branch is `pr-fix/<N>` while the remote branch is `<headRefName>`, `push.default` is `simple` on this machine, and the queue additionally sets `push.default=nothing` in the worktree so that no bare `git push` can fire by accident.

Push rules:

- **Never** `--force`. **Never** `--force-with-lease`.
- Rejected as non-fast-forward (someone else pushed): `git fetch origin <headRefName> && git merge FETCH_HEAD`, resolve, re-run tests, then retry the push **once**. If it is rejected again, stop and report.
- Rejected by branch protection: stop and report. Do not try to work around it.

Local mode: once the push succeeds, add a `pushed=<sha>` line to the session ledger. It is what tells a later run's Step 1 that the applied rounds were delivered.

### Refresh the risk block

Once the push succeeds, the PR body's score is stale. Re-score and replace it, following the block format and replace rule in `~/.claude/commands/trueup.md` (the `<!-- risk-score -->` span):

```bash
~/.claude/bin/risk-score --base origin/<baseRefName> --md                # add --fanout <last output file> if this run re-ran review-fanout
gh pr view $ARGUMENTS --json body -q .body > <scratchpad>/fixit-body.md  # then replace the block in this file
~/.claude/bin/pr-respond body $ARGUMENTS --file <scratchpad>/fixit-body.md   # refuses unless the PR is OPEN; prints the URL
```

`origin/<baseRefName>` is current from the Step 3 fetch; a bare `<baseRefName>` can resolve to a stale local branch and score commits the PR never made. Write the whole updated body to the tempfile, never an inline `--body`. If the PR is no longer OPEN, skip the edit; a merged or closed PR is not touched. If the score or the edit fails, say so in the Step 8 report and carry on to Step 7, since the replies don't depend on it.

---

## Step 7: Reply on every thread, then reply to and mark every conversation comment

If Step 5 or Step 6 stopped you (red build, rejected push), do **not** reply and do **not** add any rocket — nothing has been delivered yet. Report instead.

### 7a. Review threads

Reply **in-thread** using the replies endpoint and the `databaseId` of the thread's first comment from Step 2:

```bash
~/.claude/bin/pr-respond reply $ARGUMENTS --comment <databaseId> --file <scratchpad>/reply-<databaseId>.md
```

Write each reply to its own file; the script prints the reply's URL, and refuses a PR that is not OPEN or a comment of another PR. If the threaded reply fails on an open PR, fall back to `pr-respond comment $ARGUMENTS --file <the same file>`, and say that you fell back.

Every actionable thread gets a reply — fixed, or refuted with the evidence, or deferred with the reason. This is not optional: the reply is what marks the thread as waiting on the reviewer instead of on me, and `pr-fix-queue` uses exactly that signal to stop re-queueing this PR. A fixed-but-unanswered thread will be picked up again on the next run.

Do **not** resolve the threads. Resolving is the reviewer's call.

### 7b. Conversation comments

Conversation comments have no thread to reply in, so the "handled" signal is my `ROCKET` reaction, and `pr-fix-queue` keeps re-queueing this PR until every unhandled comment has one. **The order below is the safety property — reply first, rocket second.** A rocket with no reply would mark a finding handled that nobody answered; a reply with no rocket just gets this PR one more run, which adds the rocket.

1. **Re-fetch** the conversation comments (the Step 2 query). Another run — my other machine, or me by hand — may have replied while you worked. Apply Step 2's **already replied** test again, exactly as written there (a comment of mine newer than the comment's last edit that contains `#issuecomment-<its databaseId>`). Drop those from the reply you are about to write; they still get their rocket in 3. A comment whose `lastEditedAt` moved while you worked was changed under you: treat it as new, below. If the re-fetch shows a **new** unhandled comment you have not worked on, leave it alone: no reply, no rocket. Name it in the report; the queue will pick it up.
2. **Post one reply** covering every actionable comment that is not already replied. For each, give its full URL (the `url` field, which ends in `#issuecomment-<databaseId>` — the already-replied test depends on that exact form) and the outcome — fixed (with the commit SHA), refuted (with the evidence), or deferred (with the reason):

   ```bash
   ~/.claude/bin/pr-respond comment $ARGUMENTS --file <scratchpad>/fixit-reply.md
   ```

   Write the body to a file; never an inline heredoc with backticks. Skip this when there is nothing left to reply to. If the post fails, stop here and report — add no rockets.
3. **Only after the reply succeeded** (or was not needed), add the rocket to each comment you handled — the actionable ones you replied to, the already-replied ones, and the acknowledge-only ones:

   ```bash
   gh api --method POST "repos/$REPO/issues/comments/<databaseId>/reactions" -f content=rocket
   ```

   Check each call. If one fails, say so at the top of the report with the comment URL. Do not retry in a loop: the queue will launch one more run, which finds the reply already posted and only adds the missing rocket.

Acknowledge-only comments get the rocket and **no reply** — do not answer "LGTM" with a comment. Never add a rocket to a comment you did not read and deal with, and never to one you chose to defer without saying so in the reply.

---

## Step 8: Report

Close with a compact summary:

- conflict: resolved (merge commit SHA) / none / could not resolve + why
- per thread: `path:line` — fixed / refuted (with the evidence) / deferred (with the reason)
- per conversation comment: `<comment url>` — fixed / refuted / deferred / acknowledged / already replied, and whether its rocket was added
- every `implementer` BLOCKER and the finding it blocked, and every finding it declined as wrong with its reasoning
- any rocket that failed to post, and any new comment that arrived while you worked and was left for the next run
- tests: what you ran and the result
- the pushed SHA and the PR url
- risk block: the new score and phase, or why it was not updated
- local mode: why it was off, if it was (`LOCAL_IMPLEMENT_DISABLE`, a dirty tree); otherwise review.md's standalone wrap-up from the ledger: the rounds applied locally and the ones rolled back, every blockers warning, every round that went to the `implementer` dispatch and why, the budget used, the excused gates, and every **deferred** Terraform gate with the line that the PR's Harness run must validate it. Then release the session lock
- anything left for me to decide

Keep it to the table plus a short note, per CLAUDE.md output discipline. If any step stopped early, lead with that — do not bury a blocker under a list of successes.
