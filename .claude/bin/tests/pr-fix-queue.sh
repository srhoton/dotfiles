#!/bin/bash
#
# Launch tests for pr-fix-queue --local. The classifier has its own file
# (pr-fix-queue-classify.sh); this one runs the whole script against a fake
# `gh` (serves one GraphQL fixture), a fake `git` fetch (no network; every other
# git command is real, on a throw-away clone), and fake `claude`, `tmux` and
# `rex` that log their argv. It asserts what each launch path runs, what the
# state file records, and how long a record stays in flight.
#
# Usage: bin/tests/pr-fix-queue.sh        (exit 1 if any case fails)
# PR_FIX_QUEUE_UNDER_TEST points the same cases at another copy of the script.

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
QUEUE="${PR_FIX_QUEUE_UNDER_TEST:-$HERE/../pr-fix-queue}"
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
# gh api graphql -f query=...: the fixture; nothing else is called on the launch path
[ "$1" = api ] && [ "$2" = graphql ] && { cat "$FAKE_DIR/fixture.json"; exit 0; }
echo "fake gh: unexpected call: $*" >&2; exit 1
EOF
cat > "$FAKE/git" <<EOF
#!/bin/bash
# no network: a fetch succeeds and does nothing (the clone already holds the refs); everything else is real git
for a in "\$@"; do [ "\$a" = fetch ] && exit 0; done
exec "$REAL_GIT" "\$@"
EOF
cat > "$FAKE/claude" <<'EOF'
#!/bin/bash
{ printf 'claude'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$FAKE_DIR/launch.log"
EOF
cat > "$FAKE/tmux" <<'EOF'
#!/bin/bash
case $1 in
  list-windows) exit 0 ;;
  new-window) { printf 'tmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$FAKE_DIR/launch.log" ;;
esac
EOF
# `window ls -s <block> --json` is the block-to-session lookup used when only REX_BLOCK is set:
# FAKE_WINDOW_OUT overrides the answer (default session session:res1), FAKE_WINDOW_RC its exit status.
# Every such call is logged to lookups.log, so a case can tell whether the lookup ran.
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

# fixture <nums...>: each PR has a standing change request (so it is blocked), head feature-<n>, base master
fixture() {
  python3 - "$FAKE_DIR/fixture.json" "$@" <<'PY'
import json, sys
def pr(n):
    rv = {"nodes": [{"id": "R%d" % n, "state": "CHANGES_REQUESTED"}]}
    return {"number": n, "title": "t%d" % n, "isDraft": False, "updatedAt": "2026-09-21T12:00:%02dZ" % n,
            "headRefOid": "h%d" % n, "headRefName": "feature-%d" % n, "isCrossRepository": False,
            "mergeable": "MERGEABLE", "reviewDecision": "CHANGES_REQUESTED",
            "repository": {"nameWithOwner": "acme/repo", "name": "repo"},
            "baseRef": {"name": "master", "target": {"oid": "b0"}},
            "latestOpinionatedReviews": rv, "latestReviews": rv,
            "reviewThreads": {"nodes": []}, "comments": {"totalCount": 0, "nodes": []}}
doc = {"data": {"viewer": {"login": "me", "pullRequests": {"nodes": [pr(int(a)) for a in sys.argv[2:]]}}}}
json.dump(doc, open(sys.argv[1], "w"))
PY
}

# world <name> <PR numbers...>: a fresh HOME, clone root and state file, and a clone of acme/repo that already holds the PR refs
world() {
  local name=$1 n; shift
  W="$WORK/w-$name"; rm -rf "$W"; mkdir -p "$W/home/.claude" "$W/dir" "$W/fd"
  FAKE_DIR="$W/fd"; export FAKE_DIR
  : > "$FAKE_DIR/launch.log"
  fixture "$@"
  local c="$W/dir/repo"
  "$REAL_GIT" init -q "$c"
  "$REAL_GIT" -C "$c" -c user.name=t -c user.email=t@t.t commit -q --allow-empty -m base
  "$REAL_GIT" -C "$c" remote add origin git@github.com:acme/repo.git
  "$REAL_GIT" -C "$c" update-ref refs/remotes/origin/master HEAD
  for n in "$@"; do "$REAL_GIT" -C "$c" update-ref "refs/remotes/origin/feature-$n" HEAD; done
  STATE="$W/state.json"
}
# queue <mode: none|tmux|rex> args...: runs the script; OUT is stdout, ERR is stderr
queue() {
  local mode=$1; shift
  local envs=(HOME="$W/home" PATH="$FAKE:$PATH" PR_FIX_STATE="$STATE" PR_FIX_DIR="$W/dir" FAKE_DIR="$FAKE_DIR" GIT_CONFIG_GLOBAL=/dev/null)
  case $mode in
    tmux) envs+=(TMUX=fake-tmux) ;;
    rex) envs+=(REX_SESSION=s1 REX_BIN="$FAKE/rex") ;;
    # Rex 1.0.1: a pane has only REX_BLOCK; the session is resolved from it (fake: session:res1)
    rexblock) envs+=(REX_BLOCK=block:b1 REX_BIN="$FAKE/rex") ;;
    # an explicit REX_SESSION wins over the block
    rexboth) envs+=(REX_SESSION=s1 REX_BLOCK=block:b1 REX_BIN="$FAKE/rex") ;;
    # tmux inside a Rex pane: both TMUX and REX_BLOCK set, tmux must win
    tmuxblock) envs+=(TMUX=fake-tmux REX_BLOCK=block:b1 REX_BIN="$FAKE/rex") ;;
    # REX_BLOCK set but rex is not installed
    rexblocknorex) envs+=(REX_BLOCK=block:b1 REX_BIN="$W/no-such-rex") ;;
  esac
  # the suite may itself run inside Rex: only a mode above may set a Rex variable
  OUT=$(env -u TMUX -u REX_SESSION -u REX_BLOCK "${envs[@]}" "$QUEUE" "$@" 2>"$W/err.txt"); RC=$?
  ERR=$(cat "$W/err.txt")
  LOG=$(tr '\037' ' ' < "$FAKE_DIR/launch.log")
  LOOKUPS=$(cat "$FAKE_DIR/lookups.log" 2>/dev/null)
}
state_field() { python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1])).get(sys.argv[2])
print("absent" if d is None else d.get(sys.argv[3], "unset"))' "$STATE" "$1" "$2"; }
# state_seed <key> <hours ago> <local: 1|0> <fingerprint>
state_seed() {
  python3 -I - "$STATE" "$1" "$2" "$3" "$4" <<'PY'
import datetime, json, sys
path, key, hours, local, fp = sys.argv[1:6]
then = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=float(hours))
rec = {"launched_at": then.strftime("%Y-%m-%dT%H:%M:%SZ"), "head_sha": "h", "fingerprint": fp, "attempts": 1}
if local == "1":
    rec["local"] = True
json.dump({key: rec}, open(path, "w"))
PY
}

echo "== pr-fix-queue --local"

# ---- dry run ----
world dry 7
queue none -n --local
eq "-n --local: exit 0" 0 "$RC"
has "-n --local: the plan row says what would be launched" "$OUT" "WOULD-LAUNCH   acme/repo#7"
has "-n --local: ...and that it is /fixit 7 --local" "$OUT" "/fixit 7 --local"
has "-n --local: the note says each session applies accepted rounds with no approval pause" "$ERR" "with the local model in this terminal, one after another"
has "-n --local: ...and says there is no approval pause" "$ERR" "There is no approval pause"
lacks "-n --local: ...and no longer says it STOPS for approval" "$ERR" "STOPS for your approval"
eq "-n --local: nothing was launched" "" "$LOG"
eq "-n --local: no state was written" "no" "$([ -e "$STATE" ] && echo yes || echo no)"
queue none -n
lacks "-n without --local: the plan row names no --local" "$OUT" "--local"
lacks "-n without --local: no --local note" "$ERR" "no approval pause"

# ---- tmux ----
world tmux 7
queue tmux --local
eq "tmux --local: exit 0" 0 "$RC"
has "tmux --local: the window runs /fixit 7 --local" "$LOG" "claude --model opus -n 'fix repo#7' '/fixit 7 --local'"
has "tmux --local: ...as one new-window" "$LOG" "tmux new-window -d -n fix-repo#7"
has "tmux --local: the note says tmux window" "$ERR" "in its own tmux window"
eq "tmux --local: the state records local: true" "True" "$(state_field "acme/repo#7" local)"
world tmuxplain 7
queue tmux
has "tmux without --local: the window runs plain /fixit 7" "$LOG" "'/fixit 7'"
lacks "tmux without --local: no --local" "$LOG" "--local"
eq "tmux without --local: the state has no local field" "unset" "$(state_field "acme/repo#7" local)"

# ---- Rex ----
world rex 7
queue rex --local
eq "rex --local: exit 0" 0 "$RC"
has "rex --local: the tab runs /fixit 7 --local" "$LOG" "claude --model opus -n fix repo#7 /fixit 7 --local"
has "rex --local: the note says Rex tab" "$ERR" "in its own Rex tab"
eq "rex --local: the state records local: true" "True" "$(state_field "acme/repo#7" local)"
world rexplain 7
queue rex
lacks "rex without --local: no --local" "$LOG" "--local"
eq "rex (REX_SESSION): no block lookup" "" "$LOOKUPS"

# Rex 1.0.1 pane: only REX_BLOCK is set. It must still open a Rex tab, in the resolved session.
world rexblock 7
queue rexblock --local
eq "REX_BLOCK only: exit 0" 0 "$RC"
eq "REX_BLOCK only: the session is looked up from the block" "window ls -s block:b1 --json" "$LOOKUPS"
has "REX_BLOCK only: a Rex tab is opened" "$LOG" "rex window new -s session:res1 fix-repo#7"
has "REX_BLOCK only: the tab runs /fixit 7 --local" "$LOG" "/fixit 7 --local"
has "REX_BLOCK only: the note says Rex tab, not a sequential run" "$ERR" "in its own Rex tab"
lacks "REX_BLOCK only: not run sequentially" "$ERR" "one after another in this terminal"
eq "REX_BLOCK only: the state records the launch" "True" "$(state_field "acme/repo#7" local)"

world rexblockfail 7
FAKE_WINDOW_RC=1 queue rexblock --local
eq "REX_BLOCK, lookup fails: exit 1" 1 "$RC"
has "REX_BLOCK, lookup fails: loud error" "$ERR" "inside Rex (REX_BLOCK set) but could not resolve its session: fake rex: window ls failed"
eq "REX_BLOCK, lookup fails: nothing launched" "" "$LOG"
eq "REX_BLOCK, lookup fails: no state written" "no" "$([ -e "$STATE" ] && echo yes || echo no)"

world rexblockbad 7
FAKE_WINDOW_OUT='{"windows":[]}' queue rexblock --local
eq "REX_BLOCK, answer has no session_id: exit 1" 1 "$RC"
has "REX_BLOCK, answer has no session_id: loud error" "$ERR" "returned no session_id"
eq "REX_BLOCK, answer has no session_id: nothing launched" "" "$LOG"
FAKE_WINDOW_OUT='not json' queue rexblock --local
eq "REX_BLOCK, unparsable answer: exit 1" 1 "$RC"
has "REX_BLOCK, unparsable answer: loud error" "$ERR" "unreadable rex output"
eq "REX_BLOCK, unparsable answer: nothing launched" "" "$LOG"

world rexblocknorex 7
queue rexblocknorex --local
eq "REX_BLOCK, rex missing: exit 1" 1 "$RC"
has "REX_BLOCK, rex missing: loud error" "$ERR" "inside Rex (REX_BLOCK set) but could not resolve its session"
eq "REX_BLOCK, rex missing: not run sequentially" "" "$LOG"

world rexboth 7
queue rexboth --local
eq "REX_SESSION and REX_BLOCK: exit 0" 0 "$RC"
has "REX_SESSION and REX_BLOCK: the explicit session wins" "$LOG" "rex window new -s s1 fix-repo#7"
eq "REX_SESSION and REX_BLOCK: no block lookup" "" "$LOOKUPS"

world tmuxblock 7
queue tmuxblock --local
has "TMUX and REX_BLOCK: tmux wins" "$LOG" "tmux new-window -d -n fix-repo#7"
eq "TMUX and REX_BLOCK: no block lookup" "" "$LOOKUPS"

# ---- sequential ----
world seq 7
queue none --local
eq "sequential --local: exit 0" 0 "$RC"
has "sequential --local: claude gets /fixit 7 --local" "$LOG" "claude --model opus -n fix repo#7 /fixit 7 --local"
eq "sequential --local: the state records local: true" "True" "$(state_field "acme/repo#7" local)"
world seqplain 7
queue none
lacks "sequential without --local: no --local" "$LOG" "--local"

# ---- LOCAL_IMPLEMENT_DISABLE ----
world dis-tmux 7
LOCAL_IMPLEMENT_DISABLE=1 queue tmux --local
has "tmux: LOCAL_IMPLEMENT_DISABLE is passed explicitly" "$LOG" "env LOCAL_IMPLEMENT_DISABLE=1 claude --model opus"
world dis-rex 7
LOCAL_IMPLEMENT_DISABLE=1 queue rex --local
has "rex: LOCAL_IMPLEMENT_DISABLE is passed explicitly, before claude" "$LOG" "-- env LOCAL_IMPLEMENT_DISABLE=1 claude --model opus"
world en-tmux 7
queue tmux --local
lacks "tmux: with it unset, no env prefix" "$LOG" "LOCAL_IMPLEMENT_DISABLE"
world en-rex 7
queue rex --local
lacks "rex: with it unset, no env prefix" "$LOG" "LOCAL_IMPLEMENT_DISABLE"

# ---- -m ----
world m 7 8
queue none -n --local
eq "--local: -m defaults to 1 (one WOULD-LAUNCH)" 1 "$(grep -c '^WOULD-LAUNCH' <<<"$OUT")"
has "--local: ...and the other PR is DEFERRED by the limit" "$OUT" "limit of 1 per run reached"
queue none -n --local -m 2
eq "--local -m 2: both would launch" 2 "$(grep -c '^WOULD-LAUNCH' <<<"$OUT")"
queue none -n
eq "no --local: -m still defaults to 2" 2 "$(grep -c '^WOULD-LAUNCH' <<<"$OUT")"
queue none -n -m 1 --local
eq "-m 1 --local: one" 1 "$(grep -c '^WOULD-LAUNCH' <<<"$OUT")"

# ---- in-flight window: 6 h for a local launch, 2 h otherwise ----
world cd 7
state_seed "acme/repo#7" 3 1 "stale"
queue none -n
has "a local record 3 h old is still IN-FLIGHT" "$OUT" "IN-FLIGHT"
has "...and says the window is 6h" "$OUT" "(<6h ago)"
world cd2 7
state_seed "acme/repo#7" 7 1 "stale"
queue none -n
lacks "a local record 7 h old is no longer in flight" "$OUT" "IN-FLIGHT"
world cd3 7
state_seed "acme/repo#7" 3 0 "stale"
queue none -n
lacks "a plain record 3 h old is not in flight (2 h window)" "$OUT" "IN-FLIGHT"
world cd4 7
state_seed "acme/repo#7" 1 0 "stale"
queue none -n
has "a plain record 1 h old is IN-FLIGHT" "$OUT" "IN-FLIGHT"
has "...with the 2h window" "$OUT" "(<2h ago)"

# ---- a cleared PR keeps a local record for 6 h, a plain one for 2 h ----
world clr 7
fixture 9; python3 - "$FAKE_DIR/fixture.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
p = d["data"]["viewer"]["pullRequests"]["nodes"][0]
p["number"] = 7; p["headRefName"] = "feature-7"; p["reviewDecision"] = "APPROVED"
p["latestOpinionatedReviews"] = p["latestReviews"] = {"nodes": []}
json.dump(d, open(sys.argv[1], "w"))
PY
state_seed "acme/repo#7" 3 1 "stale"
queue none
eq "a PR that is no longer blocked keeps its local record while it is under 6 h old" "True" "$(state_field "acme/repo#7" local)"
state_seed "acme/repo#7" 3 0 "stale"
queue none
eq "...but a plain record of the same age is dropped" "absent" "$(state_field "acme/repo#7" local)"

echo
echo "pr-fix-queue: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
