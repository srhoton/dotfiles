#!/bin/bash
#
# Tests for impl-plan-sync, impl-plan-show and impl-plan-set (and the shared shape check
# lib/impl_plan_shape.jq they use with impl-plan-next). The plans are made up (repos widgets,
# gizmos, tickets ZZ-<n>). impl-plan-sync runs against fake impl-plan-status and
# impl-plan-render scripts (IMPL_PLAN_STATUS_BIN / IMPL_PLAN_RENDER_BIN), and once against the
# real ones with a stub gh (GH), so nothing here touches the network or ~/.claude/scratch.
#
# IMPL_PLAN_SYNC_BIN, IMPL_PLAN_SHOW_BIN and IMPL_PLAN_SET_BIN point the suite at other copies
# of the scripts (the mutation probes run it against deliberately broken copies and expect
# failures). A copy of show or set needs lib/impl_plan_shape.jq next to it.
#
# Usage: bin/tests/impl-plan-tools.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BIN=$(cd "$HERE/.." && pwd)
SYNC="${IMPL_PLAN_SYNC_BIN:-$BIN/impl-plan-sync}"
SHOW="${IMPL_PLAN_SHOW_BIN:-$BIN/impl-plan-show}"
SET="${IMPL_PLAN_SET_BIN:-$BIN/impl-plan-set}"
REAL_STATUS="$BIN/impl-plan-status"
REAL_RENDER="$BIN/impl-plan-render"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $(printf '%s' "$2" | head -c 700)"; }
has()    { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1 (wanted '$3')" "$2"; fi; }
lacks()  { if grep -qF -- "$3" <<<"$2"; then bad "$1 (did not want '$3')" "$2"; else ok "$1"; fi; }
names()  { find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | sort | tr '\n' ' '; }   # the entries of a directory
rc_is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted exit $3)" "exit $2; stderr: $ERR"; fi; }
is()     { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted $3)" "$2"; fi; }

# gen.py OUT [variant]: the fixture plan, written the way impl-plan-status --write writes one
# (json.dump indent=2, ensure_ascii=False, a final newline), with unicode and hostile text.
cat > "$WORK/gen.py" <<'EOS'
import json, sys
out = sys.argv[1]
variant = sys.argv[2] if len(sys.argv) > 2 else "scored"
def step(i, **kw):
    d = {"id": i, "phase": "p1", "title": "Step " + i, "work": "Work for " + i, "plain": "Plain for " + i,
         "repos": [{"name": "widgets", "exists": True}]}
    d.update(kw)
    return d
steps = [
    step("A1", title="Caf\u00e9 \u2013 na\u00efve \u2713 \U0001F600", work="Line one \"q\"\n\n- item\twith tab",
         tickets=["ZZ-1", "ZZ-2"], prs=["fullbay/widgets#11"], prStates={"fullbay/widgets#11": "MERGED"},
         status="green", statusWhy="all PRs merged: fullbay/widgets#11"),
    step("B1", phase="p2", title="Gate thing", dependsOn=["A1"],
         repos=[{"name": "gizmos", "exists": False}, {"name": "acme/widgets", "exists": True}],
         designGate={"required": True, "reason": "new mechanism touching durable state", "approved": None},
         status="orange", statusWhy="design gate not approved: new mechanism touching durable state",
         stale=True, statusNote="hello"),
    step("C1", phase="p2", title="Manual thing", dependsOn=["A1", "B1"], doneWhen="manual", done=False),
    step("D1", phase="p2", title="Last thing", dependsOn=["C1"], status="red", statusWhy="no PRs"),
    step("E1", title="Loose thing", status="red", statusWhy="no PRs"),
]
doc = {"plan": {"title": "Fixture Plan", "slug": "fixture", "source": {"kind": "session", "ref": ""},
                "summary": "A made-up plan."},
       "phases": [{"id": "p1", "title": "Phase one"}, {"id": "p2", "title": "Phase two"}],
       "steps": steps,
       "questions": [
           {"id": "q1", "question": "Open one?\nSecond line", "blocks": ["B1", "C1"], "owner": "Someone", "status": "open"},
           {"id": "q2", "question": "Resolved one?", "blocks": ["A1"], "status": "resolved", "answer": "Yes"},
           {"id": "q3", "question": "Open two?", "blocks": ["E1"], "status": "open"}],
       "warnings": ["open question q1 blocks B1, which is orange"]}
if variant == "unscored":   # what the model writes: no status fields at all
    for s in steps:
        for k in ("status", "statusWhy", "stale", "prStates"):
            s.pop(k, None)
    del doc["warnings"]
if variant == "real":       # A1 has a stale status, C1 none: a real scoring changes them
    steps[0]["status"] = "yellow"
    steps[0]["statusWhy"] = "PR open: fullbay/widgets#11"
    steps[0]["prStates"] = {"fullbay/widgets#11": "OPEN"}
    steps[1].pop("stale", None)
json.dump(doc, open(out, "w"), indent=2, ensure_ascii=False)
open(out, "a").write("\n")
EOS
python3 "$WORK/gen.py" "$WORK/fixture.json" || { echo "cannot build the fixture"; exit 1; }
python3 "$WORK/gen.py" "$WORK/fixture-real.json" real || exit 1
python3 "$WORK/gen.py" "$WORK/fixture-unscored.json" unscored || exit 1
# fixture-case.json: the fixture plus a step "a1" (A1's lower-case twin) that E1 depends on with A1
jq --indent 2 '.steps += [{id: "a1", phase: "p1", title: "Twin", work: "w", plain: "p", repos: [{name: "widgets", exists: true}]}]
               | .steps[4].dependsOn = ["A1", "a1"]' "$WORK/fixture.json" > "$WORK/fixture-case.json" || exit 1

sum_of() { cksum < "$1"; }
# case_dir NAME [FIXTURE]: a fresh directory holding plan.json (a copy of the fixture); sets D and P.
case_dir() {
  D="$WORK/$1"; mkdir -p "$D"; P="$D/plan.json"
  cp "${2:-$WORK/fixture.json}" "$P"
}
pj() { jq -c "$1" "$P"; }       # EXPR over the current plan, compact
leftovers() { find "$D" -mindepth 1 -maxdepth 1 ! -name plan.json -exec basename {} \; | sort | tr '\n' ' '; }   # anything but plan.json in the case dir

# ---------------------------------------------------------------------------------------------
# impl-plan-show
# ---------------------------------------------------------------------------------------------
show() {  # args... -> OUT, ERR, RC
  OUT=$("$SHOW" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}

show "$WORK/fixture.json"
rc_is "show: the table: exit 0" "$RC" 0
is "show: the table lists every step: id, phase, status, deps, prs count, title" "$OUT" "ID  PHASE  STATUS          DEPS   PRS  TITLE
A1  p1     green           -      1    Café – naïve ✓ 😀
B1  p2     orange (stale)  A1     0    Gate thing
C1  p2     -               A1,B1  0    Manual thing
D1  p2     red             C1     0    Last thing
E1  p1     red             -      0    Loose thing"

show "$WORK/fixture.json" B1
rc_is "show: one step: exit 0" "$RC" 0
has "show: header with phase, status, stale and title" "$OUT" "B1  [p2] orange (stale)  Gate thing"
has "show: repos, a new repo marked" "$OUT" "repos:      gizmos (new repo), acme/widgets"
has "show: dependsOn" "$OUT" "dependsOn:  A1"
has "show: the design gate and that it is not approved" "$OUT" "designGate: required - new mechanism touching durable state; not approved"
has "show: statusWhy" "$OUT" "statusWhy:  design gate not approved: new mechanism touching durable state"
has "show: statusNote" "$OUT" "statusNote: hello"
has "show: no prs" "$OUT" "prs:        none"
show "$WORK/fixture.json" A1
has "show: prs carry the stored prState" "$OUT" "prs:        fullbay/widgets#11 (MERGED)"
has "show: tickets" "$OUT" "tickets:    ZZ-1, ZZ-2"
has "show: a multi-paragraph work text is indented under its label" "$OUT" "work:       Line one \"q\"

              - item	with tab"
has "show: the plain text" "$OUT" "plain:      Plain for A1"
show "$WORK/fixture.json" C1
has "show: a manual step shows done" "$OUT" "doneWhen:   manual, done: false"
has "show: a step with no status says so" "$OUT" "C1  [p2] no status  Manual thing"
show "$WORK/fixture.json" E1 A1 E1
is "show: steps come in the order asked, once each" "$(printf '%s' "$OUT" | grep -c '^[AE]1  \[')" "2"
has "show: first E1 then A1" "$(printf '%s' "$OUT" | grep '^[AE]1  \[' | tr '\n' '|')" "E1  [p1] red  Loose thing|A1  [p1] green  Café"

show "$WORK/fixture.json" B1 --json
is "show --json with a step: the stored object, as stored" "$OUT" "$(jq -c '[.steps[1]]' "$WORK/fixture.json")"
show "$WORK/fixture.json" --json
is "show --json without a step: one summary row per step" "$(printf '%s' "$OUT" | jq -c '.[1]')" \
  '{"id":"B1","phase":"p2","status":"orange","stale":true,"dependsOn":["A1"],"prs":[],"title":"Gate thing"}'
is "  all five rows" "$(printf '%s' "$OUT" | jq 'length')" "5"

show "$WORK/fixture.json" --questions
rc_is "show --questions: exit 0" "$RC" 0
is "show --questions: the open questions and what they block, resolved ones left out" "$OUT" "Open questions (2):
  q1  blocks: B1 (orange), C1 (no status)  [owner: Someone]
      Open one?
      Second line
  q3  blocks: E1 (red)
      Open two?"
show "$WORK/fixture.json" --questions --json
is "show --questions --json" "$OUT" '[{"id":"q1","question":"Open one?\nSecond line","owner":"Someone","blocks":[{"id":"B1","status":"orange"},{"id":"C1","status":null}]},{"id":"q3","question":"Open two?","owner":null,"blocks":[{"id":"E1","status":"red"}]}]'
show "$WORK/fixture.json" --questions E1
is "show --questions STEP: only the questions that block that step" "$(printf '%s' "$OUT" | head -1)" "Open questions (1):"
has "  and it is q3" "$OUT" "q3  blocks: E1 (red)"
show "$WORK/fixture.json" --questions A1
has "show --questions: none open for a step" "$OUT" "none"

show "$WORK/fixture.json" B1 ghost
rc_is "show: an unknown step id: exit 2" "$RC" 2
has "  names the id" "$ERR" "unknown step id: ghost"
is "  nothing printed, not even the valid step" "$OUT" ""
show "$WORK/fixture.json" ghost --questions
rc_is "show: an unknown step id with --questions: exit 2" "$RC" 2
show "$WORK/no-such.json"
rc_is "show: a missing plan: exit 2" "$RC" 2
echo '{nope' > "$WORK/junk.json"
show "$WORK/junk.json"
rc_is "show: not JSON: exit 2" "$RC" 2
has "  says so" "$ERR" "not valid JSON"
jq '.steps[0].tickets = "ZZ-1"' "$WORK/fixture.json" > "$WORK/badshape.json"
show "$WORK/badshape.json"
rc_is "show: a bad shape (tickets a string): exit 2" "$RC" 2
has "  names step and field" "$ERR" "step A1: tickets must be an array of strings"
is "  nothing printed" "$OUT" ""
show
rc_is "show: no arguments: exit 2" "$RC" 2
show "$WORK/fixture.json" --bogus
rc_is "show: an unknown option: exit 2" "$RC" 2
OUT=$("$SHOW" --help 2>&1); RC=$?
rc_is "show --help: exit 0" "$RC" 0
has "  prints the header usage" "$OUT" "impl-plan-show PLAN.json [STEP...] [--questions] [--json]"
lacks "  stops at the end of the header" "$OUT" "set -uo pipefail"
case_dir show-ro
chmod a-w "$D" "$P"; before=$(sum_of "$P")
show "$P" A1 >/dev/null; show "$P" --questions >/dev/null; show "$P" --json >/dev/null
chmod u+w "$D" "$P"
is "show never writes: the plan is as it was after three runs" "$(sum_of "$P")" "$before"
is "  and the directory holds nothing else" "$(leftovers)" ""

# ---------------------------------------------------------------------------------------------
# impl-plan-set
# ---------------------------------------------------------------------------------------------
set_() {  # args... -> OUT, ERR, RC
  OUT=$("$SET" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}
# refused NAME LABEL ARGS...: run set on a fresh copy; it must exit 2 and leave everything alone.
# The message is left in ERR for the caller.
refused() {
  local name=$1 label=$2; shift 2
  case_dir "$name"
  local before; before=$(sum_of "$P")
  set_ "$P" "$@"
  rc_is "set refuses $label: exit 2" "$RC" 2
  is "  the plan is byte-identical" "$(sum_of "$P")" "$before"
  is "  no temp file is left behind" "$(leftovers)" ""
}

case_dir set-fmt
is "format: the fixture is byte-identical to jq --indent 2 of itself (status --write's layout)" "$(jq --indent 2 . "$P" | cksum)" "$(sum_of "$P")"

# --note
case_dir set-note
set_ "$P" A1 --note "Waiting on \"review\" — café"
rc_is "set --note: exit 0" "$RC" 0
is "  statusNote is set, text as given" "$(pj '.steps[0].statusNote')" '"Waiting on \"review\" — café"'
is "  and is the step's last key (appended)" "$(pj '.steps[0] | keys_unsorted | last')" '"statusNote"'
is "  the rest of the file is untouched: every other step and the questions equal the fixture" \
  "$(jq -c 'del(.steps[0].statusNote)' "$P")" "$(jq -c . "$WORK/fixture.json")"
is "  still the same layout (2-space indent, unicode raw, final newline)" "$(jq --indent 2 . "$P" | cksum)" "$(sum_of "$P")"
is "  no temp file is left" "$(leftovers)" ""
case_dir set-note2
set_ "$P" B1 --note "changed"
is "set --note on a step that has one: replaced in place (one line out, one in)" "$(diff "$WORK/fixture.json" "$P" | grep -c '^[<>]')" "2"
set_ "$P" B1 --note ""
is "set --note '': the field is removed" "$(pj '.steps[1] | has("statusNote")')" "false"

# --add-pr / --rm-pr
case_dir set-pr
set_ "$P" E1 --add-pr fullbay/widgets#21 --add-pr acme/gizmos#3
rc_is "set --add-pr twice: exit 0" "$RC" 0
is "  prs holds both, in order" "$(pj '.steps[4].prs')" '["fullbay/widgets#21","acme/gizmos#3"]'
set_ "$P" A1 --add-pr fullbay/widgets#12
is "set --add-pr on a step with prs: appended" "$(pj '.steps[0].prs')" '["fullbay/widgets#11","fullbay/widgets#12"]'
is "  prStates (script-owned) is left as it was" "$(pj '.steps[0].prStates')" '{"fullbay/widgets#11":"MERGED"}'
set_ "$P" A1 --rm-pr fullbay/widgets#11
rc_is "set --rm-pr: exit 0" "$RC" 0
is "  the PR is gone, the other stays" "$(pj '.steps[0].prs')" '["fullbay/widgets#12"]'
set_ "$P" A1 --rm-pr fullbay/widgets#12 --add-pr fullbay/widgets#13
is "set --rm-pr and --add-pr together" "$(pj '.steps[0].prs')" '["fullbay/widgets#13"]'
set_ "$P" A1 --rm-pr fullbay/widgets#13 --add-pr fullbay/widgets#13
has "set: removing and re-adding the same PR changes nothing" "$OUT" "no changes"

# --dep / --rm-dep
case_dir set-dep
set_ "$P" E1 --dep A1 --dep B1
rc_is "set --dep twice: exit 0" "$RC" 0
is "  dependsOn holds both" "$(pj '.steps[4].dependsOn')" '["A1","B1"]'
set_ "$P" D1 --dep A1
is "set --dep on a step with deps: appended" "$(pj '.steps[3].dependsOn')" '["C1","A1"]'
set_ "$P" D1 --rm-dep C1
rc_is "set --rm-dep: exit 0" "$RC" 0
is "  removed" "$(pj '.steps[3].dependsOn')" '["A1"]'
set_ "$P" D1 --rm-dep A1
is "set --rm-dep of the last one: an empty list, not a missing key" "$(pj '.steps[3].dependsOn')" '[]'
case_dir set-dep2
set_ "$P" B1 --rm-dep A1 --dep E1
rc_is "set --rm-dep and --dep together: exit 0" "$RC" 0
is "  swapped" "$(pj '.steps[1].dependsOn')" '["E1"]'

# step ids are exact: a1 and A1 are two steps, PR refs are not
case_dir set-case "$WORK/fixture-case.json"
set_ "$P" E1 --rm-dep a1
rc_is "set --rm-dep a1 with both a1 and A1 in dependsOn: exit 0" "$RC" 0
is "  only a1 is removed, A1 stays" "$(pj '.steps[4].dependsOn')" '["A1"]'
has "  the summary counts one removal" "$OUT" "dependsOn -1"
case_dir set-case2 "$WORK/fixture-case.json"
set_ "$P" E1 --rm-dep A1
is "set --rm-dep A1: a1 stays" "$(pj '.steps[4].dependsOn')" '["a1"]'
case_dir set-case3 "$WORK/fixture-case.json"
set_ "$P" D1 --dep a1
rc_is "set --dep a1 when D1 has C1 only: exit 0" "$RC" 0
is "  appended" "$(pj '.steps[3].dependsOn')" '["C1","a1"]'
set_ "$P" C1 --dep a1
is "set --dep a1 on C1 (which has A1, B1): a1 is not 'already in dependsOn'" "$(pj '.steps[2].dependsOn')" '["A1","B1","a1"]'
refused set-case4 "removing a1 from a step that has A1 but not a1" C1 --rm-dep a1
has "  says a1 is not in dependsOn" "$ERR" "C1: a1 is not in dependsOn"
case_dir set-case6
set_ "$P" A1 --rm-pr FULLBAY/Widgets#11
rc_is "set --rm-pr differing only in case: exit 0 (PR refs are compared without case)" "$RC" 0
is "  the PR is removed" "$(pj '.steps[0].prs')" '[]'
has "  counted once" "$OUT" "prs -1"
# the summary counts what changed
case_dir set-count
jq '.steps[0].prs = ["fullbay/widgets#11", "FULLBAY/widgets#11"] | .steps[0].prStates = {}' "$WORK/fixture.json" > "$P"
set_ "$P" A1 --rm-pr fullbay/widgets#11
rc_is "set --rm-pr when the step has the ref twice (differing in case): exit 0" "$RC" 0
has "  the summary counts the 2 removed, not the 1 flag" "$OUT" "prs -2"
case_dir set-count2
set_ "$P" B1 --note "x" --rm-dep A1 --dep E1
has "set: the summary lists a removal and an addition of dependsOn as counted" "$OUT" "dependsOn -1, dependsOn +1"

# --approve-gate
case_dir set-gate
set_ "$P" B1 --approve-gate 2026-12-19
rc_is "set --approve-gate: exit 0" "$RC" 0
is "  designGate.approved is the date" "$(pj '.steps[1].designGate')" '{"required":true,"reason":"new mechanism touching durable state","approved":"2026-12-19"}'
has "  says the scoring is out of date" "$OUT" "impl-plan-sync"

# --done
case_dir set-done
set_ "$P" C1 --done true
rc_is "set --done true: exit 0" "$RC" 0
is "  done is true (a boolean)" "$(pj '.steps[2].done')" 'true'
set_ "$P" C1 --done false
is "set --done false" "$(pj '.steps[2].done')" 'false'
case_dir set-done2
jq 'del(.steps[2].done)' "$WORK/fixture.json" > "$P"
set_ "$P" C1 --done true
is "set --done on a manual step with no done field: added" "$(pj '.steps[2].done')" 'true'

# several flags in one call
case_dir set-multi
set_ "$P" C1 --note "n" --add-pr fullbay/widgets#30 --dep E1 --done true
rc_is "set: several flags at once: exit 0" "$RC" 0
is "  all applied" "$(pj '.steps[2] | [.statusNote, .prs, .dependsOn, .done]')" '["n",["fullbay/widgets#30"],["A1","B1","E1"],true]'
has "  the summary names each" "$OUT" "statusNote, prs +1, dependsOn +1, done"

# nothing changes
case_dir set-same
before=$(sum_of "$P")
set_ "$P" B1 --note hello
rc_is "set to the value it already has: exit 0" "$RC" 0
has "  says no changes" "$OUT" "no changes"
is "  the file is not rewritten" "$(sum_of "$P")" "$before"

# script-owned fields and usage
for f in --status --status-why --statusWhy --stale --pr-states --prStates --warnings; do
  refused "set-owned$f" "$f (written only by impl-plan-status)" A1 "$f" green
  has "  names the owner of the field" "$ERR" "written only by impl-plan-status"
done
refused set-owned-eq "--status=green" A1 --status=green
refused set-unknown "an unknown option" A1 --title x
has "  says unknown option" "$ERR" "unknown option: --title"
refused set-noflags "a call with nothing to change" A1
has "  says nothing to change" "$ERR" "nothing to change"
refused set-nostep "a missing step id" 
refused set-ghost "an unknown step" ghost --note x
has "  names the step" "$ERR" "unknown step id: ghost"
refused set-badpr "a malformed PR ref" A1 --add-pr widgets#4
has "  says what is wrong" "$ERR" "not a PR reference"
refused set-badpr2 "a PR number of 0" A1 --add-pr fullbay/widgets#0
refused set-baddate "a malformed date" B1 --approve-gate 19/12/2026
has "  says YYYY-MM-DD" "$ERR" "YYYY-MM-DD"
refused set-baddate2 "an impossible month" B1 --approve-gate 2026-13-01
refused set-baddone "--done maybe" C1 --done maybe
has "  says true or false" "$ERR" "true or false"
refused set-noval "--note with no value" A1 --note
has "  says it needs a value" "$ERR" "needs a value"
refused set-3args "a third positional argument" A1 B1 --note x

# refused edits
refused set-duppr "a PR the step already has" A1 --add-pr fullbay/widgets#11
has "  says so" "$ERR" "A1: fullbay/widgets#11 is already in prs"
refused set-duppr-case "a PR the step has, differing only in case" A1 --add-pr fullbay/WIDGETS#11
has "  says so" "$ERR" "is already in prs"
refused set-duppr-twice "the same new PR twice in one call" E1 --add-pr fullbay/widgets#40 --add-pr fullbay/widgets#40
has "  says so" "$ERR" "given twice"
refused set-rmpr "removing a PR the step does not have" A1 --rm-pr fullbay/widgets#99
has "  says so" "$ERR" "A1: fullbay/widgets#99 is not in prs"
refused set-rmdep "removing a dependency the step does not have" A1 --rm-dep E1
has "  says so" "$ERR" "A1: E1 is not in dependsOn"
refused set-dupdep "a dependency the step already has" C1 --dep A1
has "  says so" "$ERR" "C1: A1 is already in dependsOn"
refused set-dupdep2 "the same new dependency twice in one call" E1 --dep A1 --dep A1
refused set-selfdep "a step depending on itself" E1 --dep E1
has "  says so" "$ERR" "cannot depend on itself"
refused set-unkdep "a dependency that names no step" E1 --dep ghost
has "  names the id" "$ERR" "unknown dependsOn id \"ghost\""
refused set-cycle2 "a two-step dependency cycle" A1 --dep B1
has "  prints the cycle" "$ERR" "dependency cycle: A1 -> B1 -> A1"
refused set-cycle3 "a longer dependency cycle" A1 --dep D1
has "  prints the cycle" "$ERR" "dependency cycle: A1 -> D1 -> C1 -> A1"
case_dir set-cycle-ok
set_ "$P" E1 --dep D1
rc_is "set: a dependency that closes no cycle is fine (E1 on the end of the chain)" "$RC" 0
refused set-gate-none "approving a gate the step does not have" A1 --approve-gate 2026-12-19
has "  says so" "$ERR" "no required design gate"
refused set-done-merged "--done on a step that is doneWhen merged" A1 --done true
has "  says so" "$ERR" "done only means something for manual steps"

# a plan that is not valid is never edited
case_dir set-badplan
jq '.steps[0].tickets = "ZZ-1"' "$WORK/fixture.json" > "$P"
before=$(sum_of "$P")
set_ "$P" E1 --note x
rc_is "set: a plan with a bad shape is refused: exit 2" "$RC" 2
has "  names step and field" "$ERR" "step A1: tickets must be an array of strings"
is "  untouched" "$(sum_of "$P")" "$before"
jq '.steps[3].dependsOn = ["ghost"]' "$WORK/fixture.json" > "$P"
before=$(sum_of "$P")
set_ "$P" E1 --note x
rc_is "set: a plan with an unknown dependency already in it: an edit elsewhere is refused, exit 2" "$RC" 2
is "  untouched" "$(sum_of "$P")" "$before"
set_ "$P" D1 --rm-dep ghost
rc_is "set: the edit that removes the unknown dependency repairs the plan: exit 0" "$RC" 0
is "  D1 no longer depends on it" "$(pj '.steps[3].dependsOn')" '[]'
echo '{nope' > "$P"
set_ "$P" E1 --note x
rc_is "set: not JSON: exit 2" "$RC" 2
set_ "$D/missing.json" E1 --note x
rc_is "set: a missing plan: exit 2" "$RC" 2

# dry run
case_dir set-dry
before=$(sum_of "$P")
set_ "$P" C1 --done true --add-pr fullbay/widgets#31 --dry-run
rc_is "set --dry-run: exit 0" "$RC" 0
has "  prints a unified diff of the step: the old line" "$OUT" '-  "done": false'
has "  the new line" "$OUT" '+  "done": true'
has "  the added PR" "$OUT" '+    "fullbay/widgets#31"'
lacks "  and no other step" "$OUT" '"id": "A1"'
has "  says nothing was written" "$OUT" "nothing written"
is "  the plan is byte-identical" "$(sum_of "$P")" "$before"
is "  no temp file is left" "$(leftovers)" ""
set_ "$P" C1 --done true --cycle --dry-run
rc_is "set --dry-run still refuses an unknown option: exit 2" "$RC" 2
set_ "$P" A1 --dep B1 --dry-run
rc_is "set --dry-run still refuses a cycle: exit 2" "$RC" 2
is "  and still writes nothing" "$(sum_of "$P")" "$before"

# atomic write
case_dir set-atomic
chmod 640 "$P"
set_ "$P" A1 --note "mode"
is "set keeps the plan's file mode (640, not the temp file's 600)" "$(find "$P" -maxdepth 0 -perm 640 | wc -l | tr -d ' ')" "1"
case_dir set-ro
chmod a-w "$D"; before=$(sum_of "$P")
set_ "$P" A1 --note "cannot be written"
chmod u+w "$D"
rc_is "set in a directory it cannot write to: exit 2" "$RC" 2
has "  says it cannot write" "$ERR" "cannot write next to"
is "  the original is intact" "$(sum_of "$P")" "$before"
is "  and nothing is left behind" "$(leftovers)" ""
# another writer gets in between the read and the mv: nothing is overwritten
cat > "$WORK/hook-edit" <<'EOS'
#!/bin/bash
# the pre-mv hook: someone else rewrites the plan (here: a title change) after set has read it
jq --indent 2 '.plan.title = "Edited by someone else"' "$1" > "$1.hook" && mv "$1.hook" "$1"
EOS
chmod +x "$WORK/hook-edit"
cat > "$WORK/hook-noop" <<'EOS'
#!/bin/bash
exit 0
EOS
chmod +x "$WORK/hook-noop"
case_dir set-race
set_hook() {  # HOOK args... -> OUT, ERR, RC
  local hook=$1; shift
  OUT=$(IMPL_PLAN_SET_PRE_MV_HOOK="$hook" "$SET" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}
set_hook "$WORK/hook-edit" "$P" A1 --note "mine"
rc_is "set: the plan changed between the read and the write: exit 2" "$RC" 2
has "  says to rerun" "$ERR" "plan changed while editing; rerun"
is "  the other writer's change stands" "$(pj '.plan.title')" '"Edited by someone else"'
is "  and my note was not written" "$(pj '.steps[0] | has("statusNote")')" "false"
is "  no temp file is left" "$(leftovers)" ""
set_hook "$WORK/hook-noop" "$P" A1 --note "mine"
rc_is "set: a hook that changes nothing does not block the write: exit 0" "$RC" 0
is "  the note is written" "$(pj '.steps[0].statusNote')" '"mine"'

# a signal during --dry-run still removes the temp directory (the trap is set before the mktemp)
mkdir -p "$WORK/shim" "$WORK/dry-tmp"
cat > "$WORK/shim/diff" <<'EOS'
#!/bin/bash
kill -TERM "$PPID"
sleep 1
exit 1
EOS
chmod +x "$WORK/shim/diff"
case_dir set-sig
before=$(sum_of "$P")
OUT=$(PATH="$WORK/shim:$PATH" TMPDIR="$WORK/dry-tmp" "$SET" "$P" A1 --note x --dry-run 2>"$WORK/err.txt"); RC=$?
rc_is "set --dry-run killed by a signal during the diff: exit 143" "$RC" 143
is "  the temp directory is gone" "$(names "$WORK/dry-tmp")" ""
is "  the plan is untouched" "$(sum_of "$P")" "$before"
OUT=$(TMPDIR="$WORK/dry-tmp" "$SET" "$P" A1 --note x --dry-run 2>"$WORK/err.txt"); RC=$?
is "set --dry-run leaves its temp directory nowhere, also when it finishes" "$(names "$WORK/dry-tmp")" ""

case_dir set-link
mkdir "$D/real"; mv "$P" "$D/real/plan.json"; ln -s real/plan.json "$P"
set_ "$P" A1 --note "through a link"
rc_is "set on a symlinked plan: exit 0" "$RC" 0
is "  the link is still a link" "$(test -L "$P" && echo link)" "link"
is "  and the target holds the change" "$(jq -c '.steps[0].statusNote' "$D/real/plan.json")" '"through a link"'

# the shared shape check is what impl-plan-next uses too
NEXT="$BIN/impl-plan-next"
OUT=$("$NEXT" "$WORK/badshape.json" 2>&1); RC=$?
has "next and set share the shape check: next says the same thing" "$OUT" "step A1: tickets must be an array of strings"
rc_is "  next exits 2 on it" "$RC" 2
is "  the shape file exists next to the scripts" "$(test -f "$BIN/lib/impl_plan_shape.jq" && echo yes)" "yes"

# ---------------------------------------------------------------------------------------------
# impl-plan-sync, with fake status and render
# ---------------------------------------------------------------------------------------------
cat > "$WORK/fake-status" <<'EOS'
#!/bin/bash
# FAKE_LOG: argument log. FAKE_STATUS_SET: {"ID":"status"} to apply with --write. FAKE_STALE: ["ID"].
# FAKE_WARN: number of warnings to write. FAKE_STATUS_ERR: a line for stderr. FAKE_STATUS_RC: exit code
# (2 writes nothing). FAKE_SUGGEST: a suggestion line printed with --discover. FAKE_STATUS_STDOUT:
# a line for stdout before a failing exit (the real status prints its errors there too).
echo "status $*" >> "$FAKE_LOG"
[ -z "${FAKE_STATUS_ERR:-}" ] || echo "$FAKE_STATUS_ERR" >&2
if [ "${FAKE_STATUS_RC:-0}" != 0 ] && [ -n "${FAKE_STATUS_STDOUT:-}" ]; then echo "$FAKE_STATUS_STDOUT"; fi
[ "${FAKE_STATUS_RC:-0}" != 2 ] || exit 2
plan=$1
set_=${FAKE_STATUS_SET:-}; [ -n "$set_" ] || set_='{}'
stale=${FAKE_STALE:-}; [ -n "$stale" ] || stale='[]'
jq --indent 2 --argjson set "$set_" --argjson stale "$stale" --argjson n "${FAKE_WARN:-0}" '
  .steps |= map(if $set[.id] then .status = $set[.id] | .statusWhy = "why " + .id else . end)
  | .steps |= map(.id as $i | if ($stale | index($i)) then .stale = true else del(.stale) end)
  | .warnings = [range(0; $n) | "warning \(.)"]' "$plan" > "$plan.new" && mv "$plan.new" "$plan"
echo "no changes"
echo "status: counts line"
case " $* " in *" --discover "*)
  if [ -n "${FAKE_SUGGEST:-}" ]; then echo "suggested PRs (not linked; confirm each before adding it to a step's prs):"; echo "  - $FAKE_SUGGEST"; fi ;;
esac
exit "${FAKE_STATUS_RC:-0}"
EOS
cat > "$WORK/fake-render" <<'EOS'
#!/bin/bash
# FAKE_LOG: argument log. FAKE_RENDER_RC: exit code (non-zero writes nothing). The page is a
# function of the plan's statuses, so it changes exactly when a status does.
echo "render $*" >> "$FAKE_LOG"
[ "${FAKE_RENDER_RC:-0}" = 0 ] || { echo "fake render failed" >&2; exit "$FAKE_RENDER_RC"; }
[ "$2" = "--out" ] || exit 9
{ echo "PAGE"; jq -r '.steps[] | "\(.id)=\(.status // "-")"' "$1"; } > "$3"
EOS
chmod +x "$WORK/fake-status" "$WORK/fake-render"
export FAKE_LOG="$WORK/fake.log"

sync_() {  # args... -> OUT, ERR, RC; fake status and render, a private TMPDIR
  mkdir -p "$WORK/tmp"
  OUT=$(TMPDIR="$WORK/tmp" IMPL_PLAN_STATUS_BIN="$WORK/fake-status" IMPL_PLAN_RENDER_BIN="$WORK/fake-render" \
        "$SYNC" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}
tmp_empty() { names "$WORK/tmp"; }

case_dir sync-a
: > "$FAKE_LOG"
FAKE_STATUS_SET='{"A1":"yellow","B1":"orange","C1":"red"}' sync_ "$P"
rc_is "sync: exit 0" "$RC" 0
is "sync: the change table lists only steps whose status differs (B1 kept orange; C1 had none)" "$(printf '%s' "$OUT" | head -3)" "STEP  CHANGE           WHY
A1    green -> yellow  why A1
C1    (none) -> red    why C1"
has "sync: then impl-plan-status's counts line" "$OUT" "status: counts line"
has "sync: the page is unknown without --live" "$OUT" "page: unknown"
lacks "sync: no publish line without --stage" "$OUT" "publish:"
DA=$(cd "$D" && pwd -P)
is "sync: status ran as '<plan> --write' and render as '<plan> --out <dir>/index.html'" "$(cat "$FAKE_LOG")" "status $P --write
render $P --out $DA/index.html"
is "  index.html exists next to the plan" "$(head -1 "$D/index.html")" "PAGE"
is "  the plan was scored in place" "$(pj '.steps[0].status')" '"yellow"'
is "  no temp file is left in TMPDIR" "$(tmp_empty)" ""
is "  nor in the plan directory" "$(names "$D")" "index.html plan.json "

case_dir sync-none
FAKE_STATUS_SET='{}' sync_ "$P"
is "sync: no status changed -> 'no changes' first" "$(printf '%s' "$OUT" | head -1)" "no changes"

case_dir sync-discover
: > "$FAKE_LOG"
FAKE_SUGGEST="step E1: acme/gizmos#7 [OPEN] \"x\" matches ZZ-9" sync_ "$P" --discover
is "sync --discover: passed to status" "$(head -1 "$FAKE_LOG" | sed 's/^status [^ ]* //')" "--discover --write"
has "  the suggested PRs are passed on" "$OUT" "step E1: acme/gizmos#7 [OPEN]"

# the copy is taken before scoring
case_dir sync-before
cp "$P" "$D/orig.json"
FAKE_STATUS_SET='{"A1":"red","E1":"yellow"}' sync_ "$P" --before "$D/before.json"
rc_is "sync --before: exit 0" "$RC" 0
is "sync --before: the saved copy is the plan as it was before scoring" "$(sum_of "$D/before.json")" "$(sum_of "$D/orig.json")"
is "  and differs from the scored plan" "$(test "$(sum_of "$D/before.json")" != "$(sum_of "$P")" && echo differs)" "differs"
FAKE_STATUS_SET='{"A1":"red"}' sync_ "$P" --before "$P"
rc_is "sync: --before the plan itself is refused: exit 2" "$RC" 2

# a rerun keeps the baseline (the unattended change count and plan-schedule's cross-check
# measure against the plan as it was before the first scoring)
case_dir sync-rerun
cp "$P" "$D/orig.json"
FAKE_STATUS_SET='{"A1":"red","E1":"yellow"}' sync_ "$P" --before "$D/before.json"
FIRST=$(printf '%s' "$OUT" | head -3)
is "sync twice: the first run saved the original" "$(sum_of "$D/before.json")" "$(sum_of "$D/orig.json")"
FAKE_STATUS_SET='{"A1":"red","E1":"yellow"}' sync_ "$P" --before "$D/before.json"
rc_is "  the second run: exit 0" "$RC" 0
is "  the baseline file is still the original plan, not the scored one" "$(sum_of "$D/before.json")" "$(sum_of "$D/orig.json")"
is "  the change table is measured against it again: same as the first run" "$(printf '%s' "$OUT" | head -3)" "$FIRST"
has "  the table has the changes (A1 and E1)" "$OUT" "A1    green -> red"
is "  one stderr line says the baseline was kept" "$(printf '%s' "$ERR" | grep -c 'keeping the existing --before')" "1"
is "  and that is the only stderr line" "$(printf '%s\n' "$ERR" | grep -c .)" "1"
case_dir sync-rerun-new
FAKE_STATUS_SET='{"A1":"red"}' sync_ "$P" --before "$D/before.json"
lacks "sync: a fresh --before path: no keeping notice" "$ERR" "keeping"
cp "$P" "$D/scored.json"
FAKE_STATUS_SET='{"A1":"red"}' sync_ "$P" --before "$D/before.json" --replace-before
rc_is "sync --replace-before: exit 0" "$RC" 0
is "  the baseline is now the plan as it stood before this run (the scored one)" "$(sum_of "$D/before.json")" "$(sum_of "$D/scored.json")"
is "  so nothing changed this time" "$(printf '%s' "$OUT" | head -1)" "no changes"
lacks "  and no keeping notice" "$ERR" "keeping"
sync_ "$P" --replace-before
rc_is "sync --replace-before without --before: exit 2" "$RC" 2
has "  says so" "$ERR" "--replace-before needs --before"

# page unchanged / changed, publish
case_dir sync-live
FAKE_STATUS_SET='{"A1":"yellow"}' sync_ "$P"
cp "$D/index.html" "$D/live.html"
sync_ "$P" --live "$D/live.html"
is "sync --live identical to the new page: page: unchanged" "$(printf '%s' "$OUT" | grep '^page:')" "page: unchanged"
lacks "  no publish line without --stage" "$OUT" "publish:"
echo "different" > "$D/live.html"
sync_ "$P" --live "$D/live.html"
is "sync --live that differs: page: changed" "$(printf '%s' "$OUT" | grep '^page:')" "page: changed"
printf 'PAGE\nA1=yellow' > "$D/live.html"      # same text but for the final newline
sync_ "$P" --live "$D/live.html"
is "  one byte of difference is a change" "$(printf '%s' "$OUT" | grep '^page:')" "page: changed"
sync_ "$P" --live "$D/missing.html"
rc_is "sync --live of a file that is not there: exit 2 (not 'changed')" "$RC" 2
has "  says so" "$ERR" "cannot read --live"

case_dir sync-stage
FAKE_STATUS_SET='{"A1":"yellow"}' sync_ "$P" --stage "$D/out/nested/stage"
rc_is "sync --stage: exit 0" "$RC" 0
SA=$(cd "$D/out/nested/stage" && pwd -P)
is "  files, exactly the publish_files argument" "$(printf '%s' "$OUT" | grep '^files:')" \
  "files: [{\"as\":\"index.html\",\"path\":\"$SA/index.html\"},{\"as\":\"plan.json\",\"path\":\"$SA/plan.json\"}]"
is "  publish: yes without --live" "$(printf '%s' "$OUT" | grep '^publish:')" "publish: yes"
is "  the staged plan is the scored plan" "$(sum_of "$SA/plan.json")" "$(sum_of "$P")"
is "  the staged page is the new page" "$(sum_of "$SA/index.html")" "$(sum_of "$D/index.html")"
cp "$D/index.html" "$D/live.html"
sync_ "$P" --live "$D/live.html" --stage "$D/stage2"
is "sync --stage with an unchanged page: publish: skip" "$(printf '%s' "$OUT" | grep '^publish:')" "publish: skip"
lacks "  and no files argument" "$OUT" "files:"
is "  (the staged copy is still current)" "$(sum_of "$D/stage2/index.html")" "$(sum_of "$D/index.html")"
echo "old page" > "$D/live.html"
sync_ "$P" --live "$D/live.html" --stage "$D/stage3"
is "sync --stage with a changed page: publish: yes and the files" "$(printf '%s' "$OUT" | grep -cE '^(publish: yes$|files: \[)')" "2"
sync_ "$P" --stage "$D"
rc_is "sync --stage the plan's own directory: refused, exit 2" "$RC" 2
has "  says so" "$ERR" "must not be the plan's own directory"

# --json
case_dir sync-json
FAKE_STATUS_SET='{"A1":"yellow","C1":"red"}' FAKE_STALE='["B1","E1"]' FAKE_WARN=3 sync_ "$P" --json --stage "$D/s" --live "$D/nope-yet"
rc_is "sync --json with an unreadable --live: exit 2" "$RC" 2
echo "old page" > "$D/live.html"
FAKE_STATUS_SET='{"A1":"yellow","C1":"red"}' FAKE_STALE='["B1","E1"]' FAKE_WARN=3 FAKE_SUGGEST="step E1: s" sync_ "$P" --json --stage "$D/s" --live "$D/live.html" --discover
rc_is "sync --json: exit 0" "$RC" 0
SA=$(cd "$D/s" && pwd -P)
is "sync --json: one object, with the changes, page, publish, files, stale, warnings" "$(printf '%s' "$OUT" | jq -cS .)" \
  "$(jq -cnS --arg i "$SA/index.html" --arg p "$SA/plan.json" '{changes: [{id: "A1", from: "green", to: "yellow", why: "why A1"}, {id: "C1", from: null, to: "red", why: "why C1"}],
     page: "changed", publish: "yes", files: [{as: "index.html", path: $i}, {as: "plan.json", path: $p}], stale: 2, warnings: 3, suggestions: ["step E1: s"]}')"
cp "$D/index.html" "$D/live.html"
FAKE_STATUS_SET='{}' sync_ "$P" --json --stage "$D/s" --live "$D/live.html"
is "sync --json, nothing changed: no changes, skip, files null" "$(printf '%s' "$OUT" | jq -c '[.changes, .page, .publish, .files, .warnings, .suggestions]')" '[[],"unchanged","skip",null,0,[]]'
FAKE_STATUS_SET='{}' sync_ "$P" --json
is "sync --json with no --stage and no --live: publish and files null, page unknown" "$(printf '%s' "$OUT" | jq -c '[.page, .publish, .files]')" '["unknown",null,null]'

# status and render failures
case_dir sync-bad
before=$(sum_of "$P")
FAKE_STATUS_RC=2 FAKE_STATUS_ERR="impl-plan-status: steps[0].id: duplicate step id 'A1'" sync_ "$P" --stage "$D/s"
rc_is "sync: status exit 2 (a bad plan) passes through: exit 2" "$RC" 2
has "  its stderr is shown" "$ERR" "duplicate step id 'A1'"
is "  no change table on stdout" "$OUT" ""
is "  nothing rendered, nothing staged" "$(leftovers)" ""
is "  the plan is as it was" "$(sum_of "$P")" "$before"
is "  and no temp file is left in TMPDIR" "$(tmp_empty)" ""
FAKE_STATUS_RC=1 FAKE_STATUS_ERR="impl-plan-status: PR state unknown: fullbay/widgets#11: boom" FAKE_STATUS_SET='{"A1":"yellow"}' sync_ "$P" --stage "$D/s"
rc_is "sync: status exit 1 (gh failed) passes through: exit 1" "$RC" 1
has "  its stderr is shown" "$ERR" "PR state unknown"
has "  the table is still printed" "$OUT" "A1    green -> yellow"
is "  and the page is still rendered" "$(head -1 "$D/index.html")" "PAGE"
has "  and staged" "$OUT" "files: ["
FAKE_STATUS_RC=7 sync_ "$P"
rc_is "sync: status dying with another code: exit 2" "$RC" 2
has "  says so" "$ERR" "impl-plan-status failed (exit 7)"
# with --json, stdout is JSON or nothing: a status failure's text goes to stderr
FAKE_STATUS_RC=2 FAKE_STATUS_STDOUT="impl-plan-status: steps[0].id: duplicate step id 'A1'" sync_ "$P" --json
rc_is "sync --json: status exit 2: exit 2" "$RC" 2
is "  stdout is empty (nothing that is not JSON)" "$OUT" ""
has "  the status text is on stderr" "$ERR" "duplicate step id 'A1'"
FAKE_STATUS_RC=7 FAKE_STATUS_STDOUT="status blew up" sync_ "$P" --json
rc_is "sync --json: status exit 7: exit 2" "$RC" 2
is "  stdout is empty" "$OUT" ""
has "  the status text is on stderr" "$ERR" "status blew up"
FAKE_STATUS_RC=2 FAKE_STATUS_STDOUT="plain mode text" sync_ "$P"
has "sync without --json: the same text is on stderr too" "$ERR" "plain mode text"
is "  and stdout is empty" "$OUT" ""
case_dir sync-rfail
FAKE_RENDER_RC=1 FAKE_STATUS_SET='{"A1":"yellow"}' sync_ "$P"
rc_is "sync: render fails: exit 2" "$RC" 2
has "  says the page is not current" "$ERR" "impl-plan-render failed"
sync_
rc_is "sync: no arguments: exit 2" "$RC" 2
sync_ "$WORK/no-such.json"
rc_is "sync: a missing plan: exit 2" "$RC" 2
sync_ "$P" --bogus
rc_is "sync: an unknown option: exit 2" "$RC" 2
sync_ "$P" "$P"
rc_is "sync: two plans: exit 2" "$RC" 2
sync_ "$P" --stage
rc_is "sync: --stage with no value: exit 2" "$RC" 2
OUT=$("$SYNC" --help 2>&1); RC=$?
rc_is "sync --help: exit 0" "$RC" 0
has "  prints the header usage" "$OUT" "impl-plan-sync PLAN.json [--discover] [--before FILE [--replace-before]] [--live FILE]"
lacks "  stops at the end of the header" "$OUT" "set -uo pipefail"

# ---------------------------------------------------------------------------------------------
# the real status and render, an offline fixture and a stub gh
# ---------------------------------------------------------------------------------------------
cat > "$WORK/gh" <<'EOS'
#!/bin/bash
# Answers every `gh api graphql` PR-state query with $GH_STUB_STATE for each PR it names.
q=""
for a in "$@"; do case "$a" in query=*) q=${a#query=} ;; esac; done
nums=$(printf '%s' "$q" | grep -o 'p[0-9]*:pullRequest' | sed 's/^p\([0-9]*\):.*/\1/')
body=""
for n in $nums; do body="$body${body:+,}\"p$n\":{\"state\":\"${GH_STUB_STATE:-MERGED}\"}"; done
echo "{\"data\":{\"repository\":{$body}}}"
EOS
chmod +x "$WORK/gh"
real_sync() {  # args... -> OUT, ERR, RC
  OUT=$(GH="$WORK/gh" IMPL_PLAN_STATUS_BIN="$REAL_STATUS" IMPL_PLAN_RENDER_BIN="$REAL_RENDER" "$SYNC" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}
case_dir real "$WORK/fixture-real.json"
real_sync "$P" --stage "$D/stage"
rc_is "real status and render: exit 0" "$RC" 0
has "  the table shows the two real changes (A1 yellow -> green, C1 none -> red)" "$OUT" "A1    yellow -> green"
has "  C1 had no status" "$OUT" "C1    (none) -> red"
lacks "  B1 stays orange and is not listed" "$OUT" "B1 "
is "  the plan holds the scored fields" "$(pj '[.steps[0].status, .steps[0].prStates, .steps[2].status]')" '["green",{"fullbay/widgets#11":"MERGED"},"red"]'
has "  the page was rendered with the plan's title" "$(cat "$D/index.html")" "Fixture Plan"
is "  the scored plan is still in the layout impl-plan-set writes (set preserves it)" "$(jq --indent 2 . "$P" | cksum)" "$(sum_of "$P")"
is "  and the staged plan equals it" "$(sum_of "$D/stage/plan.json")" "$(sum_of "$P")"
cp "$D/index.html" "$D/live.html"
real_sync "$P" --live "$D/live.html" --stage "$D/stage"
is "real: a second run changes nothing: no changes" "$(printf '%s' "$OUT" | head -1)" "no changes"
is "  the page is unchanged" "$(printf '%s' "$OUT" | grep '^page:')" "page: unchanged"
is "  and publish is skipped" "$(printf '%s' "$OUT" | grep '^publish:')" "publish: skip"
OUT=$("$NEXT" "$P" --json 2>&1); RC=$?
rc_is "real: impl-plan-next reads the scored plan: exit 0" "$RC" 0
# edit with set, then the real status must accept the result and re-score it
set_ "$P" C1 --done true --add-pr fullbay/widgets#12 --note "edited"
rc_is "real: impl-plan-set edits the scored plan: exit 0" "$RC" 0
real_sync "$P" --live "$D/live.html" --stage "$D/stage"
rc_is "real: impl-plan-status accepts what impl-plan-set wrote: exit 0" "$RC" 0
has "  C1 is now green (manual and done)" "$OUT" "C1    red -> green"
is "  the page changed" "$(printf '%s' "$OUT" | grep '^page:')" "page: changed"
is "  and publish is yes" "$(printf '%s' "$OUT" | grep '^publish:')" "publish: yes"
GH_STUB_STATE=OPEN real_sync "$P"
has "real: an open PR re-scores (A1 green -> yellow)" "$OUT" "A1    green -> yellow"
# real status refuses a cycle that set would have refused
case_dir real-cycle "$WORK/fixture-real.json"
jq '.steps[0].dependsOn = ["D1"]' "$WORK/fixture-real.json" > "$P"
real_sync "$P"
rc_is "real: status exit 2 on a dependency cycle passes through sync: exit 2" "$RC" 2
has "  names the cycle" "$ERR" "dependency cycle"
is "  nothing rendered" "$(leftovers)" ""

echo
echo "impl-plan-tools: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
