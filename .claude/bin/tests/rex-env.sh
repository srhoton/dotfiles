#!/bin/bash
#
# Tests for lib/rex_env.sh (rex_resolve_session), the Rex detection shared by
# deliver-session, pr-review-queue and pr-fix-queue. A fake rex (REX_CMD) answers
# `window ls -s <block> --json` from FAKE_WINDOW_OUT / FAKE_WINDOW_RC and logs its argv.
# REX_SESSION and REX_BLOCK are unset below, because the suite may run inside a Rex
# pane. Every id here is synthetic.
#
# Usage: bin/tests/rex-env.sh        (exit 1 if any case fails)
# REX_ENV_LIB=<path> runs the same cases against another copy of the lib (mutation probes).

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LIB="${REX_ENV_LIB:-$HERE/../lib/rex_env.sh}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
RC=0; ERR=""

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "      stderr: $ERR" | head -3; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if printf '%s\n' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "missing [$3] in [$2]"; fi; }

FAKE="$WORK/fake-rex"
cat > "$FAKE" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_LOG"
if [ "${FAKE_WINDOW_RC:-0}" != 0 ]; then echo "fake rex: window ls failed" >&2; echo "second line" >&2; exit "$FAKE_WINDOW_RC"; fi
def='{"session_id":"session:res1","windows":[]}'
printf '%s\n' "${FAKE_WINDOW_OUT-$def}"
EOF
chmod +x "$FAKE"

# run_resolve : runs the function in a subshell, so its exports and the caller's
# variables are checked as a script would see them. Fake behaviour comes from the
# caller's prefix assignments. RC, ERR and SESSION (the REX_SESSION left behind) are set.
run_resolve() {
  local out
  out=$(FAKE_LOG="$WORK/log" REX_CMD="${CMD:-$FAKE}" bash -c '. "$1" && rex_resolve_session testprog; rc=$?; printf "SESSION=%s\n" "${REX_SESSION:-}"; exit $rc' _ "$LIB" 2>"$WORK/err")
  RC=$?
  ERR=$(cat "$WORK/err")
  SESSION=${out#SESSION=}
}
fresh() { rm -f "$WORK/log"; }
calls() { if [ -f "$WORK/log" ]; then wc -l < "$WORK/log" | tr -d ' '; else echo 0; fi; }

unset REX_SESSION REX_BLOCK CMD

# neither variable: not in Rex
fresh
run_resolve
eq "neither set - returns 1 (not in Rex)" 1 "$RC"
eq "neither set - REX_SESSION stays empty" "" "$SESSION"
eq "neither set - no rex call" 0 "$(calls)"
eq "neither set - silent" "" "$ERR"

# explicit REX_SESSION is kept, with or without a block, and rex is not asked
fresh
REX_SESSION="session:explicit" run_resolve
eq "REX_SESSION only - returns 0" 0 "$RC"
eq "REX_SESSION only - kept" "session:explicit" "$SESSION"
eq "REX_SESSION only - no rex call" 0 "$(calls)"
fresh
REX_SESSION="session:explicit" REX_BLOCK="block:b1" run_resolve
eq "REX_SESSION and REX_BLOCK - returns 0" 0 "$RC"
eq "REX_SESSION and REX_BLOCK - the explicit session wins" "session:explicit" "$SESSION"
eq "REX_SESSION and REX_BLOCK - no rex call" 0 "$(calls)"
fresh
CMD="$WORK/no-such-rex" REX_SESSION="session:explicit" run_resolve
eq "REX_SESSION, rex missing - still 0 (the caller owns that path)" 0 "$RC"

# block only: resolved through rex
fresh
REX_BLOCK="block:b1" run_resolve
eq "REX_BLOCK only - returns 0" 0 "$RC"
eq "REX_BLOCK only - session resolved from the block" "session:res1" "$SESSION"
eq "REX_BLOCK only - one lookup, by block, json" "window ls -s block:b1 --json" "$(cat "$WORK/log")"
eq "REX_BLOCK only - silent" "" "$ERR"

# every failure is loud and distinct from "not in Rex"
fresh
REX_BLOCK="block:b1" FAKE_WINDOW_RC=1 run_resolve
eq "rex fails - returns 2" 2 "$RC"
has "rex fails - message prefix" "$ERR" "testprog: inside Rex (REX_BLOCK set) but could not resolve its session: fake rex: window ls failed"
eq "rex fails - only the first error line is shown" 1 "$(printf '%s\n' "$ERR" | wc -l | tr -d ' ')"
eq "rex fails - REX_SESSION not set" "" "$SESSION"

fresh
REX_BLOCK="block:b1" FAKE_WINDOW_OUT='{"windows":[]}' run_resolve
eq "no session_id - returns 2" 2 "$RC"
has "no session_id - message" "$ERR" "returned no session_id"
eq "no session_id - REX_SESSION not set" "" "$SESSION"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='{"session_id":null,"windows":[]}' run_resolve
eq "null session_id - returns 2" 2 "$RC"
has "null session_id - message" "$ERR" "returned no session_id"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='' run_resolve
eq "empty output - returns 2" 2 "$RC"
has "empty output - message" "$ERR" "could not resolve its session"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='not json' run_resolve
eq "unparsable output - returns 2" 2 "$RC"
has "unparsable output - message" "$ERR" "unreadable rex output"
eq "unparsable output - REX_SESSION not set" "" "$SESSION"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT=$'{"session_id":"session:a","windows":[]}\n{"session_id":"session:b","windows":[]}' run_resolve
eq "two JSON documents (two lines of session ids) - returns 2" 2 "$RC"
has "two JSON documents - message" "$ERR" "unexpected session_id (not a single 'session:...' line): session:a"
eq "two JSON documents - REX_SESSION not set" "" "$SESSION"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='{"session_id":"session:a\nsession:b","windows":[]}' run_resolve
eq "session_id containing a newline - returns 2" 2 "$RC"
eq "session_id containing a newline - REX_SESSION not set" "" "$SESSION"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='{"session_id":"block:b9","windows":[]}' run_resolve
eq "session_id that is not session:... - returns 2" 2 "$RC"
has "session_id that is not session:... - message" "$ERR" "unexpected session_id"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='{"session_id":"session:","windows":[]}' run_resolve
eq "bare session: prefix - returns 2" 2 "$RC"

REX_BLOCK="block:b1" FAKE_WINDOW_OUT='{"session_id":"session:a b","windows":[]}' run_resolve
eq "session_id with a space - returns 2" 2 "$RC"

CMD="$WORK/no-such-rex" REX_BLOCK="block:b1" run_resolve
eq "rex missing - returns 3" 3 "$RC"
has "rex missing - message" "$ERR" "testprog: inside Rex (REX_BLOCK set) but could not resolve its session: '$WORK/no-such-rex' not found"

# jq missing: PATH holds only the fake and a bash, so `command -v jq` fails
mkdir -p "$WORK/nojq"
ln -s "$(command -v bash)" "$WORK/nojq/bash"
ln -s "$(command -v dirname)" "$WORK/nojq/dirname"
# shellcheck disable=SC2016  # $1 expands in the inner bash, not here
OUT=$(PATH="$WORK/nojq" FAKE_LOG="$WORK/log" REX_CMD="$FAKE" REX_BLOCK="block:b1" "$WORK/nojq/bash" -c '. "$1" && rex_resolve_session testprog' _ "$LIB" 2>&1); RC=$?
ERR=$OUT
eq "jq missing - returns 3" 3 "$RC"
has "jq missing - message" "$ERR" "jq not found"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
