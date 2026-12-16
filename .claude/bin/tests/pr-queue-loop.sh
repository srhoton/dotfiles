#!/bin/bash
#
# Tests for pr-queue-loop. The whole script runs against fake queues that record their
# argv, a fake `rex` that answers a tab list per session (and logs `window new`), a
# fake sleep that counts its calls and fails after FAKE_SLEEP_OK of them (so a loop
# run always ends), a fake osascript, and a fixed clock (PR_QUEUE_LOOP_NOW). TZ is
# America/Chicago unless a case says otherwise. Nothing here sleeps, notifies or
# opens a tab. Every name is synthetic.
#
# Usage: bin/tests/pr-queue-loop.sh        (exit 1 if any case fails)
# PR_QUEUE_LOOP_BIN points the same cases at another copy of the script (mutation
# probes); REX_ENV_LIB is set below, so a copy needs no lib/ next to it.

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LOOP="${PR_QUEUE_LOOP_BIN:-$HERE/../pr-queue-loop}"
WORK=$(mktemp -d) || exit 1
LIVE_PID=""
cleanup() { [ -z "$LIVE_PID" ] || kill "$LIVE_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
PASS=0; FAIL=0
export TZ=America/Chicago

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"; return 0; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "missing [$3] in: $(printf '%s' "$2" | head -c 600)"; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then bad "$1" "unexpected [$3] in: $(printf '%s' "$2" | head -c 600)"; else ok "$1"; fi; }

ep() { date -j -f '%Y-%m-%d %H:%M:%S' "$1" +%s 2>/dev/null || date -d "$1" +%s; }   # local time -> epoch

FAKE="$WORK/fakebin"; mkdir -p "$FAKE"
cat > "$FAKE/rex" <<'EOF'
#!/bin/bash
# ls --json: two sessions, s1 and s2. window ls -s <sid> --json: the labels in $FAKE_DIR/labels.<sid>
# (a block id answers as session res1). window new: logged to new.log.
echo "$*" >> "$FAKE_DIR/rex.log"
case "$1 $2" in
  "ls --json")
    [ -z "${FAKE_REX_LS_FAIL:-}" ] || { echo "fake rex: ls failed" >&2; exit 1; }
    echo '{"sessions":[{"session_id":"session:s1"},{"session_id":"session:s2"}]}' ;;
  "window ls")
    [ -z "${FAKE_REX_WIN_FAIL:-}" ] || { echo "fake rex: window ls failed" >&2; exit 1; }
    sid=$4
    case $sid in block:*) sid=session:res1 ;; esac
    f="$FAKE_DIR/labels.${sid#session:}"; [ -f "$f" ] || : > "$f"
    jq -Rn --arg s "$sid" '{session_id: $s, windows: [inputs | select(length > 0) | {label: .}]}' < "$f" ;;
  "window new") echo "$*" >> "$FAKE_DIR/new.log" ;;
esac
EOF
# A fake queue that mimics the real ones. `<args> -m 0 -h` (the loop's argument check) is
# logged to <name>.help and exits FAKE_<NAME>_HELP_RC (default 0) before anything else.
# Otherwise it logs its argv and, with FAKE_<NAME>_HANG=1, first runs a real 31 s sleep
# in a child process (to prove a TERM does not wait for the queue call); then:
#   FAKE_<NAME>_NOSUM=1   fails like a usage error or a gh failure: a message on stderr, no
#                         summary line, exit FAKE_<NAME>_RC (default 1)
#   FAKE_<NAME>_NOPRS=1   the real "nothing to do" path: one line, no summary, exit 0;
#                         FAKE_<NAME>_STDERR is appended to that line
#   else it prints a LAUNCHED line (and a FAILED line when it exits 1), the summary line
#   (plus FAKE_<NAME>_EXTRA) and exits FAKE_<NAME>_RC (default 0).
mkqueue() { # name VAR
  cat > "$FAKE/$1" <<EOF
#!/bin/bash
case " \$* " in *" -m 0 -h "*) echo "\$*" >> "\$FAKE_DIR/$1.help"; echo "usage: $1"; exit "\${FAKE_$2_HELP_RC:-0}" ;; esac
echo "\$*" >> "\$FAKE_DIR/$1.argv"
[ -z "\${FAKE_$2_HANG:-}" ] || /bin/sleep 31
if [ -n "\${FAKE_$2_NOSUM:-}" ]; then
  echo "$1: fake usage error" >&2
  echo "usage: $1 [-n] [-m N]" >&2
  exit "\${FAKE_$2_RC:-1}"
fi
if [ -n "\${FAKE_$2_NOPRS:-}" ]; then
  echo "$1: no open PRs are waiting on your review\${FAKE_$2_STDERR:-}"
  exit 0
fi
rc="\${FAKE_$2_RC:-0}"
echo "LAUNCHED       acme/repo#7                              tab 'repo#7' - t"
[ "\$rc" != 1 ] || echo "FAILED         acme/repo#8                              could not read PR head SHA"
[ -z "\${FAKE_$2_STDERR:-}" ] || echo "\$FAKE_$2_STDERR" >&2
echo
echo "summary: launched=1\${FAKE_$2_EXTRA:-}"
exit "\$rc"
EOF
}
mkqueue pr-review-queue REVIEW
mkqueue pr-fix-queue FIX
cat > "$FAKE/sleep" <<'EOF'
#!/bin/bash
n=$(cat "$FAKE_DIR/sleep.count" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FAKE_DIR/sleep.count"
echo "$1" >> "$FAKE_DIR/sleep.log"
# FAKE_SLEEP_HANG: a real long sleep, to prove a TERM does not wait for it
[ -z "${FAKE_SLEEP_HANG:-}" ] || exec /bin/sleep 30
[ "$n" -le "${FAKE_SLEEP_OK:-0}" ]
EOF
# A fake timeout: logs the limit, FAKE_TIMEOUT_RC makes it report a hit limit without running the command.
cat > "$FAKE/timeout" <<'EOF'
#!/bin/bash
echo "$1" >> "$FAKE_DIR/timeout.log"
shift
[ -z "${FAKE_TIMEOUT_RC:-}" ] || exit "$FAKE_TIMEOUT_RC"
exec "$@"
EOF
# A fake mv for the stale-lock race: with FAKE_MV_RACE=<pid>, moving the lock dir first
# rewrites its pid file, as if another loop took the lock between the check and the move.
cat > "$FAKE/mv" <<'EOF'
#!/bin/bash
case "$1" in *.lock) [ -z "${FAKE_MV_RACE:-}" ] || echo "$FAKE_MV_RACE" > "$1/pid" ;; esac
exec /bin/mv "$@"
EOF
# A fake mkdir for the lock-write failure: with FAKE_MKDIR_PIDDIR=1, creating a *.lock dir
# also creates a directory named pid inside it, so that writing the pid file fails.
cat > "$FAKE/mkdir" <<'EOF'
#!/bin/bash
/bin/mkdir "$@" || exit $?
case "$1" in *.lock) [ -z "${FAKE_MKDIR_PIDDIR:-}" ] || /bin/mkdir "$1/pid" ;; esac
exit 0
EOF
cat > "$FAKE/osascript" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/osa.log"
EOF
chmod +x "$FAKE"/*

WED_10_07=$(ep "2026-12-16 10:07:00")
NOW=$WED_10_07
XENV=()

# world <name>: a fresh HOME, state, log dir and fake dir.
world() {
  W="$WORK/w-$1"; rm -rf "$W"; mkdir -p "$W/home" "$W/fd"
  FAKE_DIR="$W/fd"; STATE="$W/state/pr-queue-loop.json"; LOGDIR="$W/logs"; LOCKDIR="$W/state/pr-queue-loop.lock"
  NOW=$WED_10_07; XENV=()
}
labels() { local sid=$1; shift; : > "$FAKE_DIR/labels.$sid"; local l; for l in "$@"; do echo "$l" >> "$FAKE_DIR/labels.$sid"; done; }
# loop_env ARGS...: the loop with every hook pointed at the fakes. Every Rex variable and TMUX
# is stripped first (the suite may run inside Rex). Defaults: no timeout binary (a case that
# wants one sets PR_QUEUE_LOOP_TIMEOUT_BIN in XENV) and one huge sleep chunk (a case about
# chunking sets PR_QUEUE_LOOP_SLEEP_CHUNK); later XENV entries win.
loop_env() {
  env -u TMUX -u REX_SESSION -u REX_BLOCK TZ="$TZ" HOME="$W/home" PATH="$FAKE:$PATH" FAKE_DIR="$FAKE_DIR" \
    REX_BIN="$FAKE/rex" REX_ENV_LIB="$HERE/../lib/rex_env.sh" \
    PR_REVIEW_QUEUE_BIN="$FAKE/pr-review-queue" PR_FIX_QUEUE_BIN="$FAKE/pr-fix-queue" \
    PR_QUEUE_LOOP_STATE="$STATE" PR_QUEUE_LOOP_LOG_DIR="$LOGDIR" PR_QUEUE_LOOP_NOW="$NOW" \
    PR_QUEUE_LOOP_SLEEP_BIN="$FAKE/sleep" OSASCRIPT_BIN="$FAKE/osascript" \
    PR_QUEUE_LOOP_TIMEOUT_BIN="" PR_QUEUE_LOOP_SLEEP_CHUNK=100000000 \
    ${XENV[@]+"${XENV[@]}"} "$LOOP" "$@"
}
# loop ARGS...: OUT, ERR, RC.
loop() {
  loop_env "$@" >"$W/out.txt" 2>"$W/err.txt"
  RC=$?
  OUT=$(cat "$W/out.txt"); ERR=$(cat "$W/err.txt")
}
rd() { cat "$FAKE_DIR/$1" 2>/dev/null; }              # a fake-dir log, empty when absent
calls() { if [ -s "$FAKE_DIR/$1" ]; then grep -c . "$FAKE_DIR/$1"; else echo 0; fi; }   # lines in a fake-dir log
last() { tail -n 1 "$FAKE_DIR/$1" 2>/dev/null; }
sv() { jq -r "($1) | select(. != null)" "$STATE" 2>/dev/null; }   # false stays "false"; a missing key is empty
daylog() { cat "$LOGDIR"/2026-12-16.log 2>/dev/null; }

echo "== pr-queue-loop window"
world win
loop run --once
eq "in window: exit 0" 0 "$RC"
eq "in window: review ran once" 1 "$(calls pr-review-queue.argv)"
eq "in window: fix ran once" 1 "$(calls pr-fix-queue.argv)"
eq "in window: review gets -m 4 and a Slack sweep (first ever)" "-m 4 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "in window: fix gets -m 2" "-m 2" "$(last pr-fix-queue.argv)"
for t in "2026-12-16 08:00:00" "2026-12-16 17:59:00" "2026-12-18 12:00:00" "2026-12-14 09:00:00"; do
  world win2; NOW=$(ep "$t"); loop run --once
  eq "window edge $t: both ran" "1 1" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
done
for t in "2026-12-19 10:00:00" "2026-12-20 10:00:00" "2026-12-16 07:59:00" "2026-12-16 18:00:00" "2026-12-16 23:30:00"; do
  world win3; NOW=$(ep "$t"); loop run --once
  eq "outside window $t: exit 0" 0 "$RC"
  eq "outside window $t: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
  has "outside window $t: logged" "$OUT" "outside the window"
done
world win4; loop run --once --hours 9-17 --days 3
eq "--hours 9-17 --days 3 on Wed 10:07: ran" "1 1" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
world win5; loop run --once --days 1,2,4,5
eq "--days 1,2,4,5 on Wed: skipped" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
world win6; NOW=$(ep "2026-12-19 10:00:00"); loop run --once --days 6-7
eq "--days 6-7 on Sat: ran" "1 1" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"

echo "== pr-queue-loop caps"
world cap1
labels s1 "a#1" "b#2"
loop run --once
eq "2 review tabs open: review -m 2" "-m 2 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "2 review tabs open: fix still -m 2" "-m 2" "$(last pr-fix-queue.argv)"
world cap2
labels s1 "a#1" "b#2" "c#3" "d#4"
loop run --once
eq "4 review tabs open: review skipped" 0 "$(calls pr-review-queue.argv)"
has "4 review tabs open: logged" "$OUT" "review: cap 4 reached (4 open)"
eq "4 review tabs open: fix still ran" 1 "$(calls pr-fix-queue.argv)"
world cap2b
labels s1 "a#1" "b#2" "c#3" "d#4" "e#5" "f#6"
loop run --once
has "6 review tabs open: logged with the real count" "$OUT" "review: cap 4 reached (6 open)"
world cap3
labels s1 "fix-x#1" "a#1"
loop run --once
eq "fix-x#1 does not count as a review tab: review -m 3" "-m 3 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "one fix tab open: fix -m 1" "-m 1" "$(last pr-fix-queue.argv)"
world cap4
labels s1 "fix-x#1" "fix-y#2"
loop run --once
eq "2 fix tabs open: fix skipped" 0 "$(calls pr-fix-queue.argv)"
has "2 fix tabs open: logged" "$OUT" "fix: cap 2 reached (2 open)"
eq "2 fix tabs open: review has all 4 slots" "-m 4 --slack-hours 2" "$(last pr-review-queue.argv)"
world cap5
labels s1 "a#1"; labels s2 "b#2" "fix-z#3"
loop run --once
eq "tabs are counted across sessions: review -m 2" "-m 2 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "tabs are counted across sessions: fix -m 1" "-m 1" "$(last pr-fix-queue.argv)"
world cap6
labels s1 "pr-queue-loop" "plan-schedule" "zsh" "x#" "#4" "has space#4" "a#1"
loop run --once
eq "other tabs are not counted: review -m 3" "-m 3 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "other tabs are not counted: fix -m 2" "-m 2" "$(last pr-fix-queue.argv)"
world cap7
loop run --once --fix-arg --local
eq "--local: fix cap defaults to 1" "-m 1 --local" "$(last pr-fix-queue.argv)"
world cap8
labels s1 "fix-x#1"
loop run --once --fix-arg --local
eq "--local with one fix tab open: fix skipped" 0 "$(calls pr-fix-queue.argv)"
world cap9
loop run --once --fix-arg --local --fix-cap 3
eq "--local with --fix-cap 3: -m 3" "-m 3 --local" "$(last pr-fix-queue.argv)"
world cap10
labels s1 "a#1" "b#2" "c#3" "d#4"
loop run --once --review-cap 6 --fix-cap 5
eq "--review-cap 6 with 4 open: -m 2" "-m 2 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "--fix-cap 5: -m 5" "-m 5" "$(last pr-fix-queue.argv)"
world cap11
loop run --once --review-arg -o --review-arg fullbay --fix-arg -o --fix-arg fullbay
eq "--review-arg passes through, before the Slack flag" "-m 4 -o fullbay --slack-hours 2" "$(last pr-review-queue.argv)"
eq "--fix-arg passes through" "-m 2 -o fullbay" "$(last pr-fix-queue.argv)"

echo "== pr-queue-loop rex listing failure"
world rexfail
XENV=(FAKE_REX_LS_FAIL=1); loop run --once
eq "rex ls fails: exit 0" 0 "$RC"
eq "rex ls fails: neither queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
has "rex ls fails: logged" "$OUT" "cannot list tabs"
world rexfail2
XENV=(FAKE_REX_WIN_FAIL=1); loop run --once
eq "rex window ls fails: neither queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
has "rex window ls fails: logged" "$OUT" "cannot list tabs"
world rexfail3
XENV=(FAKE_REX_LS_FAIL=1 FAKE_SLEEP_OK=1); loop run
eq "rex fails in loop mode: the loop keeps going (two sleeps, the second one fails)" 2 "$(calls sleep.log)"
eq "rex fails in loop mode: still nothing launched" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"

echo "== pr-queue-loop slack"
world sl1
loop run --once
eq "first run ever: --slack-hours 2, not --no-slack" "-m 4 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "first run ever: the sweep time is recorded" "$NOW" "$(sv .last_slack)"
world sl2
mkdir -p "$W/state"; echo "{\"last_slack\": $((NOW - 3599))}" > "$STATE"
loop run --once
eq "sweep 59m59s ago: --no-slack" "-m 4 --no-slack" "$(last pr-review-queue.argv)"
eq "sweep 59m59s ago: sweep time unchanged" "$((NOW - 3599))" "$(sv .last_slack)"
world sl3
mkdir -p "$W/state"; echo "{\"last_slack\": $((NOW - 3600))}" > "$STATE"
loop run --once
eq "sweep exactly 60m ago: --slack-hours 2" "-m 4 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "sweep exactly 60m ago: sweep time advanced" "$NOW" "$(sv .last_slack)"
world sl4
mkdir -p "$W/state"; echo "{\"last_slack\": $((NOW - 7200))}" > "$STATE"
XENV=(FAKE_REVIEW_EXTRA=" slack=partial"); loop run --once
eq "slack=partial: sweep was attempted" "-m 4 --slack-hours 2" "$(last pr-review-queue.argv)"
eq "slack=partial: sweep time does not advance" "$((NOW - 7200))" "$(sv .last_slack)"
world sl4b
XENV=(FAKE_REVIEW_STDERR="pr-review-queue: slack sweep incomplete (C1)"); loop run --once
eq "'slack sweep incomplete' also counts as partial: nothing recorded" "" "$(sv .last_slack)"
world sl5
XENV=(FAKE_REVIEW_RC=1); loop run --once
eq "review exit 1 with a clean sweep: still recorded" "$NOW" "$(sv .last_slack)"
world sl6
XENV=(FAKE_REVIEW_RC=3); loop run --once
eq "review exit 3: sweep not recorded" "" "$(sv .last_slack)"
world sl7
loop run --once --review-arg --no-slack
eq "user --no-slack: passed once, no sweep" "-m 4 --no-slack" "$(last pr-review-queue.argv)"
eq "user --no-slack: nothing recorded" "" "$(sv .last_slack)"
world sl8
mkdir -p "$W/state"; echo "{\"last_slack\": $((NOW - 7200))}" > "$STATE"
loop run --once --review-arg --no-slack
eq "user --no-slack: no sweep even when one is due" "-m 4 --no-slack" "$(last pr-review-queue.argv)"
eq "user --no-slack: sweep time untouched" "$((NOW - 7200))" "$(sv .last_slack)"
world sl9
labels s1 "a#1" "b#2" "c#3" "d#4"
loop run --once
eq "review skipped at its cap: no sweep recorded" "" "$(sv .last_slack)"
world sl10
loop run --once --review-arg --slack-hours --review-arg 6
eq "user --slack-hours is kept, ours is not added" "-m 4 --slack-hours 6" "$(last pr-review-queue.argv)"
eq "user --slack-hours: sweep recorded" "$NOW" "$(sv .last_slack)"
# pr-review-queue prints its summary only after the sweep; its no-PRs path (exit 0) prints
# one "no open PRs are waiting" line instead. A run that printed neither never swept.
world sl11
XENV=(FAKE_REVIEW_NOPRS=1); loop run --once
eq "no-PRs path with a clean sweep: recorded" "$NOW" "$(sv .last_slack)"
world sl12
XENV=(FAKE_REVIEW_NOPRS=1 FAKE_REVIEW_STDERR=" (slack sweep incomplete)"); loop run --once
eq "no-PRs path with an incomplete sweep: not recorded" "" "$(sv .last_slack)"
has "no-PRs path with an incomplete sweep: logged" "$OUT" "slack sweep was partial"
world sl13
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_REVIEW_RC=0); loop run --once
eq "exit 0 that never reached the summary or the no-PRs line: the cycle goes on" 0 "$RC"
eq "exit 0 that never reached the summary: sweep not recorded" "" "$(sv .last_slack)"
has "exit 0 that never reached the summary: logged" "$OUT" "ended before the slack sweep was confirmed"
world sl14
XENV=(FAKE_REVIEW_STDERR="LAUNCHED       acme/repo#9    fix slack=partial parsing"); loop run --once
eq "a PR title that mentions slack=partial does not block the record" "$NOW" "$(sv .last_slack)"
world sl15
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_REVIEW_RC=1); loop run --once
eq "exit 1 without a summary (a no-summary failure): sweep not recorded" "" "$(sv .last_slack)"
has "exit 1 without a summary: logged as not confirmed" "$OUT" "ended before the slack sweep was confirmed"

echo "== pr-queue-loop exit codes"
world ex1
XENV=(FAKE_REVIEW_RC=1 FAKE_SLEEP_OK=1); loop run
eq "review exit 1: the loop continues (a second cycle ran before the sleep failed)" 2 "$(calls pr-review-queue.argv)"
eq "review exit 1: fix queue ran each cycle" 2 "$(calls pr-fix-queue.argv)"
eq "review exit 1: ends only because the sleep failed (exit 4)" 4 "$RC"
has "review exit 1: logged with its exit code" "$OUT" "review: exit 1"
has "review exit 1: FAILED line logged" "$OUT" "review: FAILED"
eq "review exit 1: ONE notification across two failing cycles" 1 "$(calls osa.log)"
has "review exit 1: it is a display notification" "$(rd osa.log)" "display notification"
world ex1b
XENV=(FAKE_FIX_RC=1); loop run --once
eq "fix exit 1: --once still exits 0" 0 "$RC"
has "fix exit 1: logged" "$OUT" "fix: exit 1"
eq "fix exit 1: one notification" 1 "$(calls osa.log)"
eq "fix exit 1: failing recorded" true "$(sv .failing)"
XENV=(FAKE_FIX_RC=1); loop run --once
eq "failing again after a failing cycle: no second notification" 1 "$(calls osa.log)"
XENV=(); loop run --once
eq "a clean cycle resets the failing flag" false "$(sv .failing)"
eq "a clean cycle sends no notification" 1 "$(calls osa.log)"
XENV=(FAKE_FIX_RC=1); loop run --once
eq "failing after a clean cycle: notifies again" 2 "$(calls osa.log)"
world ex2
XENV=(FAKE_REVIEW_RC=3 FAKE_SLEEP_OK=5); loop run
eq "review exit 3 stops the loop: exit 4" 4 "$RC"
eq "review exit 3: never reached the sleep" 0 "$(calls sleep.log)"
eq "review exit 3: the fix queue did not run" 0 "$(calls pr-fix-queue.argv)"
eq "review exit 3: review ran only once" 1 "$(calls pr-review-queue.argv)"
has "review exit 3: logged as a stop" "$OUT" "stopping the loop"
eq "review exit 3: the lock is released" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
eq "review exit 3: a stop notification" 1 "$(calls osa.log)"
world ex3
XENV=(FAKE_FIX_RC=2 FAKE_SLEEP_OK=5); loop run
eq "fix exit 2 stops the loop: exit 4" 4 "$RC"
eq "fix exit 2: never reached the sleep" 0 "$(calls sleep.log)"
world ex3b
XENV=(FAKE_REVIEW_RC=3); loop run --once
eq "--once with a queue exit 3: exit 4" 4 "$RC"
# The real queues exit 1 both for "some PR FAILED" (a summary line is printed) and for a
# usage error, a missing tool or a gh failure (no summary line: a "no-summary failure", for
# example one transient gh or network error). A no-summary failure is logged and notified
# and the loop goes on; the 3rd cycle in a row in which that queue had one stops the loop.
world ex7
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_SLEEP_OK=5); loop run
eq "review no-summary failure in 3 cycles in a row stops the loop: exit 4" 4 "$RC"
eq "review no-summary failure x3: review ran 3 times" 3 "$(calls pr-review-queue.argv)"
eq "review no-summary failure x3: the fix queue ran in the two cycles that went on" 2 "$(calls pr-fix-queue.argv)"
eq "review no-summary failure x3: two sleeps, none after the stop" 2 "$(calls sleep.log)"
has "review no-summary failure: the 1st is logged as 1 of 3" "$OUT" "review: exit 1 without a summary line (usage error, missing tool or gh failure, not failed PRs): no-summary failure 1 of 3 in a row"
has "review no-summary failure: the 2nd is logged as 2 of 3" "$OUT" "no-summary failure 2 of 3 in a row"
has "review no-summary failure: the 3rd is logged as 3 of 3" "$OUT" "no-summary failure 3 of 3 in a row"
has "review no-summary failure: the loop going on is logged" "$OUT" "review: the loop goes on and tries again next cycle"
has "review no-summary failure: the stop is logged" "$OUT" "review: 3 no-summary failures in a row: stopping the loop"
has "review no-summary failure: the queue's own message is logged" "$OUT" "review: | pr-review-queue: fake usage error"
eq "review no-summary failure: one notification for the first, one for the stop" 2 "$(calls osa.log)"
has "review no-summary failure: the first notification says what happened" "$(head -n 1 "$FAKE_DIR/osa.log")" "exited 1 without a summary line"
has "review no-summary failure: the second is the stop notification" "$(tail -n 1 "$FAKE_DIR/osa.log")" "the loop has stopped"
eq "review no-summary failure: the lock is released" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
eq "review no-summary failure: the state says exit 1" 1 "$(sv .review.exit)"
eq "review no-summary failure: the count is kept in the state" 3 "$(sv .nosum.review)"
eq "review no-summary failure: the cycles are failing" true "$(sv .failing)"
world ex7a
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_SLEEP_OK=1); loop run
eq "review no-summary failure in 2 cycles: the loop is still going (it ends only because the sleep failed: exit 4, 2 cycles)" "4 2" "$RC $(calls pr-review-queue.argv)"
has "review no-summary failure in 2 cycles: ended by the sleep, not by the count" "$OUT" "the sleep command"
lacks "review no-summary failure in 2 cycles: no stop for the count" "$OUT" "stopping the loop"
eq "review no-summary failure in 2 cycles: one notification" 1 "$(calls osa.log)"
eq "review no-summary failure in 2 cycles: the count is 2" 2 "$(sv .nosum.review)"
# The count is kept in the state file, so it carries across runs (--once) and a summary resets it.
world ex7h
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once
eq "--once with a no-summary failure (1st): the loop goes on, exit 0" 0 "$RC"
eq "1st no-summary failure: counted" 1 "$(sv .nosum.review)"
eq "1st no-summary failure: the fix queue still ran" 1 "$(calls pr-fix-queue.argv)"
eq "1st no-summary failure: notified" 1 "$(calls osa.log)"
loop status
has "status: shows the no-summary count" "$OUT" "review: 1 no-summary failure(s) in a row (the loop stops at 3)"
has "status: shows the failing flag" "$OUT" "failing: "
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once
eq "2nd consecutive no-summary failure: exit 0" 0 "$RC"
eq "2nd consecutive no-summary failure: counted" 2 "$(sv .nosum.review)"
eq "2nd consecutive no-summary failure: no second notification" 1 "$(calls osa.log)"
XENV=(); loop run --once
eq "a run with a summary line resets the count" 0 "$(sv .nosum.review)"
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once
eq "after the reset a no-summary failure counts from 1 again: exit 0" "0 1" "$RC $(sv .nosum.review)"
eq "after the reset a no-summary failure notifies again" 2 "$(calls osa.log)"
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once
eq "after the reset, the 2nd: exit 0" "0 2" "$RC $(sv .nosum.review)"
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once
eq "after the reset, the 3rd in a row stops the loop: exit 4" "4 3" "$RC $(sv .nosum.review)"
world ex7i
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once; loop run --once
XENV=(FAKE_REVIEW_NOPRS=1); loop run --once
eq "an exit 0 run (the no-PRs path, no summary line) resets the count too" 0 "$(sv .nosum.review)"
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once
eq "after that reset the count restarts at 1: exit 0" "0 1" "$RC $(sv .nosum.review)"
world ex7j
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once; loop run --once
XENV=(FAKE_REVIEW_RC=1); loop run --once
eq "an exit 1 run WITH a summary line resets the count" 0 "$(sv .nosum.review)"
world ex7k
XENV=(FAKE_REVIEW_NOSUM=1); loop run --once; loop run --once
labels s1 "a#1" "b#2" "c#3" "d#4"
loop run --once
eq "a review queue skipped at its cap neither counts nor resets: exit 0, not run, count still 2" "0 2 2" "$RC $(calls pr-review-queue.argv) $(sv .nosum.review)"
world ex7b
XENV=(FAKE_FIX_NOSUM=1 FAKE_SLEEP_OK=5); loop run
eq "fix no-summary failure in 3 cycles in a row stops the loop: exit 4" 4 "$RC"
eq "fix no-summary failure x3: review ran each cycle, the fix queue 3 times, 2 sleeps" "3 3 2" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv) $(calls sleep.log)"
has "fix no-summary failure: says why" "$OUT" "fix: exit 1 without a summary line"
has "fix no-summary failure: the stop is logged" "$OUT" "fix: 3 no-summary failures in a row: stopping the loop"
eq "fix no-summary failure: the count is per queue" "0 3" "$(sv .nosum.review) $(sv .nosum.fix)"
world ex7l
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_FIX_NOSUM=1 FAKE_SLEEP_OK=5); loop run
eq "both queues failing without a summary: the loop stops after 3 cycles, at the review queue (the fix queue ran in 2)" "4 3 2 2" "$RC $(calls pr-review-queue.argv) $(calls pr-fix-queue.argv) $(calls sleep.log)"
eq "both queues failing without a summary: one notification per queue's first failure, one for the stop (not a fourth for 'failed PRs')" 3 "$(calls osa.log)"
world ex7c
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_REVIEW_RC=3); loop run --once
eq "--once with exit 3 and no summary: any other exit stops at once: exit 4" 4 "$RC"
eq "--once with exit 3 and no summary: not counted as a no-summary failure" 0 "$(sv .nosum.review)"
world ex7d
XENV=(FAKE_REVIEW_NOSUM=1 FAKE_REVIEW_RC=3 FAKE_SLEEP_OK=5); loop run
eq "exit 3 without a summary line: stops, exit 4" 4 "$RC"
world ex7e
XENV=(FAKE_REVIEW_RC=124 FAKE_SLEEP_OK=5); loop run
eq "exit 124 with no timeout binary in use is not a timeout: stops, exit 4" 4 "$RC"
world ex7f
XENV=(FAKE_REVIEW_NOPRS=1 FAKE_FIX_NOPRS=1 FAKE_SLEEP_OK=1); loop run
eq "exit 0 with no summary line (the no-PRs path) goes on: two cycles ran" "2 2" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "exit 0 with no summary line: not failing" false "$(sv .failing)"
eq "exit 0 with no summary line: no notification" 0 "$(calls osa.log)"
world ex7g
XENV=(FAKE_REVIEW_RC=1 FAKE_FIX_RC=1 FAKE_SLEEP_OK=1); loop run
eq "exit 1 WITH a summary line goes on (both queues, two cycles)" "2 2" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "exit 1 with a summary: failing recorded" true "$(sv .failing)"
# The real scripts, not stubs. The review queue rejects a non-numeric --slack-hours and the
# fix queue a malformed --retry before any network call, each with exit 1 and no summary
# line. The up-front check (<queue> <args> -m 0 -h) exits at -h before it reads either value,
# so both reach the loop's run time: three cycles in a row stop it.
world real1
XENV=(PR_REVIEW_QUEUE_BIN="$HERE/../pr-review-queue" FAKE_SLEEP_OK=5); loop run --review-arg --slack-hours --review-arg abc
eq "real pr-review-queue exiting 1 on a bad value: passes the up-front check, stops the loop after 3 cycles: exit 4" "4 3" "$RC $(grep -c 'cycle: begin' <<<"$OUT")"
has "real pr-review-queue: its own message is in the log" "$OUT" "pr-review-queue: --slack-hours needs a number"
has "real pr-review-queue: 3 of 3 for the missing summary line" "$OUT" "review: exit 1 without a summary line (usage error, missing tool or gh failure, not failed PRs): no-summary failure 3 of 3 in a row"
eq "real pr-review-queue: the fix queue ran in the two cycles that went on" 2 "$(calls pr-fix-queue.argv)"
world real2
XENV=(PR_FIX_QUEUE_BIN="$HERE/../pr-fix-queue" FAKE_SLEEP_OK=5); loop run --fix-arg --retry --fix-arg bogus
eq "real pr-fix-queue exiting 1 on a bad value: passes the up-front check, stops the loop after 3 cycles: exit 4" "4 3" "$RC $(grep -c 'cycle: begin' <<<"$OUT")"
has "real pr-fix-queue: its own message is in the log" "$OUT" "pr-fix-queue: --retry needs OWNER/REPO#N"
has "real pr-fix-queue: 3 of 3 for the missing summary line" "$OUT" "fix: exit 1 without a summary line (usage error, missing tool or gh failure, not failed PRs): no-summary failure 3 of 3 in a row"
eq "real pr-fix-queue: the review queue ran every cycle" 3 "$(calls pr-review-queue.argv)"
world ex4
XENV=(FAKE_SLEEP_OK=2); loop run
eq "loop mode: three cycles, then the failing sleep ends it" 3 "$(calls pr-review-queue.argv)"
eq "loop mode: sleeps to each quarter hour (10:07 -> 10:15 = 480 s, then 900 s twice; the clock advances by each sleep)" "480 900 900" "$(tr '\n' ' ' < "$FAKE_DIR/sleep.log" | sed 's/ $//')"
eq "loop mode: sleep failure exits 4" 4 "$RC"
has "loop mode: the sleep failure is logged with its exit code" "$OUT" "the sleep command ($FAKE/sleep) failed (exit 1)"
world ex5
NOW=$(ep "2026-12-19 10:00:00"); XENV=(FAKE_SLEEP_OK=0); loop run
eq "idle on a Saturday: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "idle: slept until Monday 08:00 (1 day 22 h = 165600 s)" "165600" "$(head -n 1 "$FAKE_DIR/sleep.log")"
eq "idle: logged once on entering idle" 1 "$(grep -c 'idle: outside the window' <<<"$OUT")"
world ex5b
NOW=$(ep "2026-12-19 10:00:00"); XENV=(FAKE_SLEEP_OK=1); loop run
eq "idle on a Saturday, then the sleep ends: the Monday 08:00 cycle runs" "1 1" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
has "idle then wake: the cycle is stamped Monday 08:00" "$OUT" "[2026-12-21 08:00:00] cycle: begin"
world ex6
NOW=$(ep "2026-12-16 17:50:00"); XENV=(FAKE_SLEEP_OK=0); loop run
eq "last cycle of the day runs, then idles to the next window start" "1 1" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
has "17:50: next run is Thursday 08:00" "$OUT" "next run 2026-12-17 08:00:00"

echo "== pr-queue-loop lock"
world lk1
sleep 60 & LIVE_PID=$!
mkdir -p "$LOCKDIR"; echo "$LIVE_PID" > "$LOCKDIR/pid"
loop run --once
eq "lock held by a live pid: second run refused (exit 1)" 1 "$RC"
has "lock held by a live pid: says who" "$ERR" "already running (pid $LIVE_PID"
eq "lock held by a live pid: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "lock held by a live pid: lock left alone" "$LIVE_PID" "$(cat "$LOCKDIR/pid")"
loop status
has "status: shows the lock holder" "$OUT" "lock: held by pid $LIVE_PID (running)"
kill "$LIVE_PID" 2>/dev/null; wait "$LIVE_PID" 2>/dev/null; LIVE_PID=""
world lk2
( : ) & DEAD=$!; wait "$DEAD"
mkdir -p "$LOCKDIR"; echo "$DEAD" > "$LOCKDIR/pid"
loop run --once
eq "lock held by a dead pid: taken over, exit 0" 0 "$RC"
has "lock held by a dead pid: says so" "$ERR" "removing a stale lock"
eq "lock held by a dead pid: the cycle ran" "1 1" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "lock released after the run" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
world lk3
mkdir -p "$LOCKDIR"
loop run --once
eq "lock dir with no pid file: taken over" 0 "$RC"
world lk4
XENV=(FAKE_SLEEP_OK=0); loop run
eq "lock released after a loop run too" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
loop status
has "status with no loop running" "$OUT" "lock: none"
world lk5
( : ) & DEAD=$!; wait "$DEAD"
mkdir -p "$LOCKDIR"; echo "$DEAD" > "$LOCKDIR/pid"
loop run --once
eq "stale takeover: no renamed lock dir is left behind" "pr-queue-loop.json" "$(ls -A "$W/state")"
# Another loop takes the lock between the stale check and the move: the moved dir then holds
# a live pid, so it must be put back and never deleted.
world lk6
sleep 60 & LIVE_PID=$!
( : ) & DEAD=$!; wait "$DEAD"
mkdir -p "$LOCKDIR"; echo "$DEAD" > "$LOCKDIR/pid"
XENV=(FAKE_MV_RACE="$LIVE_PID"); loop run --once
eq "stale takeover that races a live loop: refused (exit 1)" 1 "$RC"
has "stale takeover that races a live loop: says who" "$ERR" "taken by pid $LIVE_PID while it was being checked"
eq "stale takeover that races a live loop: the live lock is back, untouched" "$LIVE_PID" "$(cat "$LOCKDIR/pid" 2>/dev/null)"
eq "stale takeover that races a live loop: nothing renamed is left" "pr-queue-loop.lock" "$(ls -A "$W/state")"
eq "stale takeover that races a live loop: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
kill "$LIVE_PID" 2>/dev/null; wait "$LIVE_PID" 2>/dev/null; LIVE_PID=""
# The lock dir is made but its pid cannot be written (the fake mkdir leaves a directory named
# pid in it): that is not a held lock, so the run is refused and nothing is left behind.
world lk7
XENV=(FAKE_MKDIR_PIDDIR=1); loop run --once
eq "lock whose pid cannot be written: refused (exit 1)" 1 "$RC"
has "lock whose pid cannot be written: says so" "$ERR" "cannot write the pid into the lock"
eq "lock whose pid cannot be written: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "lock whose pid cannot be written: the half-made lock is removed" "" "$(ls -A "$W/state")"

echo "== pr-queue-loop start"
world st1
loop start --dry-run
eq "start --dry-run: exit 0" 0 "$RC"
has "start --dry-run: SKIP_SETUP_ENV=1 via --env" "$OUT" "--env SKIP_SETUP_ENV=1"
has "start --dry-run: the label" "$OUT" "window new -s \\<session\\> pr-queue-loop"
has "start --dry-run: in the background" "$OUT" "--focus=false"
has "start --dry-run: runs this script's run" "$OUT" "$(cd "$(dirname "$LOOP")" && pwd -P)/$(basename "$LOOP") run --every 15 --hours 8-18 --days 1-5"
eq "start --dry-run: rex not called" "" "$(rd rex.log)"
world st2
loop start --dry-run --every 30 --hours 9-17 --days 1,3 --review-cap 3 --fix-cap 1 --review-arg -o --review-arg fullbay --fix-arg --local
has "start --dry-run: options forwarded" "$OUT" "run --every 30 --hours 9-17 --days 1\\,3 --review-cap 3 --fix-cap 1 --review-arg -o --review-arg fullbay --fix-arg --local"
world st3
XENV=(REX_SESSION=session:s1); loop start --dry-run
has "start --dry-run in Rex: the session is used" "$OUT" "window new -s session:s1 pr-queue-loop"
world st4
loop start
eq "start outside Rex: exit 3" 3 "$RC"
has "start outside Rex: says why" "$ERR" "must be run from inside Rex"
eq "start outside Rex: nothing opened" "" "$(rd new.log)"
world st5
XENV=(REX_SESSION=session:s1); loop start
eq "start: exit 0" 0 "$RC"
has "start: opens the labelled tab" "$(rd new.log)" "window new -s session:s1 pr-queue-loop -c $W/home/.claude/scratch --focus=false --env SKIP_SETUP_ENV=1 -- "
has "start: runs the loop" "$(rd new.log)" " run --every 15 --hours 8-18 --days 1-5"
has "start: says so" "$OUT" "opened the 'pr-queue-loop' tab"
world st6
labels s1 "pr-queue-loop"
XENV=(REX_SESSION=session:s1); loop start
eq "start with the tab open: refused (exit 1)" 1 "$RC"
has "start with the tab open: says so" "$ERR" "already open"
eq "start with the tab open: nothing opened" "" "$(rd new.log)"
world st7
labels s2 "pr-queue-loop"
XENV=(REX_SESSION=session:s1); loop start
eq "start with the tab open in another session: refused" 1 "$RC"
world st8
XENV=(REX_BLOCK=block:b1); loop start
eq "start with only REX_BLOCK: exit 0" 0 "$RC"
has "start with only REX_BLOCK: the session is resolved from the block" "$(rd new.log)" "window new -s session:res1 pr-queue-loop"
world st9
XENV=(REX_SESSION=session:s1 FAKE_REX_LS_FAIL=1); loop start
eq "start when rex cannot be listed: exit 4" 4 "$RC"
eq "start when rex cannot be listed: nothing opened" "" "$(rd new.log)"

echo "== pr-queue-loop next-slot"
slot() { NOW=$(ep "$1"); shift; loop next-slot "$@"; printf '%s' "$OUT"; }
world ns
eq "10:07 -> 10:15" "$(ep '2026-12-16 10:15:00') 2026-12-16 10:15:00" "$(slot '2026-12-16 10:07:00')"
eq "10:15:00 -> 10:30 (strictly after)" "$(ep '2026-12-16 10:30:00') 2026-12-16 10:30:00" "$(slot '2026-12-16 10:15:00')"
eq "10:14:59 -> 10:15" "$(ep '2026-12-16 10:15:00') 2026-12-16 10:15:00" "$(slot '2026-12-16 10:14:59')"
eq "10:50 -> 11:00" "$(ep '2026-12-16 11:00:00') 2026-12-16 11:00:00" "$(slot '2026-12-16 10:50:30')"
eq "--every 30: 10:07 -> 10:30" "$(ep '2026-12-16 10:30:00') 2026-12-16 10:30:00" "$(slot '2026-12-16 10:07:00' --every 30)"
eq "--every 60: 10:07 -> 11:00" "$(ep '2026-12-16 11:00:00') 2026-12-16 11:00:00" "$(slot '2026-12-16 10:07:00' --every 60)"
eq "--every 20: 10:41 -> 11:00" "$(ep '2026-12-16 11:00:00') 2026-12-16 11:00:00" "$(slot '2026-12-16 10:41:00' --every 20)"
eq "17:50 -> Thursday 08:00 (18:00 is outside the window)" "$(ep '2026-12-17 08:00:00') 2026-12-17 08:00:00" "$(slot '2026-12-16 17:50:00')"
eq "17:40 -> 17:45" "$(ep '2026-12-16 17:45:00') 2026-12-16 17:45:00" "$(slot '2026-12-16 17:40:00')"
eq "Friday 18:00 -> Monday 08:00" "$(ep '2026-12-21 08:00:00') 2026-12-21 08:00:00" "$(slot '2026-12-18 18:00:00')"
eq "Friday 17:50 -> Monday 08:00" "$(ep '2026-12-21 08:00:00') 2026-12-21 08:00:00" "$(slot '2026-12-18 17:50:00')"
eq "Saturday -> Monday 08:00" "$(ep '2026-12-21 08:00:00') 2026-12-21 08:00:00" "$(slot '2026-12-19 10:00:00')"
eq "Wednesday 07:07 -> 08:00 the same day" "$(ep '2026-12-16 08:00:00') 2026-12-16 08:00:00" "$(slot '2026-12-16 07:07:00')"
eq "Wednesday 07:59:59 -> 08:00" "$(ep '2026-12-16 08:00:00') 2026-12-16 08:00:00" "$(slot '2026-12-16 07:59:59')"
eq "--hours 9-17: 08:07 -> 09:00" "$(ep '2026-12-16 09:00:00') 2026-12-16 09:00:00" "$(slot '2026-12-16 08:07:00' --hours 9-17)"
eq "--days 1-3,5 on Thursday -> Friday 08:00" "$(ep '2026-12-18 08:00:00') 2026-12-18 08:00:00" "$(slot '2026-12-17 10:00:00' --days 1-3,5)"
eq "--days 7 on Wednesday -> Sunday 08:00" "$(ep '2026-12-20 08:00:00') 2026-12-20 08:00:00" "$(slot '2026-12-16 10:00:00' --days 7)"
eq "across the spring-forward weekend (2027-03-14): Friday 18:00 -> Monday 08:00" "$(ep '2027-03-15 08:00:00') 2027-03-15 08:00:00" "$(slot '2027-03-12 18:00:00')"
NOW=$(ep "2026-12-16 17:50:00"); TZ=UTC loop next-slot
eq "TZ is honoured: the same instant is 23:50 UTC, so the next run is 08:00 UTC Thursday" "$(TZ=UTC date -j -f '%Y-%m-%d %H:%M:%S' '2026-12-17 08:00:00' +%s 2>/dev/null || date -u -d '2026-12-17 08:00:00' +%s) 2026-12-17 08:00:00" "$OUT"

echo "== pr-queue-loop usage"
world us
loop run --once --review-arg -m --review-arg 3
eq "-m in --review-arg: exit 3" 3 "$RC"
has "-m in --review-arg: says the loop owns it" "$ERR" "the loop owns -m"
loop run --once --fix-arg -m
eq "-m in --fix-arg: exit 3" 3 "$RC"
loop run --once --fix-arg -m2
eq "-m2 in --fix-arg: exit 3" 3 "$RC"
loop start --dry-run --review-arg -m
eq "-m rejected by start too" 3 "$RC"
eq "-m rejected: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
for bad_opt in "--every 0" "--every 61" "--every x" "--hours 18-8" "--hours 8" "--hours 8-25" "--days 8" "--days 5-1" "--days 1,,2" "--days x" "--review-cap x" "--fix-cap -1" "--nope"; do
  # shellcheck disable=SC2086
  loop run --once $bad_opt
  eq "bad option '$bad_opt': exit 3" 3 "$RC"
done
for no_val in --every --hours --days --review-cap --fix-cap --review-arg --fix-arg; do
  loop run --once "$no_val"
  eq "$no_val with no value: usage error (exit 3, not the 'refused' exit 1)" 3 "$RC"
  has "$no_val with no value: says what is missing" "$ERR" "$no_val needs"
done
loop run --once --every 5 --fix-arg
eq "a missing value after other options: exit 3" 3 "$RC"
eq "a missing value: no queue ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
loop start --dry-run --hours
eq "start with a missing value: exit 3" 3 "$RC"
loop next-slot --every
eq "next-slot with a missing value: exit 3" 3 "$RC"
# next-slot takes the schedule options only; status takes none.
for irrelevant in "--review-cap 3" "--fix-cap 1" "--review-arg -o" "--fix-arg --local" "--once" "--dry-run" "--nope"; do
  # shellcheck disable=SC2086
  loop next-slot $irrelevant
  eq "next-slot $irrelevant: usage error (exit 3)" 3 "$RC"
  eq "next-slot $irrelevant: printed no slot" "" "$OUT"
done
loop next-slot --every 30 --hours 9-17 --days 1-5
eq "next-slot with its own options: exit 0" 0 "$RC"
loop next-slot -h
eq "next-slot -h: exit 0" 0 "$RC"
loop status --every 5
eq "status with an option: exit 3" 3 "$RC"
loop status extra
eq "status with an argument: exit 3" 3 "$RC"
# The forwarded arguments are checked once, with `<queue> <args> -m 0 -h` (offline), before the
# first cycle and before a tab is opened.
world va1
XENV=(FAKE_REVIEW_HELP_RC=1); loop run --once --review-arg -o --review-arg fullbay
eq "run: a review queue that rejects its args: exit 3" 3 "$RC"
has "run: says which queue and which values" "$ERR" "pr-review-queue rejected the --review-arg values (exit 1)"
eq "run: no cycle ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
eq "run: no lock was taken" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
eq "run: the check was the args followed by -m 0 -h" "-o fullbay -m 0 -h" "$(last pr-review-queue.help)"
XENV=(FAKE_FIX_HELP_RC=1); loop run --once --fix-arg --local
eq "run: a fix queue that rejects its args: exit 3" 3 "$RC"
has "run: says which queue" "$ERR" "pr-fix-queue rejected the --fix-arg values"
eq "run: the fix check was the args followed by -m 0 -h" "--local -m 0 -h" "$(last pr-fix-queue.help)"
XENV=(); loop run --once
eq "run: no forwarded args: the check is just -m 0 -h" "-m 0 -h" "$(last pr-review-queue.help)"
XENV=(PR_FIX_QUEUE_BIN="$W/no-such-queue"); loop run --once
eq "run: a queue that is not an executable file: exit 3" 3 "$RC"
has "run: says which" "$ERR" "the fix queue is not an executable file"
world va2
XENV=(FAKE_REVIEW_HELP_RC=1 REX_SESSION=session:s1); loop start --review-arg -o
eq "start: a queue that rejects its args: exit 3, no tab opened" "3 " "$RC $(rd new.log)"
XENV=(FAKE_FIX_HELP_RC=1); loop start --dry-run --fix-arg --local
eq "start --dry-run checks the args too: exit 3" 3 "$RC"
# The real scripts: an unknown option is rejected up front, and so is a value option cut off
# before its value (it swallows the -m, so the 0 is an unknown option). The check never does
# any work: a valid option set passes without a gh call.
world va3
XENV=(PR_REVIEW_QUEUE_BIN="$HERE/../pr-review-queue"); loop run --once --review-arg --bogus
eq "real pr-review-queue: an unknown option is refused up front: exit 3" 3 "$RC"
has "real pr-review-queue: its message is passed on" "$ERR" "unknown option '--bogus'"
eq "real pr-review-queue: no cycle ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"
XENV=(PR_FIX_QUEUE_BIN="$HERE/../pr-fix-queue"); loop run --once --fix-arg --bogus
eq "real pr-fix-queue: an unknown option is refused up front: exit 3" 3 "$RC"
REAL_QUEUES=(PR_REVIEW_QUEUE_BIN="$HERE/../pr-review-queue" PR_FIX_QUEUE_BIN="$HERE/../pr-fix-queue" REX_SESSION=session:s1)
XENV=("${REAL_QUEUES[@]}"); loop start --dry-run --review-arg -o --review-arg fullbay --review-arg --no-slack --fix-arg --local --fix-arg --include-bots
eq "real queues, valid args (a flag last in each list): start --dry-run passes the check" 0 "$RC"
XENV=("${REAL_QUEUES[@]}"); loop start --dry-run --review-arg --no-slack --fix-arg --local
eq "real queues, a value-less flag last: passes (-m 0 -h is harmless after it)" 0 "$RC"
XENV=("${REAL_QUEUES[@]}"); loop start --dry-run --review-arg -o
eq "real pr-review-queue: a dangling -o is refused up front: exit 3" 3 "$RC"
has "real pr-review-queue: a dangling -o: the queue's message is passed on" "$ERR" "unknown option '0'"
# (start --dry-run: it runs the same check and can never start a cycle against the real queues.)
for dangling in --slack-hours -c -d -o; do
  XENV=("${REAL_QUEUES[@]}"); loop start --dry-run --review-arg "$dangling"
  eq "real pr-review-queue: a dangling $dangling is refused up front: exit 3" 3 "$RC"
done
for dangling in --retry -d -o; do
  XENV=("${REAL_QUEUES[@]}"); loop start --dry-run --fix-arg "$dangling"
  eq "real pr-fix-queue: a dangling $dangling is refused up front: exit 3" 3 "$RC"
done
XENV=("${REAL_QUEUES[@]}"); loop start --dry-run --review-arg --slack-hours --review-arg 3 --fix-arg --retry --fix-arg acme/repo#1
eq "real queues: values present (their content is not checked up front): passes" 0 "$RC"
world us1
loop bogus
eq "unknown command: exit 3" 3 "$RC"
loop
eq "no command: exit 3" 3 "$RC"
loop run --dry-run
eq "run --dry-run: exit 3" 3 "$RC"
loop start --once
eq "start --once: exit 3" 3 "$RC"
loop --help
eq "--help: exit 0" 0 "$RC"
has "--help: prints the usage" "$OUT" "pr-queue-loop start"
world us2
mkdir -p "$W/state"; echo '[1,2]' > "$STATE"
loop run --once
eq "a damaged state file is an error, not a reset: exit 4" 4 "$RC"
has "a damaged state file: says so" "$ERR" "not a JSON object"
eq "a damaged state file: nothing ran" "0 0" "$(calls pr-review-queue.argv) $(calls pr-fix-queue.argv)"

echo "== pr-queue-loop queue time limit"
world to1
loop run --once
has "no timeout binary: logged once at startup" "$OUT" "no gtimeout or timeout found: queue calls run without a time limit"
world to2
XENV=(PR_QUEUE_LOOP_TIMEOUT_BIN="$FAKE/timeout"); loop run --once
eq "timeout binary: both queue calls are wrapped, 1200 s by default" "1200 1200" "$(tr '\n' ' ' < "$FAKE_DIR/timeout.log" | sed 's/ $//')"
eq "timeout binary: the queue still gets its own arguments" "-m 4 --slack-hours 2" "$(last pr-review-queue.argv)"
has "timeout binary: the limit is logged at startup" "$OUT" "queue calls are limited to 1200s each"
lacks "timeout binary: no 'without a time limit' line" "$OUT" "without a time limit"
world to3
XENV=(PR_QUEUE_LOOP_TIMEOUT_BIN="$FAKE/timeout" PR_QUEUE_LOOP_QUEUE_TIMEOUT=30); loop run --once
eq "PR_QUEUE_LOOP_QUEUE_TIMEOUT sets the limit" "30 30" "$(tr '\n' ' ' < "$FAKE_DIR/timeout.log" | sed 's/ $//')"
XENV=(PR_QUEUE_LOOP_QUEUE_TIMEOUT=x); loop run --once
eq "a bad PR_QUEUE_LOOP_QUEUE_TIMEOUT: exit 3" 3 "$RC"
world to4
XENV=(PR_QUEUE_LOOP_TIMEOUT_BIN="$FAKE/timeout" FAKE_TIMEOUT_RC=124 FAKE_SLEEP_OK=1); loop run
eq "a queue that hits the limit: the loop goes on (two cycles, then the failing sleep: exit 4)" "2 4" "$(grep -c 'cycle: begin' <<<"$OUT") $RC"
eq "a queue that hits the limit: both queues were tried each cycle" 4 "$(calls timeout.log)"
has "a queue that hits the limit: logged" "$OUT" "review: timed out after 1200s"
has "a queue that hits the limit: the fix queue is tried too" "$OUT" "fix: timed out after 1200s"
eq "a queue that hits the limit: one notification across two cycles" 1 "$(calls osa.log)"
eq "a queue that hits the limit: failing recorded" true "$(sv .failing)"
eq "a queue that hits the limit: the state says exit 124" 124 "$(sv .review.exit)"
eq "a queue that hits the limit: no Slack sweep recorded" "" "$(sv .last_slack)"

echo "== pr-queue-loop chunked sleep"
world ch1
XENV=(PR_QUEUE_LOOP_SLEEP_CHUNK=60 FAKE_SLEEP_OK=8); loop run
eq "10:07 -> 10:15 in 60 s chunks: eight sleeps, then the cycle, then the failing ninth" "9 4" "$(calls sleep.log) $RC"
eq "every chunk is 60 s" 1 "$(sort -u "$FAKE_DIR/sleep.log" | grep -c .)"
eq "the 480 s are 8 chunks of 60 s" 60 "$(head -n 1 "$FAKE_DIR/sleep.log")"
eq "the cycle waited for its slot: two cycles (10:07 and 10:15)" 2 "$(calls pr-review-queue.argv)"
has "the second cycle is stamped 10:15:00, not earlier" "$OUT" "[2026-12-16 10:15:00] cycle: begin"
world ch2
NOW=$(ep "2026-12-16 10:07:30"); XENV=(PR_QUEUE_LOOP_SLEEP_CHUNK=60 FAKE_SLEEP_OK=8); loop run
eq "450 s: seven chunks of 60 s and a last one of 30 s" "60 60 60 60 60 60 60 30" "$(head -n 8 "$FAKE_DIR/sleep.log" | tr '\n' ' ' | sed 's/ $//')"
world ch3
XENV=(PR_QUEUE_LOOP_SLEEP_CHUNK=200 FAKE_SLEEP_OK=3); loop run
eq "--chunk 200: 480 s is 200 + 200 + 80" "200 200 80" "$(head -n 3 "$FAKE_DIR/sleep.log" | tr '\n' ' ' | sed 's/ $//')"
XENV=(PR_QUEUE_LOOP_SLEEP_CHUNK=x); loop run --once
eq "a bad PR_QUEUE_LOOP_SLEEP_CHUNK: exit 3" 3 "$RC"
XENV=(PR_QUEUE_LOOP_SLEEP_CHUNK=0); loop run --once
eq "PR_QUEUE_LOOP_SLEEP_CHUNK=0: exit 3" 3 "$RC"
# A TERM during a sleep must end the loop at once. The fake sleep really sleeps 30 s; a
# foreground sleep would hold the trap until it ended.
world tm1
XENV=(FAKE_SLEEP_HANG=1 PR_QUEUE_LOOP_SLEEP_CHUNK=60)
loop_env run >"$W/out.txt" 2>"$W/err.txt" & LOOP_PID=$!
for _ in $(seq 1 100); do [ -s "$FAKE_DIR/sleep.log" ] && break; /bin/sleep 0.1; done
eq "TERM case: the loop reached its sleep" 1 "$(calls sleep.log)"
REAL_PID=$(cat "$LOCKDIR/pid")   # the loop's own pid; LOOP_PID is the subshell around it
T0=$SECONDS; kill -TERM "$REAL_PID"; wait "$LOOP_PID"; TERM_RC=$?; T1=$SECONDS
/bin/sleep 0.3
eq "TERM during the sleep: exit 143" 143 "$TERM_RC"
eq "TERM during the sleep: ends within 3 s, not after the 30 s sleep" yes "$([ $((T1 - T0)) -le 3 ] && echo yes || echo no)"
eq "TERM during the sleep: the lock is released" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
eq "TERM during the sleep: the sleep process is gone" 0 "$(pgrep -f '/bin/sleep 30' | grep -c . || true)"
# A TERM during a queue call must end the loop at once too, not when the call returns. The fake
# review queue runs a real 31 s sleep in a child process: the loop must kill the call and what
# it started, release the lock, remove the output temp file and not go on to the fix queue.
# Cases: no timeout binary, the fake one (it execs the queue) and, when installed, a real one.
REAL_TIMEOUT=$(command -v gtimeout 2>/dev/null || command -v timeout 2>/dev/null || true)
for tcase in none fake real; do
  [ "$tcase" != real ] || [ -n "$REAL_TIMEOUT" ] || continue
  world tm2
  mkdir -p "$W/tmp"
  XENV=(FAKE_REVIEW_HANG=1 TMPDIR="$W/tmp")
  case "$tcase" in
    fake) XENV+=(PR_QUEUE_LOOP_TIMEOUT_BIN="$FAKE/timeout") ;;
    real) XENV+=(PR_QUEUE_LOOP_TIMEOUT_BIN="$REAL_TIMEOUT") ;;
  esac
  loop_env run >"$W/out.txt" 2>"$W/err.txt" & LOOP_PID=$!
  for _ in $(seq 1 100); do pgrep -f '/bin/sleep 31' >/dev/null && break; /bin/sleep 0.1; done
  eq "TERM case ($tcase): the loop reached the queue call and its child sleeps" 1 "$(calls pr-review-queue.argv)"
  REAL_PID=$(cat "$LOCKDIR/pid")
  T0=$SECONDS; kill -TERM "$REAL_PID"; wait "$LOOP_PID"; TERM_RC=$?; T1=$SECONDS
  /bin/sleep 0.3
  eq "TERM during a queue call ($tcase): exit 143" 143 "$TERM_RC"
  eq "TERM during a queue call ($tcase): ends within 3 s, not after the 31 s call" yes "$([ $((T1 - T0)) -le 3 ] && echo yes || echo no)"
  eq "TERM during a queue call ($tcase): the queue's child process is gone" 0 "$(pgrep -f '/bin/sleep 31' | grep -c . || true)"
  eq "TERM during a queue call ($tcase): the lock is released" no "$([ -e "$LOCKDIR" ] && echo yes || echo no)"
  eq "TERM during a queue call ($tcase): the output temp file is removed" "" "$(ls -A "$W/tmp")"
  eq "TERM during a queue call ($tcase): the fix queue did not run" 0 "$(calls pr-fix-queue.argv)"
  pkill -f '/bin/sleep 31' 2>/dev/null || true
done
# A queue call's output and exit code still come back through the temp file and wait.
world tm3
mkdir -p "$W/tmp"
XENV=(TMPDIR="$W/tmp" FAKE_REVIEW_RC=1); loop run --once
has "a queue call's output is read back: the summary line" "$OUT" "review: exit 1 - summary: launched=1"
has "a queue call's output is read back: the FAILED line" "$OUT" "review: FAILED"
eq "a queue call leaves no temp file behind" "" "$(ls -A "$W/tmp")"
XENV=()

echo "== pr-queue-loop log pruning"
world pr1
mkdir -p "$LOGDIR/sub"
touch -t 202001010000 "$LOGDIR/2020-01-01.log" "$LOGDIR/old.txt" "$LOGDIR/sub/2020-01-02.log"
touch "$LOGDIR/recent.log"
loop run --once
eq "an old *.log in the log dir is deleted" no "$([ -e "$LOGDIR/2020-01-01.log" ] && echo yes || echo no)"
eq "a recent *.log stays" yes "$([ -e "$LOGDIR/recent.log" ] && echo yes || echo no)"
eq "an old file that is not *.log stays" yes "$([ -e "$LOGDIR/old.txt" ] && echo yes || echo no)"
eq "an old *.log in a subdirectory stays (the log dir only)" yes "$([ -e "$LOGDIR/sub/2020-01-02.log" ] && echo yes || echo no)"
has "the pruning is logged" "$OUT" "pruned 1 log file(s) older than 14 days"
eq "the day is recorded in the state" 2026-12-16 "$(sv .pruned_on)"
touch -t 202001010000 "$LOGDIR/2020-01-03.log"
loop run --once
eq "a second cycle the same day does not prune again" yes "$([ -e "$LOGDIR/2020-01-03.log" ] && echo yes || echo no)"
NOW=$(ep "2026-12-17 10:07:00"); loop run --once
eq "the first cycle of the next day prunes" no "$([ -e "$LOGDIR/2020-01-03.log" ] && echo yes || echo no)"
eq "the next day is recorded" 2026-12-17 "$(sv .pruned_on)"
world pr2
loop run --once
eq "no log dir yet: the first cycle still works" 0 "$RC"
# "Older than 14 days" is 14 days or more: find -mtime +13 (whole days of age above 13). The
# ages are against the real clock, which find uses, with hours of margin on both sides.
touch_ago() { local t; t=$(( $(date +%s) - $2 )); touch -t "$(date -r "$t" +%Y%m%d%H%M 2>/dev/null || date -d "@$t" +%Y%m%d%H%M)" "$1"; }
world pr3
mkdir -p "$LOGDIR"
touch_ago "$LOGDIR/age-14d02h.log" $((14 * 86400 + 7200))
touch_ago "$LOGDIR/age-13d22h.log" $((13 * 86400 + 79200))
touch_ago "$LOGDIR/age-20d.log" $((20 * 86400))
loop run --once
eq "a log 14 days and 2 hours old is deleted" no "$([ -e "$LOGDIR/age-14d02h.log" ] && echo yes || echo no)"
eq "a log 13 days and 22 hours old stays" yes "$([ -e "$LOGDIR/age-13d22h.log" ] && echo yes || echo no)"
eq "a log 20 days old is deleted" no "$([ -e "$LOGDIR/age-20d.log" ] && echo yes || echo no)"

echo "== pr-queue-loop log, state and status"
world lg
labels s1 "a#1"
loop run --once
LOGTXT=$(daylog)
has "stdout: timestamped, from the pinned clock" "$OUT" "[2026-12-16 10:07:00] cycle: begin"
has "stdout: the review queue's command" "$OUT" "review: pr-review-queue -m 3 --slack-hours 2"
has "stdout: the review summary line and exit code" "$OUT" "review: exit 0 - summary: launched=1"
has "stdout: the review LAUNCHED line" "$OUT" "review: LAUNCHED"
has "stdout: the fix summary line and exit code" "$OUT" "fix: exit 0 - summary: launched=1"
has "stdout: the fix LAUNCHED line" "$OUT" "fix: LAUNCHED"
lacks "stdout: the full output stays out of it" "$OUT" "full output"
has "day log: has the stdout lines" "$LOGTXT" "[2026-12-16 10:07:00] review: exit 0 - summary: launched=1"
has "day log: has the full output block" "$LOGTXT" "--- review full output (exit 0) ---"
has "day log: the full output includes the queue's own lines" "$LOGTXT" "tab 'repo#7' - t"
eq "state: last cycle" "$NOW" "$(sv .last_cycle)"
eq "state: review exit" 0 "$(sv .review.exit)"
eq "state: review summary" "summary: launched=1" "$(sv .review.summary)"
eq "state: failing false" false "$(sv .failing)"
eq "state: written atomically (no temp files left)" "pr-queue-loop.json" "$(ls -A "$W/state")"
loop status
eq "status: exit 0" 0 "$RC"
has "status: tab not open" "$OUT" "tab 'pr-queue-loop': not open"
has "status: last cycle" "$OUT" "last cycle: 2026-12-16 10:07:00 (0 min ago)"
has "status: last Slack sweep" "$OUT" "last slack sweep: 2026-12-16 10:07:00"
has "status: review result" "$OUT" "review: exit 0: summary: launched=1"
has "status: fix result" "$OUT" "fix: exit 0: summary: launched=1"
labels s2 "pr-queue-loop"
loop status
has "status: tab open" "$OUT" "tab 'pr-queue-loop': open"
world lg2
loop status
has "status with no state: never" "$OUT" "last cycle: never"
world lg3
labels s1 "a#1" "b#2" "c#3" "d#4"
loop run --once
eq "state: a skipped queue is recorded as skipped" "cap 4 reached (4 open)" "$(sv .review.skipped)"
loop status
has "status: skipped queue" "$OUT" "review: skipped: cap 4 reached (4 open)"
eq "script parses under /bin/bash" 0 "$(/bin/bash -n "$LOOP" 2>/dev/null; echo $?)"

# The loop reads each queue's output by these literals. The fakes above would keep passing if
# a real queue reworded one, so check the real sources: a rewording fails here, and the
# loop's patterns are updated with it.
echo "== pr-queue-loop contract with the real queues"
REAL_REVIEW="$HERE/../pr-review-queue"; REAL_FIX="$HERE/../pr-fix-queue"
src_has() { # NAME FILE LITERAL: the literal is in the file
  if grep -qF -- "$3" "$2"; then ok "$1"; else bad "$1" "missing [$3] in $2"; fi
}
src_has "pr-review-queue's report() starts its line with summary:" "$REAL_REVIEW" 's="summary:"'
src_has "pr-review-queue puts slack=partial after the summary" "$REAL_REVIEW" 'SUMMARY_EXTRA=" slack=partial"'
src_has "pr-review-queue prints the summary then SUMMARY_EXTRA on one line" "$REAL_REVIEW" 'print s extra'
src_has "pr-review-queue says slack sweep incomplete on stderr" "$REAL_REVIEW" 'echo "pr-review-queue: slack sweep incomplete ('
src_has "pr-review-queue's no-PRs line" "$REAL_REVIEW" 'echo "pr-review-queue: no open PRs are waiting on your review'
src_has "pr-review-queue's no-PRs line carries (slack sweep incomplete) when the sweep was partial" "$REAL_REVIEW" '(slack sweep incomplete)'
src_has "pr-fix-queue's report() starts its line with summary:" "$REAL_FIX" 's="summary:"'
src_has "pr-fix-queue's no-PRs line" "$REAL_FIX" 'echo "pr-fix-queue: none of your open PRs are blocked'
src_has "the loop matches the review summary-with-slack=partial line" "$LOOP" "'^summary:.* slack=partial|^pr-review-queue: .*slack sweep incomplete'"
src_has "the loop matches the review no-PRs line" "$LOOP" "'^pr-review-queue: no open PRs are waiting on your review'"
src_has "the loop reads the summary line as ^summary:" "$LOOP" "grep '^summary:'"

echo
echo "pr-queue-loop tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
