#!/bin/bash
#
# Tests for plan-schedule (v2: a Rex-tab session, a state file and a launchd watchdog).
# The whole script runs against fakes: `claude` (logs its argv, stdin, environment and the
# state at call time; answers a DM call with a JSON ARRAY of events like the real
# `--output-format json`), `rex`, `launchctl`, `osascript`, `timeout`, and, for the plist
# cases, the real `plutil`. The clock is pinned with PLAN_SCHEDULE_NOW (2026-01-05 is a
# Monday), every path comes from the PLAN_SCHEDULE_* variables and HOME is a temp dir, so no
# real state, LaunchAgent, Rex tab, Slack or model is ever touched. Artifact ids are made up.
#
# Usage: bin/tests/plan-schedule.sh        (exit 1 if any case fails)
# PLAN_SCHEDULE_UNDER_TEST points the same cases at another copy of the script, and
# PLAN_SCHEDULE_COMMAND_FILE at another copy of commands/plan-schedule.md (mutation probes).

# the fixtures are counted with ls/grep -l on files this test just made, and quoted
# single-quoted strings with backticks are literal markdown being searched for
# shellcheck disable=SC2012,SC2013,SC2016
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PS_PATH="${PLAN_SCHEDULE_UNDER_TEST:-$HERE/../plan-schedule}"
PS="$(cd "$(dirname "$PS_PATH")" && pwd)/$(basename "$PS_PATH")"
CMD_FILE="${PLAN_SCHEDULE_COMMAND_FILE:-$HERE/../../commands/plan-schedule.md}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"; return 0; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "missing [$3] in: $(printf '%s' "$2" | head -c 700)"; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then bad "$1" "unexpected [$3] in: $(printf '%s' "$2" | head -c 700)"; else ok "$1"; fi; }

export HOME="$WORK/home"; mkdir -p "$HOME"
unset SKIP_SETUP_ENV PLAN_SCHEDULE_LOCK_STALE_SECS PLAN_SCHEDULE_LOCK_WAIT_SECS REX_BLOCK REX_CLIENT CLAUDECODE CLAUDECODE_X
URL_A=https://claude.ai/artifact/IdAAA1
URL_B=https://claude.ai/artifact/IdBBB2
URL_C=https://claude.ai/artifact/IdCCC3
TOKEN=tok-AAAAAAAA
TOKEN2=tok-BBBBBBBB

FAKEBIN="$WORK/fakebin"; mkdir -p "$FAKEBIN"
cat > "$FAKEBIN/claude" <<'EOF'
#!/bin/bash
# logs call-N.args (one arg per line), call-N.stdin, call-N.env and call-N.state (the open
# runs and summaries that exist at the moment of the call); a haiku (DM) call is answered
# with a JSON array of events, anything else (the session tab's command) just exits
n=$(ls "$FAKE_DIR"/call-*.args 2>/dev/null | wc -l | tr -d ' '); n=$((n + 1))
printf '%s\n' "$@" > "$FAKE_DIR/call-$n.args"
cat > "$FAKE_DIR/call-$n.stdin"
{
  echo "SKIP_SETUP_ENV=${SKIP_SETUP_ENV-unset}"; echo "CLAUDECODE=${CLAUDECODE-unset}"
  echo "CLAUDECODE_X=${CLAUDECODE_X-unset}"; echo "CLAUDE_CODE_KEEP=${CLAUDE_CODE_KEEP-unset}"
  echo "PATH=$PATH"; echo "CWD=$(pwd -P)"
} > "$FAKE_DIR/call-$n.env"
{
  echo "open_runs=$(jq '(.runs // {}) | length' "$PLAN_SCHEDULE_DIR/state.json" 2>/dev/null || echo none)"
  echo "summaries=$(ls "$PLAN_SCHEDULE_LOG_DIR"/*/summary.md 2>/dev/null | wc -l | tr -d ' ')"
} > "$FAKE_DIR/call-$n.state"
if grep -qx haiku "$FAKE_DIR/call-$n.args"; then
  [ -e "$FAKE_DIR/dm-rc" ] && { echo "fake claude: dm failed" >&2; exit "$(cat "$FAKE_DIR/dm-rc")"; }
  if [ -e "$FAKE_DIR/dm-object" ]; then   # the shape v1 wrongly expected: an object, not an array
    jq -nc '{type:"result",subtype:"success",is_error:false,result:"SENT"}'; exit 0
  fi
  if [ -e "$FAKE_DIR/dm-fail" ]; then
    jq -nc '[{type:"system",subtype:"init"},{type:"result",subtype:"success",is_error:false,result:"could not send the message"}]'; exit 0
  fi
  if [ -e "$FAKE_DIR/dm-iserror" ]; then
    jq -nc '[{type:"system",subtype:"init"},{type:"result",subtype:"error_max_budget_usd",is_error:true,result:"SENT"}]'; exit 0
  fi
  jq -nc '[{type:"system",subtype:"init"},{type:"assistant",message:{content:"sending SENT soon"}},{type:"result",subtype:"success",is_error:false,result:"SENT"}]'
  exit 0
fi
exit 0
EOF
cat > "$FAKEBIN/timeout" <<'EOF'
#!/bin/bash
# passthrough: logs "-k N SECS" and runs the rest
echo "$1 $2 $3" >> "$FAKE_DIR/timeout.log"
shift 3
exec "$@"
EOF
cat > "$FAKEBIN/launchctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/launchctl.log"
case "$1" in
  bootstrap) [ -e "$FAKE_DIR/bootstrap-fail" ] && { echo "fake launchctl: bootstrap failed" >&2; exit 5; } ;;
  print) [ -e "$FAKE_DIR/loaded" ] || exit 113 ;;
esac
exit 0
EOF
cat > "$FAKEBIN/rex" <<'EOF'
#!/bin/bash
# window ls answers from $FAKE_DIR/windows.json; window new and close are logged
echo "$*" >> "$FAKE_DIR/rex.log"
case "$1 $2" in
  "window ls")
    [ -e "$FAKE_DIR/rex-ls-fail" ] && { echo "fake rex: window ls failed" >&2; exit 7; }
    if [ -e "$FAKE_DIR/windows.json" ]; then cat "$FAKE_DIR/windows.json"; else echo '{"session_id":"session:s1","windows":[]}'; fi ;;
  "window new")
    [ -e "$FAKE_DIR/rex-new-fail" ] && { echo "fake rex: window new failed" >&2; exit 8; }
    k=$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' '); k=$((k + 1))
    printf '%s\n' "$@" > "$FAKE_DIR/rexnew-$k.args" ;;
  "window close")
    [ -e "$FAKE_DIR/rex-close-fail" ] && { echo "fake rex: window close failed" >&2; exit 9; } ;;
esac
exit 0
EOF
cat > "$FAKEBIN/osascript" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >> "$FAKE_DIR/osascript.log"
[ -e "$FAKE_DIR/osa-fail" ] && exit 1
exit 0
EOF
cat > "$FAKEBIN/plutil-bad" <<'EOF'
#!/bin/bash
echo "fake plutil: lint failed" >&2; exit 1
EOF
chmod +x "$FAKEBIN"/*

CASE=0
fresh() { # a new empty world: list, log dir, agents dir, fake dir, default fakes, Monday 07:00
  CASE=$((CASE + 1)); C="$WORK/c$CASE"; mkdir -p "$C/fake" "$C/agents"
  FAKE_DIR="$C/fake"
  export FAKE_DIR PLAN_SCHEDULE_DIR="$C/d" PLAN_SCHEDULE_LOG_DIR="$C/log" PLAN_SCHEDULE_AGENTS_DIR="$C/agents" \
         PLAN_SCHEDULE_NOW=2026-01-05T07:00:00 PLAN_SCHEDULE_SELF="$PS" CLAUDE_BIN="$FAKEBIN/claude" LAUNCHCTL="$FAKEBIN/launchctl" \
         TIMEOUT_BIN="$FAKEBIN/timeout" PLUTIL=plutil OSASCRIPT="$FAKEBIN/osascript" REX_BIN="$FAKEBIN/rex" \
         REX_SESSION=session:s1 PLAN_SCHEDULE_LOCK_WAIT_SECS=0
  STATE="$PLAN_SCHEDULE_DIR/state.json"
  mkdir -p "$PLAN_SCHEDULE_DIR"; printf 'SLACK_USER_ID=U0TEST123\n' > "$PLAN_SCHEDULE_DIR/config"   # the default world can DM
}
no_slack() { rm -f "$PLAN_SCHEDULE_DIR/config"; }
psr() { OUT=$("$PS" "$@" 2>"$C/err" </dev/null); RC=$?; ERR=$(cat "$C/err"); }
psr_at() { local w=$1; shift; PLAN_SCHEDULE_NOW=$w psr "$@"; }
ncalls() { find "$FAKE_DIR" -name 'call-*.args' | wc -l | tr -d ' '; }
ndm() { grep -lx haiku "$FAKE_DIR"/call-*.args 2>/dev/null | wc -l | tr -d ' '; }
lastdm_n() { local f n=0 k; for f in $(grep -lx haiku "$FAKE_DIR"/call-*.args 2>/dev/null); do k=${f##*call-}; k=${k%.args}; [ "$k" -gt "$n" ] && n=$k; done; echo "$n"; }
lastdm() { cat "$FAKE_DIR/call-$(lastdm_n).stdin" 2>/dev/null; }
add_list() { local u=$1; shift; "$PS" add "$u" "$@" >/dev/null 2>&1; }
st() { jq -r "$1" "$STATE"; }
nepoch() { TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%S' "$1" +%s; }   # a state-clock ("naive") epoch

# ---- fixtures for runs ---------------------------------------------------------------
arm() { # [when] [token] [extra arm-record options, e.g. --force]: arm-record with fixed job ids
  local when="${1:-2026-01-05T06:00:00}" holder
  holder=${2:-$TOKEN}
  if [ $# -ge 2 ]; then shift 2; else shift "$#"; fi
  PLAN_SCHEDULE_NOW="$when" psr arm-record --token "$holder" --job refresh=job-r --job sweep=job-s "$@"
}
begin_job() { # job when [token]: sets RID RDIR and EXP (the expected rows as url<TAB>id<TAB>work<TAB>result lines)
  psr_at "$2" begin "$1" --token "${3:-$TOKEN}"
  RID=$(jq -r '.run // empty' <<<"$OUT" 2>/dev/null); RDIR=$(jq -r '.dir // empty' <<<"$OUT" 2>/dev/null)
  EXP=$(jq -r '.expected[]? | [.url, .id, .work, .result] | @tsv' <<<"$OUT" 2>/dev/null)
}
result_line() { jq -nc --arg u "$1" --argjson c "$2" --arg s "$3" '{url:$u,changes:$c,summary:$s}'; }
write_result() { # file url changes summary
  printf 'All done.\nSCHEDULE-RESULT %s\n' "$(result_line "$2" "$3" "$4")" > "$1"
}
write_plans() { # workdir before-statuses after-statuses (comma lists, step ids S0, S1, ...)
  mkdir -p "$1"
  jq -n --arg s "$2" '{steps: ($s | split(",") | to_entries | map({id: ("S" + (.key | tostring)), status: .value}))}' > "$1/plan.before.json"
  jq -n --arg s "$3" '{steps: ($s | split(",") | to_entries | map({id: ("S" + (.key | tostring)), status: .value}))}' > "$1/plan.json"
}
flow() { # job begin-when finish-when [token]: a clean run: every artifact reports "no changes", then finish
  local url work result
  begin_job "$1" "$2" "${4:-$TOKEN}"
  [ "$RC" -eq 0 ] || { bad "flow: begin $1 failed" "$ERR"; return 1; }
  while IFS=$'\t' read -r url _ work result; do
    [ -n "$url" ] || continue
    write_result "$result" "$url" 0 "no changes"; write_plans "$work" "red,green" "red,green"
    psr_at "$2" record "$RID" "$url" "$result"
  done <<<"$EXP"
  psr_at "$3" finish "$RID"
}
open_runs() { jq -r '(.runs // {}) | keys | length' "$STATE"; }

# ---- tool lists (the session command is re-parsed from the fake rex's argv) ------------------
section() { # args-file ALLOW|DENY -> the tool names of that list, one per line
  if [ "$2" = ALLOW ]; then awk '/^--allowedTools$/{f=1;next} /^--disallowedTools$/{f=0} f' "$1"
  else awk '/^--disallowedTools$/{f=1;next} f' "$1"; fi
}

DENY_EXPECTED="mcp__claude_ai_Atlassian_MCP__createJiraIssue
mcp__claude_ai_Atlassian_MCP__editJiraIssue
mcp__claude_ai_Atlassian_MCP__transitionJiraIssue
mcp__claude_ai_Atlassian_MCP__addOrEditJiraIssueComment
mcp__claude_ai_Atlassian_MCP__addCommentToJiraIssue
mcp__claude_ai_Atlassian_MCP__createIssueLink
mcp__claude_ai_Atlassian_MCP__addWorklogToJiraIssue
mcp__claude_ai_Atlassian_MCP__executeWrite
mcp__claude_ai_Atlassian_MCP__executeDestructive
mcp__claude_ai_Atlassian_MCP__createConfluenceContent
mcp__claude_ai_Atlassian_MCP__updateConfluenceContent
mcp__claude_ai_Atlassian_MCP__createConfluencePage
mcp__claude_ai_Atlassian_MCP__updateConfluencePage
mcp__claude_ai_Atlassian_MCP__createConfluenceFooterComment
mcp__claude_ai_Atlassian_MCP__createConfluenceInlineComment
mcp__claude_ai_Slack__slack_send_message
mcp__claude_ai_Slack__slack_schedule_message
mcp__claude_ai_Slack__slack_send_message_draft
mcp__claude_ai_Slack__slack_create_canvas
mcp__claude_ai_Slack__slack_update_canvas
mcp__claude_ai_Slack__slack_add_reaction
AskUserQuestion
Bash(aws:*)"
for f in -X --method -f -F --field --raw-field --input; do
  DENY_EXPECTED="$DENY_EXPECTED
Bash(gh api $f:*)
Bash(gh api * $f*)
Bash(gh api $f*)"
done

ALLOW_EXPECTED="Bash(~/.claude/bin/impl-plan-status:*)
Bash(~/.claude/bin/impl-plan-render:*)
Bash(~/.claude/bin/impl-plan-sync:*)
Bash(~/.claude/bin/pr-status:*)
Bash(~/.claude/bin/pr-find:*)
Bash(~/.claude/bin/pr-context:*)
Bash(~/.claude/bin/repo-peek:*)
Bash(~/.claude/bin/plan-schedule:*)
Bash(command -v ~/.claude/bin/repo-peek)
Bash($HOME/.claude/bin/impl-plan-status:*)
Bash($HOME/.claude/bin/impl-plan-render:*)
Bash($HOME/.claude/bin/impl-plan-sync:*)
Bash($HOME/.claude/bin/pr-status:*)
Bash($HOME/.claude/bin/pr-find:*)
Bash($HOME/.claude/bin/pr-context:*)
Bash($HOME/.claude/bin/repo-peek:*)
Bash($HOME/.claude/bin/plan-schedule:*)
Bash(command -v $HOME/.claude/bin/repo-peek)
Bash(gh pr view:*)
Bash(gh pr list:*)
Bash(gh pr diff:*)
Bash(gh pr checks:*)
Bash(gh repo view:*)
Bash(gh search:*)
Bash(gh api:*)
Bash(jq:*)
Bash(mkdir -p ~/.claude/scratch/*)
Bash(mkdir -p $HOME/.claude/scratch/*)
Skill
Agent
CronCreate
CronList
CronDelete
mcp__claude-artifacts__read_artifact
mcp__claude-artifacts__get_artifact
mcp__claude-artifacts__list_files
mcp__claude-artifacts__read_file
mcp__claude-artifacts__publish_version
mcp__claude-artifacts__publish_files
mcp__claude-artifacts__edit_version
mcp__claude-artifacts__guide
mcp__claude_ai_Atlassian_MCP__getAccessibleAtlassianResources
mcp__claude_ai_Atlassian_MCP__searchJiraIssuesUsingJql
mcp__claude_ai_Atlassian_MCP__getJiraIssue
Write(~/.claude/scratch/**)
Write(/$HOME/.claude/scratch/**)
Edit(~/.claude/scratch/**)
Edit(/$HOME/.claude/scratch/**)"
for t in Read Glob Grep; do
  for f in scratch skills commands knowledge; do
    ALLOW_EXPECTED="$ALLOW_EXPECTED
$t(~/.claude/$f/**)
$t(/$HOME/.claude/$f/**)"
  done
done
# things that must NOT be on the allow list (too broad, or a write path)
ALLOW_FORBIDDEN="Bash(gh:*)
Bash(git -C:*)
Bash(git:*)
Bash(~/.claude/bin/*)
Bash($HOME/.claude/bin/*)
Bash(aws:*)
Bash(gh api -X:*)
Write(~/.claude/skills/**)
Edit(~/.claude/skills/**)
Write(~/.claude/commands/**)
Edit(~/.claude/commands/**)"

# ---- list maintenance -------------------------------------------------------------
fresh
psr add "$URL_A"
eq "add: exit 0" 0 "$RC"
has "add: reports added" "$OUT" "added $URL_A (both, IdAAA1)"
psr add "$URL_B/" --jobs sweep --label "Grow plan"
eq "add: trailing slash, --jobs, --label: exit 0" 0 "$RC"
eq "add: row is tab separated and normalised" "$URL_B	sweep	Grow plan" "$(sed -n 2p "$PLAN_SCHEDULE_DIR/artifacts.tsv")"
psr add "$URL_A" --jobs refresh --label A2
has "add: re-adding updates" "$OUT" "updated $URL_A (refresh, A2)"
eq "add: re-adding leaves no duplicate row" 2 "$(wc -l < "$PLAN_SCHEDULE_DIR/artifacts.tsv" | tr -d ' ')"
psr ls
has "ls: shows the first row" "$OUT" "refresh  $URL_A  A2"
has "ls: shows the second row" "$OUT" "sweep    $URL_B  Grow plan"
eq "add: no temp file left behind" "" "$(find "$PLAN_SCHEDULE_DIR" -name '.artifacts.*')"
psr rm "$URL_A/"
eq "rm: exit 0" 0 "$RC"
psr ls
lacks "rm: row gone" "$OUT" "$URL_A"
has "rm: other row kept" "$OUT" "$URL_B"
psr rm "$URL_A"
eq "rm: a URL not in the list exits 1" 1 "$RC"
has "rm: says so" "$ERR" "not in the list"
fresh
psr ls
has "ls: empty list" "$OUT" "(no artifacts"
eq "ls: empty list exit 0" 0 "$RC"

# ---- URL validation and usage -------------------------------------------------------
fresh
for u in http://claude.ai/artifact/IdAAA1 https://example.com/artifact/IdAAA1 https://claude.ai/artifact/ \
         "https://claude.ai/artifact/Id AAA" "https://claude.ai/artifact/IdAAA1?x=1" https://claude.ai/artifact/a/b \
         "https://claude.ai/artifact/IdAAA1	x" IdAAA1; do
  psr add "$u"
  eq "add rejects [$u]: exit 2" 2 "$RC"
done
eq "rejected URLs create no list" no "$([ -e "$PLAN_SCHEDULE_DIR/artifacts.tsv" ] && echo yes || echo no)"
psr add "$URL_A" --jobs weekly;       eq "add: bad --jobs exits 2" 2 "$RC"
psr add "$URL_A" --label "a	b";      eq "add: tab in --label exits 2" 2 "$RC"
psr add "$URL_A" --nope;              eq "add: unknown option exits 2" 2 "$RC"
psr add "$URL_A" --jobs;              eq "add: --jobs without a value exits 2" 2 "$RC"
psr rm bogus;                         eq "rm: bad URL exits 2" 2 "$RC"
psr;                                  eq "no command exits 2" 2 "$RC"
psr frobnicate;                       eq "unknown command exits 2" 2 "$RC"
psr run refresh;                      eq "run (removed in v2) exits 2" 2 "$RC"
has "run: says it was removed and what to use" "$ERR" "run was removed in v2"
psr begin;                            eq "begin without a job exits 2" 2 "$RC"
psr begin refresh;                    eq "begin without --token exits 2" 2 "$RC"
psr begin bogus --token x;            eq "begin with a bad job exits 2" 2 "$RC"
psr record;                           eq "record without arguments exits 2" 2 "$RC"
psr finish;                           eq "finish without a run id exits 2" 2 "$RC"
psr arm-record --job refresh=a;       eq "arm-record without the sweep job id exits 2" 2 "$RC"
psr arm-record --job refresh=a --job "sweep=b c"; eq "arm-record with a bad job id exits 2" 2 "$RC"
PLAN_SCHEDULE_NOW=yesterday psr status;          eq "a bad PLAN_SCHEDULE_NOW exits 2" 2 "$RC"
psr --help;                           eq "--help exits 0" 0 "$RC"
has "--help prints the usage" "$OUT" "plan-schedule session [--dry-run]"
eq "no real call was made for any of these" 0 "$(ncalls)"

# ---- item 1: the session's tab command ---------------------------------------------------------
fresh
psr session
eq "session: exit 0" 0 "$RC"
has "session: says the tab opened" "$OUT" "opened the 'plan-schedule' tab in session:s1"
eq "session: one rex window new" 1 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"
eq "session: rex argv up to the command" "window
new
-s
session:s1
plan-schedule
-c
$HOME/.claude/scratch
--focus=false
--env
SKIP_SETUP_ENV=1
--
bash
-c" "$(head -n 13 "$FAKE_DIR/rexnew-1.args")"
# the login shell's profile runs before the command string: SKIP_SETUP_ENV must be rex's own --env
eq "session: --env SKIP_SETUP_ENV=1 comes before the -- that starts the command" yes \
  "$(awk '/^--$/{exit} /^--env$/{getline v; if (v=="SKIP_SETUP_ENV=1") f=1} END{print f ? "yes" : "no"}' "$FAKE_DIR/rexnew-1.args")"
# the real call and --dry-run share one argv: the dry-run text is the real argv, %q-quoted
REAL_Q=$(printf '%q ' "$FAKEBIN/rex"; while IFS= read -r l; do printf '%q ' "$l"; done < "$FAKE_DIR/rexnew-1.args")
psr session --dry-run
eq "session: --dry-run prints exactly the argv the real call ran" "$REAL_Q" "$OUT"
eq "session: the rex window ls ran first, in the same session" "window ls -s session:s1 --json" "$(sed -n 1p "$FAKE_DIR/rex.log")"
eq "session: the working directory was created" yes "$([ -d "$HOME/.claude/scratch" ] && echo yes || echo no)"
CMDSTR=$(tail -n 1 "$FAKE_DIR/rexnew-1.args")
has "session: command string starts with SKIP_SETUP_ENV=1 and the claude binary" "$CMDSTR" "SKIP_SETUP_ENV=1 $FAKEBIN/claude "
# re-parse: run the very string the tab would run, with a fake claude that logs its argv
( cd "$C" && bash -c "$CMDSTR" ) >/dev/null 2>&1 </dev/null
AF="$FAKE_DIR/call-1.args"
eq "argv: exactly one claude call came out of the string" 1 "$(ncalls)"
eq "argv: the prompt is the FIRST positional argument" "/plan-schedule arm" "$(sed -n 1p "$AF")"
eq "argv: the permission mode follows it" "--permission-mode
dontAsk" "$(sed -n 2,3p "$AF")"
PROMPT_LINE=$(grep -nx -- '/plan-schedule arm' "$AF" | head -n1 | cut -d: -f1)
ALLOW_LINE=$(grep -nx -- '--allowedTools' "$AF" | head -n1 | cut -d: -f1)
DENY_LINE=$(grep -nx -- '--disallowedTools' "$AF" | head -n1 | cut -d: -f1)
eq "argv: the prompt comes before --allowedTools" yes "$([ "$PROMPT_LINE" -lt "$ALLOW_LINE" ] && echo yes || echo no)"
eq "argv: --allowedTools comes before --disallowedTools" yes "$([ "$ALLOW_LINE" -lt "$DENY_LINE" ] && echo yes || echo no)"
eq "argv: the prompt appears once, nowhere inside a variadic list" 1 "$(grep -cxF -- '/plan-schedule arm' "$AF")"
eq "argv: --disallowedTools is the last flag (nothing flag-like after it)" "" "$(awk '/^--disallowedTools$/{f=1;next} f && /^--/' "$AF")"
eq "argv: SKIP_SETUP_ENV=1 reaches claude" "SKIP_SETUP_ENV=1" "$(grep '^SKIP_SETUP_ENV=' "$FAKE_DIR/call-1.env")"
D=$(section "$AF" DENY); L=$(section "$AF" ALLOW)
missing=""
while IFS= read -r t; do grep -qxF -- "$t" <<<"$D" || missing="$missing $t"; done <<<"$DENY_EXPECTED"
eq "tool lists: every denied tool is on the deny list" "" "$missing"
leak=""
while IFS= read -r t; do grep -qxF -- "$t" <<<"$L" && leak="$leak $t"; done <<<"$DENY_EXPECTED"
eq "tool lists: no denied tool on the allow list" "" "$leak"
amiss=""
while IFS= read -r t; do grep -qxF -- "$t" <<<"$L" || amiss="$amiss [$t]"; done <<<"$ALLOW_EXPECTED"
eq "tool lists: every expected tool is on the allow list" "" "$amiss"
forbidden=""
while IFS= read -r t; do grep -qxF -- "$t" <<<"$L" && forbidden="$forbidden [$t]"; done <<<"$ALLOW_FORBIDDEN"
eq "tool lists: no too-broad or write tool on the allow list" "" "$forbidden"
eq "tool lists: allow list has exactly the expected number of entries" "$(printf '%s\n' "$ALLOW_EXPECTED" | wc -l | tr -d ' ')" "$(printf '%s\n' "$L" | wc -l | tr -d ' ')"
eq "tool lists: deny list has exactly the expected number of entries" "$(printf '%s\n' "$DENY_EXPECTED" | wc -l | tr -d ' ')" "$(printf '%s\n' "$D" | wc -l | tr -d ' ')"
eq "tool lists: no allow rule for git at all" "" "$(grep -E '^Bash\(git' <<<"$L")"
eq "tool lists: no allow rule for a bare ~/.claude/bin wildcard" "" "$(grep -E '^Bash\((~|'"$HOME"')/\.claude/bin/\*\)' <<<"$L")"
eq "tool lists: no --jira anywhere in the command" "" "$(grep -F -- '--jira' "$AF")"
has "tool lists: plan-schedule itself in the ~ form" "$L" "Bash(~/.claude/bin/plan-schedule:*)"
has "tool lists: plan-schedule itself in the \$HOME form" "$L" "Bash($HOME/.claude/bin/plan-schedule:*)"

# gh api writes: each deny rule is matched the way a permission rule matches (a `cmd:*` rule is a
# prefix at a word boundary, any other `*` is a glob), against the spaced and the ATTACHED flag forms
denied() { # COMMAND: 0 when some deny rule matches it
  local rule inner
  while IFS= read -r rule; do
    case "$rule" in Bash\(*\)) inner=${rule#Bash(}; inner=${inner%)} ;; *) continue ;; esac
    if [[ $inner == *:\* ]]; then
      inner=${inner%:\*}
      [[ $1 == "$inner" || $1 == "$inner "* ]] && return 0
    else
      # shellcheck disable=SC2053  # the rule is a glob on purpose
      [[ $1 == $inner ]] && return 0
    fi
  done <<<"$D"
  return 1
}
for c in "gh api -X POST repos/a/b/issues" "gh api -XPOST repos/a/b/issues" "gh api --method POST repos/a/b" \
         "gh api --method=POST repos/a/b" "gh api repos/a/b -XPOST" "gh api repos/a/b -X POST" \
         "gh api repos/a/b --method=DELETE" "gh api repos/a/b --method DELETE" "gh api -fname=x repos/a" "gh api -f name=x repos/a" \
         "gh api -Fa=b repos/a" "gh api repos/a -F a=b" "gh api repos/x --field a=b" "gh api repos/x --field=a=b" \
         "gh api repos/x --raw-field a=b" "gh api --input=f repos/x" "gh api repos/x --input f" "aws s3 ls"; do
  if denied "$c"; then ok "deny rules catch [$c]"; else bad "deny rules miss [$c]"; fi
done
for c in "gh api repos/a/b/pulls" "gh api repos/a/b/pulls --jq .[0].title" "gh api repos/a/b/pulls?per_page=5" "gh pr view 5 --json state"; do
  if denied "$c"; then bad "deny rules wrongly catch the read [$c]"; else ok "deny rules leave the read [$c] alone"; fi
done

# ---- session: --dry-run, not in Rex, the label check and the heartbeat (items 1, 8) ------------
fresh
psr session --dry-run
eq "session --dry-run: exit 0" 0 "$RC"
has "session --dry-run: prints the rex command" "$OUT" "window new -s session:s1 plan-schedule -c $HOME/.claude/scratch --focus=false --env SKIP_SETUP_ENV=1 -- bash -c"
eq "session --dry-run: rex never ran" no "$([ -e "$FAKE_DIR/rex.log" ] && echo yes || echo no)"
eq "session --dry-run: no state written" no "$([ -e "$STATE" ] && echo yes || echo no)"
unset REX_SESSION; REX_BIN="$WORK/no-such-rex" psr session --dry-run
eq "session --dry-run outside Rex and without rex: exit 0 (placeholder session)" 0 "$RC"
has "session --dry-run: placeholder session" "$OUT" 'window new -s \<session\>'
export REX_SESSION=session:s1
unset REX_SESSION; psr session
eq "session outside Rex: exit 3" 3 "$RC"
has "session outside Rex: says so" "$ERR" "must be run from inside Rex"
export REX_SESSION=session:s1
REX_BIN="$WORK/no-such-rex" psr session
eq "session without rex: exit 3" 3 "$RC"
unset REX_SESSION; touch "$FAKE_DIR/rex-ls-fail"; REX_BLOCK=block:b1 psr session
eq "session with only REX_BLOCK and a rex that cannot resolve it: exit 4" 4 "$RC"
eq "  and never opens a tab" 0 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"
rm -f "$FAKE_DIR/rex-ls-fail"
REX_BLOCK=block:b1 psr session
eq "session with only REX_BLOCK: the session is resolved from the block, exit 0" 0 "$RC"
has "  and the tab opens in the resolved session" "$(cat "$FAKE_DIR/rexnew-1.args")" "session:s1"
export REX_SESSION=session:s1

# a tab is alive while its session is armed (under 30 days), however long it has been idle; a tab
# with an expired arm or none at all is dead and is closed and replaced; --force replaces an armed one
fresh
echo '{"session_id":"session:s1","windows":[{"window_id":"window:w9","label":"plan-schedule"},{"window_id":"window:w1","label":"other"}]}' > "$FAKE_DIR/windows.json"
arm 2026-01-05T06:00:00 >/dev/null
psr_at 2026-01-05T07:30:00 session
eq "tab exists, armed: refused, exit 1" 1 "$RC"
has "tab exists, armed: says so" "$ERR" "already exists and its session is armed (armed 2026-01-05, 0 day(s) ago"
has "tab exists, armed: names --force" "$ERR" "session --force"
eq "tab exists, armed: no window new" 0 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"
eq "tab exists, armed: nothing closed" 0 "$(grep -c 'window close' "$FAKE_DIR/rex.log")"
psr_at 2026-01-05T23:30:00 session
eq "tab exists, armed, heartbeat 17 h old (healthy and idle): still refused" 1 "$RC"
psr_at 2026-01-19T07:30:00 session
eq "tab exists, armed 14 days ago, heartbeat 14 days old: still refused (the heartbeat does not decide)" 1 "$RC"
eq "  and still nothing opened or closed" "0 0" "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ') $(grep -c 'window close' "$FAKE_DIR/rex.log")"
psr_at 2026-01-19T07:30:00 session --force
eq "tab exists, armed: --force replaces it, exit 0" 0 "$RC"
has "  says it is closing the armed tab" "$ERR" "--force: closing the armed 'plan-schedule' tab"
has "  closed exactly that window" "$(cat "$FAKE_DIR/rex.log")" "window close -s session:s1 window:w9"
eq "  and opened a new one" 1 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"
# the 30-day edge: 29 d 23 h 59 min is armed, exactly 30 d is expired
fresh
echo '{"windows":[{"window_id":"window:w9","label":"plan-schedule"}]}' > "$FAKE_DIR/windows.json"
psr_at 2026-01-05T06:00:00 arm-record --token $TOKEN --job refresh=job-r --job sweep=job-s --date 2025-12-06
psr_at 2026-01-04T23:59:59 session
eq "tab exists, arm 29 d 23 h 59 min old: refused" 1 "$RC"
psr_at 2026-01-05T00:00:00 session
eq "tab exists, arm exactly 30 d old: expired, replaced, exit 0" 0 "$RC"
has "  says the arm expired" "$ERR" "looks dead (its arm of 2025-12-06 expired, 30 days ago)"
has "  closed exactly that window" "$(cat "$FAKE_DIR/rex.log")" "window close -s session:s1 window:w9"
eq "  and opened a new one" 1 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"
# a tab with a fresh heartbeat but no arm record is dead too (an arm is what proves a session)
fresh
echo '{"windows":[{"window_id":"window:w9","label":"plan-schedule"}]}' > "$FAKE_DIR/windows.json"
printf '{"heartbeat": %s}\n' "$(nepoch 2026-01-05T06:59:00)" > "$STATE"
psr_at 2026-01-05T07:00:00 session
eq "tab exists, heartbeat 1 min old but no arm record: replaced, exit 0" 0 "$RC"
has "  said so" "$ERR" "has no arm record"
# no state at all, a tab exists: no arm record, so it is replaced
fresh
echo '{"windows":[{"id":"w2","name":"plan-schedule"}]}' > "$FAKE_DIR/windows.json"
psr session
eq "tab exists, no state at all: replaced (id/name field names)" 0 "$RC"
has "tab exists, no state: said so" "$ERR" "has no arm record"
has "tab exists, no state: closed w2" "$(cat "$FAKE_DIR/rex.log")" "window close -s session:s1 w2"
fresh; touch "$FAKE_DIR/rex-ls-fail"; psr session
eq "rex window ls failure: exit 4, no tab" 4 "$RC"
eq "rex window ls failure: nothing opened" 0 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"
fresh; touch "$FAKE_DIR/rex-new-fail"; psr session
eq "rex window new failure: exit 4" 4 "$RC"
fresh; echo '{"windows":[{"window_id":"w3","label":"plan-schedule"}]}' > "$FAKE_DIR/windows.json"; touch "$FAKE_DIR/rex-close-fail"; psr session
eq "a stale tab that cannot be closed: exit 4, no second tab" 4 "$RC"
eq "a stale tab that cannot be closed: no window new" 0 "$(ls "$FAKE_DIR"/rexnew-*.args 2>/dev/null | wc -l | tr -d ' ')"

# the helpers keep the heartbeat (item 8)
fresh; add_list "$URL_A" --label A
psr_at 2026-01-05T06:00:00 arm-record --token $TOKEN --job refresh=r --job sweep=s
eq "arm-record sets the heartbeat" 0 "$(PLAN_SCHEDULE_NOW=2026-01-05T06:00:00 "$PS" status --json | jq .heartbeat_age_min)"
begin_job sweep 2026-01-05T07:40:00
eq "begin sets the heartbeat (age 10 at 07:50)" 10 "$(PLAN_SCHEDULE_NOW=2026-01-05T07:50:00 "$PS" status --json | jq .heartbeat_age_min)"
IFS=$'\t' read -r U1 _ W1 R1 <<<"$EXP"
write_result "$R1" "$U1" 0 "no changes"
psr_at 2026-01-05T07:55:00 record "$RID" "$U1" "$R1"
eq "record sets the heartbeat (age 5 at 08:00)" 5 "$(PLAN_SCHEDULE_NOW=2026-01-05T08:00:00 "$PS" status --json | jq .heartbeat_age_min)"
psr_at 2026-01-05T08:10:00 finish "$RID"
eq "finish sets the heartbeat (age 20 at 08:30)" 20 "$(PLAN_SCHEDULE_NOW=2026-01-05T08:30:00 "$PS" status --json | jq .heartbeat_age_min)"

# ---- arm-record never takes over another session's live arm without --force -----------------------------
TAB_JSON='{"session_id":"session:s1","windows":[{"window_id":"window:w9","label":"plan-schedule"}]}'
armed_world() { fresh; arm 2026-01-05T06:00:00 >/dev/null; }   # TOKEN's arm and heartbeat at 06:00
armed_world
psr_at 2026-01-05T06:30:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record: another token, arm 30 min old, heartbeat 30 min old: refused, exit 3" 3 "$RC"
has "  says another session holds the arm" "$ERR" "another session holds the arm (armed 2026-01-05; its last sign of life was 30 min ago)"
has "  and names --force" "$ERR" "--force"
eq "  the arm is untouched (token, jobs)" "$TOKEN job-r job-s" "$(st '[.arm.token, .arm.jobs.refresh, .arm.jobs.sweep] | join(" ")')"
eq "  the heartbeat is untouched" "$(nepoch 2026-01-05T06:00:00)" "$(st .heartbeat)"
eq "  nothing was printed on stdout (no token handed out)" "" "$OUT"
psr_at 2026-01-05T06:30:00 arm-record --job refresh=x --job sweep=y
eq "arm-record: no --token (a new one would be generated) is another session too: refused" 3 "$RC"
psr_at 2026-01-05T06:30:00 arm-record --token $TOKEN --job refresh=x --job sweep=y
eq "arm-record: the SAME token (a renewal by the holder) is accepted" 0 "$RC"
eq "  and replaces the job ids" "x y" "$(st '[.arm.jobs.refresh, .arm.jobs.sweep] | join(" ")')"
armed_world
psr_at 2026-01-05T06:30:00 arm-record --force --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record --force: another session's live arm is taken over, exit 0" 0 "$RC"
eq "  the token is the new one" "$TOKEN2" "$(st .arm.token)"
# the heartbeat edge: 26 h
armed_world
psr_at 2026-01-06T07:59:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record: heartbeat 25 h 59 min old, no tab: refused" 3 "$RC"
psr_at 2026-01-06T08:00:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record: heartbeat exactly 26 h old, no tab: the holder is gone, taken over" 0 "$RC"
# a heartbeat that is old does not matter while the holder's tab is still there
armed_world
echo "$TAB_JSON" > "$FAKE_DIR/windows.json"
psr_at 2026-01-12T06:00:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record: heartbeat 7 days old but the plan-schedule tab exists: refused" 3 "$RC"
has "  says the tab is why" "$ERR" "a 'plan-schedule' tab exists in Rex"
eq "  the arm is untouched" "$TOKEN" "$(st .arm.token)"
rm -f "$FAKE_DIR/windows.json"
psr_at 2026-01-12T06:00:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record: the same world without the tab: taken over" 0 "$RC"
# an expired arm (30 days) is nobody's, even with a tab
armed_world
echo "$TAB_JSON" > "$FAKE_DIR/windows.json"
psr_at 2026-02-04T06:00:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record: the other arm is 30 days old (expired), a tab exists: taken over" 0 "$RC"
# outside Rex, or with rex failing, only the heartbeat can say: refuse while it is recent, say so when it is not
armed_world
unset REX_SESSION
psr_at 2026-01-05T06:30:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record outside Rex, heartbeat recent: refused" 3 "$RC"
psr_at 2026-01-12T06:00:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record outside Rex, heartbeat old: taken over" 0 "$RC"
has "  and says the tab could not be looked for" "$ERR" "could not look for the 'plan-schedule' tab in Rex"
export REX_SESSION=session:s1
armed_world; touch "$FAKE_DIR/rex-ls-fail"
psr_at 2026-01-12T06:00:00 arm-record --token $TOKEN2 --job refresh=x --job sweep=y
eq "arm-record with rex window ls failing, heartbeat old: taken over, with the warning" "0 yes" "$RC $(grep -q 'could not look for' <<<"$ERR" && echo yes || echo no)"

# ---- items 2, 3, 6: arm, begin, the expected list, token ---------------------------------------------
fresh
add_list "$URL_A" --label Alpha; add_list "$URL_B" --label Beta; add_list "$URL_C" --jobs sweep --label Gamma
psr_at 2026-01-05T06:00:00 arm-record --token $TOKEN --job refresh=job-r --job sweep=job-s
eq "arm-record: exit 0" 0 "$RC"
has "arm-record: prints the token" "$OUT" "token: $TOKEN"
eq "arm-record: the arm is stored (date, jobs, token)" "2026-01-05 job-r job-s $TOKEN" "$(st '[.arm.date, .arm.jobs.refresh, .arm.jobs.sweep, .arm.token] | join(" ")')"
psr_at 2026-01-20T06:00:00 arm-record --job refresh=job-r2 --job sweep=job-s2
eq "arm-record without --token generates one" yes "$([[ "$OUT" =~ token:\ [0-9a-f-]{16,} ]] && echo yes || echo no)"
eq "arm-record: a re-arm REPLACES the ids (the old ones are what arm must CronDelete)" "job-r2 job-s2" "$(st '[.arm.jobs.refresh, .arm.jobs.sweep] | join(" ")')"
eq "arm-record: the token changed on the re-arm" no "$([ "$(st .arm.token)" = "$TOKEN" ] && echo yes || echo no)"
eq "arm-record: status --json shows the job ids" "job-r2 job-s2" "$("$PS" status --json | jq -r '[.arm.jobs.refresh, .arm.jobs.sweep] | join(" ")')"
eq "arm-record: status --json keeps the token out" none "$("$PS" status --json | jq -r '.arm.token // "none"')"
psr_at 2026-01-20T06:00:00 arm-record --force --token $TOKEN --job refresh=job-r --job sweep=job-s --date 2025-12-31
eq "arm-record --date: the arm age follows the date" 20 "$(PLAN_SCHEDULE_NOW=2026-01-20T06:00:00 "$PS" status --json | jq .arm.age_days)"

psr_at 2026-01-05T07:00:00 begin refresh --token $TOKEN
eq "begin: exit 0" 0 "$RC"
RID=$(jq -r .run <<<"$OUT"); RDIR=$(jq -r .dir <<<"$OUT")
eq "begin: the run id is the clock stamp and the job" "2026-01-05T070000-refresh" "$RID"
eq "begin: the run dir is under the log dir" "$PLAN_SCHEDULE_LOG_DIR/$RID" "$RDIR"
eq "begin: the expected list is the refresh/both rows, in list order (item 3)" "[\"$URL_A\",\"$URL_B\"]" "$(jq -c '[.expected[].url]' <<<"$OUT")"
eq "begin: expected rows carry label, id, work dir and result file" "Alpha IdAAA1 $RDIR/IdAAA1 $RDIR/IdAAA1.txt" "$(jq -r '.expected[0] | [.label, .id, .work, .result] | join(" ")' <<<"$OUT")"
eq "begin: the work dirs exist" yes "$([ -d "$RDIR/IdAAA1" ] && [ -d "$RDIR/IdBBB2" ] && echo yes || echo no)"
eq "begin: the sweep-only row is not expected" "" "$(jq -r '.expected[].url' <<<"$OUT" | grep -F IdCCC3)"
eq "begin: the run is open in state, with the expected list stored" "$URL_A,$URL_B" "$(st '.runs["'"$RID"'"].expected | map(.url) | join(",")')"
eq "begin: the last begin of the job is recorded" "yes" "$([ "$(st '.last.refresh.begin')" != null ] && echo yes || echo no)"
psr_at 2026-01-05T07:30:00 begin sweep --token $TOKEN
eq "begin sweep (another run is open, same token): exit 0, it is a dead run (item 2)" 0 "$RC"
eq "begin sweep: expected list is the sweep/both rows" "[\"$URL_A\",\"$URL_B\",\"$URL_C\"]" "$(jq -c '[.expected[].url]' <<<"$OUT")"
eq "begin sweep: only the new run is open" 1 "$(open_runs)"

# nothing scheduled, and the empty-list rule
fresh; arm >/dev/null
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
eq "begin with an empty list: exit 0 (nothing scheduled)" 0 "$RC"
eq "begin with an empty list: run is null and the list is empty" '{"run":null,"dir":null,"expected":[],"invalid":[]}' "$OUT"
has "begin with an empty list: says nothing is scheduled" "$ERR" "nothing scheduled for refresh"
eq "begin with an empty list: no run left open" 0 "$(open_runs)"
eq "begin with an empty list: begin and finish are recorded so the watchdog stays quiet" "yes yes" "$([ "$(st .last.refresh.begin)" != null ] && echo yes) $([ "$(st .last.refresh.finish)" != null ] && echo yes)"
fresh; arm >/dev/null
printf 'junk\tboth\tBadUrl\n%s\tweekly\tBadJobs\n' "$URL_B" > "$PLAN_SCHEDULE_DIR/artifacts.tsv"
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
eq "begin when every row is invalid: never an empty list with exit 0 (exit 1)" 1 "$RC"
S=$(cat "$PLAN_SCHEDULE_LOG_DIR"/*-refresh/summary.md)
has "begin, all rows invalid: FAILED row for the bad URL" "$S" "- FAILED BadUrl (junk): invalid artifact URL 'junk'"
has "begin, all rows invalid: FAILED row for the bad jobs" "$S" "- FAILED BadJobs ($URL_B): invalid jobs 'weekly'"
eq "begin, all rows invalid: the failure is DMed" 1 "$(ndm)"
eq "begin, all rows invalid: the run is closed" 0 "$(open_runs)"
fresh; arm >/dev/null
printf '# comment\n\n%s\tboth\tGood\nhttps://example.com/x\tboth\tBadUrl\n' "$URL_A" > "$PLAN_SCHEDULE_DIR/artifacts.tsv"
begin_job refresh 2026-01-06T07:10:00
eq "begin with one good and one bad row: the good one is expected" "[\"$URL_A\"]" "$(jq -c '[.expected[].url]' <<<"$OUT")"
eq "begin: the bad row is reported under invalid" "BadUrl" "$(jq -r '.invalid[0].label' <<<"$OUT")"
IFS=$'\t' read -r U1 _ W1 R1 <<<"$EXP"
write_result "$R1" "$U1" 0 "no changes"; write_plans "$W1" red red
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
psr_at 2026-01-06T07:30:00 finish "$RID"
eq "finish with an invalid list row: exit 1" 1 "$RC"
has "finish: the invalid row is FAILED in the summary" "$(cat "$RDIR/summary.md")" "- FAILED BadUrl (https://example.com/x): invalid artifact URL"
has "finish: counts include it" "$(cat "$RDIR/summary.md")" "counts: artifacts=2 ok=1 changed=0 failed=1"

# token mismatch: another session armed (item 2)
fresh; add_list "$URL_A" --label A; arm >/dev/null
psr_at 2026-01-06T07:10:00 begin refresh --token wrong-token-1
eq "begin with a token that is not the arm's: exit 3" 3 "$RC"
has "begin, wrong token: says another session armed" "$ERR" "another session has armed since"
eq "begin, wrong token: no run opened" 0 "$(open_runs)"
eq "begin, wrong token: a DM tells you" 1 "$(ndm)"
has "begin, wrong token: the DM names the refusal" "$(lastdm)" "begin refresh REFUSED"
fresh; add_list "$URL_A" --label A
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
eq "begin with no arm record: exit 3" 3 "$RC"
has "begin, no arm: says so" "$ERR" "there is no arm record"
eq "begin, no arm: DM sent" 1 "$(ndm)"

# a second session arms while the first one's run is open
fresh; add_list "$URL_A" --label A; add_list "$URL_B" --label B; arm >/dev/null
begin_job refresh 2026-01-06T07:10:00 $TOKEN
OLDRID=$RID
arm 2026-01-06T07:15:00 $TOKEN2 --force >/dev/null
psr_at 2026-01-06T07:20:00 begin refresh --token $TOKEN
eq "the old session's begin after another armed: exit 3" 3 "$RC"
eq "  its open run is left untouched" 1 "$(open_runs)"
eq "  DM sent" 1 "$(ndm)"
psr_at 2026-01-06T07:25:00 begin refresh --token $TOKEN2
eq "the new session's begin: exit 0" 0 "$RC"
NEWRID=$(jq -r .run <<<"$OUT")
eq "  the old session's run was closed as FAILED (superseded) and a new one opened" "1 no" "$(open_runs) $([ "$NEWRID" = "$OLDRID" ] && echo yes || echo no)"
S=$(cat "$PLAN_SCHEDULE_LOG_DIR/$OLDRID/summary.md")
has "  the superseded summary says so" "$S" "status: ABANDONED - superseded"
has "  nothing was recorded: every artifact is FAILED (no record)" "$S" "counts: artifacts=2 ok=0 changed=0 failed=2"
eq "  its DM was sent" 2 "$(ndm)"

# dead run: same token, begin again
fresh; add_list "$URL_A" --label A; add_list "$URL_B" --label B; arm >/dev/null
begin_job refresh 2026-01-06T07:10:00
DEADRID=$RID; DEADDIR=$RDIR
IFS=$'\t' read -r U1 _ W1 R1 <<<"$(sed -n 1p <<<"$EXP")"
write_result "$R1" "$U1" 3 "step 1 red -> yellow; step 2 red -> yellow; step 3 red -> yellow"; write_plans "$W1" "red,red,red,green" "yellow,yellow,yellow,green"
psr_at 2026-01-06T07:20:00 record "$DEADRID" "$U1" "$R1"
eq "dead run setup: the first artifact recorded CHANGED" 0 "$RC"
has "  record prints the row" "$OUT" "CHANGED A ($URL_A): 3 change(s)"
psr_at 2026-01-06T09:00:00 begin refresh --token $TOKEN
eq "begin on an open run of the same token (dead run): exit 0" 0 "$RC"
NEWRID=$(jq -r .run <<<"$OUT")
eq "  a new run id" "2026-01-06T090000-refresh" "$NEWRID"
eq "  the dead run is gone from state, only the new one is open" "1 $NEWRID" "$(open_runs) $(st '.runs | keys[0]')"
S=$(cat "$DEADDIR/summary.md")
has "  its summary was written and says ABANDONED" "$S" "status: ABANDONED - begin refresh was called with this session's token while the run was still open"
has "  it keeps the recorded row" "$S" "- CHANGED A ($URL_A): 3 change(s)"
has "  the unrecorded artifact is FAILED (no record)" "$S" "- FAILED B ($URL_B): FAILED (no record)"
has "  counts" "$S" "counts: artifacts=2 ok=1 changed=1 failed=1"
eq "  the dead run was DMed" 1 "$(ndm)"
has "  the DM carries the dead run's summary" "$(lastdm)" "ABANDONED"

# ---- item 3 and 4: record and finish ------------------------------------------------------------------
fresh; add_list "$URL_A" --label Alpha; add_list "$URL_B" --label Beta; arm >/dev/null
begin_job refresh 2026-01-06T07:10:00
IFS=$'\t' read -r UA _ WA RA <<<"$(sed -n 1p <<<"$EXP")"; IFS=$'\t' read -r UB _ WB RB <<<"$(sed -n 2p <<<"$EXP")"
write_result "$RA" "$UA" 0 "no changes"; write_plans "$WA" red,green red,green
psr_at 2026-01-06T07:20:00 record "$RID" "https://claude.ai/artifact/IdZZZ9" "$RA"
eq "record of a URL that is not in the run's expected list: refused, exit 3" 3 "$RC"
has "  says so" "$ERR" "is not in run $RID's expected list"
psr_at 2026-01-06T07:20:00 record "no-such-run" "$UA" "$RA"
eq "record on an unknown run: refused, exit 3" 3 "$RC"
psr_at 2026-01-06T07:20:00 record "$RID" "$UA" "$RDIR/some-other-file.txt"
eq "record of a file that is not the run's result file for that URL: refused, exit 3" 3 "$RC"
has "  names the file it wants" "$ERR" "must be $RDIR/IdAAA1.txt"
psr_at 2026-01-06T07:20:00 record "$RID" "$UA" "$RB"
eq "record of another artifact's result file: refused" 3 "$RC"
psr_at 2026-01-06T07:20:00 record "$RID" "$UA" "$RA"
eq "record: exit 0" 0 "$RC"
has "record: says OK" "$OUT" "OK Alpha ($UA): no changes"
psr_at 2026-01-06T07:21:00 record "$RID" "$UA" "$RA"
eq "record of an artifact that is already recorded: refused, exit 3" 3 "$RC"
has "  says so" "$ERR" "is already recorded"
eq "  and the first row is untouched" 1 "$(st '.runs["'"$RID"'"].rows | length')"
psr_at 2026-01-06T07:40:00 finish "$RID"
eq "finish with an artifact never recorded: exit 1" 1 "$RC"
S=$(cat "$RDIR/summary.md")
has "  the unrecorded artifact is FAILED (no record)" "$S" "- FAILED Beta ($UB): FAILED (no record)"
has "  counts say failed=1" "$S" "counts: artifacts=2 ok=1 changed=0 failed=1"
has "  the recorded row is kept" "$S" "- OK Alpha ($UA): no changes"
eq "  the run is closed in state" 0 "$(open_runs)"
eq "  the job's last finish is recorded" yes "$([ "$(st .last.refresh.finish)" != null ] && echo yes || echo no)"
eq "  the failure was DMed" 1 "$(ndm)"
has "  finish prints the outcome" "$OUT" "outcome: FAILED - artifacts=2 ok=1 changed=0 failed=1"
psr_at 2026-01-06T07:41:00 finish "$RID"
eq "finish twice: refused, exit 3" 3 "$RC"
eq "  no second DM" 1 "$(ndm)"
psr_at 2026-01-06T07:41:00 record "$RID" "$UB" "$RB"
eq "record into a closed run: refused" 3 "$RC"

# all ok / changed outcomes
fresh; add_list "$URL_A" --label Alpha; add_list "$URL_B" --label Beta; arm >/dev/null
begin_job refresh 2026-01-06T07:10:00
IFS=$'\t' read -r UA _ WA RA <<<"$(sed -n 1p <<<"$EXP")"; IFS=$'\t' read -r UB _ WB RB <<<"$(sed -n 2p <<<"$EXP")"
write_result "$RA" "$UA" 2 "step 2 yellow -> green; step 4 red -> yellow"; write_plans "$WA" "red,yellow,green,red" "red,green,green,yellow"
write_result "$RB" "$UB" 0 "no changes"; write_plans "$WB" "red,green" "red,green"
psr_at 2026-01-06T07:20:00 record "$RID" "$UA" "$RA"; psr_at 2026-01-06T07:21:00 record "$RID" "$UB" "$RB"
psr_at 2026-01-06T07:30:00 finish "$RID"
eq "finish changed + no changes: exit 0" 0 "$RC"
S=$(cat "$RDIR/summary.md")
has "summary: counts" "$S" "counts: artifacts=2 ok=2 changed=1 failed=0"
has "summary: changed row" "$S" "- CHANGED Alpha ($UA): 2 change(s) - step 2 yellow -> green; step 4 red -> yellow"
has "summary: unchanged row" "$S" "- OK Beta ($UB): no changes"
has "summary is printed" "$OUT" "counts: artifacts=2 ok=2 changed=1 failed=0"
has "finish prints the outcome" "$OUT" "outcome: CHANGED - artifacts=2 ok=2 changed=1 failed=0"
eq "exactly one DM" 1 "$(ndm)"
has "DM carries the summary" "$(lastdm)" "- CHANGED Alpha ($UA): 2 change(s)"
has "finish says the DM was sent" "$OUT" "Slack DM sent"
fresh; add_list "$URL_A" --label A; arm >/dev/null
flow refresh 2026-01-06T07:10:00 2026-01-06T07:30:00
eq "finish, nothing changed: exit 0" 0 "$RC"
eq "finish, nothing changed: no DM" 0 "$(ndm)"
has "finish, nothing changed: outcome" "$OUT" "outcome: OK (no changes) - artifacts=1 ok=1 changed=0 failed=0"
lacks "finish, nothing changed: no DM message" "$OUT" "Slack DM sent"
has "finish, nothing changed: summary written" "$(cat "$PLAN_SCHEDULE_LOG_DIR/2026-01-06T071000-refresh/summary.md")" "counts: artifacts=1 ok=1 changed=0 failed=0"

# ---- item 4: file freshness, --error, the validation table ----------------------------------------------
setup_one() { # job [label]: a world with one artifact and an open run; sets U1 W1 R1
  fresh; add_list "$URL_A" --label "${2:-X}"; arm >/dev/null
  begin_job "$1" 2026-01-06T07:10:00
  IFS=$'\t' read -r U1 _ W1 R1 <<<"$EXP"
}
expect_row() { # name expected-row-fragment
  has "$1" "$OUT" "$2"
  eq "$1: the row is FAILED in state" FAILED "$(st '.runs["'"$RID"'"].rows[0].status')"
}
setup_one refresh
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
eq "record, the agent wrote no file: exit 0 and a FAILED row" 0 "$RC"
expect_row "  missing file" "FAILED X ($U1): no result file: the agent never wrote $R1"
setup_one refresh
write_result "$R1" "$U1" 0 "no changes"; write_plans "$W1" red red
touch -t 202001010000 "$R1"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "record trusting a stale file is FAILED (older than begin)" "FAILED X ($U1): the result file is older than this run's begin"
setup_one refresh
write_result "$R1" "$U1" 0 "no changes"; write_plans "$W1" red red
touch -t 202001010000 "$R1"
psr_at 2020-01-01T00:00:30 record "$RID" "$U1" "$R1"
eq "  (control: a record whose begin is older than the file is fine; the clock decides)" 0 "$RC"
setup_one refresh
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" --error "Agent error: model overloaded (529)
second line"
eq "record --error: exit 0" 0 "$RC"
expect_row "  --error is a FAILED row with the message verbatim (one line)" "FAILED X ($U1): the agent failed: Agent error: model overloaded (529) second line"
eq "  --error writes no result file" no "$([ -e "$R1" ] && echo yes || echo no)"
psr_at 2026-01-06T07:30:00 finish "$RID"
eq "  and finish reports it, exit 1" 1 "$RC"
has "  summary carries the agent error" "$(cat "$RDIR/summary.md")" "the agent failed: Agent error: model overloaded (529) second line"

expect_failed() { # name text-written-to-the-result-file reason-fragment
  setup_one refresh
  printf '%s\n' "$2" > "$R1"; write_plans "$W1" red red
  psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
  eq "$1: record exits 0" 0 "$RC"
  expect_row "$1" "FAILED X ($U1): $3"
  psr_at 2026-01-06T07:30:00 finish "$RID"
  eq "$1: finish exits 1" 1 "$RC"
  eq "$1: not counted ok" 0 "$(grep -c 'ok=1' <<<"$(sed -n 2p "$RDIR/summary.md")")"
  eq "$1: the failure is DMed" 1 "$(ndm)"
}
expect_failed "missing result line" "I refreshed the plan and nothing changed." "no SCHEDULE-RESULT line in the result file"
expect_failed "invalid JSON in the line" 'done
SCHEDULE-RESULT {"url": "https://claude.ai/artifact/IdAAA1", "changes": 2, "summary": ' "SCHEDULE-RESULT line is invalid"
expect_failed "negative changes" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":-1,"summary":"x"}' "SCHEDULE-RESULT line is invalid"
expect_failed "fractional changes" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":1.5,"summary":"x"}' "SCHEDULE-RESULT line is invalid"
expect_failed "exponent changes (1e20)" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":1e20,"summary":"x"}' "SCHEDULE-RESULT line is invalid"
expect_failed "changes at the 1000000 bound" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":1000000,"summary":"x"}' "SCHEDULE-RESULT line is invalid"
expect_failed "string changes" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":"0","summary":"x"}' "SCHEDULE-RESULT line is invalid"
expect_failed "missing summary" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":0}' "SCHEDULE-RESULT line is invalid"
expect_failed "result for another artifact" 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdZZZ9","changes":0,"summary":"x"}' "SCHEDULE-RESULT line is invalid or names another url"
expect_failed "result line not at column 0" '  SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":0,"summary":"x"}' "no SCHEDULE-RESULT line in the result file"
expect_failed "an empty result file" "" "no SCHEDULE-RESULT line in the result file"

setup_one refresh
printf 'first\nSCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":1,"summary":"a"}\nSCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1/","changes":2,"summary":"multi word"}\n' > "$R1"
write_plans "$W1" "red,red,green" "yellow,yellow,green"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
has "the last result line wins; a trailing slash on the url is fine" "$OUT" "CHANGED X ($U1): 2 change(s) - multi word"
setup_one refresh
printf 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":1,"summary":"line one\\nline two"}\n' > "$R1"
write_plans "$W1" "red" "yellow"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
has "a summary with an escaped newline becomes one line" "$OUT" "1 change(s) - line one line two"
setup_one refresh
printf 'SCHEDULE-RESULT {"url":"https://claude.ai/artifact/IdAAA1","changes":999999,"summary":"x"}\n' > "$R1"
mkdir -p "$W1"; jq -n '{steps:[range(0;999999)|{id:("S"+tostring),status:"red"}]}' > "$W1/plan.before.json"; jq -n '{steps:[range(0;999999)|{id:("S"+tostring),status:"green"}]}' > "$W1/plan.json"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
has "changes just under the bound (999999), matching a real diff, is accepted" "$OUT" "CHANGED X ($U1): 999999 change(s)"

# the refresh changes cross-check against the before/after plan.json status diff
setup_one refresh
write_result "$R1" "$U1" 2 "two moved"; write_plans "$W1" "red,red,yellow,green" "red,yellow,green,green"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
has "refresh: claimed 2, the status diff is 2 (a step added or removed does not matter): CHANGED" "$OUT" "CHANGED X ($U1): 2 change(s)"
setup_one refresh
write_result "$R1" "$U1" 0 "no changes"; write_plans "$W1" "red,red,yellow,green" "red,yellow,green,green"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "refresh: claimed 0 but 2 statuses changed is FAILED" "FAILED X ($U1): the result says 0 change(s) but 2 step status(es) differ between plan.before.json and plan.json"
setup_one refresh
write_result "$R1" "$U1" 3 "three"; write_plans "$W1" "red,red,yellow,green" "red,yellow,green,green"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "refresh: claimed 3 but 2 statuses changed is FAILED" "the result says 3 change(s) but 2 step status(es) differ"
setup_one refresh
write_result "$R1" "$U1" 1 "one"; write_plans "$W1" "red,red" "red,red"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "refresh: claimed 1 but nothing changed is FAILED" "the result says 1 change(s) but 0 step status(es) differ"
setup_one refresh
write_result "$R1" "$U1" 0 "no changes"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "refresh with no before/after copies is FAILED (it cannot be cross-checked)" "a refresh must leave plan.before.json and plan.json in $W1"
setup_one refresh
write_result "$R1" "$U1" 0 "no changes"; mkdir -p "$W1"; echo '{nope' > "$W1/plan.before.json"; echo '{}' > "$W1/plan.json"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "refresh with an unreadable plan copy is FAILED" "is not valid JSON, so the changes cannot be cross-checked"
setup_one refresh
write_result "$R1" "$U1" 0 "no changes"; mkdir -p "$W1"; echo '{"steps":[{"id":"A","status":"red"}]}' > "$W1/plan.before.json"; echo '{"steps":[{"id":"A","status":"red"},{"id":"B","status":"red"}]}' > "$W1/plan.json"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "refresh: a step that only exists after counts as a difference" "the result says 0 change(s) but 1 step status(es) differ"
# the sweep counts the Monday refresh: at least the status diff, never less
setup_one sweep
write_result "$R1" "$U1" 1 "one doc edit"; write_plans "$W1" "red,red,yellow" "yellow,green,yellow"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
expect_row "sweep: claimed 1 but its refresh changed 2 statuses is FAILED" "the sweep's refresh changed 2 step status(es): they count toward changes"
setup_one sweep
write_result "$R1" "$U1" 3 "two status changes and one doc edit"; write_plans "$W1" "red,red,yellow" "yellow,green,yellow"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
has "sweep: claimed 3 (2 refresh changes + 1 doc edit) is CHANGED" "$OUT" "CHANGED X ($U1): 3 change(s)"
setup_one sweep
write_result "$R1" "$U1" 0 "no changes"
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
has "sweep of a doc that is not a plan: no copies, no cross-check, OK" "$OUT" "OK X ($U1): no changes"

# a failure tail, in the summary
setup_one refresh
{ seq -f 'L%02g' 1 30; } > "$R1"; write_plans "$W1" red red
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
psr_at 2026-01-06T07:30:00 finish "$RID"
S=$(cat "$RDIR/summary.md")
has "failure tail: last line" "$S" "    L30"
has "failure tail: 20th line from the end" "$S" "    L11"
lacks "failure tail: capped at 20 lines" "$S" "    L10"

# ---- item 12: the DM comes after the state is closed -------------------------------------------------------
setup_one refresh
write_result "$R1" "$U1" 1 "one"; write_plans "$W1" red yellow
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
CLAUDECODE=1 CLAUDECODE_X=zz CLAUDE_CODE_KEEP=keepme psr_at 2026-01-06T07:30:00 finish "$RID"
eq "DM after finish: one DM" 1 "$(ndm)"
N=$(lastdm_n)
eq "DM time: the run was already closed in state" "open_runs=0" "$(grep '^open_runs=' "$FAKE_DIR/call-$N.state")"
eq "DM time: the summary was already written" "summaries=1" "$(grep '^summaries=' "$FAKE_DIR/call-$N.state")"
eq "DM: CLAUDECODE is cleared" "CLAUDECODE=unset" "$(grep '^CLAUDECODE=' "$FAKE_DIR/call-$N.env")"
eq "DM: every CLAUDECODE* variable is cleared" "CLAUDECODE_X=unset" "$(grep '^CLAUDECODE_X=' "$FAKE_DIR/call-$N.env")"
eq "DM: other CLAUDE_CODE_ variables are left alone" "CLAUDE_CODE_KEEP=keepme" "$(grep '^CLAUDE_CODE_KEEP=' "$FAKE_DIR/call-$N.env")"
eq "DM: SKIP_SETUP_ENV=1" "SKIP_SETUP_ENV=1" "$(grep '^SKIP_SETUP_ENV=' "$FAKE_DIR/call-$N.env")"
eq "DM: bounded by timeout -k 30 300" "-k 30 300" "$(tail -n 1 "$FAKE_DIR/timeout.log")"
A=$(cat "$FAKE_DIR/call-$N.args")
has "DM runs on haiku" "$A" "haiku"
has "DM allows only the Slack send tool" "$A" "mcp__claude_ai_Slack__slack_send_message"
eq "DM passes --permission-mode dontAsk" "--permission-mode dontAsk" "$(grep -x -A1 -- --permission-mode "$FAKE_DIR/call-$N.args" | tr '\n' ' ' | sed 's/ $//')"
has "DM asks for json output" "$(grep -x -A1 -- --output-format "$FAKE_DIR/call-$N.args" | tr '\n' ' ')" "--output-format json"
has "DM turns the built-in tools off (--tools \"\")" "$(grep -x -A1 -- --tools "$FAKE_DIR/call-$N.args" | tr '\n' '|')" "--tools||"
has "DM names the configured Slack user" "$(cat "$FAKE_DIR/call-$N.stdin")" "Slack user with ID U0TEST123"

# the DM answer is a JSON ARRAY of events: parsed from the last "result" element
for variant in dm-object dm-fail dm-iserror dm-rc; do
  setup_one refresh
  write_result "$R1" "$U1" 1 "one"; write_plans "$W1" red yellow
  psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
  case $variant in dm-rc) echo 3 > "$FAKE_DIR/dm-rc" ;; *) touch "$FAKE_DIR/$variant" ;; esac
  psr_at 2026-01-06T07:30:00 finish "$RID"
  lacks "DM variant $variant is not reported as sent" "$OUT" "Slack DM sent"
  has "DM variant $variant: warning" "$ERR" "the Slack DM was NOT sent"
  eq "DM variant $variant: finish itself still succeeds (changes only)" 0 "$RC"
  eq "DM variant $variant: kept as dm_failed" 1 "$(st '(.dm_failed // []) | length')"
  if [ "$variant" = dm-object ]; then
    has "DM answer that is an object, not an array, is refused loudly" "$ERR" "not a JSON array"
  fi
done
setup_one refresh
write_result "$R1" "$U1" 1 "one"; write_plans "$W1" red yellow
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"; no_slack
psr_at 2026-01-06T07:30:00 finish "$RID"
has "no Slack id: loud warning" "$ERR" "WARNING: no SLACK_USER_ID"
eq "no Slack id: no DM call" 0 "$(ndm)"
eq "no Slack id: kept as dm_failed" 1 "$(st '(.dm_failed // []) | length')"
setup_one refresh; printf 'SLACK_USER_ID=bad id\n' > "$PLAN_SCHEDULE_DIR/config"
write_result "$R1" "$U1" 1 "one"; write_plans "$W1" red yellow
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"; psr_at 2026-01-06T07:30:00 finish "$RID"
has "malformed Slack id is treated as missing" "$ERR" "WARNING: no SLACK_USER_ID"
setup_one refresh; TIMEOUT_BIN="$WORK/no-such-timeout" psr_at 2026-01-06T07:20:00 record "$RID" "$U1" --error "boom"
TIMEOUT_BIN="$WORK/no-such-timeout" psr_at 2026-01-06T07:30:00 finish "$RID"
has "no timeout command: the DM is not sent (never an unbounded claude call)" "$ERR" "no timeout or gtimeout command found"
eq "no timeout command: no claude call" 0 "$(ncalls)"
eq "no timeout command: the failure is kept as dm_failed" 1 "$(st '(.dm_failed // []) | length')"

# the DM text is cut at 3500 bytes: never in the middle of a character (3-byte chars; the label
# padding is grown until the cut falls inside a character). macOS iconv in strict mode rejects
# valid UTF-8 above ~3 KB, so "valid" here means: iconv -c drops nothing.
valid_utf8() { cat > "$WORK/v.txt"; iconv -c -f UTF-8 -t UTF-8 < "$WORK/v.txt" > "$WORK/v.out" 2>/dev/null; cmp -s "$WORK/v.out" "$WORK/v.txt"; }
EURO=$(printf '\xe2\x82\xac')
LINE=""; for _ in $(seq 1 200); do LINE="$LINE$EURO"; done   # 600 bytes, clipped to 500 in the reason
for padn in 0 3 6 9 12 15 18 21 24 27 30 33 36 39 42 45 48; do
  pad=$(printf '%*s' "$padn" '' | tr ' ' a)
  fresh; arm >/dev/null
  for k in 1 2 3 4 5 6 7 8 9 10; do add_list "https://claude.ai/artifact/IdU$k" --label "A$pad"; done
  begin_job refresh 2026-01-06T07:10:00
  while IFS=$'\t' read -r u i w r; do [ -n "$u" ] && psr_at 2026-01-06T07:20:00 record "$RID" "$u" --error "$LINE"; done <<<"$EXP"
  psr_at 2026-01-06T07:30:00 finish "$RID"
  head -c 3500 "$RDIR/summary.md" | valid_utf8 || break
done
eq "DM cut: the test summary does have a cut inside a character (precondition)" no "$(head -c 3500 "$RDIR/summary.md" | valid_utf8 && echo yes || echo no)"
eq "DM cut: the summary itself is valid UTF-8" yes "$(valid_utf8 < "$RDIR/summary.md" && echo yes || echo no)"
eq "DM cut: the DM text is valid UTF-8" yes "$(valid_utf8 < "$FAKE_DIR/call-$(lastdm_n).stdin" && echo yes || echo no)"
eq "DM cut: the DM was sent" 1 "$(ndm)"

# ---- item 9: the state lock ------------------------------------------------------------------------------------
fresh; add_list "$URL_A"; arm >/dev/null
mkdir "$PLAN_SCHEDULE_DIR/state.lock.d"; echo 4242 > "$PLAN_SCHEDULE_DIR/state.lock.d/pid"
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
eq "state lock held, no wait: exit 1" 1 "$RC"
has "state lock held: says who" "$ERR" "the state lock is held (pid 4242)"
eq "state lock held: nothing was written" 0 "$(open_runs)"
eq "state lock held: the other holder's lock is untouched" 4242 "$(cat "$PLAN_SCHEDULE_DIR/state.lock.d/pid")"
( sleep 1; rm -rf "$PLAN_SCHEDULE_DIR/state.lock.d" ) &
PLAN_SCHEDULE_LOCK_WAIT_SECS=20 psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
wait
eq "state lock released while waiting: the begin goes ahead" 0 "$RC"
eq "state lock released while waiting: the run is open" 1 "$(open_runs)"
eq "state lock is released after every command" no "$([ -e "$PLAN_SCHEDULE_DIR/state.lock.d" ] && echo yes || echo no)"
fresh; add_list "$URL_A"; arm >/dev/null
mkdir "$PLAN_SCHEDULE_DIR/state.lock.d"; touch -t 200001010000 "$PLAN_SCHEDULE_DIR/state.lock.d"
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
eq "stale state lock: removed, the begin proceeds" 0 "$RC"
has "stale state lock: warned" "$ERR" "removing a stale state lock"
# an old lock whose holder is still running is slow, not dead: it is not stolen
fresh; add_list "$URL_A"; arm >/dev/null
sleep 60 & LIVEPID=$!
mkdir "$PLAN_SCHEDULE_DIR/state.lock.d"; echo "$LIVEPID" > "$PLAN_SCHEDULE_DIR/state.lock.d/pid"; touch -t 200001010000 "$PLAN_SCHEDULE_DIR/state.lock.d"
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
kill "$LIVEPID" 2>/dev/null; wait "$LIVEPID" 2>/dev/null
eq "old state lock, holder alive: not stolen, exit 1" 1 "$RC"
has "  says who holds it" "$ERR" "the state lock is held (pid $LIVEPID)"
lacks "  never says it removed it" "$ERR" "removing a stale state lock"
eq "  the lock is untouched" "$LIVEPID" "$(cat "$PLAN_SCHEDULE_DIR/state.lock.d/pid" 2>/dev/null)"
eq "  nothing was written" 0 "$(open_runs)"
# the same lock whose holder is gone is stolen
fresh; add_list "$URL_A"; arm >/dev/null
sleep 0.1 & DEADPID=$!; wait "$DEADPID"
mkdir "$PLAN_SCHEDULE_DIR/state.lock.d"; echo "$DEADPID" > "$PLAN_SCHEDULE_DIR/state.lock.d/pid"; touch -t 200001010000 "$PLAN_SCHEDULE_DIR/state.lock.d"
psr_at 2026-01-06T07:10:00 begin refresh --token $TOKEN
eq "old state lock, holder gone: stolen, the begin proceeds" 0 "$RC"
has "  says the pid is not running" "$ERR" "pid $DEADPID is not running"
# a lock that was taken over while we held it is not ours to remove at the end
fresh
mkdir -p "$C/shim"
REALJQ=$(command -v jq)
cat > "$C/shim/jq" <<EOF
#!/bin/bash
# the first jq call made while the state lock exists hands the lock to "another process"
if [ -e "\$FAKE_DIR/steal-lock" ] && [ -d "\$PLAN_SCHEDULE_DIR/state.lock.d" ]; then
  echo 99999 > "\$PLAN_SCHEDULE_DIR/state.lock.d/pid"; rm -f "\$FAKE_DIR/steal-lock"
fi
exec "$REALJQ" "\$@"
EOF
chmod +x "$C/shim/jq"; touch "$FAKE_DIR/steal-lock"
PATH="$C/shim:$PATH" psr_at 2026-01-05T06:00:00 arm-record --token $TOKEN --job refresh=a --job sweep=b
eq "lock replaced during the command: the command itself finishes, exit 0" 0 "$RC"
eq "  the other holder's lock is still there, with its pid" 99999 "$(cat "$PLAN_SCHEDULE_DIR/state.lock.d/pid" 2>/dev/null)"
has "  and it said so" "$ERR" "the state lock is no longer ours (pid 99999)"
rm -rf "$PLAN_SCHEDULE_DIR/state.lock.d"
psr_at 2026-01-05T06:10:00 status
eq "  (control: with the lock gone the next command runs normally)" 0 "$RC"
# eight records at once: no row may be lost
fresh; arm >/dev/null
for k in 1 2 3 4 5 6 7 8; do add_list "https://claude.ai/artifact/IdP$k" --label "P$k"; done
begin_job refresh 2026-01-06T07:10:00
while IFS=$'\t' read -r u i w r; do
  [ -n "$u" ] || continue
  write_result "$r" "$u" 0 "no changes"; write_plans "$w" red red
  ( PLAN_SCHEDULE_NOW=2026-01-06T07:20:00 PLAN_SCHEDULE_LOCK_WAIT_SECS=60 "$PS" record "$RID" "$u" "$r" >/dev/null 2>&1 </dev/null ) &
done <<<"$EXP"
wait
eq "eight parallel records: all eight rows are in state (no lost update)" 8 "$(st '.runs["'"$RID"'"].rows | length')"
eq "eight parallel records: the lock is released" no "$([ -e "$PLAN_SCHEDULE_DIR/state.lock.d" ] && echo yes || echo no)"
echo '{broken' > "$STATE"
psr_at 2026-01-06T07:30:00 finish "$RID"
eq "a damaged state file is an error, never silently reset: exit 1" 1 "$RC"
has "  names the file" "$ERR" "the state file is not a JSON object"
eq "  and the file is left as it was" "{broken" "$(cat "$STATE")"

# ---- items 5, 6, 7, 14, 17: the watchdog (check) ------------------------------------------------------------------
# Week of 2026-01-05: Mon 05 (sweep 07:37), Tue 06 .. Fri 09 (refresh 07:07), Sat 10, Sun 11, Mon 12.
check_at() { psr_at "$1" check; }
# settle WHEN: both jobs look as if they had begun and finished at WHEN, so only the arm-age
# conditions can fire at WHEN
settle() {
  local e; e=$(nepoch "$1")
  jq --argjson e "$e" '.last = {refresh: {begin: $e, finish: $e}, sweep: {begin: $e, finish: $e}}' "$STATE" > "$C/state.tmp" && mv "$C/state.tmp" "$STATE"
}
old_world() { # an arm dated 2025-12-12, jobs settled
  fresh; add_list "$URL_A" --label A
  psr_at 2026-01-06T06:00:00 arm-record --token $TOKEN --job refresh=a --job sweep=b --date 2025-12-12
}
dms_before=0
expect_quiet() { # name when
  dms_before=$(ndm); check_at "$2"
  eq "$1: exit 0" 0 "$RC"
  has "$1: nothing to report" "$OUT" "nothing to report"
  eq "$1: no DM" "$dms_before" "$(ndm)"
}
expect_alert() { # name when tag
  dms_before=$(ndm); check_at "$2"
  eq "$1: one new DM" $((dms_before + 1)) "$(ndm)"
  has "$1: the DM says $3" "$(lastdm)" "$3"
  eq "$1: exit 0 (delivered)" 0 "$RC"
}
week_world() { # a healthy week up to Friday: the sweep ran Monday, the refresh Tuesday to Friday
  fresh; add_list "$URL_A" --label A; arm 2026-01-05T06:00:00 >/dev/null
  flow sweep 2026-01-05T07:40:00 2026-01-05T08:00:00
  local d
  for d in 06 07 08 09; do flow refresh "2026-01-${d}T07:10:00" "2026-01-${d}T07:30:00"; done
}
# Sunday: quiet
week_world
expect_quiet "Sunday after a healthy week" 2026-01-11T10:00:00
# Monday mid-sweep: the sweep began 07:40 and is within its limit (1 x 45 + 30 min = 75 min)
begin_job sweep 2026-01-12T07:40:00
expect_quiet "Monday mid-sweep (50 min open, limit 75)" 2026-01-12T08:30:00
expect_quiet "Monday mid-sweep (74 min open)" 2026-01-12T08:54:00
expect_alert "Monday sweep stuck (76 min open, limit 75)" 2026-01-12T08:56:00 "RUN STUCK"
has "  names the run and its limit" "$(lastdm)" "over its limit of 75 min (1 artifact(s) x 45 min + 30)"
expect_quiet "  the same stuck run is not alerted twice" 2026-01-12T09:56:00
# Tuesday after the sweep: its own cron, its own begin
week_world
flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00
expect_quiet "Tuesday 07:30, refresh fire 07:07 inside its 30 min grace" 2026-01-13T07:30:00
expect_alert "Tuesday 09:00, refresh never began (the Monday sweep's finish must not hide it)" 2026-01-13T09:00:00 "REFRESH DID NOT START"
expect_quiet "  the same condition is alerted once" 2026-01-13T10:00:00
expect_quiet "  and once more later in the day" 2026-01-13T15:00:00
week_world
flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00; flow refresh 2026-01-13T07:15:00 2026-01-13T07:30:00
expect_quiet "Tuesday after the sweep with the refresh run" 2026-01-13T09:00:00
# a refresh missed on Friday while the Monday sweep ran: one global last-begin would call this fine
week_world
fresh; add_list "$URL_A" --label A; arm 2026-01-05T06:00:00 >/dev/null
flow sweep 2026-01-05T07:40:00 2026-01-05T08:00:00
for d in 06 07 08; do flow refresh "2026-01-${d}T07:10:00" "2026-01-${d}T07:30:00"; done
flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00
expect_alert "Monday, Friday's refresh never ran although the Monday sweep did" 2026-01-12T09:00:00 "REFRESH DID NOT START"
has "  names Friday's fire time" "$(lastdm)" "expected 2026-01-09 07:07"
# begun and never finished, with no open run left to blame (state lost the run)
week_world
begin_job refresh 2026-01-12T07:15:00
cp "$STATE" "$C/state.keep"; jq 'del(.runs)' "$C/state.keep" > "$STATE"
flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00
expect_quiet "refresh began Monday?? (no refresh fire on a Monday: only Friday's counts)" 2026-01-12T09:00:00
week_world
begin_job refresh 2026-01-13T07:15:00
jq 'del(.runs)' "$STATE" > "$C/state.tmp" && mv "$C/state.tmp" "$STATE"
flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00
expect_quiet "Tuesday 07:50, begun and within the grace + limit (07:07 + 30 + 45 min = 08:22)" 2026-01-13T07:50:00
expect_alert "Tuesday 09:00, begun but never finished and nothing open" 2026-01-13T09:00:00 "REFRESH NEVER FINISHED"
# weekends are quiet unless a run is open
week_world
expect_quiet "Saturday, everything healthy" 2026-01-10T10:00:00
fresh; add_list "$URL_A" --label A
expect_quiet "Saturday with no arm record at all (quiet at weekends)" 2026-01-10T10:00:00
fresh; add_list "$URL_A" --label A; arm 2026-01-05T06:00:00 >/dev/null
begin_job refresh 2026-01-09T07:10:00
expect_alert "Saturday with a run still open from Friday" 2026-01-10T10:00:00 "RUN STUCK"

# no arm record
fresh; add_list "$URL_A" --label A
expect_alert "Tuesday, no arm record" 2026-01-06T10:00:00 "NO ARM RECORD"
expect_quiet "  the same condition is alerted once" 2026-01-06T11:00:00
arm 2026-01-06T11:30:00 >/dev/null
expect_quiet "  once armed the condition clears (the refresh fire 07:07 is before the arm)" 2026-01-06T12:00:00
eq "  and its key was dropped from state" 0 "$(st '(.alerts // {}) | keys | map(select(startswith("noarm"))) | length')"
jq 'del(.arm)' "$STATE" > "$C/state.tmp" && mv "$C/state.tmp" "$STATE"
expect_alert "  if the arm record disappears later it alerts again" 2026-01-07T10:00:00 "NO ARM RECORD"
# the arm is old
old_world
settle 2026-01-06T00:00:00
expect_quiet "arm exactly 25 days old (the rule is: older than 25)" 2026-01-06T00:00:00
settle 2026-01-07T10:00:00
expect_alert "arm 26 days old" 2026-01-07T10:00:00 "ARM IS OLD"
has "  says the age and the 30 day expiry" "$(lastdm)" "armed 2025-12-12, 26 days ago"
settle 2026-01-07T11:00:00
expect_quiet "  once per condition" 2026-01-07T11:00:00
settle 2026-01-12T10:00:00
expect_alert "arm 31 days old: a different message, the jobs have expired" 2026-01-12T10:00:00 "ARM EXPIRED"
lacks "  not the 25 day warning" "$(lastdm)" "ARM IS OLD"
# once armed, missed fires before the arm are not blamed on the session
fresh; add_list "$URL_A" --label A; arm 2026-01-06T09:30:00 >/dev/null
expect_quiet "armed at 09:30 on Tuesday: today's 07:07 refresh predates the arm" 2026-01-06T10:00:00

# item 5: run limits (artifacts x 15 min refresh / x 45 min sweep, plus 30 min)
fresh; arm 2026-01-06T06:00:00 >/dev/null
for k in 1 2; do add_list "https://claude.ai/artifact/IdL$k" --label "L$k"; done
begin_job refresh 2026-01-06T07:10:00
expect_quiet "refresh, 2 artifacts, open 59 min (limit 60)" 2026-01-06T08:09:00
expect_alert "refresh, 2 artifacts, open 61 min (limit 60)" 2026-01-06T08:11:00 "over its limit of 60 min (2 artifact(s) x 15 min + 30)"
fresh; arm >/dev/null
for k in 1 2; do add_list "https://claude.ai/artifact/IdL$k" --label "L$k"; done
begin_job sweep 2026-01-05T07:40:00
expect_quiet "sweep, 2 artifacts, open 119 min (limit 120)" 2026-01-05T09:39:00
expect_alert "sweep, 2 artifacts, open 121 min (limit 120)" 2026-01-05T09:41:00 "over its limit of 120 min (2 artifact(s) x 45 min + 30)"

# item 17: one distinct text per condition
TXT_NOARM=$(mktemp "$WORK/t.XXXXXX"); fresh; add_list "$URL_A"; check_at 2026-01-06T10:00:00; lastdm > "$TXT_NOARM"
week_world; flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00
TXT_NOBEGIN=$(mktemp "$WORK/t.XXXXXX"); check_at 2026-01-13T09:00:00; lastdm > "$TXT_NOBEGIN"
week_world; begin_job refresh 2026-01-13T07:15:00; jq 'del(.runs)' "$STATE" > "$C/state.tmp" && mv "$C/state.tmp" "$STATE"
flow sweep 2026-01-12T07:40:00 2026-01-12T08:00:00
TXT_NOFIN=$(mktemp "$WORK/t.XXXXXX"); check_at 2026-01-13T09:00:00; lastdm > "$TXT_NOFIN"
week_world; begin_job sweep 2026-01-12T07:40:00
TXT_STUCK=$(mktemp "$WORK/t.XXXXXX"); check_at 2026-01-12T10:00:00; lastdm > "$TXT_STUCK"
old_world; settle 2026-01-07T10:00:00
TXT_OLD=$(mktemp "$WORK/t.XXXXXX"); check_at 2026-01-07T10:00:00; lastdm > "$TXT_OLD"
old_world; settle 2026-01-12T10:00:00
TXT_EXP=$(mktemp "$WORK/t.XXXXXX"); check_at 2026-01-12T10:00:00; lastdm > "$TXT_EXP"
tags="NO ARM RECORD|REFRESH DID NOT START|REFRESH NEVER FINISHED|RUN STUCK|ARM IS OLD|ARM EXPIRED"
i=0
for f_tag in "$TXT_NOARM|NO ARM RECORD" "$TXT_NOBEGIN|REFRESH DID NOT START" "$TXT_NOFIN|REFRESH NEVER FINISHED" "$TXT_STUCK|RUN STUCK" "$TXT_OLD|ARM IS OLD" "$TXT_EXP|ARM EXPIRED"; do
  f=${f_tag%%|*}; tag=${f_tag#*|}; i=$((i + 1))
  has "item 17: message $i carries its own tag [$tag]" "$(cat "$f")" "$tag"
  others=$(printf '%s' "$tags" | tr '|' '\n' | grep -vxF "$tag")
  hit=""; while IFS= read -r o; do grep -qF -- "$o" "$f" && hit="$hit [$o]"; done <<<"$others"
  eq "item 17: message $i [$tag] carries no other condition's tag" "" "$hit"
done
eq "item 17: all six messages differ" 6 "$(for f in "$TXT_NOARM" "$TXT_NOBEGIN" "$TXT_NOFIN" "$TXT_STUCK" "$TXT_OLD" "$TXT_EXP"; do cksum < "$f"; done | sort -u | wc -l | tr -d ' ')"

# two conditions at once go out in one DM
fresh; add_list "$URL_A" --label A; arm 2026-01-05T06:00:00 >/dev/null
begin_job refresh 2026-01-06T07:10:00
psr_at 2026-01-06T10:00:00 check
eq "two conditions (a stuck refresh): one DM" 1 "$(ndm)"
psr_at 2026-01-13T10:00:00 check
eq "a week later: arm ok, the open run is still stuck (already alerted), the sweep never ran: one more DM" 2 "$(ndm)"
has "  that DM is about the sweep" "$(lastdm)" "SWEEP DID NOT START"
lacks "  and does not repeat the stuck run" "$(lastdm)" "RUN STUCK"

# item 14: a failed DM is kept and carried into the watchdog's next DM
fresh; add_list "$URL_A" --label A; arm 2026-01-05T06:00:00 >/dev/null
begin_job refresh 2026-01-06T07:10:00
IFS=$'\t' read -r U1 _ W1 R1 <<<"$EXP"
write_result "$R1" "$U1" 1 "one"; write_plans "$W1" red yellow
psr_at 2026-01-06T07:20:00 record "$RID" "$U1" "$R1"
touch "$FAKE_DIR/dm-fail"
psr_at 2026-01-06T07:30:00 finish "$RID"
eq "dm_failed: the finish DM failed" 1 "$(st '.dm_failed | length')"
has "dm_failed: the stored text names the run" "$(st '.dm_failed[0]')" "plan-schedule refresh 2026-01-06T071000"
has "dm_failed: status shows it" "$("$PS" status)" "undelivered DM: DM not delivered"
rm -f "$FAKE_DIR/dm-fail"
flow sweep 2026-01-05T07:40:00 2026-01-05T08:00:00 >/dev/null 2>&1
psr_at 2026-01-06T10:00:00 check
eq "dm_failed: the watchdog sends a DM although no condition is new" 2 "$(ndm)"
has "dm_failed: carried into the watchdog's next DM" "$(lastdm)" "EARLIER MESSAGE(S) NEVER DELIVERED"
has "dm_failed: the carried text is in it" "$(lastdm)" "plan-schedule refresh 2026-01-06T071000"
eq "dm_failed: cleared once delivered" 0 "$(st '(.dm_failed // []) | length')"
psr_at 2026-01-06T11:00:00 check
eq "dm_failed: and not repeated" 2 "$(ndm)"
has "dm_failed: quiet afterwards" "$OUT" "nothing to report"
# the watchdog's own DM fails: osascript fallback, and the alert is kept for the next hour
fresh; add_list "$URL_A" --label A
touch "$FAKE_DIR/dm-fail"
psr_at 2026-01-06T10:00:00 check
eq "watchdog DM fails: exit 0 (the notification was shown)" 0 "$RC"
has "watchdog DM fails: says so" "$ERR" "a macOS notification was shown instead"
eq "watchdog DM fails: osascript ran" 2 "$(wc -l < "$FAKE_DIR/osascript.log" | tr -d ' ')"
has "watchdog DM fails: the notification carries the alert" "$(cat "$FAKE_DIR/osascript.log")" "NO ARM RECORD"
has "watchdog DM fails: display notification" "$(cat "$FAKE_DIR/osascript.log")" "display notification"
eq "watchdog DM fails: the alert is kept as dm_failed" 1 "$(st '.dm_failed | length')"
rm -f "$FAKE_DIR/dm-fail"
psr_at 2026-01-06T11:00:00 check
has "watchdog DM fails: the next hour re-sends it" "$(lastdm)" "NEVER DELIVERED"
has "watchdog DM fails: with the original text" "$(lastdm)" "NO ARM RECORD"
eq "watchdog DM fails: then cleared" 0 "$(st '(.dm_failed // []) | length')"
# DM and notification both fail: exit 1
fresh; add_list "$URL_A" --label A
touch "$FAKE_DIR/dm-fail" "$FAKE_DIR/osa-fail"
psr_at 2026-01-06T10:00:00 check
eq "DM and osascript both fail: exit 1" 1 "$RC"
has "  says nothing was delivered" "$ERR" "NOT delivered by DM or notification"
# a quote or backslash in the message never breaks the osascript line
fresh; add_list "$URL_A" --label A; no_slack
psr_at 2026-01-06T10:00:00 check
has "no Slack id: the watchdog falls back to the notification" "$ERR" "WARNING: no SLACK_USER_ID"
eq "no Slack id: osascript ran" 2 "$(wc -l < "$FAKE_DIR/osascript.log" | tr -d ' ')"
fresh; add_list "$URL_A" --label A; echo 4 > "$FAKE_DIR/dm-rc"
psr_at 2026-01-06T10:00:00 check
eq "claude fails outright: osascript fallback" 2 "$(wc -l < "$FAKE_DIR/osascript.log" | tr -d ' ')"

# an undelivered message is not resent forever: a notification that shows it is a delivery, and
# one that no channel can deliver is dropped after 3 checks (loudly)
carried_world() { # a quiet settled world with one undelivered DM waiting in state
  fresh; add_list "$URL_A" --label A
  psr_at 2026-01-05T06:00:00 arm-record --token $TOKEN --job refresh=a --job sweep=b
  settle 2026-01-06T07:10:00
  jq --arg t "DM not delivered (finish): plan-schedule refresh 2026-01-06T071000" '.dm_failed = [$t]' "$STATE" > "$C/state.tmp" && mv "$C/state.tmp" "$STATE"
}
carried_world; touch "$FAKE_DIR/dm-fail"
psr_at 2026-01-06T10:00:00 check
eq "carried DM, DM fails, notification works: exit 0" 0 "$RC"
has "  the notification shows the carried text" "$(cat "$FAKE_DIR/osascript.log")" "plan-schedule refresh 2026-01-06T071000"
eq "  the carried DM counts as delivered: dm_failed is empty" 0 "$(st '(.dm_failed // []) | length')"
eq "  and nothing is left counting down" 0 "$(st '(.dm_tries // {}) | length')"
psr_at 2026-01-06T11:00:00 check
has "  the next hour has nothing to say" "$OUT" "nothing to report"
eq "  and made no further DM attempt" 1 "$(ndm)"
eq "  and no further notification" 2 "$(wc -l < "$FAKE_DIR/osascript.log" | tr -d ' ')"
# neither channel works: counted per message, dropped on the third check with a last notification
carried_world; touch "$FAKE_DIR/dm-fail" "$FAKE_DIR/osa-fail"
psr_at 2026-01-06T10:00:00 check
eq "carried DM, no channel works, check 1: exit 1" 1 "$RC"
eq "  still carried" 1 "$(st '(.dm_failed // []) | length')"
eq "  one attempt counted" 1 "$(st '.dm_tries | to_entries | .[0].value')"
psr_at 2026-01-06T11:00:00 check
eq "  check 2: still carried, two attempts" "1 2" "$(st '(.dm_failed | length) as $n | "\($n) \(.dm_tries | to_entries | .[0].value)"')"
eq "  no final notification yet (one osascript call per check)" 2 "$(grep -c -- '^-e$' "$FAKE_DIR/osascript.log")"
psr_at 2026-01-06T12:00:00 check
eq "  check 3: exit 1" 1 "$RC"
eq "  check 3: the message is dropped from dm_failed" 0 "$(st '(.dm_failed // []) | length')"
eq "  check 3: and its counter is gone" 0 "$(st '(.dm_tries // {}) | length')"
has "  check 3: says it dropped one" "$ERR" "dropping 1 message(s) that could not be delivered"
has "  check 3: names the message" "$ERR" "plan-schedule refresh 2026-01-06T071000"
has "  check 3: a final local notification was tried" "$(cat "$FAKE_DIR/osascript.log")" "GIVING UP on 1 undelivered message(s)"
psr_at 2026-01-06T13:00:00 check
eq "  check 4: nothing left to resend" "0 yes" "$RC $(grep -q 'nothing to report' <<<"$OUT" && echo yes || echo no)"
eq "  check 4: no DM attempt (3 in all)" 3 "$(ndm)"
# a delivery resets the count
carried_world; touch "$FAKE_DIR/dm-fail" "$FAKE_DIR/osa-fail"
psr_at 2026-01-06T10:00:00 check; psr_at 2026-01-06T11:00:00 check
rm -f "$FAKE_DIR/osa-fail"
psr_at 2026-01-06T12:00:00 check
eq "carried DM, notification works on the 3rd check: delivered, not dropped" "0 0 0" "$RC $(st '(.dm_failed // []) | length') $(st '(.dm_tries // {}) | length')"
lacks "  and it never says it gave up" "$ERR" "dropping"
# no Slack id: the notification is the one channel by design, nothing is queued for a DM
fresh; add_list "$URL_A" --label A; no_slack
psr_at 2026-01-06T10:00:00 check
eq "no Slack id, a new condition, notification works: exit 0" 0 "$RC"
has "  the notification carries it" "$(cat "$FAKE_DIR/osascript.log")" "NO ARM RECORD"
eq "  nothing is queued as an undelivered DM" 0 "$(st '(.dm_failed // []) | length')"
psr_at 2026-01-06T11:00:00 check
has "  and the next hour does not repeat it" "$OUT" "nothing to report"
eq "  (one notification in all)" 2 "$(wc -l < "$FAKE_DIR/osascript.log" | tr -d ' ')"
fresh; add_list "$URL_A" --label A; no_slack; touch "$FAKE_DIR/osa-fail"
psr_at 2026-01-06T10:00:00 check
eq "no Slack id and the notification fails too: exit 1" 1 "$RC"
eq "  still nothing queued as a DM" 0 "$(st '(.dm_failed // []) | length')"
rm -f "$FAKE_DIR/osa-fail"
psr_at 2026-01-06T11:00:00 check
eq "  the next check tries the alert again (it was not forgotten): exit 0" 0 "$RC"
has "  and the notification shows it" "$(cat "$FAKE_DIR/osascript.log")" "NO ARM RECORD"
# a DM left by a finish with no Slack id is delivered by the watchdog's notification, once
carried_world; no_slack
psr_at 2026-01-06T10:00:00 check
eq "carried DM and no Slack id: the notification delivers it" "0 0" "$RC $(st '(.dm_failed // []) | length')"
has "  it shows the text" "$(cat "$FAKE_DIR/osascript.log")" "plan-schedule refresh 2026-01-06T071000"
eq "check takes no arguments" 2 "$(psr check extra; echo $RC)"

# ---- status ---------------------------------------------------------------------------------------------------------
fresh; add_list "$URL_A" --label A
psr status
has "status: never armed" "$OUT" "armed: never (no arm record)"
has "status: heartbeat none" "$OUT" "heartbeat: none"
has "status: never begun" "$OUT" "refresh: last begin never, last finish never"
has "status: not installed" "$OUT" "watchdog: agent com.srhoton.plan-schedule.watchdog not installed"
arm 2026-01-05T06:00:00 >/dev/null
begin_job refresh 2026-01-06T07:10:00
psr_at 2026-01-06T07:40:00 status
has "status: armed" "$OUT" "armed: 2026-01-05 (1 day(s) ago), refresh=job-r sweep=job-s"
has "status: heartbeat" "$OUT" "heartbeat: 30 min ago"
has "status: last begin" "$OUT" "refresh: last begin 2026-01-06 07:10, last finish never"
has "status: open run" "$OUT" "open run: $RID (refresh, 0/1 recorded, open 30 min)"
J=$(PLAN_SCHEDULE_NOW=2026-01-06T07:40:00 "$PS" status --json)
eq "status --json: open run" "1 0 1" "$(jq -r '"\(.open_runs | length) \(.open_runs[0].recorded) \(.open_runs[0].expected)"' <<<"$J")"
eq "status --json: no token in it" null "$(jq -r '.arm.token // "null"' <<<"$J")"
touch "$FAKE_DIR/loaded"; "$PS" install >/dev/null 2>&1; psr status
has "status: loaded" "$OUT" "watchdog: agent com.srhoton.plan-schedule.watchdog loaded"
rm -f "$FAKE_DIR/loaded"; psr status
has "status: installed but not loaded" "$OUT" "installed but NOT loaded"
psr status --nope; eq "status: bad option exits 2" 2 "$RC"

# ---- install / uninstall: the one watchdog plist -------------------------------------------------------------------
fresh
psr install --slack-user-id U0TEST123
eq "install: exit 0" 0 "$RC"
P="$PLAN_SCHEDULE_AGENTS_DIR/com.srhoton.plan-schedule.watchdog.plist"
eq "install: exactly one plist" 1 "$(ls "$PLAN_SCHEDULE_AGENTS_DIR" | wc -l | tr -d ' ')"
eq "install: the plist lints" OK "$(plutil -lint "$P" | sed 's/^.*: //')"
J=$(plutil -convert json -o - "$P")
eq "install: label" "com.srhoton.plan-schedule.watchdog" "$(jq -r .Label <<<"$J")"
eq "install: program arguments" "[\"$PS\",\"check\"]" "$(jq -c .ProgramArguments <<<"$J")"
eq "install: SKIP_SETUP_ENV" 1 "$(jq -r .EnvironmentVariables.SKIP_SETUP_ENV <<<"$J")"
eq "install: PATH" "$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" "$(jq -r .EnvironmentVariables.PATH <<<"$J")"
eq "install: stdout log" "$PLAN_SCHEDULE_LOG_DIR/launchd-watchdog.log" "$(jq -r .StandardOutPath <<<"$J")"
eq "install: stderr log" "$PLAN_SCHEDULE_LOG_DIR/launchd-watchdog.log" "$(jq -r .StandardErrorPath <<<"$J")"
eq "install: does not run at load" false "$(jq -r .RunAtLoad <<<"$J")"
eq "install: WorkingDirectory is ~/.claude/scratch" "$HOME/.claude/scratch" "$(jq -r .WorkingDirectory <<<"$J")"
eq "install: the WorkingDirectory exists (launchd would fail the job otherwise)" yes "$([ -d "$HOME/.claude/scratch" ] && echo yes || echo no)"
eq "install: hourly 08:00 to 18:00 (11 entries)" "8 9 10 11 12 13 14 15 16 17 18" "$(jq -r '[.StartCalendarInterval[] | .Hour] | map(tostring) | join(" ")' <<<"$J")"
eq "install: every entry is on the hour" "0" "$(jq -r '[.StartCalendarInterval[] | .Minute] | unique | map(tostring) | join(" ")' <<<"$J")"
eq "install: no Weekday key anywhere (every day)" 0 "$(jq '[.StartCalendarInterval[] | select(has("Weekday"))] | length' <<<"$J")"
UIDV=$(id -u)
eq "install: launchctl bootout then bootstrap, once" "bootout gui/$UIDV/com.srhoton.plan-schedule.watchdog
bootstrap gui/$UIDV $P" "$(cat "$FAKE_DIR/launchctl.log")"
eq "install: Slack id stored" "SLACK_USER_ID=U0TEST123" "$(cat "$PLAN_SCHEDULE_DIR/config")"
eq "install: config is private" 600 "$(stat -f %Lp "$PLAN_SCHEDULE_DIR/config" 2>/dev/null || stat -c %a "$PLAN_SCHEDULE_DIR/config")"
eq "install: log dir created" yes "$([ -d "$PLAN_SCHEDULE_LOG_DIR" ] && echo yes || echo no)"
eq "install: no temp plist left" "" "$(find "$PLAN_SCHEDULE_AGENTS_DIR" -name '*.tmp')"
has "install: points at the session" "$OUT" "plan-schedule session"
psr install --slack-user-id U0OTHER99
eq "install: re-run is fine" 0 "$RC"
eq "install: re-run replaces the id, one line" "SLACK_USER_ID=U0OTHER99" "$(cat "$PLAN_SCHEDULE_DIR/config")"

# v1 per-job agents are removed by install and uninstall
fresh; for j in refresh sweep; do : > "$PLAN_SCHEDULE_AGENTS_DIR/com.srhoton.plan-schedule.$j.plist"; done
psr install --slack-user-id U0TEST123
eq "install with v1 agents present: exit 0" 0 "$RC"
eq "install removes the v1 agents" "com.srhoton.plan-schedule.watchdog.plist" "$(ls "$PLAN_SCHEDULE_AGENTS_DIR")"
has "install: says it removed them" "$OUT" "removed the v1 agent com.srhoton.plan-schedule.refresh"
has "install: booted the v1 agent out" "$(cat "$FAKE_DIR/launchctl.log")" "bootout gui/$UIDV/com.srhoton.plan-schedule.sweep"

fresh; no_slack
psr install
eq "install without an id: exit 0" 0 "$RC"
has "install without an id: warns" "$ERR" "no SLACK_USER_ID"
fresh; psr install --slack-user-id "bad id"
eq "install: malformed Slack id exits 2" 2 "$RC"
fresh; CLAUDE_BIN="$WORK/no-such-claude" psr install
eq "install refuses without claude: exit 1" 1 "$RC"; has "install refuses without claude: says so" "$ERR" "claude binary not found"
eq "install refuses without claude: no plist" "" "$(ls -A "$PLAN_SCHEDULE_AGENTS_DIR")"
fresh; TIMEOUT_BIN="$WORK/no-such-timeout" psr install
eq "install refuses without a timeout command: exit 1" 1 "$RC"; has "install refuses without timeout: says so" "$ERR" "no timeout or gtimeout command found"
eq "install refuses without timeout: no plist" "" "$(ls -A "$PLAN_SCHEDULE_AGENTS_DIR")"
eq "install refuses without timeout: launchctl untouched" 0 "$(cat "$FAKE_DIR/launchctl.log" 2>/dev/null | wc -l | tr -d ' ')"
fresh; PLAN_SCHEDULE_SELF="$WORK/not-installed" psr install
eq "install refuses when the script is not installed: exit 1" 1 "$RC"; has "install refuses: says so" "$ERR" "not executable"
fresh; PLUTIL="$FAKEBIN/plutil-bad" psr install
eq "install refuses when plutil -lint fails: exit 1" 1 "$RC"
eq "plutil failure: no plist installed" "" "$(ls -A "$PLAN_SCHEDULE_AGENTS_DIR")"
eq "plutil failure: launchctl untouched" 0 "$(cat "$FAKE_DIR/launchctl.log" 2>/dev/null | wc -l | tr -d ' ')"
fresh; touch "$FAKE_DIR/bootstrap-fail"; psr install
eq "install: a failed bootstrap exits 1" 1 "$RC"; has "install: bootstrap failure named" "$ERR" "launchctl bootstrap failed"

fresh; psr install >/dev/null 2>&1; rm -f "$FAKE_DIR/launchctl.log"
psr uninstall
eq "uninstall: exit 0" 0 "$RC"
eq "uninstall: the plist is removed" "" "$(ls -A "$PLAN_SCHEDULE_AGENTS_DIR")"
eq "uninstall: launchctl bootout" "bootout gui/$UIDV/com.srhoton.plan-schedule.watchdog" "$(cat "$FAKE_DIR/launchctl.log")"
psr uninstall
eq "uninstall: second run exit 0" 0 "$RC"
has "uninstall: says not installed" "$OUT" "was not installed"
fresh; for j in refresh sweep; do : > "$PLAN_SCHEDULE_AGENTS_DIR/com.srhoton.plan-schedule.$j.plist"; done
psr uninstall
eq "uninstall also removes v1 agents" "" "$(ls -A "$PLAN_SCHEDULE_AGENTS_DIR")"

# ---- the command file (commands/plan-schedule.md) ---------------------------------------------------------------------
CF=$(cat "$CMD_FILE" 2>/dev/null)
eq "command file exists" yes "$([ -n "$CF" ] && echo yes || echo no)"
line_of() { grep -nF -- "$1" "$CMD_FILE" | head -n1 | cut -d: -f1; }
LCL=$(line_of "CronList"); LCD=$(line_of "CronDelete"); LCC=$(line_of "CronCreate"); LAR=$(line_of "arm-record")
eq "arm: CronList, then CronDelete, then CronCreate, then arm-record (never doubled)" yes \
  "$([ -n "$LCL" ] && [ -n "$LCD" ] && [ -n "$LCC" ] && [ -n "$LAR" ] && [ "$LCL" -lt "$LCD" ] && [ "$LCD" -lt "$LCC" ] && [ "$LCC" -lt "$LAR" ] && echo yes || echo no)"
has "arm: deletes every job whose prompt starts with /plan-schedule run" "$CF" 'prompt starts with `/plan-schedule run`'
has "arm: and the job ids recorded in state" "$CF" "plan-schedule status --json"
has "arm: refresh cron" "$CF" '`7 7 * * 2-5`'
has "arm: sweep cron" "$CF" '`37 7 * * 1`'
has "arm: refresh job prompt" "$CF" '/plan-schedule run refresh'
has "arm: sweep job prompt" "$CF" '/plan-schedule run sweep'
has "arm: renewal on the final run" "$CF" "final run"
has "arm: early re-arm past 20 days" "$CF" "20 days"
has "arm: an explicit arm passes --force to arm-record" "$CF" 'arm-record --job refresh=<refresh id> --job sweep=<sweep id> --force'
has "arm: a renewal passes its own token and no --force" "$CF" '--token <your token>` with no `--force`'
has "arm: exit 3 from arm-record means another session holds the arm" "$CF" 'Exit 3, "another session holds the arm"'
has "arm: a refused renewal never forces" "$CF" 'never add `--force` yourself'
has "arm: no token after a compaction arms as an explicit arm" "$CF" "you arm as an explicit \`arm\` (with \`--force\`)"
has "run: begin exit 3 is 'another session armed' and stands down" "$CF" 'Exit 3, "another session armed"'
BEGIN3=$(grep -F 'Exit 3, "another session armed"' "$CMD_FILE")
has "run: begin exit 3 deletes this session's own run jobs" "$BEGIN3" 'CronDelete` every job whose prompt starts with `/plan-schedule run`'
has "run: begin exit 3 then stops, no arm" "$BEGIN3" "Do not retry and do not arm"
ARM3=$(grep -F 'Exit 3, "another session holds the arm"' "$CMD_FILE")
has "arm: a refused renewal deletes this session's run jobs and stops" "$ARM3" 'CronDelete` every job whose prompt starts with `/plan-schedule run`'
has "run: begin passes the token" "$CF" "begin <job> --token"
has "run: sonnet for refresh" "$CF" "model: sonnet"
has "run: opus for the sweep" "$CF" "model: opus"
has "run: one general-purpose Agent per artifact" "$CF" "general-purpose"
has "run: the agent writes its own result file" "$CF" "result file"
has "run: record with the file" "$CF" "plan-schedule record <run> <url> <result file>"
has "run: record --error on an Agent error" "$CF" '--error'
has "run: finish with the long Bash timeout" "$CF" "600000"
has "run: never AskUserQuestion" "$CF" "AskUserQuestion"
has "run: the orchestrator never writes a SCHEDULE-RESULT line" "$CF" "never write a SCHEDULE-RESULT line"
has "run: never --jira" "$CF" "never \`--jira\`"
has "run: the work dir and before copy for a refresh" "$CF" "plan.before.json"

# ---- housekeeping -----------------------------------------------------------------------------------------------------
eq "script parses under /bin/bash" 0 "$(/bin/bash -n "$PS" 2>/dev/null; echo $?)"

echo
echo "plan-schedule tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
