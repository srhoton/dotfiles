#!/bin/bash
#
# Tests for review-prep. pr-context, risk-score, review-context and git are replaced
# through PR_CONTEXT_BIN, RISK_SCORE_BIN, REVIEW_CONTEXT_BIN and GIT_BIN by fakes that log
# every call (argv and working directory) to one ordered file, so the order of
# fetch -> risk-score -> review-context can be asserted. No network, no real git, no
# `gh`. HOME points into the temp dir, so the default out directory never touches the real
# ~/.claude. Every name is synthetic.
#
# Usage: bin/tests/review-prep.sh        (exit 1 if any case fails)
# REVIEW_PREP_BIN points the same cases at another copy of the script (mutation probes).

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PREP="${REVIEW_PREP_BIN:-$HERE/../review-prep}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"; return 0; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "missing [$3] in: $(printf '%s' "$2" | head -c 700)"; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then bad "$1" "unexpected [$3] in: $(printf '%s' "$2" | head -c 700)"; else ok "$1"; fi; }
exists() { if [ -e "$2" ]; then ok "$1"; else bad "$1" "missing file $2"; fi; }
absent() { if [ -e "$2" ]; then bad "$1" "unexpected file $2"; else ok "$1"; fi; }

FAKE="$WORK/fake"; mkdir -p "$FAKE"
PRHEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# Fake pr-context: logs argv, then fails with FAKE_PRC_RC (stderr message) or prints the
# fixture $FAKE_DIR/ctx.json (FAKE_PRC_RAW=1 prints $FAKE_DIR/raw.txt instead).
cat > "$FAKE/pr-context" <<'EOF'
#!/bin/bash
echo "pr-context $*" >> "$FAKE_DIR/calls.log"
if [ "${FAKE_PRC_RC:-0}" != 0 ]; then echo "pr-context: fake failure (exit $FAKE_PRC_RC)" >&2; exit "$FAKE_PRC_RC"; fi
if [ -n "${FAKE_PRC_RAW:-}" ]; then cat "$FAKE_DIR/raw.txt"; exit 0; fi
case " $* " in
  *" --diff "*) cat "$FAKE_DIR/ctx.json" ;;
  *) jq 'del(.diff, .diff_error)' "$FAKE_DIR/ctx.json" ;;   # like the real one: no --diff, no diff field
esac
EOF
# Fake risk-score: logs argv and cwd; prints a markdown block or fails with FAKE_RISK_RC.
cat > "$FAKE/risk-score" <<'EOF'
#!/bin/bash
echo "risk-score $* [cwd=$(pwd)]" >> "$FAKE_DIR/calls.log"
if [ "${FAKE_RISK_RC:-0}" != 0 ]; then echo "risk-score: fake failure" >&2; exit "$FAKE_RISK_RC"; fi
printf '**Risk 3/5** (pre-review)\nhot 2 | complexity 3 | config 1 | review gap 4\n- a driver\n'
EOF
cat > "$FAKE/review-context" <<'EOF'
#!/bin/bash
echo "review-context $* [cwd=$(pwd)]" >> "$FAKE_DIR/calls.log"
if [ "${FAKE_RCTX_RC:-0}" != 0 ]; then echo "review-context: fake failure" >&2; exit "$FAKE_RCTX_RC"; fi
printf 'repo root: /fake\nCHANGED FILES\nsrc/a.ts\n'
EOF
# Fake git: logs argv; `fetch` fails with FAKE_GIT_FETCH_RC; `rev-parse HEAD` prints
# FAKE_GIT_HEAD; `rev-parse @{u}` prints FAKE_GIT_UPSTREAM (fails when unset, like a branch
# with no upstream); `remote get-url origin` prints FAKE_GIT_ORIGIN (fails when FAKE_GIT_ORIGIN
# is set empty, like a directory that is not a repo).
cat > "$FAKE/git" <<'EOF'
#!/bin/bash
echo "git $*" >> "$FAKE_DIR/calls.log"
case "$1" in
  fetch) if [ "${FAKE_GIT_FETCH_RC:-0}" != 0 ]; then echo "fatal: fake fetch failure" >&2; exit "$FAKE_GIT_FETCH_RC"; fi ;;
  rev-parse)
    if [ "$2" = '@{u}' ]; then
      [ -n "${FAKE_GIT_UPSTREAM:-}" ] || { echo "fatal: no upstream configured" >&2; exit 128; }
      echo "$FAKE_GIT_UPSTREAM"
    else
      echo "${FAKE_GIT_HEAD:-}"
    fi ;;
  remote)
    [ -n "${FAKE_GIT_ORIGIN-git@github.com:acme/widget.git}" ] || { echo "fatal: not a git repository" >&2; exit 128; }
    echo "${FAKE_GIT_ORIGIN-git@github.com:acme/widget.git}" ;;
esac
exit 0
EOF
chmod +x "$FAKE"/*

# new_case NAME: a fresh FAKE_DIR, HOME and working directory; the PR-context fixture is
# built from the CTX_* variables (reset here): CTX_INREPO (true|false), CTX_MATCH
# (true|false|null), CTX_DIFF (a string, "null", or "absent"), CTX_BASE, CTX_NFILES.
new_case() {
  FAKE_DIR="$WORK/$1"; mkdir -p "$FAKE_DIR/home" "$FAKE_DIR/cwd"; export FAKE_DIR
  unset FAKE_PRC_RC FAKE_PRC_RAW FAKE_RISK_RC FAKE_RCTX_RC FAKE_GIT_FETCH_RC FAKE_GIT_HEAD \
        FAKE_GIT_UPSTREAM FAKE_GIT_ORIGIN
  CTX_INREPO=true; CTX_MATCH=true; CTX_DIFF="1| +line"; CTX_BASE=master; CTX_NFILES=3
  CTX_TRUNC="0 0 0"   # pr-context's truncated.threads, .comments, .files
  : > "$FAKE_DIR/calls.log"
}
mkctx() {
  local tt tc tf
  read -r tt tc tf <<<"$CTX_TRUNC"
  jq -n --arg inrepo "$CTX_INREPO" --arg match "$CTX_MATCH" --arg diff "$CTX_DIFF" \
        --arg base "$CTX_BASE" --argjson n "$CTX_NFILES" --arg head "$PRHEAD" \
        --argjson tt "$tt" --argjson tc "$tc" --argjson tf "$tf" '
    {repo: "acme/widget", viewer: "me",
     pr: {number: 7, title: "Add the widget", url: "https://example.invalid/acme/widget/pull/7",
          state: "OPEN", isDraft: false, baseRefName: $base, headRefName: "feat/widget",
          headRefOid: $head, mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
          reviewDecision: null, body: "the body"},
     local: (if $inrepo == "true"
             then {inRepo: true, branch: "main", head: $head, headMatchesPr: ($match == "true"),
                   uncommittedCount: 2, upstream: null, unpushedCount: null}
             else {inRepo: false, headMatchesPr: null} end),
     files: ({totalCount: ($n + $tf), nodes: [range(0; $n) | {path: "src/file\(.).ts", additions: 1, deletions: 0}]}
             + (if $tf > 0 then {files_truncated: true, files_warning: "only the first \($n) of \($n + $tf) files listed (fake)"} else {} end)),
     truncated: {threads: $tt, comments: $tc, files: $tf},
     reviews: [],
     checks: {state: "FAILURE", total: 4, pass: 2, fail: 1, pending: 1, failing: ["lint"], pendingNames: ["slow"],
              contexts: [{name: "build", result: "SUCCESS", bucket: "pass"},
                         {name: "test", result: "SUCCESS", bucket: "pass"},
                         {name: "lint", result: "FAILURE", bucket: "fail"},
                         {name: "slow", result: "IN_PROGRESS", bucket: "pending"}]},
     actionable: {mergeConflict: false,
                  threads: [{id: "t1", replyToId: 1, path: "a", line: 1, author: "x", commentCount: 1, comments: []},
                            {id: "t2", replyToId: 2, path: "b", line: 2, author: "y", commentCount: 1, comments: []}],
                  comments: [{databaseId: 9, author: "z", body: "hm", alreadyReplied: false}]},
     body: "the body"}
    + (if $diff == "absent" then {} elif $diff == "null" then {diff: null, diff_error: "gh pr diff failed: HTTP 406"} else {diff: $diff} end)
  ' > "$FAKE_DIR/ctx.json"
}

# prep ARGS...: runs from $FAKE_DIR/cwd with the fakes; sets OUT (stdout), ERR (stderr), RC.
prep() {
  mkctx
  OUT=$(cd "$FAKE_DIR/cwd" && HOME="$FAKE_DIR/home" PR_CONTEXT_BIN="$FAKE/pr-context" RISK_SCORE_BIN="$FAKE/risk-score" \
        REVIEW_CONTEXT_BIN="$FAKE/review-context" GIT_BIN="$FAKE/git" "$PREP" "$@" 2>"$FAKE_DIR/stderr")
  RC=$?
  ERR=$(cat "$FAKE_DIR/stderr")
}
calls() { cat "$FAKE_DIR/calls.log"; }
SCR() { echo "$FAKE_DIR/home/.claude/scratch/widget/review-7"; }   # default out dir

# ---- usage -------------------------------------------------------------------------
new_case usage
prep -h
eq "-h exits 0" 0 "$RC"
has "-h prints the usage line" "$OUT" "Usage: review-prep <PR#|URL>"
lacks "-h does not run pr-context" "$(calls)" "pr-context"
prep
eq "no argument exits 2" 2 "$RC"
has "no argument says a PR is required" "$ERR" "a PR number or URL is required"
prep 7 --bogus
eq "unknown option exits 2" 2 "$RC"
prep 7 8
eq "two PR arguments exit 2" 2 "$RC"
prep 7 --out
eq "--out without a value exits 2" 2 "$RC"
prep 7 -R
eq "-R without a value exits 2" 2 "$RC"
prep 7 --risk-only
eq "--risk-only without --out exits 2" 2 "$RC"
prep 7 --risk-only --no-risk --out "$FAKE_DIR/x"
eq "--risk-only with --no-risk exits 2" 2 "$RC"
eq "usage errors never call pr-context" "" "$(calls)"

# ---- pr-context failure --------------------------------------------------------------
new_case prc-fail
FAKE_PRC_RC=1 prep 7
eq "pr-context exit 1 propagates" 1 "$RC"
has "pr-context stderr passes through" "$ERR" "pr-context: fake failure (exit 1)"
eq "failure prints no digest" "" "$OUT"
absent "failure creates no out dir" "$FAKE_DIR/home/.claude"
new_case prc-fail2
FAKE_PRC_RC=2 prep 7
eq "pr-context exit 2 propagates" 2 "$RC"
new_case prc-fail3
FAKE_PRC_RC=3 prep 7
eq "pr-context exit 3 propagates as 3" 3 "$RC"
new_case prc-notjson
printf 'not json at all\n' > "$FAKE_DIR/raw.txt"
FAKE_PRC_RAW=1 prep 7
eq "non-JSON pr-context output exits 2" 2 "$RC"
has "non-JSON output is named" "$ERR" "did not return the JSON of a PR"
printf '{"repo":"acme/widget"}\n' > "$FAKE_DIR/raw.txt"
FAKE_PRC_RAW=1 prep 7
eq "JSON without a PR exits 2" 2 "$RC"

# ---- pr-context arguments and the out dir ---------------------------------------------
new_case args
prep 7
eq "default run exits 0" 0 "$RC"
has "pr-context gets --json --body --diff once" "$(calls)" "pr-context 7 --json --body --diff"
eq "pr-context called exactly once" 1 "$(grep -c '^pr-context' "$FAKE_DIR/calls.log")"
exists "default out dir holds pr-context.json" "$(SCR)/pr-context.json"
eq "saved JSON is pr-context's output" "$(jq -S . "$FAKE_DIR/ctx.json")" "$(jq -S . "$(SCR)/pr-context.json")"
has "digest names the out dir" "$OUT" "$(SCR)/pr-context.json"
new_case urlarg
prep https://example.invalid/acme/widget/pull/7 -R acme/widget
has "URL and -R are passed to pr-context" "$(calls)" "pr-context https://example.invalid/acme/widget/pull/7 -R acme/widget --json --body --diff"
exists "a URL argument still names the out dir by PR number" "$(SCR)/pr-context.json"
prep 7
: > "$FAKE_DIR/calls.log"
prep 7 --no-diff
has "--no-diff keeps --json --body" "$(calls | grep '^pr-context')" "pr-context 7 --json --body"
lacks "--no-diff drops --diff" "$(calls | grep '^pr-context')" "--diff"
has "--no-diff: digest says the diff was not fetched" "$OUT" "diff: not fetched"
eq "--no-diff leaves exit 0" 0 "$RC"

new_case outdir
prep 7 --out "$FAKE_DIR/custom/dir"
eq "--out run exits 0" 0 "$RC"
exists "--out writes pr-context.json there" "$FAKE_DIR/custom/dir/pr-context.json"
absent "--out leaves the default dir unused" "$FAKE_DIR/home/.claude"
has "digest lists the --out path" "$OUT" "$FAKE_DIR/custom/dir/pr-context.json"
(cd "$FAKE_DIR/cwd" && HOME="$FAKE_DIR/home" PR_CONTEXT_BIN="$FAKE/pr-context" RISK_SCORE_BIN="$FAKE/risk-score" \
  REVIEW_CONTEXT_BIN="$FAKE/review-context" GIT_BIN="$FAKE/git" "$PREP" 7 --out rel/out --no-risk >"$FAKE_DIR/rel.out" 2>&1)
exists "a relative --out is created under the cwd" "$FAKE_DIR/cwd/rel/out/pr-context.json"
has "a relative --out is reported as an absolute path" "$(cat "$FAKE_DIR/rel.out")" "$FAKE_DIR/cwd/rel/out/pr-context.json"

# ---- digest --------------------------------------------------------------------------
new_case digest
prep 7
has "digest: repo and PR" "$OUT" "review-prep: acme/widget#7  OPEN  Add the widget"
has "digest: base, head and mergeable" "$OUT" "base: master  head: aaaaaaaaaaaa (feat/widget)  mergeable: MERGEABLE"
has "digest: local state" "$OUT" "local: inRepo=true headMatchesPr=true uncommitted=2 unpushed=none"
has "digest: file count" "$OUT" "files: 3 changed"
has "digest: file paths" "$OUT" "  src/file2.ts"
has "digest: checks by conclusion" "$OUT" "checks: FAILURE 1, IN_PROGRESS 1, SUCCESS 2 (state FAILURE)"
has "digest: actionable counts" "$OUT" "actionable: 2 threads, 1 conversation comments"
has "digest: diff present" "$OUT" "diff: present"
has "digest: out dir line" "$OUT" "out: $(SCR)"
new_case manyfiles
CTX_NFILES=35
prep 7 --no-risk
has "digest: lists the 30th path" "$OUT" "  src/file29.ts"
lacks "digest: stops after 30 paths" "$OUT" "src/file30.ts"
has "digest: says how many more" "$OUT" "... 5 more in pr-context.json"
has "digest: full count" "$OUT" "files: 35 changed"

# ---- null diff ------------------------------------------------------------------------
new_case nulldiff
CTX_DIFF=null
prep 7 --no-risk
eq "null diff does not fail" 0 "$RC"
has "null diff: diff_error in the text digest" "$OUT" "diff: unavailable (gh pr diff failed: HTTP 406)"
prep 7 --no-risk --json
eq "null diff --json: exit 0" 0 "$RC"
eq "null diff --json: diff_error recorded" "gh pr diff failed: HTTP 406" "$(jq -r '.diff_error' <<<"$OUT")"
eq "null diff --json: diff_present false" false "$(jq -r '.diff_present' <<<"$OUT")"

# ---- risk: not in the repo / HEAD is not the PR head ----------------------------------
new_case notinrepo
CTX_INREPO=false
prep 7
eq "not in repo: exit 0" 0 "$RC"
has "not in repo: risk skipped with the reason" "$OUT" "risk: skipped (not in a checkout of acme/widget)"
has "not in repo: review-context skipped with the reason" "$OUT" "review-context: skipped (not in a checkout of acme/widget)"
lacks "not in repo: no git call" "$(calls)" "git "
lacks "not in repo: no risk-score call" "$(calls)" "risk-score"
lacks "not in repo: no review-context call" "$(calls)" "review-context"
absent "not in repo: no risk-pre.md" "$(SCR)/risk-pre.md"
absent "not in repo: no review-context.txt" "$(SCR)/review-context.txt"
exists "not in repo: pr-context.json still written" "$(SCR)/pr-context.json"

new_case headmismatch
CTX_MATCH=false
prep 7
eq "HEAD mismatch: exit 0" 0 "$RC"
has "HEAD mismatch: exact skip reason" "$OUT" "risk: skipped (HEAD is not the PR head; check out the PR first)"
has "HEAD mismatch: review-context skipped too" "$OUT" "review-context: skipped (HEAD is not the PR head; check out the PR first)"
lacks "HEAD mismatch: no fetch" "$(calls)" "git "
lacks "HEAD mismatch: no risk-score call" "$(calls)" "risk-score"
lacks "HEAD mismatch: no review-context call" "$(calls)" "review-context"
absent "HEAD mismatch: no risk-pre.md" "$(SCR)/risk-pre.md"

# ---- risk: in the repo, HEAD is the PR head -------------------------------------------
new_case match
prep 7
eq "match: exit 0" 0 "$RC"
C=$(calls | grep -v '^pr-context')
eq "match: fetch, then risk-score, then review-context, nothing else" \
  "git fetch origin master
risk-score --base origin/master --md [cwd=$FAKE_DIR/cwd]
review-context --base origin/master --no-defects [cwd=$FAKE_DIR/cwd]" "$C"
exists "match: risk-pre.md written" "$(SCR)/risk-pre.md"
exists "match: review-context.txt written" "$(SCR)/review-context.txt"
has "match: risk-pre.md holds the risk-score output" "$(cat "$(SCR)/risk-pre.md")" "hot 2 | complexity 3"
has "match: review-context.txt holds its output" "$(cat "$(SCR)/review-context.txt")" "CHANGED FILES"
has "match: digest has the score line" "$OUT" "risk: **Risk 3/5** (pre-review)"
has "match: digest says review-context written" "$OUT" "review-context: written"
has "match: digest lists risk-pre.md" "$OUT" "$(SCR)/risk-pre.md"
has "match: digest lists review-context.txt" "$OUT" "$(SCR)/review-context.txt"
lacks "match: --live is not passed by default" "$(calls)" "--live"

new_case live
prep 7 --live
has "--live reaches risk-score" "$(calls)" "risk-score --base origin/master --md --live"
lacks "--live is not passed to review-context" "$(calls | grep '^review-context')" "--live"

new_case slashbase
CTX_BASE=release/2.0
prep 7
has "a base with a slash is fetched as named" "$(calls)" "git fetch origin release/2.0"
has "a base with a slash is scored as origin/<base>" "$(calls)" "risk-score --base origin/release/2.0 --md"
has "a base with a slash is given to review-context" "$(calls)" "review-context --base origin/release/2.0 --no-defects"

new_case norisk
prep 7 --no-risk
eq "--no-risk: exit 0" 0 "$RC"
has "--no-risk: digest says so" "$OUT" "risk: skipped (--no-risk)"
lacks "--no-risk: no git call" "$(calls)" "git "
lacks "--no-risk: no risk-score call" "$(calls)" "risk-score"
lacks "--no-risk: no review-context call" "$(calls)" "review-context"
absent "--no-risk: no risk-pre.md" "$(SCR)/risk-pre.md"

new_case stale
prep 7
exists "stale: first run writes risk-pre.md" "$(SCR)/risk-pre.md"
printf 'EARLIER\n' > "$(SCR)/risk-pre.md"
prep 7 --no-risk
exists "skip: a --no-risk run leaves the earlier risk-pre.md alone" "$(SCR)/risk-pre.md"
eq "skip: and does not touch its content" "EARLIER" "$(cat "$(SCR)/risk-pre.md")"
exists "skip: nor the earlier review-context.txt" "$(SCR)/review-context.txt"
lacks "skip: the digest does not list files it did not write" "$OUT" "risk-pre.md"
CTX_MATCH=false
prep 7
exists "skip: a HEAD-mismatch run leaves the earlier risk-pre.md alone" "$(SCR)/risk-pre.md"
CTX_MATCH=true
prep 7
has "rewrite: a run that scores replaces the earlier risk-pre.md" "$(cat "$(SCR)/risk-pre.md")" "**Risk 3/5**"
printf 'EARLIER\n' > "$(SCR)/risk-pre.md"
FAKE_RISK_RC=1 prep 7
absent "rewrite: a failing run does not leave the earlier risk-pre.md as if current" "$(SCR)/risk-pre.md"
printf 'EARLIER\n' > "$(SCR)/risk-pre.md"; printf 'EARLIER\n' > "$(SCR)/review-context.txt"
FAKE_GIT_FETCH_RC=1 prep 7
absent "rewrite: a failed fetch removes the earlier risk-pre.md (it was about to be rewritten)" "$(SCR)/risk-pre.md"
absent "rewrite: and the earlier review-context.txt" "$(SCR)/review-context.txt"

# ---- the default out dir of a --no-diff run (/fixit) is not /reviewit's ------------------
new_case fixitdir
prep 7 --no-diff --no-risk
exists "--no-diff: default out dir is fixit-<PR>" "$FAKE_DIR/home/.claude/scratch/widget/fixit-7/pr-context.json"
absent "--no-diff: review-<PR> is not created" "$FAKE_DIR/home/.claude/scratch/widget/review-7"
has "--no-diff: the digest names fixit-<PR>" "$OUT" "out: $FAKE_DIR/home/.claude/scratch/widget/fixit-7"
prep 7 --no-risk
exists "no --no-diff: default out dir stays review-<PR>" "$(SCR)/pr-context.json"
prep 7 --no-diff --no-risk --out "$FAKE_DIR/mine"
exists "--no-diff with --out: --out wins" "$FAKE_DIR/mine/pr-context.json"

# ---- truncation counts -----------------------------------------------------------------
new_case trunc
CTX_TRUNC="3 5 20"
prep 7 --no-risk
has "truncation: threads not checked" "$OUT" "actionable: 2 threads (3 not checked), 1 conversation comments (5 not checked)"
has "truncation: files not checked" "$OUT" "files: 23 changed (20 not checked)"
has "truncation: the file-list warning" "$OUT" "WARNING: file list truncated: only the first 3 of 23 files listed (fake)"
prep 7 --no-risk --json
eq "truncation --json: threads" 3 "$(jq -r '.truncated.threads' <<<"$OUT")"
eq "truncation --json: comments" 5 "$(jq -r '.truncated.comments' <<<"$OUT")"
eq "truncation --json: files" 20 "$(jq -r '.truncated.files' <<<"$OUT")"
eq "truncation --json: files.truncated" true "$(jq -r '.files.truncated' <<<"$OUT")"
eq "truncation --json: files.warning" "only the first 3 of 23 files listed (fake)" "$(jq -r '.files.warning' <<<"$OUT")"
CTX_TRUNC="3 0 0"
prep 7 --no-risk
has "truncation: only the non-zero counts get a suffix (threads)" "$OUT" "actionable: 2 threads (3 not checked), 1 conversation comments"
lacks "truncation: zero comments, no suffix" "$OUT" "conversation comments ("
lacks "truncation: zero files, no suffix or warning" "$OUT" "WARNING: file list truncated"
CTX_TRUNC="0 0 0"
prep 7 --no-risk
lacks "no truncation: no suffix at all" "$OUT" "not checked"
prep 7 --no-risk --json
eq "no truncation --json: zeros" "0 0 0 false" "$(jq -r '"\(.truncated.threads) \(.truncated.comments) \(.truncated.files) \(.files.truncated)"' <<<"$OUT")"

# ---- failures: exit 1, the other outputs are still written -----------------------------
new_case riskfail
FAKE_RISK_RC=1 prep 7
eq "risk failure: exit 1" 1 "$RC"
has "risk failure: reported in the digest" "$OUT" "risk: FAILED (risk-score failed: risk-score: fake failure)"
has "risk failure: listed under errors" "$OUT" "  - risk-score failed: risk-score: fake failure"
absent "risk failure: no risk-pre.md left behind" "$(SCR)/risk-pre.md"
exists "risk failure: review-context.txt still written" "$(SCR)/review-context.txt"
exists "risk failure: pr-context.json still written" "$(SCR)/pr-context.json"
has "risk failure: review-context still ran" "$(calls)" "review-context --base origin/master"

new_case rctxfail
FAKE_RCTX_RC=1 prep 7
eq "review-context failure: exit 1" 1 "$RC"
has "review-context failure: reported" "$OUT" "review-context: FAILED (review-context failed: review-context: fake failure)"
exists "review-context failure: risk-pre.md still written" "$(SCR)/risk-pre.md"
absent "review-context failure: no review-context.txt left behind" "$(SCR)/review-context.txt"
has "review-context failure: the score is still shown" "$OUT" "risk: **Risk 3/5** (pre-review)"

new_case fetchfail
FAKE_GIT_FETCH_RC=1 prep 7
eq "fetch failure: exit 1" 1 "$RC"
has "fetch failure: reported with git's message" "$OUT" "git fetch origin master failed: fatal: fake fetch failure"
lacks "fetch failure: risk-score not run on a stale base" "$(calls)" "risk-score"
lacks "fetch failure: review-context not run on a stale base" "$(calls)" "review-context"
exists "fetch failure: pr-context.json still written" "$(SCR)/pr-context.json"

# ---- --json ----------------------------------------------------------------------------
new_case json
prep 7 --json
eq "--json: exit 0" 0 "$RC"
if jq -e . >/dev/null 2>&1 <<<"$OUT"; then ok "--json: stdout is one valid JSON document"; else bad "--json: stdout is one valid JSON document" "$OUT"; fi
eq "--json: repo" acme/widget "$(jq -r '.repo' <<<"$OUT")"
eq "--json: pr" 7 "$(jq -r '.pr' <<<"$OUT")"
eq "--json: head" "$PRHEAD" "$(jq -r '.head' <<<"$OUT")"
eq "--json: headMatchesPr" true "$(jq -r '.local.headMatchesPr' <<<"$OUT")"
eq "--json: file count" 3 "$(jq -r '.files.count' <<<"$OUT")"
eq "--json: checks by conclusion" 2 "$(jq -r '.checks.byConclusion.SUCCESS' <<<"$OUT")"
eq "--json: score line" "**Risk 3/5** (pre-review)" "$(jq -r '.risk.score_line' <<<"$OUT")"
eq "--json: context path" "$(SCR)/pr-context.json" "$(jq -r '.written.context' <<<"$OUT")"
eq "--json: risk path" "$(SCR)/risk-pre.md" "$(jq -r '.written.risk' <<<"$OUT")"
eq "--json: review-context path" "$(SCR)/review-context.txt" "$(jq -r '.written.review_context' <<<"$OUT")"
eq "--json: out dir" "$(SCR)" "$(jq -r '.out' <<<"$OUT")"
eq "--json: no errors" 0 "$(jq -r '.errors | length' <<<"$OUT")"
FAKE_RISK_RC=1 prep 7 --json
eq "--json with a failure: exit 1" 1 "$RC"
eq "--json with a failure: risk status" failed "$(jq -r '.risk.status' <<<"$OUT")"
eq "--json with a failure: no risk path listed" null "$(jq -r '.written.risk' <<<"$OUT")"
eq "--json with a failure: the error is listed" 1 "$(jq -r '.errors | length' <<<"$OUT")"

# ---- --risk-only: the call after the PR checkout ---------------------------------------
new_case riskonly
CTX_MATCH=false   # the first call ran before the checkout: pr-context saw another HEAD
prep 7 --no-risk --out "$FAKE_DIR/rp"
eq "risk-only setup: first call exits 0" 0 "$RC"
: > "$FAKE_DIR/calls.log"
FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"
eq "risk-only: exit 0" 0 "$RC"
eq "risk-only: pr-context is not called again" 0 "$(grep -c '^pr-context' "$FAKE_DIR/calls.log")"
eq "risk-only: origin and HEAD are re-read, then fetch, risk-score, review-context" \
  "git remote get-url origin
git rev-parse HEAD
git fetch origin master
risk-score --base origin/master --md [cwd=$FAKE_DIR/cwd]
review-context --base origin/master --no-defects [cwd=$FAKE_DIR/cwd]" "$(calls)"
exists "risk-only: risk-pre.md written into --out" "$FAKE_DIR/rp/risk-pre.md"
exists "risk-only: review-context.txt written into --out" "$FAKE_DIR/rp/review-context.txt"
has "risk-only: digest has the score line" "$OUT" "risk: **Risk 3/5** (pre-review)"
has "risk-only: the saved context is listed" "$OUT" "$FAKE_DIR/rp/pr-context.json"
has "risk-only: the freshly compared HEAD is reported as matching" "$OUT" "headMatchesPr=true"
has "risk-only: the counts are labelled as the first call's" "$OUT" "uncommitted=2 unpushed=none (counts from the first call)"
FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp" --json
eq "risk-only --json: local.countsFrom" "first call" "$(jq -r '.local.countsFrom' <<<"$OUT")"
prep 7 --no-risk --out "$FAKE_DIR/first"
lacks "first call: counts are not labelled (they are this call's)" "$OUT" "counts from the first call"
prep 7 --no-risk --out "$FAKE_DIR/first" --json
eq "first call --json: local.countsFrom" "this call" "$(jq -r '.local.countsFrom' <<<"$OUT")"
: > "$FAKE_DIR/calls.log"
FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp" --live
has "risk-only: --live reaches risk-score" "$(calls)" "risk-score --base origin/master --md --live"
: > "$FAKE_DIR/calls.log"
FAKE_GIT_HEAD=$OTHER prep 7 --risk-only --out "$FAKE_DIR/rp"
eq "risk-only, HEAD still not the PR head: exit 0" 0 "$RC"
has "risk-only, HEAD still not the PR head: skipped with the reason" "$OUT" "risk: skipped (HEAD is not the PR head; check out the PR first)"
lacks "risk-only, HEAD still not the PR head: no fetch" "$(calls)" "git fetch"
lacks "risk-only, HEAD still not the PR head: no risk-score" "$(calls)" "risk-score"
exists "risk-only, skipped: the earlier risk-pre.md is left alone" "$FAKE_DIR/rp/risk-pre.md"
lacks "risk-only, no upstream: not reported as a moved head" "$OUT" "PR head moved"
FAKE_GIT_HEAD='' prep 7 --risk-only --out "$FAKE_DIR/rp"
has "risk-only, HEAD unreadable: skipped" "$OUT" "risk: skipped (HEAD is not the PR head"
FAKE_GIT_HEAD='' FAKE_GIT_UPSTREAM='' prep 7 --risk-only --out "$FAKE_DIR/rp"
lacks "risk-only, HEAD unreadable: never a moved head" "$OUT" "PR head moved"

# The PR head moved between the two calls: HEAD (after `gh pr checkout`) is the upstream's tip
# but not the saved head. No network call decides it.
: > "$FAKE_DIR/calls.log"
FAKE_GIT_HEAD=$OTHER FAKE_GIT_UPSTREAM=$OTHER prep 7 --risk-only --out "$FAKE_DIR/rp"
eq "risk-only, head moved: exit 0" 0 "$RC"
has "risk-only, head moved: the distinct reason" "$OUT" "risk: skipped (PR head moved since the saved context; re-run without --risk-only)"
has "risk-only, head moved: review-context skipped with it too" "$OUT" "review-context: skipped (PR head moved since the saved context; re-run without --risk-only)"
lacks "risk-only, head moved: not the generic reason" "$OUT" "HEAD is not the PR head"
lacks "risk-only, head moved: no fetch (no network)" "$(calls)" "git fetch"
lacks "risk-only, head moved: no risk-score" "$(calls)" "risk-score"
lacks "risk-only, head moved: no review-context" "$(calls)" "review-context"
has "risk-only, head moved: upstream was read from git" "$(calls)" 'git rev-parse @{u}'
FAKE_GIT_HEAD=$OTHER FAKE_GIT_UPSTREAM=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"
has "risk-only, HEAD differs and upstream is not HEAD: generic reason" "$OUT" "risk: skipped (HEAD is not the PR head; check out the PR first)"
FAKE_GIT_HEAD=$OTHER FAKE_GIT_UPSTREAM=$OTHER prep 7 --risk-only --out "$FAKE_DIR/rp" --json
eq "risk-only, head moved --json: detail" "PR head moved since the saved context; re-run without --risk-only" "$(jq -r '.risk.detail' <<<"$OUT")"
: > "$FAKE_DIR/calls.log"
FAKE_GIT_HEAD=$PRHEAD FAKE_GIT_UPSTREAM=$OTHER prep 7 --risk-only --out "$FAKE_DIR/rp"
has "risk-only, HEAD is the saved head: scored even when the upstream differs" "$OUT" "risk: **Risk 3/5**"
lacks "risk-only, HEAD is the saved head: upstream is not consulted" "$(calls)" '@{u}'
FAKE_GIT_HEAD=$PRHEAD prep https://example.invalid/acme/widget/pull/7 --risk-only --out "$FAKE_DIR/rp"
eq "risk-only accepts the PR URL of the saved PR" 0 "$RC"
FAKE_GIT_HEAD=$PRHEAD prep 8 --risk-only --out "$FAKE_DIR/rp"
eq "risk-only for another PR number exits 2" 2 "$RC"
has "risk-only for another PR names both" "$ERR" "holds PR #7, not #8"
FAKE_GIT_HEAD=$PRHEAD prep latest --risk-only --out "$FAKE_DIR/rp"
eq "risk-only with no readable PR number exits 2" 2 "$RC"
has "risk-only with no readable PR number says so" "$ERR" "cannot read a PR number from 'latest'"
FAKE_GIT_HEAD=$PRHEAD prep '#7' --risk-only --out "$FAKE_DIR/rp"
eq "risk-only accepts #7" 0 "$RC"
FAKE_GIT_HEAD=$PRHEAD prep 'https://example.invalid/acme/widget' --risk-only --out "$FAKE_DIR/rp"
eq "risk-only with a repo URL (no /pull/N) exits 2" 2 "$RC"
FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/nope"
eq "risk-only with a missing --out exits 2" 2 "$RC"
mkdir -p "$FAKE_DIR/empty"
FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/empty"
eq "risk-only without a saved pr-context.json exits 2" 2 "$RC"
FAKE_GIT_HEAD=$PRHEAD FAKE_RISK_RC=1 prep 7 --risk-only --out "$FAKE_DIR/rp"
eq "risk-only: a risk failure exits 1" 1 "$RC"
exists "risk-only: the saved context survives a failure" "$FAKE_DIR/rp/pr-context.json"

# inRepo is re-derived from origin's URL, not trusted from the saved first call.
new_case riskonly-notinrepo
CTX_INREPO=true   # the first call ran inside the repo ...
prep 7 --no-risk --out "$FAKE_DIR/rp"
: > "$FAKE_DIR/calls.log"
FAKE_GIT_ORIGIN=git@github.com:other/project.git FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"   # ... this one runs in another repo
eq "risk-only in another checkout: exit 0" 0 "$RC"
has "risk-only in another checkout: skipped with the reason" "$OUT" "risk: skipped (not in a checkout of acme/widget)"
has "risk-only in another checkout: inRepo is false now" "$OUT" "local: inRepo=false headMatchesPr=none"
eq "risk-only in another checkout: only origin is read" "git remote get-url origin" "$(calls)"
FAKE_GIT_ORIGIN='' FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"
has "risk-only outside any repo (no origin): skipped with the reason" "$OUT" "risk: skipped (not in a checkout of acme/widget)"

new_case riskonly-fromelsewhere
CTX_INREPO=false CTX_MATCH=false   # the first call ran from another directory ...
prep 7 --no-risk --out "$FAKE_DIR/rp"
: > "$FAKE_DIR/calls.log"
FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"   # ... and this one runs in the repo
eq "risk-only now in the repo: exit 0" 0 "$RC"
has "risk-only now in the repo: scored although the saved inRepo was false" "$OUT" "risk: **Risk 3/5** (pre-review)"
has "risk-only now in the repo: inRepo is true now" "$OUT" "local: inRepo=true headMatchesPr=true"

# origin URL forms, case-insensitively, against the saved repo acme/widget
for url in https://github.com/acme/widget.git https://github.com/acme/widget https://github.com/acme/widget/ \
           git@github.com:acme/widget.git git@github-work:acme/widget ssh://git@github.com:443/acme/widget.git \
           https://x-access-token:tok@github.com/ACME/Widget.git; do
  new_case "origin-form"
  prep 7 --no-risk --out "$FAKE_DIR/rp"
  FAKE_GIT_ORIGIN=$url FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"
  has "origin form $url counts as the repo" "$OUT" "risk: **Risk 3/5**"
done
for url in https://github.com/acme/widget-extra.git git@github.com:acme-co/widget.git https://github.com/other/widget.git https://github.com/widget.git; do
  new_case "origin-other"
  prep 7 --no-risk --out "$FAKE_DIR/rp"
  FAKE_GIT_ORIGIN=$url FAKE_GIT_HEAD=$PRHEAD prep 7 --risk-only --out "$FAKE_DIR/rp"
  has "origin $url is not the repo" "$OUT" "risk: skipped (not in a checkout of acme/widget)"
done

echo
echo "review-prep: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
