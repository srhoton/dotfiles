#!/bin/bash
#
# Tests for repo-peek. Everything is local and made up: bare "origins" and clones under a temp root
# (REPO_PEEK_ROOT, HOME and XDG_CACHE_HOME all point into it), a `git` shim on PATH that logs (and can
# fail or slow down) every fetch, and a fake `gh` (GH env var) that answers from a per-case world.json
# keyed by the exact argv and logs every call. No network, no real clone is read.
# REPO_PEEK_BIN=<path> runs the suite against another copy of the script (used for mutation probes).
#
# Usage: bin/tests/repo-peek.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PEEK="${REPO_PEEK_BIN:-$HERE/../repo-peek}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
T=$'\t'

REAL_GIT=$(command -v git)
export HOME="$WORK/home" XDG_CACHE_HOME="$WORK/cache" REPO_PEEK_ROOT="$WORK/git"
export GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME=Ann GIT_AUTHOR_EMAIL=ann@example.test GIT_COMMITTER_NAME=Tom GIT_COMMITTER_EMAIL=tom@example.test
ROOT="$REPO_PEEK_ROOT"; ORIG="$WORK/origin"; SEED="$WORK/seed"
mkdir -p "$HOME" "$ROOT" "$ORIG" "$SEED" "$WORK/shim"

# git shim: logs every fetch ($WORK/fetch.log), FETCH_FAIL=1 makes it fail, FETCH_SLEEP=N slows it.
# It also logs the locale variables every `git grep` runs with ($WORK/env.log).
cat > "$WORK/shim/git" <<EOS
#!/bin/bash
for a in "\$@"; do
  if [ "\$a" = grep ]; then
    echo "LC_ALL=[\${LC_ALL-unset}] LC_CTYPE=[\${LC_CTYPE-unset}] LC_MESSAGES=[\${LC_MESSAGES-unset}] LANGUAGE=[\${LANGUAGE-unset}]" >> "$WORK/env.log"
    break
  fi
  if [ "\$a" = fetch ]; then
    echo "\$*" >> "$WORK/fetch.log"
    if [ -n "\${FETCH_FAIL:-}" ]; then echo "fatal: simulated fetch failure" >&2; exit 128; fi
    [ -n "\${FETCH_SLEEP:-}" ] && sleep "\$FETCH_SLEEP"
    break
  fi
done
exec "$REAL_GIT" "\$@"
EOS
chmod +x "$WORK/shim/git"
export PATH="$WORK/shim:$PATH"; : > "$WORK/fetch.log"

# Fake gh. $STUB_DIR/world.json: {"<argv joined by spaces>": {"out": "..."} | {"rc": N, "err": "..."}}.
# An argv with no entry answers HTTP 404. Any write-looking flag exits 99.
STUB="$WORK/gh"
cat > "$STUB" <<'EOS'
#!/usr/bin/env python3
import json, os, sys
d = os.environ["STUB_DIR"]
a = sys.argv[1:]
open(d + "/calls.log", "a").write(" ".join(a) + "\n")
if any(x in ("-X", "--method", "-f", "-F", "--field", "--raw-field", "--input") for x in a):
    print("write-looking gh call", file=sys.stderr); sys.exit(99)
hit = json.load(open(d + "/world.json")).get(" ".join(a))
if hit is None:
    print("gh: HTTP 404: Not Found (no fixture: %s)" % " ".join(a), file=sys.stderr); sys.exit(1)
if hit.get("rc"):
    print(hit.get("err", ""), file=sys.stderr); sys.exit(hit["rc"])
sys.stdout.write(hit["out"])
EOS
chmod +x "$STUB"
export GH="$STUB"
STUB_DIR="$WORK/gh-empty"; mkdir -p "$STUB_DIR"; echo '{}' > "$STUB_DIR/world.json"; export STUB_DIR

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $2"; }
expect() { if printf '%s\n' "$2" | grep -Eq -- "$3"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
reject() { if printf '%s\n' "$2" | grep -Eq -- "$3"; then bad "$1 (did not want /$3/)" "$2"; else ok "$1"; fi; }
rc_is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted exit $3)" "exit $2 / out: $OUT / err: $ERR"; fi; }
eq()     { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted '$3')" "'$2'"; fi; }
hasl()   { if printf '%s\n' "$2" | grep -Fxq -- "$3"; then ok "$1"; else bad "$1 (wanted the line '$3')" "$2"; fi; }
nol()    { if printf '%s\n' "$2" | grep -Fxq -- "$3"; then bad "$1 (did not want the line '$3')" "$2"; else ok "$1"; fi; }

run() {  # args... -> OUT (stdout), ERR (stderr), RC
  OUT=$(cd "$WORK" && "$PEEK" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}
body() { printf '%s\n' "$OUT" | tail -n +2; }  # stdout without the (single) header line
nfetch() { grep -c -- "^-C $ROOT/$1 " "$WORK/fetch.log" 2>/dev/null || true; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
snap() {  # CLONE -> one hash over HEAD, branch refs, index and every working tree file
  ( cd "$1" && { "$REAL_GIT" rev-parse HEAD; cat .git/HEAD; "$REAL_GIT" for-each-ref refs/heads; shasum .git/index
      find . -path ./.git -prune -o -type f -exec shasum {} + | sort; } 2>&1 | shasum )
}
jq_() {  # EXPR -> python expression over the first JSON line of OUT (as d)
  printf '%s\n' "$OUT" | head -1 | python3 -c 'import json,sys; d=json.loads(sys.stdin.readline()); print(eval(sys.argv[1]))' "$1"
}

# ---- fixtures -------------------------------------------------------------------------------------
new_repo() {  # NAME BRANCH
  "$REAL_GIT" init -q --bare -b "$2" "$ORIG/$1.git"
  "$REAL_GIT" init -q -b "$2" "$SEED/$1"
  "$REAL_GIT" -C "$SEED/$1" remote add origin "$ORIG/$1.git"
}
sc() {  # NAME FILE CONTENT SUBJECT DATE [AUTHOR]: commit one file in the seed and push the current branch
  mkdir -p "$(dirname "$SEED/$1/$2")"; printf '%s' "$3" > "$SEED/$1/$2"
  "$REAL_GIT" -C "$SEED/$1" add -A
  GIT_AUTHOR_NAME="${6:-Ann}" GIT_AUTHOR_DATE="$5" GIT_COMMITTER_DATE="$5" "$REAL_GIT" -C "$SEED/$1" commit -q -m "$4"
  "$REAL_GIT" -C "$SEED/$1" push -q origin HEAD
}
clone() {  # NAME
  "$REAL_GIT" clone -q "$ORIG/$1.git" "$ROOT/$1"
  "$REAL_GIT" -C "$ROOT/$1" config remote.origin.followRemoteHEAD never
}

new_repo wor-alpha main
sc wor-alpha README.md $'line1\nline2\nline3\nline4\nline5\n' init 2020-01-10T10:00:00Z
sc wor-alpha src/main/Real.java $'needle one\n' "add real" 2020-01-11T10:00:00Z
C1=$("$REAL_GIT" -C "$SEED/wor-alpha" rev-parse HEAD)
for f in src/test/java/A.java foo.test.ts __tests__/x.ts FooTest.java x.spec.ts; do
  mkdir -p "$(dirname "$SEED/wor-alpha/$f")"; printf 'needle t\n' > "$SEED/wor-alpha/$f"
done
printf 'NEEDLE caps\n' > "$SEED/wor-alpha/src/main/Case.txt"
printf 'a.b(c)\n' > "$SEED/wor-alpha/src/main/F.txt"
printf 'axbc\n' > "$SEED/wor-alpha/src/main/G.txt"
printf 'bulk-m 1\nbulk-m 2\nbulk-m 3\nbulk-m 4\nbulk-m 5\n' > "$SEED/wor-alpha/many.txt"
sc wor-alpha src/main/more.txt $'more\n' "tests and fixtures" 2020-02-10T10:00:00Z Bob
sc wor-alpha src/main/Real.java $'needle one\nneedle two\n' "touch real" 2020-03-10T10:00:00Z
"$REAL_GIT" -C "$SEED/wor-alpha" checkout -q -b feature
sc wor-alpha feat.txt $'feature file\n' "feature work" 2020-04-10T10:00:00Z
"$REAL_GIT" -C "$SEED/wor-alpha" checkout -q main
clone wor-alpha

new_repo wor-beta master
sc wor-beta README.md $'beta master\n' init 2020-01-10T10:00:00Z
"$REAL_GIT" -C "$SEED/wor-beta" checkout -q -b main
sc wor-beta README.md $'beta main\n' "main only" 2020-01-11T10:00:00Z
clone wor-beta
mkdir -p "$ROOT/wor-notrepo"; : > "$ROOT/wor-file"

new_repo m-main main;      sc m-main f.txt $'on main\n' init 2020-01-10T10:00:00Z;      clone m-main
new_repo m-nohead-main main;   sc m-nohead-main f.txt $'on main\n' init 2020-01-10T10:00:00Z
clone m-nohead-main; "$REAL_GIT" -C "$ROOT/m-nohead-main" remote set-head origin -d >/dev/null
new_repo m-nohead-master master; sc m-nohead-master f.txt $'on master\n' init 2020-01-10T10:00:00Z
clone m-nohead-master; "$REAL_GIT" -C "$ROOT/m-nohead-master" remote set-head origin -d >/dev/null
new_repo m-none develop;   sc m-none f.txt $'on develop\n' init 2020-01-10T10:00:00Z
clone m-none; "$REAL_GIT" -C "$ROOT/m-none" remote set-head origin -d >/dev/null

# schemas
new_repo sch-one main
cat > "$WORK/main.json" <<'EOF'
{
 "type": "object",
 "required": ["id", "name", "address"],
 "properties": {
  "id": {"type": "string"},
  "name": {"type": "string"},
  "tags": {"type": "array", "items": {"type": "string"}},
  "address": {"type": "object", "required": ["street"], "properties": {
    "street": {"type": "string"},
    "geo": {"type": "object", "properties": {"lat": {"type": "number"}}}}},
  "contacts": {"type": "array", "items": {"$ref": "#/definitions/contact"}},
  "meta": {"type": "object", "additionalProperties": {"type": "integer"}},
  "owner": {"$ref": "other.json#/defs/person"},
  "node": {"$ref": "#/definitions/node"},
  "kind": {"oneOf": [{"type": "string"}, {"type": "number"}]},
  "extra": {"allOf": [{"$ref": "#/$defs/base"},
    {"type": "object", "required": ["z"], "properties": {"z": {"type": "boolean"}}}]},
  "pay": {"anyOf": [
    {"type": "object", "required": ["card"], "properties": {"card": {"type": "string"}}},
    {"type": "object", "properties": {"iban": {"type": "string"}}}]},
  "esc": {"$ref": "#/definitions/a~1b"},
  "bad": {"$ref": "#/definitions/nope"}
 },
 "definitions": {
  "contact": {"type": "object", "required": ["email"], "properties": {"email": {"type": "string"}}},
  "node": {"type": "object", "properties": {"value": {"type": "string"}, "next": {"$ref": "#/definitions/node"}}},
  "a/b": {"type": "string"}
 },
 "$defs": {"base": {"type": "object", "required": ["b1"], "properties": {"b1": {"type": "string"}}}}
}
EOF
sc sch-one schemas/main.json "$(cat "$WORK/main.json")" init 2020-01-10T10:00:00Z
printf '%s\n' '{"defs":{"person":{"type":"object","required":["pid"],"properties":{"pid":{"type":"string"},"main":{"$ref":"main.json#/definitions/contact"},"boss":{"$ref":"#/defs/person"}}}}}' > "$SEED/sch-one/schemas/other.json"
printf '%s\n' '{"type":"object","properties":{"child":{"$ref":"#"},"list":{"type":"array","items":[{"type":"string"},{"type":"integer"}]}}}' > "$SEED/sch-one/schemas/self.json"
printf '%s\n' '{"type": "object", "properties": ' > "$SEED/sch-one/schemas/broken.json"
# cycles that go through allOf / anyOf / oneOf, not through a root-level $ref
printf '%s\n' '{"properties":{"a":{"allOf":[{"$ref":"#/definitions/X"}]}},"definitions":{"X":{"type":"object","properties":{"b":{"allOf":[{"$ref":"#/definitions/X"}]}}}}}' > "$SEED/sch-one/schemas/cyc-allof.json"
printf '%s\n' '{"type":"object","properties":{"next":{"anyOf":[{"$ref":"#/definitions/N"},{"type":"null"}]}},"definitions":{"N":{"type":"object","properties":{"val":{"type":"string"},"next":{"anyOf":[{"$ref":"#/definitions/N"},{"type":"null"}]}}}}}' > "$SEED/sch-one/schemas/cyc-nullable.json"
printf '%s\n' '{"type":"object","properties":{"a":{"oneOf":[{"$ref":"#/definitions/A"},{"type":"null"}]}},"definitions":{"A":{"type":"object","properties":{"b":{"oneOf":[{"$ref":"#/definitions/B"},{"type":"null"}]}}},"B":{"type":"object","properties":{"a":{"oneOf":[{"$ref":"#/definitions/A"},{"type":"null"}]}}}}}' > "$SEED/sch-one/schemas/cyc-mutual.json"
printf '%s\n' '{"type":"object","properties":{"b":{"anyOf":[{"$ref":"cyc-rel-b.json#/defs/B"},{"type":"null"}]}}}' > "$SEED/sch-one/schemas/cyc-rel-a.json"
printf '%s\n' '{"defs":{"B":{"type":"object","properties":{"c":{"anyOf":[{"$ref":"#/defs/B"},{"type":"null"}]}}}}}' > "$SEED/sch-one/schemas/cyc-rel-b.json"
# not a cycle: a property typed as a schema that the node also extends
printf '%s\n' '{"type":"object","properties":{"ext":{"$ref":"#/definitions/Ext"}},"definitions":{"Base":{"type":"object","properties":{"id":{"type":"string"}}},"Ext":{"allOf":[{"$ref":"#/definitions/Base"},{"type":"object","properties":{"base":{"$ref":"#/definitions/Base"}}}]}}}' > "$SEED/sch-one/schemas/extends.json"
printf '%s\n' '{"type":"object","required":["x"],"properties":{"y":{"type":"string"}}}' > "$SEED/sch-one/schemas/reqonly.json"
# the same, with a property both Base and Ext declare: Ext's `parent` is typed Base, Base's own `parent` is not
printf '%s\n' '{"properties":{"ext":{"$ref":"#/definitions/Ext"}},"definitions":{"Base":{"properties":{"id":{"type":"string"},"parent":{"type":"object"}}},"Ext":{"allOf":[{"$ref":"#/definitions/Base"},{"properties":{"parent":{"$ref":"#/definitions/Base"}}}]}}}' > "$SEED/sch-one/schemas/extends2.json"
# $ref targets that cannot be read: invalid JSON, a binary file, a directory, a missing file; siblings stay
printf '%s\n' '{"type":"object","properties":{"first":{"type":"string"},"inv":{"$ref":"ref-invalid.json"},"inv2":{"$ref":"ref-invalid.json"},"bin":{"$ref":"ref-binary.bin"},"dir":{"$ref":"subdir"},"gone":{"$ref":"nothere.json"},"last":{"type":"integer"}}}' > "$SEED/sch-one/schemas/refbad.json"
printf '%s\n' '{"type": "object", "properties": ' > "$SEED/sch-one/schemas/ref-invalid.json"
printf 'a\0b\n' > "$SEED/sch-one/schemas/ref-binary.bin"
mkdir -p "$SEED/sch-one/schemas/subdir"; printf '{}\n' > "$SEED/sch-one/schemas/subdir/x.json"
# a file whose name starts with two dots is inside the repository; ../ is not
printf '%s\n' '{"type":"string"}' > "$SEED/sch-one/..dots.json"
printf '%s\n' '{"type":"object","properties":{"dots":{"$ref":"..dots.json"},"out":{"$ref":"../outside.json"},"up":{"$ref":".."}}}' > "$SEED/sch-one/dotref.json"
python3 - "$SEED/sch-one/schemas" <<'PY'
import json, sys
d = sys.argv[1]
n = 14
defs = {f"D{i}": {"type": "object", "properties": {"l": {"$ref": f"#/definitions/D{i+1}"}, "r": {"$ref": f"#/definitions/D{i+1}"}}} for i in range(n)}
defs[f"D{n}"] = {"type": "string"}
json.dump({"$ref": "#/definitions/D0", "definitions": defs}, open(d + "/diamond.json", "w"))
deep = {"type": "string"}  # far deeper than the interpreter's recursion limit allows a walk to go
for _ in range(700):
    deep = {"type": "array", "items": deep}
json.dump(deep, open(d + "/deep.json", "w"))
PY
sc sch-one schemas/also.txt $'x\n' "more schemas" 2020-01-11T10:00:00Z
clone sch-one

# capitalised test directories, and a non-ASCII file name
new_repo tst-two main
mkdir -p "$SEED/tst-two/Tests" "$SEED/tst-two/src/IntegrationTests" "$SEED/tst-two/src/MyTests"
printf 'needle cap\n' > "$SEED/tst-two/Tests/z.ts"; printf 'needle cap\n' > "$SEED/tst-two/src/IntegrationTests/y.ts"
printf 'needle cap\n' > "$SEED/tst-two/src/MyTests/w.ts"
sc tst-two src/Real.ts $'needle cap\n' init 2020-01-10T10:00:00Z
clone tst-two
new_repo uni-one main
sc uni-one "café.txt" $'needle cafe\n' init 2020-01-10T10:00:00Z
clone uni-one

# owner/name resolution: a clone whose origin URL says acme/widgets, and one that says globex/other
new_repo widgets main; sc widgets README.md $'widgets readme\n' init 2020-01-10T10:00:00Z; clone widgets
"$REAL_GIT" -C "$ROOT/widgets" remote set-url origin git@github.com:acme/widgets.git
"$REAL_GIT" -C "$ROOT/widgets" config "url.$ORIG/widgets.git.insteadOf" git@github.com:acme/widgets.git
new_repo other main; sc other README.md $'other readme\n' init 2020-01-10T10:00:00Z; clone other
"$REAL_GIT" -C "$ROOT/other" remote set-url origin https://github.com/globex/other.git
"$REAL_GIT" -C "$ROOT/other" config "url.$ORIG/other.git.insteadOf" https://github.com/globex/other.git

# ---- default branch resolution --------------------------------------------------------------------
run wor-alpha -- head
rc_is "head on a main clone: exit 0" "$RC" 0
expect "  header names the short sha and origin/HEAD" "$(printf '%s\n' "$OUT" | head -1)" '^== wor-alpha @ [0-9a-f]{7} \(origin/HEAD\)$'
hasl "  default branch" "$OUT" "wor-alpha:branch: main"
run wor-beta -- cat README.md
hasl "origin/HEAD wins over a main branch: master content" "$OUT" "wor-beta:beta master"
run --no-fetch m-nohead-main -- cat f.txt
rc_is "no origin/HEAD, main exists: exit 0" "$RC" 0
expect "  falls back to origin/main" "$(printf '%s\n' "$OUT" | head -1)" '\(origin/main\)$'
hasl "  and reads it" "$OUT" "m-nohead-main:on main"
run --no-fetch m-nohead-master -- cat f.txt
expect "no origin/HEAD, only master: origin/master" "$(printf '%s\n' "$OUT" | head -1)" '\(origin/master\)$'
run --no-fetch m-none -- cat f.txt
rc_is "no origin/HEAD, main or master: UNREADABLE, exit 2" "$RC" 2
expect "  says so" "$OUT" '^== m-none UNREADABLE no origin/HEAD, origin/main or origin/master'

# ---- --ref ------------------------------------------------------------------------------------------
run --ref feature wor-alpha -- cat feat.txt
rc_is "--ref <branch> reads origin/<branch>: exit 0" "$RC" 0
expect "  header shows the ref" "$(printf '%s\n' "$OUT" | head -1)" '\(origin/feature\)$'
hasl "  content from the branch" "$OUT" "wor-alpha:feature file"
run --ref "$C1" wor-alpha -- cat src/main/Real.java
expect "--ref <sha> used as given" "$(printf '%s\n' "$OUT" | head -1)" "^== wor-alpha @ ${C1:0:7} \($C1\)\$"
hasl "  the content as of that commit" "$OUT" "wor-alpha:needle one"
run --ref refs/remotes/origin/feature wor-alpha -- cat feat.txt
rc_is "--ref <full ref> used as given" "$RC" 0
run --ref nope wor-alpha wor-beta -- head
rc_is "--ref that resolves nowhere: exit 2" "$RC" 2
expect "  UNREADABLE with the ref" "$OUT" "^== wor-alpha UNREADABLE cannot resolve ref 'nope'"
expect "  for every repo" "$OUT" "^== wor-beta UNREADABLE cannot resolve ref 'nope'"

# ---- stale clone: fetch, no-fetch, stamp --------------------------------------------------------------
new_repo stale-one master
sc stale-one old.txt $'old\n' init 2020-01-10T10:00:00Z
clone stale-one
sc stale-one new.txt $'fresh\n' "second" 2020-01-11T10:00:00Z
S0=$(snap "$ROOT/stale-one")
: > "$WORK/fetch.log"
run --no-fetch stale-one -- cat new.txt
rc_is "--no-fetch does not see the new commit: exit 2" "$RC" 2
expect "  says the file is not there" "$OUT" 'UNREADABLE new.txt not found at origin/HEAD'
eq "  and fetched nothing" "$(nfetch stale-one)" 0
run stale-one -- cat new.txt
rc_is "default run fetches and sees the new commit: exit 0" "$RC" 0
hasl "  new content" "$OUT" "stale-one:fresh"
eq "  one fetch" "$(nfetch stale-one)" 1
eq "the clone's HEAD, branch refs, index and working tree are byte-identical after the fetch" "$(snap "$ROOT/stale-one")" "$S0"
eq "  while origin/HEAD moved ahead of the local branch" "$("$REAL_GIT" -C "$ROOT/stale-one" rev-list --count master..origin/master)" 1
STAMP="$XDG_CACHE_HOME/claude-bin/repo-peek/$(python3 -c 'import hashlib,os,sys; print(hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest())' "$ROOT/stale-one")"
if [ -f "$STAMP" ]; then ok "the fetch left a stamp named by the sha256 of the clone's path"; else bad "stamp file" "$(ls "$XDG_CACHE_HOME/claude-bin/repo-peek")"; fi
eq "  the stamp directory is mode 700" "$(mode_of "$XDG_CACHE_HOME/claude-bin/repo-peek")" 700
sc stale-one third.txt $'third\n' "third" 2020-01-12T10:00:00Z
run stale-one -- cat third.txt
rc_is "a second run inside 10 minutes does not fetch (the third commit is not visible)" "$RC" 2
eq "  still one fetch" "$(nfetch stale-one)" 1
touch -t 200001010000 "$STAMP"
run stale-one -- cat third.txt
rc_is "an expired stamp fetches again: exit 0" "$RC" 0
eq "  two fetches in all" "$(nfetch stale-one)" 2
eq "  the stamp was renewed (a run right after does not fetch)" "$(run stale-one -- head; nfetch stale-one)" 2
rm -rf "$XDG_CACHE_HOME"
FETCH_FAIL=1 run stale-one -- cat old.txt
rc_is "a failed fetch still reads the existing ref: exit 0" "$RC" 0
hasl "  content printed" "$OUT" "stale-one:old"
hasl "  WARN on stderr" "$ERR" "WARN stale-one: fetch failed, reading existing origin/HEAD"
hasl "  followed by git's own first error line" "$ERR" "  git: fatal: simulated fetch failure"
run stale-one -- cat old.txt
eq "  a failed fetch leaves no stamp: the next run fetches" "$(nfetch stale-one)" 4
rm -rf "$XDG_CACHE_HOME"; : > "$WORK/fetch.log"
FETCH_SLEEP=1 run m-main wor-alpha m-nohead-main wor-beta -- head
rc_is "four repos fetched" "$RC" 0
eq "  each fetched once" "$(cat "$WORK/fetch.log" | wc -l | tr -d ' ')" 4
t0=$(date +%s); rm -rf "$XDG_CACHE_HOME"; FETCH_SLEEP=1 run m-main wor-alpha m-nohead-main wor-beta -- head; t1=$(date +%s)
if [ $((t1 - t0)) -le 2 ]; then ok "  in parallel (four 1s fetches took $((t1 - t0))s)"; else bad "  fetches ran in parallel" "$((t1 - t0))s"; fi
eq "  and print in input order" "$(printf '%s\n' "$OUT" | grep '^== ' | awk '{print $2}' | tr '\n' ' ')" "m-main wor-alpha m-nohead-main wor-beta "

# ---- grep and the test-path exclusion --------------------------------------------------------------------
run --no-fetch wor-alpha -- grep needle
rc_is "grep: exit 0" "$RC" 0
hasl "  repo:path:line:text, no ref prefix" "$OUT" "wor-alpha:src/main/Real.java:1:needle one"
hasl "  second match" "$OUT" "wor-alpha:src/main/Real.java:2:needle two"
eq "  only the two real lines, every test path excluded" "$(body | wc -l | tr -d ' ')" 2
for f in src/test/java/A.java foo.test.ts __tests__/x.ts FooTest.java x.spec.ts; do
  reject "  excluded: $f" "$OUT" "$f"
done
run --no-fetch wor-alpha -- grep needle --tests
for f in src/test/java/A.java foo.test.ts __tests__/x.ts FooTest.java x.spec.ts; do
  hasl "  --tests includes $f" "$OUT" "wor-alpha:$f:1:needle t"
done
eq "  seven lines with --tests" "$(body | wc -l | tr -d ' ')" 7
run --no-fetch wor-alpha -- grep needle src/test
rc_is "an explicit pathspec inside the excluded tree finds nothing without --tests: exit 1" "$RC" 1
expect "  and the hint names --tests" "$ERR" '--tests'
run --no-fetch wor-alpha -- grep needle src/main
eq "pathspec limits the search" "$(body | wc -l | tr -d ' ')" 2
run --no-fetch wor-alpha -- grep needle -i
hasl "-i: case-insensitive match" "$OUT" "wor-alpha:src/main/Case.txt:1:NEEDLE caps"
run --no-fetch wor-alpha -- grep needle
nol "  without -i it is not found" "$OUT" "wor-alpha:src/main/Case.txt:1:NEEDLE caps"
run --no-fetch wor-alpha -- grep 'a.b(c)' -F
hasl "-F: a literal string" "$OUT" "wor-alpha:src/main/F.txt:1:a.b(c)"
eq "  matches only the literal" "$(body | wc -l | tr -d ' ')" 1
run --no-fetch wor-alpha -- grep 'a.b(c)'
hasl "default is a regex: a.b(c) matches axbc" "$OUT" "wor-alpha:src/main/G.txt:1:axbc"
run --no-fetch wor-alpha -- grep bulk-m many.txt --max 2
eq "--max 2 keeps two lines and a note" "$(body | wc -l | tr -d ' ')" 3
hasl "  truncation note" "$OUT" "wor-alpha:… truncated (3 more)"
run --no-fetch wor-alpha -- grep bulk-m many.txt
eq "default --max does not truncate five matches" "$(body | wc -l | tr -d ' ')" 5
run --no-fetch wor-alpha wor-beta -- grep 'zzz-nothing'
rc_is "grep with no match anywhere: exit 1" "$RC" 1
eq "  headers still print for both" "$(printf '%s\n' "$OUT" | grep -c '^== ')" 2
run --no-fetch wor-alpha wor-beta -- grep 'beta'
rc_is "a match in one repo of two: exit 0" "$RC" 0
run --no-fetch wor-alpha nowhere-repo-x -- grep zzz-nothing
rc_is "no match plus an unreadable repo: exit 2 not 1" "$RC" 2

# ---- cat -------------------------------------------------------------------------------------------------------
run --no-fetch wor-alpha -- cat README.md
eq "cat prints every line prefixed with the repo" "$(body | tr '\n' ' ')" "wor-alpha:line1 wor-alpha:line2 wor-alpha:line3 wor-alpha:line4 wor-alpha:line5 "
run --no-fetch wor-alpha -- cat README.md:2-3
eq "cat with a range numbers the lines" "$(body | tr '\n' ' ')" "wor-alpha:2| line2 wor-alpha:3| line3 "
run --no-fetch wor-alpha -- cat README.md:4-99
eq "an END past the end is clamped" "$(body | tr '\n' ' ')" "wor-alpha:4| line4 wor-alpha:5| line5 "
run --no-fetch wor-alpha -- cat README.md:6-8
rc_is "a START past the end: UNREADABLE, exit 2" "$RC" 2
expect "  names the length" "$OUT" 'UNREADABLE README.md: range 6-8 is beyond the end of the file \(5 lines\)'
run --no-fetch wor-alpha -- cat README.md:3
eq "a single line number" "$(body)" "wor-alpha:3| line3"
run --no-fetch wor-alpha -- cat nope.txt
rc_is "a missing file: exit 2" "$RC" 2
expect "  names it" "$OUT" 'UNREADABLE nope.txt not found at origin/HEAD'
run --no-fetch wor-alpha -- cat src
rc_is "a directory is not a file: exit 2" "$RC" 2
expect "  says tree" "$OUT" 'src is a tree, not a file'
for r in README.md:3-2 README.md:0-2 README.md:0 README.md:-3 README.md:3-; do
  run --no-fetch wor-alpha -- cat "$r"
  rc_is "bad range $r: exit 3" "$RC" 3
done

# ---- tree ----------------------------------------------------------------------------------------------------------
run --no-fetch wor-alpha -- tree
expect "tree lists every file" "$OUT" '^wor-alpha:src/main/Real.java$'
run --no-fetch wor-alpha -- tree src/main
eq "tree PREFIX lists the files under it" "$(body | tr '\n' ' ')" "wor-alpha:src/main/Case.txt wor-alpha:src/main/F.txt wor-alpha:src/main/G.txt wor-alpha:src/main/Real.java wor-alpha:src/main/more.txt "
run --no-fetch wor-alpha -- tree --depth 1
eq "tree --depth 1: top-level files and directories" "$(body | tr '\n' ' ')" "wor-alpha:FooTest.java wor-alpha:README.md wor-alpha:__tests__/ wor-alpha:foo.test.ts wor-alpha:many.txt wor-alpha:src/ wor-alpha:x.spec.ts "
run --no-fetch wor-alpha -- tree src --depth 1
eq "tree PREFIX --depth 1 counts below the prefix" "$(body | tr '\n' ' ')" "wor-alpha:src/main/ wor-alpha:src/test/ "
run --no-fetch wor-alpha -- tree src --depth 2
expect "tree PREFIX --depth 2" "$(body | tr '\n' ' ')" 'wor-alpha:src/main/Case.txt .*wor-alpha:src/test/java/ $'
run --no-fetch wor-alpha -- tree nothing/here
rc_is "a prefix with no entries is an answer, not an error: exit 0" "$RC" 0
expect "  says so" "$OUT" '^wor-alpha:\(no entries under nothing/here\)$'

# ---- log -------------------------------------------------------------------------------------------------------------
run --no-fetch wor-alpha -- log
eq "log: three commits, newest first" "$(body | sed 's/^wor-alpha:[0-9a-f]\{7\} //' | tr '\n' '|')" "2020-03-10 Ann touch real|2020-02-10 Bob tests and fixtures|2020-01-11 Ann add real|2020-01-10 Ann init|"
run --no-fetch wor-alpha -- log -n 2
eq "log -n 2" "$(body | wc -l | tr -d ' ')" 2
run --no-fetch wor-alpha -- log --path src/main/Real.java
eq "log --path" "$(body | sed 's/^wor-alpha:[0-9a-f]\{7\} //' | tr '\n' '|')" "2020-03-10 Ann touch real|2020-01-11 Ann add real|"
run --no-fetch wor-alpha -- log --since 2020-02-01
eq "log --since <date>" "$(body | sed 's/^wor-alpha:[0-9a-f]\{7\} //' | tr '\n' '|')" "2020-03-10 Ann touch real|2020-02-10 Bob tests and fixtures|"
run --no-fetch wor-alpha -- log --since 30d
rc_is "log --since 30d: exit 0" "$RC" 0
eq "  nothing in the last 30 days of an old fixture" "$(body | wc -l | tr -d ' ')" 0
run --no-fetch wor-alpha -- log --since yesterday
rc_is "a bad --since: exit 3" "$RC" 3

# ---- prefix expansion --------------------------------------------------------------------------------------------------
run --no-fetch wor- -- head
eq "wor- expands to the two clones, sorted; the plain directory and the file are ignored" "$(printf '%s\n' "$OUT" | grep '^== ' | awk '{print $2}' | tr '\n' ' ')" "wor-alpha wor-beta "
run --no-fetch 'wor*' -- head
eq "wor* is the same" "$(printf '%s\n' "$OUT" | grep -c '^== ')" 2
run --no-fetch nope- -- head
rc_is "a prefix with no clone: exit 3" "$RC" 3
expect "  names the prefix" "$ERR" "'nope-'"
run --no-fetch wor-alpha wor- wor-alpha -- head
eq "a repo named twice, or by name and prefix, prints once" "$(printf '%s\n' "$OUT" | grep -c '^== wor-alpha ')" 1
run --no-fetch acme/wid- -- head
rc_is "owner/prefix needs a matching origin owner: no match is exit 3" "$RC" 3
run --no-fetch 'acme/wid*' -- head
rc_is "owner/prefix* with a matching clone: exit 0" "$RC" 0
expect "  the clone is used" "$OUT" '^== widgets @ '

# ---- -C, REPO_PEEK_ROOT, ~/git ------------------------------------------------------------------------------------------
mkdir -p "$WORK/root2"; "$REAL_GIT" clone -q "$ORIG/m-main.git" "$WORK/root2/only-here"
run --no-fetch -C "$WORK/root2" only-here -- cat f.txt
hasl "-C beats REPO_PEEK_ROOT" "$OUT" "only-here:on main"
ln -s "$ROOT" "$HOME/git"
OUT=$(cd "$WORK" && env -u REPO_PEEK_ROOT "$PEEK" --no-fetch m-main -- cat f.txt 2>&1); RC=$?
hasl "with neither, ~/git is the root" "$OUT" "m-main:on main"

# ---- owner/name ------------------------------------------------------------------------------------------------------------
run --no-fetch acme/widgets -- cat README.md
rc_is "owner/name whose clone has that origin: exit 0" "$RC" 0
expect "  read from the clone, no [remote]" "$(printf '%s\n' "$OUT" | head -1)" '^== acme/widgets @ [0-9a-f]{7} \(origin/HEAD\)$'
hasl "  content" "$OUT" "acme/widgets:widgets readme"
run --no-fetch acme/other -- cat README.md
rc_is "owner/name whose clone has a different origin goes to GitHub (no fixture: UNREADABLE)" "$RC" 2
expect "  [remote] and gh's own error" "$OUT" '^== acme/other UNREADABLE gh: HTTP 404.* \[remote\]$'
eq "  and gh was asked for acme/other, not globex/other" "$(grep -c 'repos/acme/other' "$STUB_DIR/calls.log")" 1
run --no-fetch globex/other -- cat README.md
expect "the right owner picks the clone" "$OUT" '^== globex/other @ '

# ---- remote (no clone) ----------------------------------------------------------------------------------------------------------
new_world() {  # writes the fixture world for acme/remote-a and a few failing repos
  STUB_DIR="$WORK/gh-$1"; mkdir -p "$STUB_DIR"; export STUB_DIR
  python3 - "$STUB_DIR" <<'PY'
import base64, json, sys
w = {}
def ok(argv, out): w[argv] = {"out": out}
def fail(argv, err, rc=1): w[argv] = {"rc": rc, "err": err}
def b64(s): return base64.encodebytes(s.encode()).decode()
def file(path, text): ok(f"api repos/acme/remote-a/contents/{path}?ref={SHA}", json.dumps({"type": "file", "encoding": "base64", "content": b64(text)}))
SHA = "abcdef0123456789abcdef0123456789abcdef01"
R = "acme/remote-a"
ok(f"api repos/{R} --jq .default_branch", "main\n")
ok(f"api repos/{R}/commits/main", json.dumps({"sha": SHA, "commit": {"committer": {"date": "2021-04-05T06:07:08Z"}}}))
ok(f"api repos/{R}/commits/dev", json.dumps({"sha": SHA, "commit": {"committer": {"date": "2021-04-05T06:07:08Z"}}}))
file("README.md", "r1\nr2\nr3\nr4\n")
file("schemas/s.json", json.dumps({"type": "object", "required": ["a"], "properties": {"a": {"type": "string"}, "o": {"$ref": "o.json#/defs/x"}, "self": {"$ref": "#"}}}))
file("schemas/o.json", json.dumps({"defs": {"x": {"type": "object", "required": ["q"], "properties": {"q": {"type": "integer"}}}}}))
file("schemas/bad.json", "{nope")
file("schemas/refs.json", json.dumps({"type": "object", "properties": {"ok": {"type": "string"}, "bad": {"$ref": "bad.json"}, "dir": {"$ref": "d"}}}))
ok(f"api repos/{R}/contents/schemas/d?ref={SHA}", json.dumps([{"type": "file", "name": "x.json"}]))
fail(f"api repos/{R}/contents/missing.txt?ref={SHA}", "gh: HTTP 404: Not Found")
ok(f"api repos/{R}/git/trees/{SHA}?recursive=1", json.dumps({"truncated": False, "tree": [
    {"path": "README.md", "type": "blob"}, {"path": "src", "type": "tree"}, {"path": "src/a.txt", "type": "blob"},
    {"path": "src/deep/b.txt", "type": "blob"}, {"path": "docs/c.md", "type": "blob"}]}))
ok(f"search code needle --repo {R} --json path,textMatches --limit 100", json.dumps([
    {"path": "src/main/Real.java", "textMatches": [{"fragment": "line a\nthe needle here\nline c", "matches": [{"text": "needle"}]}]},
    {"path": "src/test/java/A.java", "textMatches": [{"fragment": "needle in a test", "matches": [{"text": "needle"}]}]},
    {"path": "x.spec.ts", "textMatches": [{"fragment": "needle spec", "matches": [{"text": "needle"}]}]},
    {"path": "src/IntegrationTests/y.ts", "textMatches": [{"fragment": "needle cap", "matches": [{"text": "needle"}]}]}]))
commits = [{"sha": "1" * 40, "commit": {"author": {"name": "Zed", "date": "2021-03-02T00:00:00Z"}, "message": "second\n\nbody"}},
           {"sha": "2" * 40, "commit": {"author": {"name": "Yan", "date": "2021-02-01T00:00:00Z"}, "message": "first"}}]
ok(f"api repos/{R}/commits?sha={SHA}&per_page=20", json.dumps(commits))
ok(f"api repos/{R}/commits?sha={SHA}&per_page=1", json.dumps(commits))
ok(f"api repos/{R}/commits?sha={SHA}&per_page=100", json.dumps(commits))
ok(f"api repos/{R}/commits?sha={SHA}&per_page=20&path=src%2Fa.txt", json.dumps(commits[1:]))
fail("api repos/fullbay/broken --jq .default_branch", "gh: HTTP 500: Server Error")
open(sys.argv[1] + "/world.json", "w").write(json.dumps(w))
PY
}
new_world remote
run --no-fetch acme/remote-a -- cat README.md
rc_is "remote cat: exit 0" "$RC" 0
eq "  header marks [remote], gives the sha and the default branch" "$(printf '%s\n' "$OUT" | head -1)" "== acme/remote-a @ abcdef0 (main) [remote]"
eq "  base64 decoded, prefixed" "$(body | tr '\n' ' ')" "acme/remote-a:r1 acme/remote-a:r2 acme/remote-a:r3 acme/remote-a:r4 "
if grep -q 'api repos/acme/remote-a --jq .default_branch' "$STUB_DIR/calls.log"; then
  ok "  the default branch came from the repo API"
else
  bad "  default branch lookup" "$(cat "$STUB_DIR/calls.log")"
fi
run --no-fetch acme/remote-a -- cat README.md:2-3
eq "remote cat with a range" "$(body | tr '\n' ' ')" "acme/remote-a:2| r2 acme/remote-a:3| r3 "
run --no-fetch acme/remote-a -- cat missing.txt
rc_is "remote cat of a missing file: exit 2" "$RC" 2
expect "  not found at the branch" "$OUT" 'UNREADABLE missing.txt not found at main \[remote\]$'
run --no-fetch --ref origin/dev acme/remote-a -- head
expect "--ref origin/dev reads branch dev through the API" "$(printf '%s\n' "$OUT" | head -1)" '\(dev\) \[remote\]$'
run --no-fetch acme/remote-a -- head
eq "remote head" "$(body | tr '\n' ' ')" "acme/remote-a:branch: main acme/remote-a:sha: abcdef0123456789abcdef0123456789abcdef01 acme/remote-a:date: 2021-04-05T06:07:08Z "
run --no-fetch acme/remote-a -- tree
eq "remote tree: blobs only" "$(body | tr '\n' ' ')" "acme/remote-a:README.md acme/remote-a:src/a.txt acme/remote-a:src/deep/b.txt acme/remote-a:docs/c.md "
run --no-fetch acme/remote-a -- tree src --depth 1
eq "remote tree PREFIX --depth" "$(body | tr '\n' ' ')" "acme/remote-a:src/a.txt acme/remote-a:src/deep/ "
run --no-fetch acme/remote-a -- grep needle
rc_is "remote grep: exit 0" "$RC" 0
expect "  header carries the remote-search note" "$(printf '%s\n' "$OUT" | head -1)" '\[remote\] \(remote search: literal terms, default branch only\)$'
eq "  the match line (no line number), tests excluded" "$(body)" "acme/remote-a:src/main/Real.java:-:the needle here"
run --no-fetch --json acme/remote-a -- grep needle
eq "  and --json carries it in notes" "$(jq_ "d['notes']")" "['(remote search: literal terms, default branch only)']"
run --no-fetch acme/remote-a -- grep needle --max 150 -i
expect "  --max above 100 and -i add their own notes to the header" "$(printf '%s\n' "$OUT" | head -1)" '\(remote search: literal terms, default branch only\) \(remote search returns at most 100 results; --max 150 cannot be met\) \(remote search ignores -i and -F\)$'
run --no-fetch --json acme/remote-a -- grep needle -F
eq "  -F too, and the notes list has each one" "$(jq_ "d['notes']")" "['(remote search: literal terms, default branch only)', '(remote search ignores -i and -F)']"
run --no-fetch acme/remote-a -- grep needle --max 100
reject "  --max 100 is within the limit: no note about it" "$OUT" 'cannot be met'
run --no-fetch acme/remote-a -- grep needle --tests
eq "  --tests keeps the test paths (including a capitalised Tests directory)" "$(body | wc -l | tr -d ' ')" 4
run --no-fetch acme/remote-a -- grep needle src/main
eq "  a pathspec filters by path prefix" "$(body | wc -l | tr -d ' ')" 1
run --no-fetch acme/remote-a -- grep zzz
rc_is "  remote grep, nothing found, no fixture answers 404: exit 2" "$RC" 2
run --no-fetch acme/remote-a -- log
eq "remote log" "$(body | tr '\n' '|')" "acme/remote-a:1111111 2021-03-02 Zed second|acme/remote-a:2222222 2021-02-01 Yan first|"
run --no-fetch acme/remote-a -- log -n 1
eq "remote log -n 1 caps the answer" "$(body | wc -l | tr -d ' ')" 1
run --no-fetch --json acme/remote-a -- log -n 150
eq "remote log -n above 100 says it is capped, in notes" "$(jq_ "d['notes']")" "['(remote log returns at most 100 commits; -n 150 cannot be met)']"
run --no-fetch acme/remote-a -- log -n 150
expect "  and in the header" "$(printf '%s\n' "$OUT" | head -1)" '\[remote\] \(remote log returns at most 100 commits; -n 150 cannot be met\)$'
run --no-fetch acme/remote-a -- log --path src/a.txt
eq "remote log --path" "$(body)" "acme/remote-a:2222222 2021-02-01 Yan first"
run --no-fetch acme/remote-a -- schema schemas/s.json
eq "remote schema (relative-file ref and a cycle)" "$(body | tr '\n' '|')" "acme/remote-a:a${T}string${T}yes|acme/remote-a:o${T}object${T}no|acme/remote-a:o.q${T}integer${T}yes|acme/remote-a:self${T}(cycle → #)${T}no|"
run --no-fetch acme/remote-a -- schema schemas/bad.json
rc_is "remote schema with bad JSON: exit 2" "$RC" 2
expect "  carries the parse error" "$OUT" 'UNREADABLE schemas/bad.json: invalid JSON \(.*\) \[remote\]$'
run --no-fetch acme/remote-a -- schema schemas/refs.json
rc_is "remote schema whose \$refs are invalid JSON and a directory: exit 0" "$RC" 0
eq "  unresolved rows, the sibling stays" "$(body | sed "s/^acme\/remote-a://; s/(Expecting [^()]*([^()]*))/(PARSE ERROR)/" | tr '\n' '|')" "ok${T}string${T}no|bad${T}(unresolved → bad.json: schemas/bad.json: invalid JSON (PARSE ERROR))${T}no|dir${T}(unresolved → d: schemas/d is a directory, not a file)${T}no|"
run --no-fetch wor-beta fullbay/broken acme/remote-a -- cat README.md
rc_is "a gh failure makes that repo UNREADABLE: exit 2" "$RC" 2
hasl "  with gh's first error line" "$OUT" "== fullbay/broken UNREADABLE gh: HTTP 500: Server Error [remote]"
hasl "  the clone before it still prints" "$OUT" "wor-beta:beta master"
hasl "  and the remote after it" "$OUT" "acme/remote-a:r1"
reject "remote reads, trees and logs ask for the resolved sha, never the branch name" "$(cat "$STUB_DIR/calls.log")" 'ref=main|trees/main|sha=main'
: > "$STUB_DIR/calls.log"
run --no-fetch ghostly apex architecture-foo -- head
for want in "repos/fullbay/ghostly " "repos/fb-peo-apex/apex " "repos/fb-architecture/architecture-foo "; do
  if grep -q -- "$want" "$STUB_DIR/calls.log"; then
    ok "bare name with no clone: asked gh for ${want% }"
  else
    bad "owner mapping ${want% }" "$(cat "$STUB_DIR/calls.log")"
  fi
done
reject "gh was only ever asked read-only questions (the fake exits 99 on a write flag)" "$ERR$OUT" 'write-looking'
run --no-fetch wor-notrepo -- head
rc_is "a plain directory with the repo's name is not a repo, not a GitHub fallback: exit 2" "$RC" 2
expect "  says so" "$OUT" '^== wor-notrepo UNREADABLE .*wor-notrepo is not a git repository$'

# ---- schema --------------------------------------------------------------------------------------------------------------------------
run --no-fetch sch-one -- schema schemas/main.json
rc_is "schema: exit 0" "$RC" 0
cat > "$WORK/expect.txt" <<EOF
sch-one:id${T}string${T}yes
sch-one:name${T}string${T}yes
sch-one:tags${T}array${T}no
sch-one:tags[]${T}string${T}-
sch-one:address${T}object${T}yes
sch-one:address.street${T}string${T}yes
sch-one:address.geo${T}object${T}no
sch-one:address.geo.lat${T}number${T}no
sch-one:contacts${T}array${T}no
sch-one:contacts[]${T}object${T}-
sch-one:contacts[].email${T}string${T}yes
sch-one:meta${T}object${T}no
sch-one:meta.*${T}integer${T}-
sch-one:owner${T}object${T}no
sch-one:owner.pid${T}string${T}yes
sch-one:owner.main${T}object${T}no
sch-one:owner.main.email${T}string${T}yes
sch-one:owner.boss${T}(cycle → #/defs/person)${T}no
sch-one:node${T}object${T}no
sch-one:node.value${T}string${T}no
sch-one:node.next${T}(cycle → #/definitions/node)${T}no
sch-one:kind${T}string|number${T}no
sch-one:extra${T}object${T}no
sch-one:extra.b1${T}string${T}yes
sch-one:extra.z${T}boolean${T}yes
sch-one:pay${T}object${T}no
sch-one:pay.card${T}string${T}yes|
sch-one:pay.iban${T}string${T}no|
sch-one:esc${T}string${T}no
sch-one:bad${T}(unresolved → #/definitions/nope: /definitions/nope not found in schemas/main.json)${T}no
EOF
eq "the whole flattened schema (properties, items, additionalProperties, allOf, anyOf, oneOf, local and relative refs, ~1, cycle, unresolved)" "$(body)" "$(cat "$WORK/expect.txt")"
run --no-fetch sch-one -- schema schemas/main.json --required
eq "--required: only the required rows" "$(body | sed "s/^sch-one://; s/${T}.*//" | tr '\n' ' ')" "id name address address.street contacts[].email owner.pid owner.main.email extra.b1 extra.z "
reject "  and no row that is not required" "$OUT" "${T}no"
run --no-fetch sch-one -- schema schemas/self.json
eq "a \$ref back to the root is a cycle (and tuple items are indexed)" "$(body)" "sch-one:child${T}(cycle → #)${T}no
sch-one:list${T}array${T}no
sch-one:list[0]${T}string${T}-
sch-one:list[1]${T}integer${T}-"
run --no-fetch sch-one -- schema schemas/broken.json
rc_is "invalid JSON: UNREADABLE, exit 2" "$RC" 2
expect "  with the parse error" "$OUT" '^== sch-one UNREADABLE schemas/broken.json: invalid JSON \(.+\)$'
run --no-fetch sch-one wor-beta -- schema schemas/main.json
rc_is "a schema path missing in one repo: exit 2" "$RC" 2
expect "  UNREADABLE for that repo" "$OUT" '^== wor-beta UNREADABLE schemas/main.json not found at origin/HEAD'
expect "  the other still prints" "$OUT" '^sch-one:id'

# ---- head ---------------------------------------------------------------------------------------------------------------------------
new_repo hd-one master
sc hd-one README.md $'one\n' init 2020-01-10T10:00:00Z
clone hd-one
printf 'local\n' > "$ROOT/hd-one/local.txt"
"$REAL_GIT" -C "$ROOT/hd-one" add local.txt
GIT_AUTHOR_DATE=2020-01-11T10:00:00Z GIT_COMMITTER_DATE=2020-01-11T10:00:00Z "$REAL_GIT" -C "$ROOT/hd-one" commit -q -m "local only"
sc hd-one two.txt $'two\n' "upstream" 2020-01-12T10:00:00Z
sc hd-one three.txt $'three\n' "upstream 2" 2020-01-13T10:00:00Z
run hd-one -- head
hasl "head: a clean clone on its default branch" "$OUT" "hd-one:local master: behind 2, ahead 1"
hasl "  checked out" "$OUT" "hd-one:checked-out: master"
hasl "  clean" "$OUT" "hd-one:dirty: no"
expect "  ref commit date from origin/HEAD" "$OUT" '^hd-one:date: 2020-01-13T10:00:00(Z|\+00:00)$'
"$REAL_GIT" -C "$ROOT/hd-one" checkout -q -b topic
printf 'changed\n' >> "$ROOT/hd-one/README.md"
S1=$(snap "$ROOT/hd-one")
run hd-one -- head
hasl "head on another branch with a modified file" "$OUT" "hd-one:checked-out: topic"
hasl "  dirty" "$OUT" "hd-one:dirty: yes"
hasl "  drift is about the local default branch" "$OUT" "hd-one:local master: behind 2, ahead 1"
eq "  head leaves HEAD, refs, index and the working tree alone, even when dirty" "$(snap "$ROOT/hd-one")" "$S1"

# ---- --json ------------------------------------------------------------------------------------------------------------------------------
run --no-fetch --json wor-alpha acme/remote-a wor-beta -- grep needle
rc_is "--json: exit 0" "$RC" 0
eq "  one JSON object per repo per line" "$(printf '%s\n' "$OUT" | python3 -c 'import json,sys; print(len([json.loads(l) for l in sys.stdin]))')" 3
eq "  keys" "$(jq_ 'sorted(d)')" "['error', 'matches', 'notes', 'op', 'ref', 'remote', 'repo', 'sha']"
eq "  clone values" "$(jq_ "(d['repo'], d['op'], d['ref'], d['remote'], d['error'], len(d['sha']), d['matches'][0])")" "('wor-alpha', 'grep', 'origin/HEAD', False, None, 40, {'path': 'src/main/Real.java', 'line': 1, 'text': 'needle one'})"
eq "  remote values (no line number, the branch as ref)" "$(printf '%s\n' "$OUT" | sed -n 2p | python3 -c 'import json,sys; d=json.loads(sys.stdin.readline()); print((d["remote"], d["ref"], d["matches"][0]["line"]))')" "(True, 'main', None)"
run --no-fetch --json wor-alpha fullbay/broken -- log -n 1
rc_is "--json with an unreadable repo: exit 2" "$RC" 2
eq "  its error is in the object" "$(printf '%s\n' "$OUT" | sed -n 2p | python3 -c 'import json,sys; d=json.loads(sys.stdin.readline()); print((d["error"], d["entries"], d["remote"]))')" "('gh: HTTP 500: Server Error', [], True)"
run --no-fetch --json wor-alpha -- log -n 1
eq "  log entries" "$(jq_ "(sorted(d['entries'][0]), d['entries'][0]['subject'])")" "(['author', 'date', 'sha', 'short', 'subject'], 'touch real')"
run --no-fetch --json sch-one -- schema schemas/self.json
eq "  schema fields" "$(jq_ "d['fields'][0]")" "{'path': 'child', 'type': '(cycle → #)', 'required': 'no'}"
run --no-fetch --json wor-alpha -- head
eq "  head fields" "$(jq_ "(d['fields']['default_branch'], d['fields']['behind'], d['fields']['dirty'])")" "('main', 0, False)"
run --no-fetch --json wor-alpha -- tree --depth 1
eq "  tree entries" "$(jq_ "d['entries'][:2]")" "['FooTest.java', 'README.md']"
run --no-fetch --json wor-alpha -- cat README.md:1-2
eq "  cat lines" "$(jq_ "d['lines']")" "['1| line1', '2| line2']"

# ---- schema cycles through allOf / anyOf / oneOf, rows and depth caps ----------------------------------------------------------------------
run --no-fetch sch-one -- schema schemas/cyc-allof.json
rc_is "allOf-wrapped self reference: exit 0, not UNREADABLE" "$RC" 0
eq "  rows and a cycle row" "$(body)" "sch-one:a${T}object${T}no
sch-one:a.b${T}any${T}no
sch-one:a.b${T}(cycle → #/definitions/X)${T}no"
reject "  the depth-limit guard did not have to fire" "$OUT" 'depth limit'
run --no-fetch sch-one -- schema schemas/cyc-nullable.json
rc_is "nullable recursive type (anyOf with null), not reached through a root \$ref: exit 0" "$RC" 0
eq "  rows and a cycle row" "$(body)" "sch-one:next${T}object|null${T}no
sch-one:next.val${T}string${T}no|
sch-one:next.next${T}any|null${T}no|
sch-one:next.next${T}(cycle → #/definitions/N)${T}no|"
reject "  the depth-limit guard did not have to fire" "$OUT" 'depth limit'
run --no-fetch sch-one -- schema schemas/cyc-mutual.json
rc_is "oneOf mutual recursion A -> B -> A: exit 0" "$RC" 0
eq "  rows and a cycle row" "$(body)" "sch-one:a${T}object|null${T}no
sch-one:a.b${T}object|null${T}no|
sch-one:a.b.a${T}any|null${T}no|
sch-one:a.b.a${T}(cycle → #/definitions/A)${T}no|"
reject "  the depth-limit guard did not have to fire" "$OUT" 'depth limit'
run --no-fetch sch-one -- schema schemas/cyc-rel-a.json
rc_is "the same through a relative-file \$ref: exit 0" "$RC" 0
eq "  rows and a cycle row (the recursive definition lives in the other file)" "$(body)" "sch-one:b${T}object|null${T}no
sch-one:b.c${T}any|null${T}no|
sch-one:b.c${T}(cycle → #/defs/B)${T}no|"
reject "  the depth-limit guard did not have to fire" "$OUT" 'depth limit'
run --no-fetch sch-one -- schema schemas/extends.json
eq "a property typed as a schema the node extends is not a cycle" "$(body)" "sch-one:ext${T}object${T}no
sch-one:ext.id${T}string${T}no
sch-one:ext.base${T}object${T}no
sch-one:ext.base.id${T}string${T}no"
run --no-fetch sch-one -- schema schemas/reqonly.json
eq "a name that is only in required is not dropped" "$(body)" "sch-one:y${T}string${T}no
sch-one:x${T}any${T}yes"
run --no-fetch sch-one -- schema schemas/diamond.json
rc_is "shared definitions that fan out exponentially: exit 0" "$RC" 0
eq "  capped at 5000 rows plus a note" "$(body | wc -l | tr -d ' ')" 5001
expect "  the last row says it was truncated" "$(printf '%s\n' "$OUT" | tail -1)" "^sch-one:\.${T}\(truncated: more than 5000 rows\)${T}-$"
run --no-fetch sch-one -- schema schemas/diamond.json --required
eq "--required keeps the truncation row (nothing else here is required)" "$(body)" "sch-one:.${T}(truncated: more than 5000 rows)${T}-"
run --no-fetch --json sch-one -- schema schemas/diamond.json --required
eq "  and --json says so in notes" "$(jq_ "d['notes']")" "['truncated: schema has more than 5000 rows']"
run --no-fetch sch-one -- schema schemas/deep.json
rc_is "a schema nested past the recursion limit: exit 0, not a traceback" "$RC" 0
expect "  a (depth limit) row marks where the walk stopped" "$OUT" "${T}\(depth limit\)${T}"
run --no-fetch sch-one -- schema schemas/deep.json --required
eq "--required keeps the depth-limit row" "$(body | cut -f2 | tr '\n' ' ')" "(depth limit) "
run --no-fetch --json sch-one -- schema schemas/deep.json --required
eq "  and --json says so in notes" "$(jq_ "d['notes']")" "['depth limit: part of the schema was not walked']"
run --no-fetch --json sch-one -- schema schemas/main.json
eq "a complete walk has no notes" "$(jq_ "d['notes']")" "[]"

# ---- review round 2: chains per definition, unreadable \$ref targets, dot names ------------------------------------------------------------
run --no-fetch sch-one -- schema schemas/extends2.json
rc_is "Ext extends Base and has a property typed Base, both with a \`parent\`: exit 0" "$RC" 0
eq "  no false cycle, and ext.parent.id is kept" "$(body)" "sch-one:ext${T}object${T}no
sch-one:ext.id${T}string${T}no
sch-one:ext.parent${T}object${T}no
sch-one:ext.parent.id${T}string${T}no
sch-one:ext.parent.parent${T}object${T}no"
reject "  nothing is reported as a cycle" "$OUT" 'cycle'
run --no-fetch sch-one -- schema schemas/refbad.json
rc_is "\$ref to invalid JSON, a binary file, a directory and a missing file: exit 0, the schema still prints" "$RC" 0
eq "  each is an unresolved row with its reason; the other properties stay" "$(body | sed "s/^sch-one://; s/(Expecting [^()]*([^()]*))/(PARSE ERROR)/" | tr '\n' '|')" "first${T}string${T}no|inv${T}(unresolved → ref-invalid.json: schemas/ref-invalid.json: invalid JSON (PARSE ERROR))${T}no|inv2${T}(unresolved → ref-invalid.json: schemas/ref-invalid.json: invalid JSON (PARSE ERROR))${T}no|bin${T}(unresolved → ref-binary.bin: schemas/ref-binary.bin is a binary file)${T}no|dir${T}(unresolved → subdir: schemas/subdir is a tree, not a file)${T}no|gone${T}(unresolved → nothere.json: schemas/nothere.json not found)${T}no|last${T}integer${T}no|"
run --no-fetch sch-one -- schema schemas/ref-invalid.json
rc_is "the MAIN file being invalid JSON is still UNREADABLE: exit 2" "$RC" 2
run --no-fetch sch-one -- schema schemas/ref-binary.bin
rc_is "  and so is a binary main file" "$RC" 2
expect "  says why" "$OUT" 'UNREADABLE schemas/ref-binary.bin is a binary file$'
run --no-fetch sch-one -- schema schemas/subdir
rc_is "  and a directory" "$RC" 2
run --no-fetch sch-one -- schema dotref.json
eq "a ref to ..dots.json resolves; ../outside.json and .. are outside the repository" "$(body | sed "s/^sch-one://" | tr '\n' '|')" "dots${T}string${T}no|out${T}(unresolved → ../outside.json: outside the repository)${T}no|up${T}(unresolved → ..: outside the repository)${T}no|"

# ---- review fixes: quoting, regex errors, test dirs, spec errors, dedupe -------------------------------------------------------------------
run --no-fetch tst-two -- grep 'needle cap'
eq "Tests/, IntegrationTests/ and MyTests/ directories are excluded by default" "$(body)" "tst-two:src/Real.ts:1:needle cap"
run --no-fetch tst-two -- grep 'needle cap' --tests
eq "  and --tests brings them back" "$(body | wc -l | tr -d ' ')" 4
run --no-fetch uni-one -- tree
eq "tree prints a non-ASCII name as is, not C-quoted" "$(body)" "uni-one:café.txt"
run --no-fetch uni-one -- grep needle
eq "grep prints a non-ASCII name as is" "$(body)" "uni-one:café.txt:1:needle cafe"
run --no-fetch uni-one -- cat "café.txt"
eq "  and the printed name round-trips into cat" "$(body)" "uni-one:needle cafe"
run --no-fetch uni-one wor-alpha -- grep 'nee(dle'
rc_is "an invalid regex is a usage error: exit 3" "$RC" 3
expect "  says so and names git's complaint" "$ERR" 'invalid regular expression: .*not balanced'
eq "  and prints no repo output" "$OUT" ""
run --no-fetch --json uni-one -- grep '[a'
rc_is "  also in --json mode" "$RC" 3
run --no-fetch uni-one -- grep 'nee(dle' -F
rc_is "  but -F takes the same text literally: no match, exit 1" "$RC" 1
: > "$WORK/env.log"
LC_ALL=de_DE.UTF-8 LANGUAGE=de run --no-fetch uni-one -- grep needle
eq "git grep runs with English messages whatever LC_ALL/LANGUAGE say (the regex-error check reads them)" "$(tail -1 "$WORK/env.log")" "LC_ALL=[unset] LC_CTYPE=[de_DE.UTF-8] LC_MESSAGES=[C] LANGUAGE=[unset]"
: > "$WORK/env.log"
LC_CTYPE=en_US.UTF-8 LANG=fr_FR.UTF-8 run --no-fetch uni-one -- grep needle
eq "  and without LC_ALL, the user's LC_CTYPE is left alone" "$(tail -1 "$WORK/env.log")" "LC_ALL=[unset] LC_CTYPE=[en_US.UTF-8] LC_MESSAGES=[C] LANGUAGE=[unset]"
if [ "$(id -u)" != 0 ]; then
  mkdir -p "$WORK/noaccess"; chmod 000 "$WORK/noaccess"
  run -C "$WORK/noaccess" x-  -- head
  chmod 755 "$WORK/noaccess"
  rc_is "an unreadable root: exit 2, not a traceback" "$RC" 2
  eq "  one line on stderr" "$(printf '%s\n' "$ERR" | wc -l | tr -d ' ')" 1
  expect "  naming the problem" "$ERR" '^repo-peek: .*Permission denied'
fi
rm -rf "$XDG_CACHE_HOME"; : > "$WORK/fetch.log"
run widgets acme/widgets -- head
eq "one clone named two ways prints once" "$(printf '%s\n' "$OUT" | grep -c '^== ')" 1
eq "  and is fetched once" "$(nfetch widgets)" 1
run --no-fetch ghostly-r fullbay/ghostly-r Fullbay/Ghostly-R -- head
eq "one GitHub repo named three ways is read once" "$(printf '%s\n' "$OUT" | grep -c '^== ')" 1
: > "$STUB_DIR/calls.log"
for spec in a/b/c /x acme/ acme/a..b/c 'acme/na me' 'acme/x?y=1' 'ac me/x' '..' 'acme/..' 'acme/*' 'acme/x*y' '-x*' 'x$'; do
  run --no-fetch "$spec" -- head
  rc_is "a repo spec '$spec' that is not [owner/]name: usage error, exit 3" "$RC" 3
done
expect "  the message names the spec and the allowed characters" "$ERR" "not a repo name: 'x\\$'.*letters, digits"
eq "  and gh was never asked" "$(wc -l < "$STUB_DIR/calls.log" | tr -d ' ')" 0
run --no-fetch 'wor-*' acme/remote-a wor-alpha my.repo_1 -- head
if [ "$RC" -ne 3 ]; then ok "valid specs (prefix, owner/name, bare name with . _ -) are not usage errors"; else bad "valid specs" "$ERR"; fi

# ---- usage -------------------------------------------------------------------------------------------------------------------------------
run wor-alpha head
rc_is "no --: exit 3" "$RC" 3
expect "  says what is missing" "$ERR" 'missing `--`'
run wor-alpha -- bogus
rc_is "unknown op: exit 3" "$RC" 3
expect "  names it" "$ERR" "unknown operation 'bogus'"
run -- head
rc_is "no repos: exit 3" "$RC" 3
run wor-alpha --
rc_is "no operation: exit 3" "$RC" 3
run wor-alpha -- grep
rc_is "grep without a pattern: exit 3" "$RC" 3
run wor-alpha -- log -n 0
rc_is "log -n 0: exit 3" "$RC" 3
run wor-alpha -- grep x --max 0
rc_is "--max 0: exit 3" "$RC" 3
run wor-alpha --frobnicate -- head
rc_is "an unknown option: exit 3" "$RC" 3
run wor-alpha -- cat
rc_is "cat without a path: exit 3" "$RC" 3
run -h
rc_is "-h: exit 0" "$RC" 0
expect "  prints usage" "$OUT" 'Usage: repo-peek'
eq "usage errors fetch nothing and print no header" "$(run --no-fetch wor-alpha -- bogus; printf '%s' "$OUT")" ""

# ---- read-only ---------------------------------------------------------------------------------------------------------------------------
S2=$(snap "$ROOT/wor-alpha")
rm -rf "$XDG_CACHE_HOME"
run wor-alpha -- grep needle
run wor-alpha -- cat README.md:1-2
run wor-alpha -- tree
run wor-alpha -- log
run wor-alpha -- head
eq "a fetching run of every op leaves the clone's HEAD, refs, index and working tree untouched" "$(snap "$ROOT/wor-alpha")" "$S2"
eq "  and git status stays clean" "$("$REAL_GIT" -C "$ROOT/wor-alpha" status --porcelain | wc -l | tr -d ' ')" 0

echo
echo "repo-peek: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
