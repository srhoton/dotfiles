#!/bin/bash
#
# Tests for impl-plan-boards. The inputs are a synthetic plan.json and synthetic board maps
# (made-up repos and boards only: widgets-svc -> WID, gadgets- -> GAD, ...). Nothing here
# touches the network or the real knowledge/repo-boards.json (every run passes --map), except the
# last section, which only reads the default map (its validity; its emptiness only in the git copy).
#
# Usage: bin/tests/impl-plan-boards.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BOARDS="$HERE/../impl-plan-boards"
WORK=$(mktemp -d) || exit 1
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $(printf '%s' "$2" | head -c 400)"; }
has()    { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 (wanted '$3')" "$2"; fi; }
lacks()  { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1 (did not want '$3')" "$2"; else ok "$1"; fi; }
rc_is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted exit $3)" "exit $2"; fi; }
is()     { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted $3)" "$2"; fi; }

# gen.py OUT [variant]: the fixture plan.
#   S1 widgets-svc                      one board
#   S2 gadgets-api, widgets-svc, gadgets-web   two boards (gadgets repo listed first)
#   S3 no repos
#   S4 zeta-thing                       unmapped
#   S5 acme/widgets-svc                 owner/repo form
#   S6 gadgets-core-lib, gadgets-special, gadgets-api   longest prefix, exact beats prefix
#   S7 widgets-svc, zeta-thing          a mapped and an unmapped repo
cat > "$WORK/gen.py" <<'EOS'
import json, sys
variant = sys.argv[2] if len(sys.argv) > 2 else "full"
def step(i, repos, **kw):
    d = {"id": i, "phase": "p1", "title": "Step " + i, "work": "Work " + i, "plain": "Plain " + i,
         "repos": [{"name": n, "exists": True} for n in repos]}
    d.update(kw)
    return d
steps = [
    step("S1", ["widgets-svc"]),
    step("S2", ["gadgets-api", "widgets-svc", "gadgets-web"]),
    step("S3", []),
    step("S4", ["zeta-thing"]),
    step("S5", ["acme/widgets-svc"]),
    step("S6", ["gadgets-core-lib", "gadgets-special", "gadgets-api"]),
    step("S7", ["widgets-svc", "zeta-thing"]),
]
if variant == "single":
    steps = [step("S1", ["widgets-svc"]), step("S5", ["acme/widgets-svc"])]
if variant == "unmapped-only":
    steps = [step("S4", ["zeta-thing"])]
if variant == "owner":
    steps = [step("S1", ["acme-org/widgets"])]
if variant == "frommap":
    # argv[3] is a valid map: one step naming every key (a prefix key gets a suffix), plus one unmapped repo
    keys = sorted(json.load(open(sys.argv[3]))["repos"])
    names = [k + "probe" if k.endswith("-") else k for k in keys] + ["zzz-unmapped-probe"]
    steps = [step("S1", names)]
epics = None
if variant == "ticketed":
    epics = ["WID-100"]
    steps = [
        step("T1", ["widgets-svc"], tickets=["WID-1"]),                           # one board, ticketed
        step("T2", ["gadgets-api", "widgets-svc"], tickets=["WID-2"]),            # split, only WID ticketed
        step("T3", ["widgets-svc"], tickets=["GAD-5"]),                           # a ticket on another board
        step("T4", ["widgets-svc"], tickets=["WID-7", "WID-8"]),                  # two tickets on the board
        step("T5", [], tickets=["WID-9"]),                                        # no repos: board null
        step("T6", ["widgets-svc"], tickets=["WIDGET-3"]),                        # a longer project key
        step("T7", ["widgets-svc"]),                                              # no tickets at all
        step("T8", ["widgets-svc"], tickets=["XYZ-1"]),                           # old single-board flow: tickets on X, repo maps to WID
        step("T9", ["widgets-svc"], tickets=["XYZ-1", "WID-3"]),                  # on X and on the story's board
        step("T10", ["gadgets-api", "widgets-svc"], tickets=["XYZ-2", "GAD-4"]),  # split; GAD-4 is a sibling's, XYZ-2 is on neither board
    ]
plan = {"title": "Fixture", "slug": "fixture", "source": {"kind": "session", "ref": ""}, "summary": "s"}
if epics is not None:
    plan["epics"] = epics
doc = {"plan": plan, "phases": [{"id": "p1", "title": "Phase one"}], "steps": steps, "questions": []}
if variant == "bad":
    del doc["steps"][0]["phase"]
json.dump(doc, open(sys.argv[1], "w"), indent=2)
EOS

# pyq EXPR: evaluate EXPR over the last output parsed as JSON (variable d), print it as sorted-key JSON.
pyq() { printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps(eval(sys.argv[1]), sort_keys=True))' "$1" 2>&1; }

run() {  # ARGS... -> OUT (stdout), ERR (stderr), RC
  OUT=$("$BOARDS" "$@" 2>"$WORK/err.txt"); RC=$?
  ERR=$(cat "$WORK/err.txt")
}

python3 "$WORK/gen.py" "$WORK/plan.json"
python3 "$WORK/gen.py" "$WORK/single.json" single
python3 "$WORK/gen.py" "$WORK/unmapped.json" unmapped-only
python3 "$WORK/gen.py" "$WORK/bad.json" bad
python3 "$WORK/gen.py" "$WORK/owner.json" owner
python3 "$WORK/gen.py" "$WORK/ticketed.json" ticketed
cat > "$WORK/map.json" <<'EOS'
{
  "version": 1,
  "repos": {
    "widgets-svc": "WID",
    "gadgets-": "GAD",
    "gadgets-core-": "GAC",
    "gadgets-special": "SPC"
  }
}
EOS

# ---- lookup rules ------------------------------------------------------------------
run "$WORK/plan.json" --map "$WORK/map.json"
rc_is "a plan with an unmapped repo: exit 1, and the answer is still printed" "$RC" 1
is "exact name maps" "$(pyq 'd["repos"]["widgets-svc"]')" '"WID"'
is "prefix maps" "$(pyq 'd["repos"]["gadgets-api"]')" '"GAD"'
is "prefix maps another repo" "$(pyq 'd["repos"]["gadgets-web"]')" '"GAD"'
is "longest prefix wins (gadgets-core- over gadgets-)" "$(pyq 'd["repos"]["gadgets-core-lib"]')" '"GAC"'
is "an exact name beats a prefix" "$(pyq 'd["repos"]["gadgets-special"]')" '"SPC"'
is "no match: null" "$(pyq 'd["repos"]["zeta-thing"]')" 'null'
is "unmapped lists exactly the repos with no board" "$(pyq 'd["unmapped"]')" '["zeta-thing"]'
is "owner/repo matches on the part after the slash" "$(pyq 'd["repos"]["acme/widgets-svc"]')" '"WID"'
is "repos are sorted by name" "$(pyq 'list(d["repos"]) == sorted(d["repos"])')" 'true'

cat > "$WORK/map-owner.json" <<'EOS'
{"version": 1, "repos": {"acme/widgets-svc": "OWN", "widgets-svc": "WID", "acme/gadgets-": "OGA"}}
EOS
run "$WORK/plan.json" --map "$WORK/map-owner.json"
is "owner/repo: the full string is tried before the part after the slash" "$(pyq 'd["repos"]["acme/widgets-svc"]')" '"OWN"'
cat > "$WORK/map-ownerprefix.json" <<'EOS'
{"version": 1, "repos": {"widgets-": "WID", "acme/widgets-": "OWN"}}
EOS
run "$WORK/plan.json" --map "$WORK/map-ownerprefix.json"
is "owner/repo: the longest prefix wins across both forms" "$(pyq 'd["repos"]["acme/widgets-svc"]')" '"OWN"'
is "  and a plain name only sees the plain prefix" "$(pyq 'd["repos"]["widgets-svc"]')" '"WID"'
echo '{"version": 1, "repos": {"acme-": "OWN"}}' > "$WORK/map-ownerleak.json"
run "$WORK/owner.json" --map "$WORK/map-ownerleak.json"
rc_is "a plain prefix key does not match the owner (acme- vs acme-org/widgets): unmapped, exit 1" "$RC" 1
is "  acme-org/widgets has no board" "$(pyq 'd["repos"]["acme-org/widgets"]')" 'null'
echo '{"version": 1, "repos": {"widgets": "EXA", "acme-": "OWN"}}' > "$WORK/map-ownerleak4.json"
run "$WORK/owner.json" --map "$WORK/map-ownerleak4.json"
is "  an exact plain key (widgets) still matches acme-org/widgets, ignoring the prefix on the owner" "$(pyq 'd["repos"]["acme-org/widgets"]')" '"EXA"'

# ---- stories: the split ------------------------------------------------------------
run "$WORK/plan.json" --map "$WORK/map.json"
is "stories are one per (step, board), in plan order" \
  "$(pyq '[[s["step"], s["board"]] for s in d["stories"]]')" \
  '[["S1", "WID"], ["S2", "GAD"], ["S2", "WID"], ["S3", null], ["S4", null], ["S5", "WID"], ["S6", "GAC"], ["S6", "SPC"], ["S6", "GAD"], ["S7", "WID"], ["S7", null]]'
is "a split step carries each board's own repos" \
  "$(pyq '[s["repos"] for s in d["stories"] if s["step"] == "S2"]')" '[["gadgets-api", "gadgets-web"], ["widgets-svc"]]'
is "a story carries the step title" "$(pyq 'd["stories"][0]["title"]')" '"Step S1"'
is "a step with no repos appears as a board-null story, not dropped" \
  "$(pyq '[s for s in d["stories"] if s["step"] == "S3"]')" '[{"board": null, "existing": [], "otherTickets": [], "repos": [], "step": "S3", "title": "Step S3"}]'
is "a step with only unmapped repos appears as a board-null story" \
  "$(pyq '[[s["board"], s["repos"]] for s in d["stories"] if s["step"] == "S4"]')" '[[null, ["zeta-thing"]]]'
is "a step with mapped and unmapped repos keeps both (unmapped as the null story)" \
  "$(pyq '[[s["board"], s["repos"]] for s in d["stories"] if s["step"] == "S7"]')" '[["WID", ["widgets-svc"]], [null, ["zeta-thing"]]]'
is "mixedSteps names the step with mapped and unmapped repos (S7), and only it" "$(pyq 'd["mixedSteps"]')" '["S7"]'
is "  S4 (only unmapped) and S3 (no repos) are not mixed" "$(pyq '[x for x in ("S3", "S4") if x in d["mixedSteps"]]')" '[]'
is "every step is present in stories" "$(pyq 'sorted({s["step"] for s in d["stories"]}) == ["S%d" % i for i in range(1, 8)]')" 'true'
is "a plan with no epics reports an empty epics list" "$(pyq 'd["epics"]')" '[]'
is "a plan with no tickets: every story's existing list is empty" "$(pyq 'all(s["existing"] == [] for s in d["stories"])')" 'true'
is "  and so is every otherTickets list" "$(pyq 'all(s["otherTickets"] == [] for s in d["stories"])')" 'true'
# a repo named twice in one step is listed once (the validator rejects it, so call build() directly)
dedup=$(python3 - "$BOARDS" <<'EOS'
import importlib.machinery, importlib.util, json, sys
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("ipb", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("ipb", loader))
loader.exec_module(mod)
doc = {"plan": {}, "steps": [{"id": "S1", "title": "t", "repos": [{"name": "widgets-svc"}, {"name": "gadgets-api"}, {"name": "widgets-svc"}, {"name": "gadgets-api"}]}]}
out = mod.build(doc, {"widgets-svc": "WID", "gadgets-api": "GAD"})
print(json.dumps([[s["board"], s["repos"]] for s in out["stories"]]))
EOS
)
is "a repo named twice in one step is listed once" "$dedup" '[["WID", ["widgets-svc"]], ["GAD", ["gadgets-api"]]]'

# ---- stories: what is already ticketed (idempotent re-runs) ------------------------
run "$WORK/ticketed.json" --map "$WORK/map.json"
rc_is "a fully mapped, ticketed plan: exit 0" "$RC" 0
is "epics is plan.epics" "$(pyq 'd["epics"]')" '["WID-100"]'
is "existing: the step's tickets on the story's own board" \
  "$(pyq '[[s["step"], s["board"], s["existing"]] for s in d["stories"]]')" \
  '[["T1", "WID", ["WID-1"]], ["T2", "GAD", []], ["T2", "WID", ["WID-2"]], ["T3", "WID", []], ["T4", "WID", ["WID-7", "WID-8"]], ["T5", null, []], ["T6", "WID", []], ["T7", "WID", []], ["T8", "WID", []], ["T9", "WID", ["WID-3"]], ["T10", "GAD", ["GAD-4"]], ["T10", "WID", []]]'
is "  a split step is ticketed per board (only its WID story exists)" \
  "$(pyq '[[s["board"], bool(s["existing"])] for s in d["stories"] if s["step"] == "T2"]')" '[["GAD", false], ["WID", true]]'
is "  a ticket on another board does not count (T3 has GAD-5 only)" "$(pyq '[s["existing"] for s in d["stories"] if s["step"] == "T3"]')" '[[]]'
is "  a longer project key does not count (WIDGET-3 is not on WID)" "$(pyq '[s["existing"] for s in d["stories"] if s["step"] == "T6"]')" '[[]]'
is "  a board-null story has no existing list entries even when the step has tickets" "$(pyq '[s["existing"] for s in d["stories"] if s["step"] == "T5"]')" '[[]]'
is "otherTickets: the step's tickets on a board with no story for it, per story" \
  "$(pyq '[[s["step"], s["board"], s["otherTickets"]] for s in d["stories"]]')" \
  '[["T1", "WID", []], ["T2", "GAD", []], ["T2", "WID", []], ["T3", "WID", ["GAD-5"]], ["T4", "WID", []], ["T5", null, ["WID-9"]], ["T6", "WID", ["WIDGET-3"]], ["T7", "WID", []], ["T8", "WID", ["XYZ-1"]], ["T9", "WID", ["XYZ-1"]], ["T10", "GAD", ["XYZ-2"]], ["T10", "WID", ["XYZ-2"]]]'
is "  the old-flow case: tickets on X, repo mapped to WID: nothing existing, the X ticket is other" \
  "$(pyq '[[s["existing"], s["otherTickets"]] for s in d["stories"] if s["step"] == "T8"]')" '[[[], ["XYZ-1"]]]'
is "  a board-null story lists all the step's tickets (T5)" "$(pyq '[s["otherTickets"] for s in d["stories"] if s["step"] == "T5"]')" '[["WID-9"]]'
is "  a split step's sibling-board ticket is not other (T2: WID-2 is not other for GAD)" "$(pyq '[s["otherTickets"] for s in d["stories"] if s["step"] == "T2"]')" '[[], []]'
is "  existing and otherTickets are disjoint on every story" "$(pyq 'all(not set(s["existing"]) & set(s["otherTickets"]) for s in d["stories"])')" 'true'
is "  a fully mapped plan has no mixedSteps" "$(pyq 'd["mixedSteps"]')" '[]'

# ---- boards and crossBoard ---------------------------------------------------------
run "$WORK/plan.json" --map "$WORK/map.json"
is "boards: most stories first, then by key" "$(pyq 'd["boards"]')" '["WID", "GAD", "GAC", "SPC"]'
is "crossBoard is true with more than one board" "$(pyq 'd["crossBoard"]')" 'true'
run "$WORK/single.json" --map "$WORK/map.json"
rc_is "a single-board, fully mapped plan: exit 0" "$RC" 0
is "  crossBoard is false" "$(pyq 'd["crossBoard"]')" 'false'
is "  one board" "$(pyq 'd["boards"]')" '["WID"]'
is "  unmapped is empty" "$(pyq 'd["unmapped"]')" '[]'
run "$WORK/unmapped.json" --map "$WORK/map.json"
rc_is "an all-unmapped plan: exit 1" "$RC" 1
is "  crossBoard is false with no boards" "$(pyq '[d["crossBoard"], d["boards"]]')" '[false, []]'
is "  the step still appears with a null board" "$(pyq '[[s["step"], s["board"]] for s in d["stories"]]')" '[["S4", null]]'
echo '{"version": 1, "repos": {"zeta-": "ZET", "widgets-svc": "WID", "gadgets-": "GAD", "gadgets-core-": "GAC", "gadgets-special": "SPC"}}' > "$WORK/map-full.json"
run "$WORK/plan.json" --map "$WORK/map-full.json"
rc_is "a plan whose repos are all mapped (a plan with a no-repo step too): exit 0" "$RC" 0

# ---- determinism -------------------------------------------------------------------
a=$("$BOARDS" "$WORK/plan.json" --map "$WORK/map.json" 2>/dev/null); b=$("$BOARDS" "$WORK/plan.json" --map "$WORK/map.json" 2>/dev/null)
if [ -n "$a" ] && [ "$a" = "$b" ]; then ok "two runs give identical output"; else bad "non-deterministic output" ""; fi
echo '{"repos": {"gadgets-special": "SPC", "gadgets-core-": "GAC", "gadgets-": "GAD", "widgets-svc": "WID"}, "version": 1}' > "$WORK/map-shuffled.json"
c=$("$BOARDS" "$WORK/plan.json" --map "$WORK/map-shuffled.json" 2>/dev/null)
if [ "$a" = "$c" ]; then ok "the map's key order does not change the output"; else bad "output depends on map key order" "$c"; fi

# ---- exit 2: invalid plan or map -----------------------------------------------------
run "$WORK/bad.json" --map "$WORK/map.json"
rc_is "a plan that fails the schema: exit 2" "$RC" 2
has "  names the field" "$ERR" 'steps[0]'
lacks "  no traceback" "$ERR" 'Traceback'
echo '{nope' > "$WORK/junk.json"
run "$WORK/junk.json" --map "$WORK/map.json"
rc_is "a plan that is not JSON: exit 2" "$RC" 2
run "$WORK/missing.json" --map "$WORK/map.json"
rc_is "a missing plan: exit 2" "$RC" 2
lacks "  no traceback" "$ERR" 'Traceback'
run "$WORK/plan.json" --map "$WORK/junk.json"
rc_is "a map that is not JSON: exit 2" "$RC" 2
has "  names the map" "$ERR" 'junk.json'
lacks "  no traceback" "$ERR" 'Traceback'
run "$WORK/plan.json" --map "$WORK/no-such-map.json"
rc_is "a missing map is an empty map: exit 1 (everything unmapped), not 2" "$RC" 1
is "  every repo is unmapped" "$(pyq '[d["unmapped"], d["boards"]]')" '[["acme/widgets-svc", "gadgets-api", "gadgets-core-lib", "gadgets-special", "gadgets-web", "widgets-svc", "zeta-thing"], []]'
lacks "  no traceback" "$ERR" 'Traceback'
run "$WORK/plan.json" --map "$WORK"
rc_is "a map path that is a directory (present but unreadable): still exit 2" "$RC" 2
lacks "  no traceback" "$ERR" 'Traceback'
badmap() {  # NAME JSON: a map that must be rejected
  echo "$2" > "$WORK/badmap.json"
  run "$WORK/plan.json" --map "$WORK/badmap.json"
  rc_is "malformed map ($1): exit 2" "$RC" 2
  lacks "  no traceback ($1)" "$ERR" 'Traceback'
}
badmap "lowercase board key" '{"version": 1, "repos": {"widgets-svc": "wid"}}'
badmap "board key starting with a digit" '{"version": 1, "repos": {"widgets-svc": "1WID"}}'
badmap "board key with a dash" '{"version": 1, "repos": {"widgets-svc": "WID-1"}}'
badmap "board is not a string" '{"version": 1, "repos": {"widgets-svc": 5}}'
badmap "board is null" '{"version": 1, "repos": {"widgets-svc": null}}'
badmap "repo name is not a repo name" '{"version": 1, "repos": {"bad name": "WID"}}'
badmap "wrong version" '{"version": 2, "repos": {}}'
badmap "version is a boolean" '{"version": true, "repos": {}}'
badmap "repos is a list" '{"version": 1, "repos": []}'
badmap "missing repos" '{"version": 1}'
badmap "extra key" '{"version": 1, "repos": {}, "other": 1}'
badmap "top level is a list" '[]'
run
rc_is "no arguments: usage, exit 2" "$RC" 2
run "$WORK/plan.json" --replace --map "$WORK/map.json"
rc_is "--replace without --set: exit 2" "$RC" 2

# ---- --set -------------------------------------------------------------------------
M="$WORK/set.json"
rm -f "$M"
run --set widgets-svc=WID --map "$M"
rc_is "--set creates a map that does not exist: exit 0" "$RC" 0
is "  written as a version 1 map" "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$M")" '{"repos": {"widgets-svc": "WID"}, "version": 1}'
run "$WORK/single.json" --map "$M"
rc_is "  and the helper reads it back: exit 0" "$RC" 0
run --set gadgets-=GAD zeta-thing=ZET --map "$M"
rc_is "--set takes several pairs (and a prefix key): exit 0" "$RC" 0
run "$WORK/plan.json" --map "$M"
is "  all three are in the map" "$(pyq '[d["repos"]["gadgets-api"], d["repos"]["zeta-thing"], d["repos"]["widgets-svc"]]')" '["GAD", "ZET", "WID"]'
run --set acme/tools=TLS --set acme/gizmos-=GIZ --map "$M"
rc_is "--set may be repeated, and takes owner/repo names: exit 0" "$RC" 0
is "  keys are written sorted" "$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["repos"]; print(list(r)==sorted(r))' "$M")" 'True'

before=$(cat "$M")
run --set widgets-svc=OTH --map "$M"
rc_is "--set refuses to change an existing mapping: exit 2" "$RC" 2
has "  names the repo and both boards" "$ERR" 'widgets-svc'
has "  says how to override" "$ERR" '--replace'
is "  the map is untouched" "$(cat "$M")" "$before"
run --set widgets-svc=OTH gadgets-=NEW fresh-repo=FRE --map "$M"
rc_is "a conflicting pair in a batch: exit 2" "$RC" 2
is "  nothing from the batch is written" "$(cat "$M")" "$before"
run --set widgets-svc=WID --map "$M"
rc_is "--set of the same mapping again is a no-op: exit 0" "$RC" 0
is "  the map is unchanged" "$(cat "$M")" "$before"
run --set widgets-svc=OTH --replace --map "$M"
rc_is "--replace changes an existing mapping: exit 0" "$RC" 0
run "$WORK/single.json" --map "$M"
is "  the new board is used" "$(pyq 'd["boards"]')" '["OTH"]'
run --set dup=AAA dup=BBB --map "$M"
rc_is "the same repo given two boards in one call: exit 2" "$RC" 2

before=$(cat "$M")
for arg in 'widgets=wid' 'widgets=1AB' 'widgets=' '=WID' 'widgets' 'widgets=WID-1' 'bad name=WID' 'a/b/c=WID'; do
  run --set "$arg" --map "$M"
  rc_is "--set rejects '$arg': exit 2" "$RC" 2
  lacks "  no traceback" "$ERR" 'Traceback'
done
is "rejected --set calls leave the map untouched" "$(cat "$M")" "$before"
run --set a=AAA "$WORK/plan.json" --map "$M"
rc_is "--set together with a PLAN.json: exit 2" "$RC" 2

# atomic: the file is replaced by a rename (new inode), no temp files are left, the mode is kept readable
ino() { python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }
D="$WORK/atomic"; mkdir "$D"; cp "$WORK/map.json" "$D/m.json"
i1=$(ino "$D/m.json")
run --set newrepo=NEW --map "$D/m.json"
i2=$(ino "$D/m.json")
if [ "$i1" != "$i2" ]; then ok "--set replaces the file by rename (temp file plus rename), not in place"; else bad "--set rewrote the file in place" "inode $i1"; fi
is "  no temp files are left in the directory" "$(ls -A "$D")" "m.json"
is "  the map is mode 644" "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$D/m.json")" '0o644'
is "  the old entries survive" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["repos"]["gadgets-special"])' "$D/m.json")" 'SPC'
# a failed write leaves the map as it was
cp "$D/m.json" "$D/before.json"; chmod a-w "$D"
run --set another=ANO --map "$D/m.json"
chmod u+w "$D"
if [ "$(id -u)" = 0 ]; then ok "(running as root: the read-only directory case is skipped)"; else
  rc_is "--set into a directory it cannot write: exit 2" "$RC" 2
  lacks "  no traceback" "$ERR" 'Traceback'
  is "  the map is as it was" "$(cat "$D/m.json")" "$(cat "$D/before.json")"
fi

# --set against a malformed existing map: refused, file untouched
for junk in '{nope' '{"version": 1, "repos": {"widgets-svc": "wid"}}' '[]'; do
  printf '%s\n' "$junk" > "$WORK/malformed.json"
  run --set fresh=FRE --map "$WORK/malformed.json"
  rc_is "--set against a malformed map ($junk): exit 2" "$RC" 2
  has "  names the map" "$ERR" 'malformed.json'
  lacks "  no traceback" "$ERR" 'Traceback'
  is "  the file is untouched" "$(cat "$WORK/malformed.json")" "$junk"
done
is "  and no temp file was left behind" "$(find "$WORK" -maxdepth 1 -name '.repo-boards-*' | wc -l | tr -d ' ')" '0'

# a symlinked map keeps its link: the target is replaced, in the target's directory
mkdir "$WORK/real" "$WORK/links"
cp "$WORK/map.json" "$WORK/real/m.json"; chmod 600 "$WORK/real/m.json"
ln -s "$WORK/real/m.json" "$WORK/links/m.json"
run --set linked=LNK --map "$WORK/links/m.json"
rc_is "--set through a symlinked map: exit 0" "$RC" 0
if [ -L "$WORK/links/m.json" ]; then ok "  the symlink is still a symlink"; else bad "  the symlink was replaced by a regular file" "$(ls -l "$WORK/links")"; fi
is "  the link's target got the new mapping" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["repos"]["linked"])' "$WORK/real/m.json")" 'LNK'
is "  no temp file in the link's directory" "$(ls -A "$WORK/links")" 'm.json'
is "  no temp file in the target's directory" "$(ls -A "$WORK/real")" 'm.json'
is "  the existing file's mode (600) is kept" "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$WORK/real/m.json")" '0o600'
# a symlink to a file that does not exist yet is created at the target
ln -s "$WORK/real/new.json" "$WORK/links/dangling.json"
run --set fresh=FRE --map "$WORK/links/dangling.json"
rc_is "--set through a dangling symlink creates the target: exit 0" "$RC" 0
if [ -L "$WORK/links/dangling.json" ] && [ -f "$WORK/real/new.json" ]; then ok "  the link is kept and the target exists"; else bad "  dangling link handling" "$(ls -l "$WORK/links" "$WORK/real")"; fi

# a map that changes between the read and the rename is not overwritten (the helper is called directly)
stale=$(python3 - "$BOARDS" "$WORK" <<'EOS'
import importlib.machinery, importlib.util, json, os, sys
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("ipb", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("ipb", loader))
loader.exec_module(mod)
work = sys.argv[2]
path = os.path.join(work, "race.json")
open(path, "w").write('{"version": 1, "repos": {"a-svc": "AAA"}}\n')
# wrap read_bytes so another writer changes the file right after set_mappings' first read
orig_rb = mod.read_bytes
calls = []
def racing_rb(p):
    data = orig_rb(p)
    if not calls:
        calls.append(1)
        open(path, "w").write('{"version": 1, "repos": {"a-svc": "AAA", "other-svc": "OTH"}}\n')
    return data
mod.read_bytes = racing_rb
try:
    mod.set_mappings(["b-svc=BBB"], path, False, mod.REPO_RE)
    print("no error")
except mod.MapError as e:
    print("MapError:", e)
print("file:", json.dumps(json.load(open(path)), sort_keys=True))
print("temp files:", [n for n in os.listdir(work) if n.startswith(".repo-boards-")])
EOS
)
has "a map changed between the read and the rename: --set aborts" "$stale" 'MapError: '
has "  with a message that says to rerun" "$stale" 'rerun'
has "  and the other writer's content is intact" "$stale" 'file: {"repos": {"a-svc": "AAA", "other-svc": "OTH"}, "version": 1}'
has "  and no temp file is left" "$stale" 'temp files: []'
# the same check when the file appears after a "no file" read
absent_race=$(python3 - "$BOARDS" "$WORK" <<'EOS'
import importlib.machinery, importlib.util, json, os, sys
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("ipb", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("ipb", loader))
loader.exec_module(mod)
path = os.path.join(sys.argv[2], "race2.json")
open(path, "w").write('{"version": 1, "repos": {}}\n')
try:
    mod.write_map_atomic(path, {"x-svc": "XXX"}, None)
    print("no error")
except mod.MapError as e:
    print("MapError")
EOS
)
is "  a file that appeared after a 'no file' read is not overwritten either" "$absent_race" 'MapError'

# --set does not load the validator: a copy of the script with no impl-plan-status next to it
mkdir "$WORK/lone"; cp "$BOARDS" "$WORK/lone/impl-plan-boards"
run_lone() { OUT=$("$WORK/lone/impl-plan-boards" "$@" 2>"$WORK/err.txt"); RC=$?; ERR=$(cat "$WORK/err.txt"); }
run_lone --set alone=ALN --map "$WORK/lone/m.json"
rc_is "--set works without impl-plan-status beside the script: exit 0" "$RC" 0
run_lone "$WORK/plan.json" --map "$WORK/lone/m.json"
rc_is "plan mode without impl-plan-status: exit 2" "$RC" 2
has "  names impl-plan-status" "$ERR" 'impl-plan-status'
lacks "  no traceback" "$ERR" 'Traceback'
lacks "  no assertion" "$ERR" 'AssertionError'
# the local REPO_RE and the validator's must not drift apart
same=$(python3 - "$BOARDS" "$HERE/../impl-plan-status" <<'EOS'
import importlib.machinery, importlib.util, sys
sys.dont_write_bytecode = True
def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    mod = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, loader))
    loader.exec_module(mod)
    return mod
print(load("a", sys.argv[1]).REPO_RE.pattern == load("b", sys.argv[2]).REPO_RE.pattern)
EOS
)
is "the helper's REPO_RE is the validator's REPO_RE" "$same" 'True'

# ---- the shipped map ---------------------------------------------------------------
SHIPPED="$HERE/../../knowledge/repo-boards.json"
if [ -f "$SHIPPED" ]; then
  # The file is machine-local in a live ~/.claude (it holds saved mappings), so its contents are only
  # checked for validity there. Emptiness is asserted only for the copy tracked and unmodified in git.
  SHIPPED_DIR=$(dirname "$SHIPPED")
  if git -C "$SHIPPED_DIR" ls-files --error-unmatch -- "$SHIPPED" >/dev/null 2>&1 \
     && git -C "$SHIPPED_DIR" diff --quiet -- "$SHIPPED" 2>/dev/null; then
    MAP_MODE=shipped
  else
    MAP_MODE=live
  fi
  echo "note  shipped-map checks: $MAP_MODE mode ($( [ "$MAP_MODE" = shipped ] && echo 'tracked and unmodified in git: must be the empty map' || echo 'not a pristine git copy: must be a valid version 1 map, contents not asserted'))"
  # Validity: the script's own loader (version 1, exactly the keys version and repos, repos an object of
  # repo name -> Jira project key), so the test cannot accept a map the script would reject.
  valid=$(python3 - "$BOARDS" "$SHIPPED" <<'EOS'
import importlib.machinery, importlib.util, sys
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("ipb", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("ipb", loader))
loader.exec_module(mod)
try:
    mod.read_map(sys.argv[2], mod.REPO_RE)
    print("valid")
except mod.MapError as e:
    print("invalid: " + str(e))
EOS
)
  is "the map file is a valid version 1 map" "$valid" 'valid'
  if [ "$valid" = valid ]; then
    if [ "$MAP_MODE" = shipped ]; then
      is "the shipped map is empty" "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$SHIPPED")" '{"repos": {}, "version": 1}'
      run "$WORK/single.json"
      rc_is "the default map (the shipped one) is read when --map is absent: all unmapped, exit 1" "$RC" 1
    fi
    # Contents-independent: a plan naming every mapped repo and one unmapped repo reads the same with and
    # without --map pointing at the default file (a different file would give a different answer).
    python3 "$WORK/gen.py" "$WORK/frommap.json" frommap "$SHIPPED"
    run "$WORK/frommap.json"; def_out=$OUT; def_rc=$RC
    run "$WORK/frommap.json" --map "$SHIPPED"
    is "the default map is the shipped file: same output with and without --map" "$def_out" "$OUT"
    is "  and the same exit code" "$def_rc" "$RC"
    has "  and the probe repo with no mapping is unmapped" "$OUT" '"zzz-unmapped-probe"'
    rc_is "  and so the run exits 1" "$RC" 1
  fi
else
  bad "the shipped knowledge/repo-boards.json exists" "$SHIPPED"
fi
if ls "$HERE"/../__pycache__ >/dev/null 2>&1; then bad "importing the validator left bytecode in bin/" "$(ls "$HERE"/../__pycache__)"; else ok "importing the validator leaves no bytecode in bin/"; fi

echo
echo "impl-plan-boards: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
