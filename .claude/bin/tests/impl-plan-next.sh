#!/bin/bash
#
# Tests for impl-plan-next. The inputs are synthetic plan.json files built in a temp dir
# (just the fields the script reads: phases[].id, steps[].id/phase/title/status/stale/
# dependsOn/tickets/repos) and a fake git root of throwaway `git init` dirs, passed through
# IMPL_PLAN_NEXT_GIT_ROOT. Nothing touches the network, ~/git or ~/.claude/scratch/plans.
#
# IMPL_PLAN_NEXT_BIN points the suite at another copy of the script (the mutation probes
# run it against deliberately broken copies and expect failures).
#
# Usage: bin/tests/impl-plan-next.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NEXT="${IMPL_PLAN_NEXT_BIN:-$HERE/../impl-plan-next}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $(printf '%s' "$2" | head -c 600)"; }
has()    { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 (wanted '$3')" "$2"; fi; }
lacks()  { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 (did not want '$3')" "$2"; else ok "$1"; fi; }
rc_is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted exit $3)" "exit $2; stderr: $ERR"; fi; }
is()     { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted $3)" "$2"; fi; }

# plan FILE PHASES_JSON STEPS_JSON : write a plan document.
plan() { printf '{"phases": %s, "steps": %s}\n' "$2" "$3" > "$1"; }
# step ID PHASE STATUS [EXTRA_JSON_OBJECT] : one step object (extra keys are merged in).
step() {
  local extra=${4:-}
  [ -n "$extra" ] || extra='{}'
  jq -cn --arg id "$1" --arg ph "$2" --arg st "$3" --argjson x "$extra" \
    '{id: $id, phase: $ph, title: ("Step " + $id), status: $st, tickets: [], repos: []} + $x'
}
# steps STEP... : a JSON array from step objects.
steps() { printf '%s\n' "$@" | jq -cs .; }
PH1='[{"id":"p1","title":"One"}]'

run() {  # ARGS... -> OUT (stdout), ERR (stderr), RC; the git root is the fake one
  OUT=$(IMPL_PLAN_NEXT_GIT_ROOT="${ROOT:-$WORK/git}" "$NEXT" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}
# q EXPR : evaluate EXPR over the last output (JSON), print compact.
q() { printf '%s' "$OUT" | jq -c "$1" 2>&1; }

# ---- fake git root ------------------------------------------------------------------
mkdir -p "$WORK/git"
git init -q "$WORK/git/cloned-svc" || { echo "cannot create test repo"; exit 1; }
git init -q "$WORK/git/bar" || exit 1
mkdir -p "$WORK/git/plain-dir"            # a directory that is not a work tree

# ---- 1. dependencies and readiness --------------------------------------------------
plan "$WORK/nodeps.json" "$PH1" "$(steps \
  "$(step a p1 red)" \
  "$(step b p1 orange '{"dependsOn":null}')" \
  "$(step c p1 red '{"dependsOn":[]}')")"
run "$WORK/nodeps.json" --json
rc_is "no dependsOn / null / empty: exit 0" "$RC" 0
is "  all three are ready, in steps[] order" "$(q '[.ready[].id]')" '["a","b","c"]'
is "  nothing is blocked" "$(q '.blocked')" '[]'
is "  the output has exactly ready and blocked" "$(q 'keys')" '["blocked","ready"]'
is "  a ready step carries id,title,phase,status,tickets,repos" \
  "$(q '.ready[0] | keys')" '["id","phase","repos","status","tickets","title"]'

plan "$WORK/green.json" "$PH1" "$(steps \
  "$(step d1 p1 green)" \
  "$(step d2 p1 green '{"stale":false}')" \
  "$(step t p1 red '{"dependsOn":["d1","d2"]}')")"
run "$WORK/green.json" --json
is "all dependencies green and fresh: the step is ready (green steps themselves are not listed)" "$(q '[.ready[].id]')" '["t"]'
is "  and not blocked" "$(q '.blocked')" '[]'

plan "$WORK/yellow.json" "$PH1" "$(steps \
  "$(step d1 p1 green)" \
  "$(step d2 p1 yellow)" \
  "$(step t p1 red '{"dependsOn":["d1","d2"]}')")"
run "$WORK/yellow.json" --json
is "one dependency yellow: nothing is ready" "$(q '.ready')" '[]'
is "  the step is blocked, waiting only on the yellow dependency" "$(q '.blocked[0] | [.id, .waitingOn]')" '["t",[{"id":"d2","status":"yellow","stale":false}]]'
is "  selfStale is false" "$(q '.blocked[0].selfStale')" 'false'

plan "$WORK/stalegreen.json" "$PH1" "$(steps \
  "$(step d1 p1 green '{"stale":true}')" \
  "$(step t p1 orange '{"dependsOn":["d1"]}')")"
run "$WORK/stalegreen.json" --json
is "a stale green dependency blocks" "$(q '.ready')" '[]'
is "  and is reported as stale" "$(q '.blocked[0].waitingOn')" '[{"id":"d1","status":"green","stale":true}]'

plan "$WORK/stalecand.json" "$PH1" "$(steps \
  "$(step s1 p1 red '{"stale":true}')" \
  "$(step s2 p1 red)")"
run "$WORK/stalecand.json" --json
is "a stale candidate step is excluded from ready" "$(q '[.ready[].id]')" '["s2"]'
is "  it is listed as blocked with selfStale true and nothing it waits on" "$(q '.blocked | map([.id, .selfStale, .waitingOn])')" '[["s1",true,[]]]'

plan "$WORK/orange.json" "$PH1" "$(steps "$(step o p1 orange)")"
run "$WORK/orange.json" --json
is "an orange step is ready" "$(q '[.ready[] | [.id, .status]]')" '[["o","orange"]]'

plan "$WORK/notcand.json" "$PH1" "$(steps \
  "$(step y p1 yellow)" \
  "$(step g p1 green)" \
  "$(step r p1 red)")"
run "$WORK/notcand.json" --json
is "yellow and green steps are neither ready nor blocked" "$(q '[[.ready[].id], [.blocked[].id]]')" '[["r"],[]]'

plan "$WORK/nostatus.json" "$PH1" "$(steps \
  '{"id":"u","phase":"p1","title":"unscored"}' \
  "$(step t p1 red '{"dependsOn":["u"]}')")"
run "$WORK/nostatus.json" --json
rc_is "a dependency with no status: exit 0" "$RC" 0
is "  it blocks, with a null status" "$(q '.blocked[0].waitingOn')" '[{"id":"u","status":null,"stale":false}]'
has "  a stderr note says the plan is unscored" "$ERR" "no status"

# the fga-implementation shape: 9 is green with no deps, 10 depends on 8 and 9, 8 depends on 6
plan "$WORK/fga.json" '[{"id":"s1","title":"One"}]' "$(steps \
  "$(step 6 s1 orange)" \
  "$(step 8 s1 orange '{"dependsOn":["6"]}')" \
  "$(step 9 s1 green '{"dependsOn":null}')" \
  "$(step 10 s1 orange '{"dependsOn":["8","9"]}')")"
run "$WORK/fga.json" --json
is "fga shape: 10 waits only on 8 (9 is green)" "$(q '.blocked | map([.id, [.waitingOn[].id]])')" '[["8",["6"]],["10",["8"]]]'

# ---- 2. unknown dependsOn id -> exit 2 ----------------------------------------------
plan "$WORK/unknown.json" "$PH1" "$(steps \
  "$(step a p1 red)" \
  "$(step b p1 red '{"dependsOn":["a","ghost"]}')")"
run "$WORK/unknown.json" --json
rc_is "an unknown dependsOn id: exit 2" "$RC" 2
has "  names the step" "$ERR" "step b"
has "  names the id" "$ERR" "ghost"
is "  nothing on stdout" "$OUT" ""
plan "$WORK/unknown2.json" "$PH1" "$(steps \
  "$(step a p1 green '{"dependsOn":["nope"]}')" \
  "$(step b p1 red)")"
run "$WORK/unknown2.json" --json
rc_is "  also when the step with the bad id is not a candidate (green): exit 2" "$RC" 2
run "$WORK/unknown.json"
rc_is "  also in table mode: exit 2" "$RC" 2

# ---- 3. ordering --------------------------------------------------------------------
plan "$WORK/order.json" '[{"id":"p2","title":"Two"},{"id":"p1","title":"One"}]' "$(steps \
  "$(step s1 p1 red)" \
  "$(step s2 p2 red)" \
  "$(step s3 p1 red)" \
  "$(step s4 p2 orange)" \
  "$(step s5 zz red)" \
  "$(step s6 p1 red)" \
  "$(step s7 p2 red)")"
run "$WORK/order.json" --json
is "ready order: phase position in phases[] first, then steps[] position; an unknown phase last" \
  "$(q '[.ready[].id]')" '["s2","s4","s7","s1","s3","s6","s5"]'

plan "$WORK/order2.json" '[{"id":"p1","title":"One"},{"id":"p2","title":"Two"}]' "$(steps \
  "$(step z1 p2 red)" \
  "$(step a1 p1 red)" \
  "$(step z2 p1 red)")"
run "$WORK/order2.json" --json
is "a later step in an earlier phase comes before an earlier step in a later phase" "$(q '[.ready[].id]')" '["a1","z2","z1"]'

# ---- 4. blocked: contents and cap ---------------------------------------------------
plan "$WORK/blocked.json" '[{"id":"p2","title":"Two"},{"id":"p1","title":"One"}]' "$(steps \
  "$(step gate p1 yellow)" \
  "$(step b1 p1 red '{"dependsOn":["gate"]}')" \
  "$(step b2 p2 orange '{"dependsOn":["gate","b1"]}')" \
  "$(step b3 p1 red '{"dependsOn":["gate"]}')" \
  "$(step b4 p2 red '{"dependsOn":["gate"]}')" \
  "$(step b5 p1 red '{"dependsOn":["gate"]}')" \
  "$(step b6 p2 red '{"dependsOn":["gate"]}')" \
  "$(step b7 p1 red '{"dependsOn":["gate"]}')")"
run "$WORK/blocked.json" --json
rc_is "nothing ready: still exit 0" "$RC" 0
is "  ready is empty" "$(q '.ready')" '[]'
is "  blocked is the first 5, in phase-then-step order" "$(q '[.blocked[].id]')" '["b2","b4","b6","b1","b3"]'
is "  each says what it waits on (b2: the yellow gate and the red b1)" \
  "$(q '.blocked[0].waitingOn')" '[{"id":"gate","status":"yellow","stale":false},{"id":"b1","status":"red","stale":false}]'
is "  blocked entries carry the step fields too" "$(q '.blocked[0] | [.id, .title, .phase, .status]')" '["b2","Step b2","p2","orange"]'

plan "$WORK/blocked3.json" "$PH1" "$(steps \
  "$(step gate p1 yellow)" \
  "$(step b1 p1 red '{"dependsOn":["gate"]}')" \
  "$(step b2 p1 red '{"dependsOn":["gate"]}')")"
run "$WORK/blocked3.json" --json
is "fewer than 5 blocked: all of them" "$(q '[.blocked[].id]')" '["b1","b2"]'

plan "$WORK/mixed.json" "$PH1" "$(steps \
  "$(step r1 p1 red)" \
  "$(step gate p1 yellow)" \
  "$(step b1 p1 red '{"dependsOn":["gate"]}')")"
run "$WORK/mixed.json" --json
is "ready and blocked can both be non-empty" "$(q '[[.ready[].id], [.blocked[].id]]')" '[["r1"],["b1"]]'

# ---- 5. repos and cloned ------------------------------------------------------------
plan "$WORK/repos.json" "$PH1" "$(steps \
  "$(step r1 p1 red '{"tickets":["HUB-1","FLEET-2"],"repos":[{"name":"cloned-svc","exists":true},{"name":"acme/bar","exists":true},{"name":"missing-svc","exists":true},{"name":"plain-dir","exists":true},{"name":"brand-new","exists":false}]}')")"
run "$WORK/repos.json" --json
is "cloned: a git work tree under the root is true; owner/repo uses the part after the slash; the rest false" \
  "$(q '.ready[0].repos | map([.name, .exists, .cloned])')" \
  '[["cloned-svc",true,true],["acme/bar",true,true],["missing-svc",true,false],["plain-dir",true,false],["brand-new",false,false]]'
is "  tickets are passed through" "$(q '.ready[0].tickets')" '["HUB-1","FLEET-2"]'
plan "$WORK/repos2.json" "$PH1" "$(steps \
  "$(step gate p1 yellow)" \
  "$(step b1 p1 red '{"dependsOn":["gate"],"repos":[{"name":"cloned-svc","exists":true},{"name":"missing-svc","exists":true}]}')")"
run "$WORK/repos2.json" --json
is "  blocked steps get cloned too" "$(q '.blocked[0].repos | map(.cloned)')" '[true,false]'
plan "$WORK/norepos.json" "$PH1" "$(steps '{"id":"x","phase":"p1","title":"bare","status":"red"}')"
run "$WORK/norepos.json" --json
is "a step with no tickets or repos fields: empty lists" "$(q '.ready[0] | [.tickets, .repos]')" '[[],[]]'

mkdir -p "$WORK/home/git"
git init -q "$WORK/home/git/cloned-svc" || exit 1
OUT=$(env -u IMPL_PLAN_NEXT_GIT_ROOT HOME="$WORK/home" "$NEXT" "$WORK/repos.json" --json 2>/dev/null); RC=$?
is "the default git root is \$HOME/git" "$(q '.ready[0].repos | map(.cloned)')" '[true,false,false,false,false]'

# ---- 6. table output ----------------------------------------------------------------
run "$WORK/repos.json"
rc_is "table: exit 0" "$RC" 0
has "table: a Ready heading with a count" "$OUT" "Ready (1):"
has "  step id and title" "$OUT" "r1  [p1] red  Step r1"
has "  tickets" "$OUT" "tickets: HUB-1, FLEET-2"
has "  a repo that is not cloned says so" "$OUT" "missing-svc (not cloned)"
has "  a repo that has to be created says so" "$OUT" "brand-new (new repo)"
lacks "  a cloned repo has no annotation" "$OUT" "cloned-svc ("
lacks "  not JSON" "$OUT" '"ready"'
run "$WORK/blocked.json"
has "table with nothing ready: says none" "$OUT" "Ready (0):
  none"
has "  lists the blocked steps with what they wait on" "$OUT" "waiting on: gate (yellow), b1 (red)"
run "$WORK/stalecand.json"
has "table: a stale step says so" "$OUT" "this step is stale"
run "$WORK/nodeps.json"
has "table with nothing blocked: says none" "$OUT" "Blocked (0 shown, max 5):
  none"

# ---- 7. read-only -------------------------------------------------------------------
RO="$WORK/ro"; mkdir "$RO"; cp "$WORK/repos2.json" "$RO/plan.json"
before=$(cd "$RO" && find . -type f -exec cksum {} + | sort; find "$RO" | wc -l)
chmod a-w "$RO/plan.json" "$RO"
run "$RO/plan.json"; rc1=$RC
run "$RO/plan.json" --json; rc2=$RC
chmod u+w "$RO" "$RO/plan.json"
after=$(cd "$RO" && find . -type f -exec cksum {} + | sort; find "$RO" | wc -l)
is "it never writes: plan and directory identical after runs (read-only dir too)" "$after" "$before"
is "  and both runs succeeded" "$rc1 $rc2" "0 0"

# ---- 8. bad plans: exit 2 -----------------------------------------------------------
run "$WORK/no-such.json"
rc_is "a missing plan: exit 2" "$RC" 2
echo '{nope' > "$WORK/junk.json"
run "$WORK/junk.json"
rc_is "a plan that is not JSON: exit 2" "$RC" 2
has "  says so" "$ERR" "not valid JSON"
: > "$WORK/empty.json"
run "$WORK/empty.json"
rc_is "an empty file: exit 2" "$RC" 2
echo '{"phases": []}' > "$WORK/nosteps.json"
run "$WORK/nosteps.json"
rc_is "no steps array: exit 2" "$RC" 2
has "  names steps" "$ERR" "steps"
echo '{"steps": []}' > "$WORK/nophases.json"
run "$WORK/nophases.json"
rc_is "no phases array: exit 2" "$RC" 2
has "  names phases" "$ERR" "phases"
echo '{"phases": [], "steps": {}}' > "$WORK/stepsobj.json"
run "$WORK/stepsobj.json"
rc_is "steps not an array: exit 2" "$RC" 2
echo '[]' > "$WORK/toplist.json"
run "$WORK/toplist.json"
rc_is "top level not an object: exit 2" "$RC" 2
echo '{"phases": [], "steps": [{"phase":"p1"}]}' > "$WORK/noid.json"
run "$WORK/noid.json"
rc_is "a step with no id: exit 2" "$RC" 2
has "  names the step index" "$ERR" "steps[0]"
plan "$WORK/dup.json" "$PH1" "$(steps "$(step a p1 red)" "$(step a p1 red)")"
run "$WORK/dup.json"
rc_is "a duplicate step id: exit 2" "$RC" 2
has "  names the id" "$ERR" "duplicate step id a"
echo '{"phases": [], "steps": [{"id":"a","phase":"p1","status":"red","dependsOn":"b"}]}' > "$WORK/depstr.json"
run "$WORK/depstr.json"
rc_is "dependsOn that is not an array: exit 2" "$RC" 2
echo '{"phases": [], "steps": []}' > "$WORK/emptyplan.json"
run "$WORK/emptyplan.json" --json
rc_is "an empty plan (no steps): exit 0" "$RC" 0
is "  empty ready and blocked" "$(q '[.ready, .blocked]')" '[[],[]]'
lacks "no jq traceback noise on a bad plan" "$ERR" "jq: error"

# ---- 8b. step field shapes: exit 2, never a silent empty or a half-printed table -----------
# one_bad NAME EXTRA_JSON WANT : a ready step whose fields (merged in) are malformed.
one_bad() {
  plan "$WORK/bad-$1.json" "$PH1" "$(steps "$(step r1 p1 red "$2")")"
  run "$WORK/bad-$1.json" --json
  rc_is "$1 (--json): exit 2" "$RC" 2
  has "  names the step" "$ERR" "step r1"
  has "  names the field" "$ERR" "$3"
  is "  nothing on stdout" "$OUT" ""
  run "$WORK/bad-$1.json"
  rc_is "$1 (table): exit 2" "$RC" 2
  is "  nothing on stdout" "$OUT" ""
}
one_bad repo-no-name '{"repos":[{"exists":true}]}' "repos[0]"
one_bad repo-null-name '{"repos":[{"name":null,"exists":true}]}' "repos[0]"
one_bad repo-num-name '{"repos":[{"name":7,"exists":true}]}' "repos[0]"
one_bad repo-string '{"repos":["cloned-svc"]}' "repos[0]"
one_bad repos-string '{"repos":"cloned-svc"}' "repos must be an array"
one_bad repos-object '{"repos":{"name":"cloned-svc"}}' "repos must be an array"
one_bad repo-exists-string '{"repos":[{"name":"cloned-svc","exists":"yes"}]}' "exists"
one_bad tickets-string '{"tickets":"HUB-1"}' "tickets must be an array of strings"
one_bad tickets-number-entry '{"tickets":["HUB-1", 2]}' "tickets must be an array of strings"
one_bad phase-number '{"phase":3}' "phase"
one_bad title-object '{"title":{"a":1}}' "title"
# a second bad step is reported too, each problem on its own line
plan "$WORK/bad-two.json" "$PH1" "$(steps \
  "$(step r1 p1 red '{"tickets":"x"}')" \
  "$(step r2 p1 red '{"repos":[{}]}')")"
run "$WORK/bad-two.json" --json
has "every bad step is named (r1)" "$ERR" "step r1"
has "  (r2)" "$ERR" "step r2"
# valid shapes still pass: null/missing tickets, repos, phase, title, exists
plan "$WORK/shape-ok.json" "$PH1" "$(steps \
  '{"id":"n1","status":"red","tickets":null,"repos":null,"phase":null,"title":null}' \
  '{"id":"n2","status":"red","repos":[{"name":"cloned-svc"},{"name":"brand-new","exists":null}]}')"
run "$WORK/shape-ok.json" --json
rc_is "null/missing tickets, repos, phase, title and exists are accepted" "$RC" 0
is "  both steps are ready" "$(q '[.ready[].id]')" '["n1","n2"]'

# ---- 8c. a failing jq anywhere is exit 2, never exit 0 ------------------------------------
# A jq shim that fails (exit 5) when its arguments contain $FAKE_JQ_FAIL, else runs the real jq.
mkdir -p "$WORK/fakebin"
cat > "$WORK/fakebin/jq" <<EOF
#!/bin/bash
if [ -n "\${FAKE_JQ_FAIL:-}" ] && [[ "\$*" == *"\$FAKE_JQ_FAIL"* ]]; then exit 5; fi
exec "$(command -v jq)" "\$@"
EOF
chmod +x "$WORK/fakebin/jq"
jq_fails() {  # LABEL PATTERN PLAN [ARGS...]
  local label=$1 pat=$2 pl=$3; shift 3
  OUT=$(PATH="$WORK/fakebin:$PATH" FAKE_JQ_FAIL="$pat" IMPL_PLAN_NEXT_GIT_ROOT="$WORK/git" "$NEXT" "$pl" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
  rc_is "jq failing in the $label step: exit 2" "$RC" 2
  has "  says so on stderr" "$ERR" "impl-plan-next:"
  is "  nothing on stdout" "$OUT" ""
}
jq_fails "selection" "phase_rank" "$WORK/repos.json" --json
jq_fails "repo-name listing" "unique[]" "$WORK/repos.json" --json
jq_fails "cloned map" "--argjson v" "$WORK/repos.json" --json
jq_fails "cloned merge" "addcl" "$WORK/repos.json" --json
jq_fails "unscored count" "select((.status // null) == null)" "$WORK/repos.json" --json
jq_fails "table render" "Ready (" "$WORK/repos.json"
OUT=$(PATH="$WORK/fakebin:$PATH" FAKE_JQ_FAIL="" IMPL_PLAN_NEXT_GIT_ROOT="$WORK/git" "$NEXT" "$WORK/repos.json" --json 2>/dev/null); RC=$?
rc_is "the shim passes through when nothing is told to fail: exit 0" "$RC" 0

# ---- 8d. table placeholders for a missing title or phase ----------------------------------
plan "$WORK/notitle.json" "$PH1" "$(steps '{"id":"x","status":"red"}' '{"id":"y","status":"red","phase":null,"title":null}')"
run "$WORK/notitle.json"
rc_is "a step with no title or phase: table exit 0" "$RC" 0
has "  title placeholder and phase dash" "$OUT" "x  [-] red  (no title)"
has "  also for explicit nulls" "$OUT" "y  [-] red  (no title)"
lacks "  no literal null in the table" "$OUT" "null"
run "$WORK/notitle.json" --json
is "  --json keeps the raw values" "$(q '.ready | map([.title, .phase])')" '[[null,null],[null,null]]'

# ---- 8e. cloned: a repo name that is not a safe bare directory name is never cloned -------
# Each of these dirs would pass the work-tree test if the name were used unchecked.
git init -q "$WORK/git/-dash" || exit 1
git init -q "$WORK/git/sp ace" || exit 1
git init -q "$WORK/git/semi;colon" || exit 1
git init -q "$WORK/rootgit" || exit 1
mkdir -p "$WORK/rootgit/kid"
plan "$WORK/badnames.json" "$PH1" "$(steps "$(step r1 p1 red '{"repos":[{"name":"-dash","exists":true},{"name":"acme/-dash","exists":true},{"name":"sp ace","exists":true},{"name":"semi;colon","exists":true},{"name":"cloned-svc","exists":true}]}')")"
run "$WORK/badnames.json" --json
is "leading dash, space, shell metacharacter: cloned false; a normal name is still true" \
  "$(q '.ready[0].repos | map([.name, .cloned])')" \
  '[["-dash",false],["acme/-dash",false],["sp ace",false],["semi;colon",false],["cloned-svc",true]]'
plan "$WORK/dotname.json" "$PH1" "$(steps "$(step r1 p1 red '{"repos":[{"name":".","exists":true},{"name":"acme/.","exists":true},{"name":"trail/","exists":true}]}')")"
ROOT="$WORK/rootgit" run "$WORK/dotname.json" --json
is "'.', 'owner/.' and a trailing slash (the git root itself): cloned false" \
  "$(q '.ready[0].repos | map(.cloned)')" '[false,false,false]'
plan "$WORK/dotdot.json" "$PH1" "$(steps "$(step r1 p1 red '{"repos":[{"name":"..","exists":true},{"name":"acme/..","exists":true}]}')")"
ROOT="$WORK/rootgit/kid" run "$WORK/dotdot.json" --json
is "'..' and 'owner/..' (the parent, a git work tree): cloned false" \
  "$(q '.ready[0].repos | map(.cloned)')" '[false,false]'

# ---- 9. usage: exit 3 ---------------------------------------------------------------
run
rc_is "no arguments: exit 3" "$RC" 3
has "  usage line" "$ERR" "usage: impl-plan-next PLAN.json"
run --json
rc_is "--json without a plan: exit 3" "$RC" 3
run "$WORK/nodeps.json" --bogus
rc_is "unknown option: exit 3" "$RC" 3
run "$WORK/nodeps.json" "$WORK/green.json"
rc_is "two plans: exit 3" "$RC" 3
run --json "$WORK/nodeps.json"
rc_is "--json before the plan: exit 0" "$RC" 0
OUT=$("$NEXT" --help 2>&1); RC=$?
rc_is "--help: exit 0" "$RC" 0
has "  prints the header usage" "$OUT" "impl-plan-next PLAN.json [--json]"
lacks "  stops at the end of the header" "$OUT" "set -uo pipefail"

echo
echo "impl-plan-next: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
