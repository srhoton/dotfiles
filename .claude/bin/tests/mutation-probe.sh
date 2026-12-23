#!/bin/bash
#
# Tests for mutation-probe, in throwaway git repos. The "tests" are tiny shell commands that grep the
# file under mutation. All names are invented.
#
# Usage: bin/tests/mutation-probe.sh        (exit 1 if any case fails)
#        MUTATION_PROBE=<path> bin/tests/mutation-probe.sh   (test another copy)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
MP=${MUTATION_PROBE:-$HERE/../mutation-probe}
WORK=$(mktemp -d) || exit 1
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0; OUT=""; RC=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "$OUT" | sed 's/^/      | /' | head -30; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$2" <<<"$OUT"; then ok "$1"; else bad "$1" "output missing: $2"; fi; }
same() { if cmp -s "$2" "$3"; then ok "$1"; else bad "$1" "$2 differs from $3"; fi; }

R="$WORK/repo"
mkdir -p "$R" && git -C "$R" init -q
printf 'limit=10\nname=widget\n' > "$R/a.conf"
printf 'first\n  second $x *[y]\nthird\nfourth\n' > "$R/b.txt"
printf 'no newline at end, crlf\r\nvalue=1' > "$R/c.bin"
chmod 755 "$R/c.bin"
git -C "$R" add . && git -C "$R" commit -q -m base
mkdir -p "$WORK/orig"; cp -p "$R/a.conf" "$R/b.txt" "$R/c.bin" "$WORK/orig/"
restored() { for f in a.conf b.txt c.bin; do same "$1: $f restored byte for byte" "$R/$f" "$WORK/orig/$f"; done; }

mp() { OUT=$(cd "$R" && TMPDIR="$WORK" "$MP" "$@" 2>&1); RC=$?; }

# ---- swap -----------------------------------------------------------------------
mp --test 'grep -q "^limit=10$" a.conf' --swap a.conf 'limit=10' 'limit=11'
eq "caught mutant: exit 0" 0 "$RC"
has "caught mutant: VALID" "VALID:   swap in a.conf"
has "caught mutant: restore confirmed" "restore:  PASS (original back in place)"
restored "caught"

mp --test 'grep -q "^limit" a.conf' --swap a.conf 'limit=10' 'limit=11'
eq "surviving mutant: exit 1" 1 "$RC"
has "surviving mutant is said" "VACUOUS: swap in a.conf — the mutant survived"
restored "survived"

mp --test 'grep -q "second" b.txt && grep -q "^third$" b.txt' --swap b.txt $'  second $x *[y]\nthird\n' $'gone\n'
eq "multi-line literal OLD with shell and glob characters: exit 0" 0 "$RC"
restored "multi-line"

mp --test 'grep -q "^third$" b.txt' --swap b.txt $'third\n' ''
eq "empty NEW deletes: exit 0" 0 "$RC"
restored "delete"

# several swaps are ONE mutation: the test needs both to be gone at once to fail
mp --test 'grep -q "^limit=10$" a.conf || grep -q "^first$" b.txt' --swap a.conf 'limit=10' 'limit=0' --swap b.txt 'first' 'zeroth'
eq "two files applied together: exit 0" 0 "$RC"
has "one probe line naming both" "VALID:   swap in a.conf b.txt"
eq "exactly one probe" 1 "$(grep -c '^VALID\|^VACUOUS' <<<"$OUT")"
restored "together"

mp --test 'grep -q "^limit=10$" a.conf || grep -q "name=widget" a.conf' --swap a.conf 'limit=10' 'limit=0' --swap a.conf 'name=widget' 'name=gear'
eq "two swaps in one file both apply: exit 0" 0 "$RC"
restored "same file"

mp --test 'grep -q "^value=1" c.bin && test -x c.bin' --swap c.bin 'value=1' 'value=2'
eq "CRLF, no final newline, mode: exit 0" 0 "$RC"
restored "bytes"
if [ -x "$R/c.bin" ]; then ok "mode kept"; else bad "mode kept" "not executable"; fi

# ---- usage errors touch nothing and run nothing ---------------------------------
for spec in "absent|nope|x|found 0" "twice|e|x|found 2"; do
  IFS='|' read -r label old new why <<<"$spec"
  rm -f "$WORK/ran"
  mp --test "touch '$WORK/ran'" --swap a.conf "$old" "$new"
  eq "OLD $label: exit 1" 1 "$RC"
  has "OLD $label: says why" "$why"
  if [ -e "$WORK/ran" ]; then bad "OLD $label: test not run" "it ran"; else ok "OLD $label: test not run"; fi
  restored "OLD $label"
done
printf 'aaa\n' > "$R/o.txt"
mp --test true --swap o.txt aa b
eq "overlapping occurrences count as two: exit 1" 1 "$RC"
mp --test true --swap a.conf 'limit=10' 'limit=11' --swap b.txt 'nope' 'x'
eq "a bad second swap: exit 1" 1 "$RC"
restored "bad second swap"
mp --test true --swap a.conf 'limit=10' 'name' --swap a.conf 'name' 'x'
eq "a swap made ambiguous by an earlier one: exit 1" 1 "$RC"
has "and says so" "after the earlier --swap options"
mp --test true --swap a.conf '' x;               eq "empty OLD: exit 1" 1 "$RC"
mp --test true --swap a.conf 'limit' 'limit';    eq "OLD equal to NEW: exit 1" 1 "$RC"
mp --test true --swap missing.txt a b;           eq "missing file: exit 1" 1 "$RC"
mp --test true --swap a.conf 'limit';            eq "--swap with two arguments: exit 1" 1 "$RC"
mp --test true --swap a.conf limit x b.txt;      eq "--swap plus a fix file: exit 1" 1 "$RC"
mp --swap a.conf limit x;                        eq "--swap without --test: exit 1" 1 "$RC"
restored "usage errors"

# ---- baseline and interrupts ----------------------------------------------------
mp --test false --swap a.conf 'limit=10' 'limit=11'
eq "failing baseline: exit 1" 1 "$RC"
has "failing baseline: said" "BASELINE FAIL"
restored "baseline"

# The test command signals mutation-probe itself once the file is mutated ($$ inside the eval'd
# command is mutation-probe's pid), as a killed run would.
for sig in INT TERM; do
  mp --test "grep -q '^limit=11' a.conf && { cp a.conf '$WORK/seen-$sig'; kill -$sig \$\$; }; true" --swap a.conf 'limit=10' 'limit=11'
  if [ "$sig" = INT ]; then want=130; else want=143; fi
  eq "$sig while mutated: exit $want" "$want" "$RC"
  eq "$sig: the run really was mutated" "limit=11" "$(head -1 "$WORK/seen-$sig" 2>/dev/null)"
  restored "$sig"
done
eq "no backup directory is left behind" "" "$(ls -d "$WORK"/mutation-probe.* 2>/dev/null)"

# A signal to the whole process group (Ctrl-C, a tool timeout) while the test is running.
cat > "$WORK/group.py" <<'PY'
import os, signal, subprocess, sys, time
p = subprocess.Popen(sys.argv[2:], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(600):
    if os.path.exists(sys.argv[1]):
        break
    time.sleep(0.05)
os.killpg(p.pid, signal.SIGINT)
print(p.wait(timeout=60))
PY
rm -f "$WORK/running"
OUT=$(cd "$R" && python3 "$WORK/group.py" "$WORK/running" "$MP" --test "grep -q '^limit=11' a.conf && { touch '$WORK/running'; sleep 20; }; true" --swap a.conf 'limit=10' 'limit=11')
eq "INT to the process group: exit 130" 130 "$OUT"
restored "group INT"

# ---- revert mode, unchanged -----------------------------------------------------
printf 'limit=20\nname=widget\n' > "$R/a.conf"; cp -p "$R/a.conf" "$WORK/orig/a.conf"
mp --test 'grep -q "^limit=20$" a.conf' a.conf
eq "revert mode: VALID, exit 0" 0 "$RC"
has "revert mode: message" "VALID:   a.conf — tests fail without the fix"
has "revert mode: restore message" "restore:  PASS (fix back in place)"
restored "revert"
mp --test 'grep -q "^limit" a.conf' a.conf
eq "revert mode: VACUOUS, exit 1" 1 "$RC"
has "revert mode: vacuous message" "tests still pass with the fix reverted"
printf 'new\n' > "$R/n.txt"
mp --test 'test -f n.txt' n.txt
eq "revert mode: a new file is removed and brought back" 0 "$RC"
eq "and is back" new "$(cat "$R/n.txt")"
mp --test 'test -f n.txt || kill -TERM $$' n.txt
eq "revert mode: TERM while reverted: exit 143" 143 "$RC"
eq "and the new file is back" new "$(cat "$R/n.txt" 2>/dev/null)"

OUT=$("$MP" --help); RC=$?
eq "--help exits 0" 0 "$RC"
has "--help documents --swap" "--swap FILE OLD NEW"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
