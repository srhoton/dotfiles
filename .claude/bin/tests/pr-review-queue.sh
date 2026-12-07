#!/bin/bash
#
# Launch tests for pr-review-queue's multiplexer choice (Rex via REX_BLOCK or
# REX_SESSION, tmux, sequential). It runs the whole script against a fake `gh`
# (serves one PR-search fixture and a head SHA), a fake `git` fetch (no network;
# every other git command is real, on a throw-away clone) and fake `claude`, `tmux`
# and `rex` that log their argv. The Slack sweep is off (--no-slack), so nothing
# starts a model. Every name here is synthetic.
#
# Usage: bin/tests/pr-review-queue.sh        (exit 1 if any case fails)
# PR_REVIEW_QUEUE_UNDER_TEST points the same cases at another copy of the script;
# REX_ENV_LIB points them at another copy of lib/rex_env.sh (mutation probes).

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
QUEUE="${PR_REVIEW_QUEUE_UNDER_TEST:-$HERE/../pr-review-queue}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
REAL_GIT=$(command -v git)

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"; return 0; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "missing [$3] in: $(printf '%s' "$2" | head -c 500)"; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then bad "$1" "unexpected [$3] in: $(printf '%s' "$2" | head -c 500)"; else ok "$1"; fi; }

FAKE="$WORK/fakebin"; mkdir -p "$FAKE"
cat > "$FAKE/gh" <<'EOF'
#!/bin/bash
# the two calls on the launch path: the review-request search and a PR's head SHA
if [ "$1 $2" = "search prs" ]; then cat "$FAKE_DIR/search.json"; exit 0; fi
if [ "$1 $2" = "pr view" ]; then cat "$FAKE_DIR/sha"; exit 0; fi
echo "fake gh: unexpected call: $*" >&2; exit 1
EOF
cat > "$FAKE/git" <<EOF
#!/bin/bash
# no network: a fetch succeeds and does nothing (the clone already holds the commit); everything else is real git
for a in "\$@"; do [ "\$a" = fetch ] && exit 0; done
exec "$REAL_GIT" "\$@"
EOF
cat > "$FAKE/claude" <<'EOF'
#!/bin/bash
# a sequential (in-terminal) run lands here; a Rex or tmux launch never runs it from the script
{ printf 'claude'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$FAKE_DIR/launch.log"
EOF
cat > "$FAKE/tmux" <<'EOF'
#!/bin/bash
case $1 in
  list-windows) exit 0 ;;
  new-window) { printf 'tmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$FAKE_DIR/launch.log" ;;
esac
EOF
# `window ls -s <block> --json` is the block-to-session lookup used when only REX_BLOCK is
# set: FAKE_WINDOW_OUT overrides the answer (default session:res1), FAKE_WINDOW_RC its
# exit status. Every such call is logged to lookups.log.
cat > "$FAKE/rex" <<'EOF'
#!/bin/bash
case "$1 $2" in
  "ls --json") echo '{"sessions":[]}' ;;
  "window ls")
    echo "$*" >> "$FAKE_DIR/lookups.log"
    if [ "${FAKE_WINDOW_RC:-0}" != 0 ]; then echo "fake rex: window ls failed" >&2; exit "$FAKE_WINDOW_RC"; fi
    def='{"session_id":"session:res1","windows":[]}'
    printf '%s\n' "${FAKE_WINDOW_OUT-$def}" ;;
  "window new") { printf 'rex'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$FAKE_DIR/launch.log" ;;
esac
EOF
chmod +x "$FAKE"/*

# world <name>: a fresh HOME, clone root and state file, one review request (acme/repo#7)
# and a clone of acme/repo that already holds the head commit.
world() {
  W="$WORK/w-$1"; rm -rf "$W"; mkdir -p "$W/home/.claude" "$W/dir" "$W/fd"
  FAKE_DIR="$W/fd"; export FAKE_DIR
  : > "$FAKE_DIR/launch.log"
  cat > "$FAKE_DIR/search.json" <<'JSON'
[{"repository": {"nameWithOwner": "acme/repo", "name": "repo"}, "number": 7, "title": "t7", "isDraft": false,
  "author": {"login": "someone"}, "updatedAt": "2026-09-21T12:00:07Z"}]
JSON
  local c="$W/dir/repo"
  "$REAL_GIT" init -q "$c"
  "$REAL_GIT" -C "$c" -c user.name=t -c user.email=t@t.t commit -q --allow-empty -m base
  "$REAL_GIT" -C "$c" remote add origin git@github.com:acme/repo.git
  "$REAL_GIT" -C "$c" rev-parse HEAD > "$FAKE_DIR/sha"
  STATE="$W/home/.claude/state/pr-review-queue.json"
}
# queue <mode> args...: runs the script; OUT is stdout, ERR is stderr, LOG the launches,
# LOOKUPS the block lookups. Every Rex variable and TMUX is stripped first, because the
# suite may itself run inside Rex; only a mode below sets any.
queue() {
  local mode=$1; shift
  local envs=(HOME="$W/home" PATH="$FAKE:$PATH" PR_REVIEW_DIR="$W/dir" FAKE_DIR="$FAKE_DIR" GIT_CONFIG_GLOBAL=/dev/null)
  case $mode in
    none) ;;
    tmux) envs+=(TMUX=fake-tmux) ;;
    rex) envs+=(REX_SESSION=session:s1 REX_BIN="$FAKE/rex") ;;
    # Rex 1.0.1: a pane has only REX_BLOCK; the session is resolved from it (fake: session:res1)
    rexblock) envs+=(REX_BLOCK=block:b1 REX_BIN="$FAKE/rex") ;;
    # an explicit REX_SESSION wins over the block
    rexboth) envs+=(REX_SESSION=session:s1 REX_BLOCK=block:b1 REX_BIN="$FAKE/rex") ;;
    # tmux inside a Rex pane: both TMUX and REX_BLOCK set, tmux must win
    tmuxblock) envs+=(TMUX=fake-tmux REX_BLOCK=block:b1 REX_BIN="$FAKE/rex") ;;
    # REX_BLOCK set but rex is not installed
    rexblocknorex) envs+=(REX_BLOCK=block:b1 REX_BIN="$W/no-such-rex") ;;
  esac
  OUT=$(env -u TMUX -u REX_SESSION -u REX_BLOCK "${envs[@]}" "$QUEUE" --no-slack "$@" 2>"$W/err.txt"); RC=$?
  ERR=$(cat "$W/err.txt")
  LOG=$(tr '\037' ' ' < "$FAKE_DIR/launch.log")
  LOOKUPS=$(cat "$FAKE_DIR/lookups.log" 2>/dev/null)
}
state_exists() { [ -e "$STATE" ] && echo yes || echo no; }

echo "== pr-review-queue multiplexer"

# ---- control: sequential ----
world seq
queue none
eq "no multiplexer: exit 0" 0 "$RC"
has "no multiplexer: claude runs in this terminal" "$LOG" "claude -n review repo#7 /reviewit 7"
has "no multiplexer: reported as run in this terminal" "$OUT" "ran in this terminal"

# ---- Rex via REX_SESSION (the existing path) ----
world rex
queue rex
eq "REX_SESSION: exit 0" 0 "$RC"
has "REX_SESSION: a Rex tab is opened in that session, in the background" "$LOG" "rex window new -s session:s1 repo#7"
has "REX_SESSION: ...with --focus=false" "$LOG" "--focus=false"
has "REX_SESSION: ...running claude on /reviewit 7" "$LOG" "-- claude -n review repo#7 /reviewit 7"
eq "REX_SESSION: no block lookup" "" "$LOOKUPS"

# ---- Rex 1.0.1 pane: only REX_BLOCK ----
world rexblock
queue rexblock
eq "REX_BLOCK only: exit 0" 0 "$RC"
eq "REX_BLOCK only: the session is looked up from the block" "window ls -s block:b1 --json" "$LOOKUPS"
has "REX_BLOCK only: a Rex tab is opened in the resolved session" "$LOG" "rex window new -s session:res1 repo#7"
has "REX_BLOCK only: ...with --focus=false" "$LOG" "--focus=false"
has "REX_BLOCK only: ...running claude on /reviewit 7" "$LOG" "-- claude -n review repo#7 /reviewit 7"
eq "REX_BLOCK only: claude is not run in this terminal" 0 "$(grep -c '^claude' <<<"$LOG")"
eq "REX_BLOCK only: exactly one launch line" 1 "$(grep -c . <<<"$LOG")"
has "REX_BLOCK only: reported as a tab" "$OUT" "tab 'repo#7'"
eq "REX_BLOCK only: state recorded" "yes" "$(state_exists)"

# ---- REX_BLOCK, resolution fails: loud, nothing launched, never sequential ----
world rexblockfail
FAKE_WINDOW_RC=1 queue rexblock
eq "REX_BLOCK, lookup fails: exit 1" 1 "$RC"
has "REX_BLOCK, lookup fails: loud error" "$ERR" "pr-review-queue: inside Rex (REX_BLOCK set) but could not resolve its session: fake rex: window ls failed"
eq "REX_BLOCK, lookup fails: no tab created and no sequential claude run" "" "$LOG"
eq "REX_BLOCK, lookup fails: no state written" "no" "$(state_exists)"

world rexblockbad
FAKE_WINDOW_OUT='{"windows":[]}' queue rexblock
eq "REX_BLOCK, answer has no session_id: exit 1" 1 "$RC"
has "REX_BLOCK, answer has no session_id: loud error" "$ERR" "returned no session_id"
eq "REX_BLOCK, answer has no session_id: nothing launched" "" "$LOG"
FAKE_WINDOW_OUT=$'{"session_id":"session:a"}\n{"session_id":"session:b"}' queue rexblock
eq "REX_BLOCK, two session ids: exit 1" 1 "$RC"
has "REX_BLOCK, two session ids: loud error" "$ERR" "unexpected session_id"
eq "REX_BLOCK, two session ids: nothing launched" "" "$LOG"

world rexblocknorex
queue rexblocknorex
eq "REX_BLOCK, rex missing: exit 1" 1 "$RC"
has "REX_BLOCK, rex missing: loud error" "$ERR" "inside Rex (REX_BLOCK set) but could not resolve its session"
eq "REX_BLOCK, rex missing: not run sequentially" "" "$LOG"

# ---- precedence ----
world rexboth
queue rexboth
eq "REX_SESSION and REX_BLOCK: exit 0" 0 "$RC"
has "REX_SESSION and REX_BLOCK: the explicit session wins" "$LOG" "rex window new -s session:s1 repo#7"
eq "REX_SESSION and REX_BLOCK: no block lookup" "" "$LOOKUPS"

world tmuxblock
queue tmuxblock
has "TMUX and REX_BLOCK: tmux wins" "$LOG" "tmux new-window -d -n repo#7"
eq "TMUX and REX_BLOCK: no block lookup" "" "$LOOKUPS"
lacks "TMUX and REX_BLOCK: no rex window" "$LOG" "rex window new"

echo
echo "pr-review-queue: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
