#!/bin/bash
#
# Tests for prospect-trace. No AWS call is made: usage errors are rejected before any
# session is built, and the pure functions (PII filter, outcome classifiers, routing,
# exit codes, --watch change detection) are imported from the script and run under
# `uv run` with fixed inputs.
#
# Usage: bin/tests/prospect-trace.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PT="${PROSPECT_TRACE_SCRIPT:-$HERE/../prospect-trace}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "      stdout: $OUT" | head -5; echo "      stderr: $ERR" | head -5; }

assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_out_has() { if printf '%s\n' "$OUT" | grep -qF -- "$2"; then ok "$1"; else bad "$1" "stdout missing: $2"; fi; }
assert_err_has() { if printf '%s\n' "$ERR" | grep -qF -- "$2"; then ok "$1"; else bad "$1" "stderr missing: $2"; fi; }

run_pt() {
  local errf="$WORK/stderr.txt"
  OUT=$("$PT" "$@" 2>"$errf" < /dev/null)
  RC=$?
  ERR=$(cat "$errf")
}

# ---- 1. help and usage ---------------------------------------------------------------
run_pt --help
assert_eq "help - exit 0" 0 "$RC"
assert_out_has "help - names the entity option" "--entity-id"
assert_out_has "help - documents the exit codes" "4 still waiting"

check_usage() { # name args...
  local name="$1"; shift
  run_pt "$@"
  assert_eq "$name - exit 3" 3 "$RC"
  assert_eq "$name - nothing on stdout" "" "$OUT"
}
check_usage "no arguments"
check_usage "unknown flag" --bogus
check_usage "entity and name together" --entity-id 5 --name x
check_usage "entity id zero" --entity-id 0
check_usage "entity id not a number" --entity-id abc
check_usage "empty name" --name ""
check_usage "watch below the minimum" --entity-id 5 --watch 5
check_usage "unknown env" --entity-id 5 --envs dev,sandbox
check_usage "datalake is not a reportable env" --entity-id 5 --envs datalake
check_usage "bad since" --entity-id 5 --since banana
check_usage "since in the future" --entity-id 5 --since 2999-01-01T00:00:00Z
check_usage "a profile cannot be chosen" --entity-id 5 --profile fb-qa-non-prod/Admin
assert_err_has "usage error names the problem" "unrecognized arguments"

# ---- 2. pure functions ---------------------------------------------------------------
UNIT=$(PYTHONDONTWRITEBYTECODE=1 PT_PATH="$PT" uv run --quiet --with boto3 python - <<'PY' 2>&1
import importlib.machinery, importlib.util, json, os, sys
from datetime import datetime, timedelta, timezone

path = os.environ["PT_PATH"]
loader = importlib.machinery.SourceFileLoader("prospect_trace", path)
spec = importlib.util.spec_from_loader("prospect_trace", loader)
pt = importlib.util.module_from_spec(spec)
sys.modules["prospect_trace"] = pt
loader.exec_module(pt)

def check(name, cond, detail=""):
    print(("PASS  " if cond else "FAIL  ") + name + ("" if cond else f"\n      {detail}"))

def eq(name, got, want):
    check(name, got == want, f"expected {want!r} got {got!r}")

T = lambda s: datetime.fromisoformat(s).replace(tzinfo=timezone.utc)
NOW = T("2026-12-02T22:30:00")

# -- PII filter
dirty = {"name": "Shop", "billingContact": {"firstName": "A", "lastName": "B", "emailAddress": "x@y.com",
         "phone": "1", "billingCity": "Phoenix"}, "users": [{"email": "a@b.co", "role": "SIGNUP", "Phone2": "2"}],
         "eventPhone": "3", "FIRSTNAME": "Z"}
clean = pt.scrub(dirty)
eq("scrub drops email/phone/first/last at every depth, case-insensitively", clean,
   {"name": "Shop", "billingContact": {"billingCity": "Phoenix"}, "users": [{"role": "SIGNUP"}]})
check("scrub keeps shop title", pt.scrub({"title": "Random Shop Name"}) == {"title": "Random Shop Name"})
txt = pt.redact_text('failed for grow-signup+test@example.com {"firstName":"Josh","phone":"480-555-1234","ok":"y"}')
check("redact_text removes emails", "grow-signup" not in txt and "example.com" not in txt, txt)
check("redact_text removes JSON PII values", "Josh" not in txt and "480" not in txt and '"ok":"y"' in txt, txt)
rep_json = json.dumps(pt.scrub({"stages": {"x": [{"evidence": "ok", "emailAddress": "a@b.co"}]}}))
check("scrub applies to the --json shape", "emailAddress" not in rep_json, rep_json)

# -- routing
env_vars = {"DEMO_ENTITY_IDS": "1,3,1073", "DEMO_ENTITY_ENVIRONMENTS": "dev,qa,stage,demo",
            "OTHER_ENTITY_ENVIRONMENTS": "prod"}
eq("demo-list entity routes to dev,qa,stage,demo", pt.routing_for(1, env_vars)[0], ["dev", "qa", "stage", "demo"])
eq("other entity routes to prod only", pt.routing_for(12677, env_vars)[0], ["prod"])
eq("1073 is exact, 10730 is not demo", pt.routing_for(10730, env_vars)[0], ["prod"])
eq("missing env vars fall back to the documented routing", pt.routing_for(5, {})[0], ["prod"])

# -- ledger classifier
eq("REQUESTED with eventId on a routed env is OK",
   pt.classify_ledger({"status": "REQUESTED", "eventId": "e1"}, True, None)[0], "OK")
eq("REQUESTED on an unrouted env contradicts routing", pt.classify_ledger({"status": "REQUESTED", "eventId": "e1"}, False, None)[0], "FAIL")
eq("NOT_ROUTED on an unrouted env is N-A", pt.classify_ledger({"status": "NOT_ROUTED", "reason": "routed to prod"}, False, None)[0], "N-A")
eq("NOT_ROUTED on a routed env contradicts routing", pt.classify_ledger({"status": "NOT_ROUTED"}, True, None)[0], "FAIL")
eq("no row on a routed env is WAIT", pt.classify_ledger(None, True, None)[0], "WAIT")
eq("no row on an unrouted env is N-A", pt.classify_ledger(None, False, None)[0], "N-A")
eq("a poller failed entry is FAIL", pt.classify_ledger({"status": "REQUESTED", "eventId": "e"}, True, [[3, "qa"]])[0], "FAIL")
eq("an unknown ledger status waits", pt.classify_ledger({"status": "HELD"}, True, None)[0], "WAIT")

# -- poller log
runs = [(T("2026-12-02T22:10:23"), 'run-complete {"published": [[11533, "prod"]], "failed": [], "notRouted": [[11533, "demo", 12677]]}'),
        (T("2026-12-02T22:11:23"), 'run-complete {"published": [], "failed": [[11533, "qa", "boom"]]}'),
        (T("2026-12-02T22:12:23"), "run-complete not json")]
first, failed = pt.parse_poller_lines(runs, 11533, "prod")
eq("published time is the first run-complete naming [loc, env]", first, T("2026-12-02T22:10:23"))
eq("notRouted entries are not published", pt.parse_poller_lines(runs, 11533, "demo")[0], None)
eq("failed entries are returned", pt.parse_poller_lines(runs, 11533, "qa")[1], [[11533, "qa", "boom"]])

# -- int-create-account-fun classifier
def L(*msgs):
    return [(T("2026-12-02T21:45:25"), m) for m in msgs]
START = "START RequestId: r1 Version: $LATEST"
started = L(START, '{"message":"entity.json written","bucket":"b","key":"outbound/1/entity.json"}',
            '{"message":"EntityMigrationStarted.v1 published"}')
res = pt.classify_create(started)
eq("EntityMigrationStarted is OK", res["status"], "OK")
check("OK evidence names the entity.json location", "s3://b/outbound/1/entity.json" in res["evidence"], res["evidence"])
real = L(START, '2026\tr1\tWARN\t{"message":"x already holds y from a real migration","Reason":"real-seed"}')
eq("real-seed is N-A", pt.classify_create(real)["status"], "N-A")
nr = '2026\tr1\tERROR\tInvoke Error \t{"errorType":"ProspectAccountNotReadyError","errorMessage":"Prospect account not ready (no-account) for legacyEntityId=1"}'
res = pt.classify_create(L(START, nr, START, nr, START, nr))
eq("not-ready after 3 attempts is FAIL", res["status"], "FAIL")
check("FAIL reports the reason and attempts", res["reason"] == "no-account" and res["attempts"] == 3, str(res))
res = pt.classify_create(L(START, nr, START, nr))
eq("not-ready after 2 attempts is still WAIT", res["status"], "WAIT")
eq("WAIT reports the attempt count", res["attempts"], 2)
other = L(START, '2026\tr1\tERROR\tInvoke Error \t{"errorType":"TypeError","errorMessage":"boom for a@b.com"}')
res = pt.classify_create(other)
eq("any other error is FAIL", res["status"], "FAIL")
check("FAIL carries errorType and errorMessage, redacted", "TypeError: boom" in res["evidence"] and "a@b.com" not in res["evidence"], res["evidence"])
eq("no lines is WAIT", pt.classify_create([])["status"], "WAIT")
eq("first match wins: a later success beats an earlier not-ready",
   pt.classify_create(L(START, nr, START, '{"message":"EntityMigrationStarted.v1 published"}'))["status"], "OK")

# -- migration classifier
def run(status, start, **kw):
    return {"executionArn": "arn:" + start, "startTime": start, "endTime": start, "status": status,
            "message": "m", "sfnStatus": "X", **kw}
hist = lambda r: "AccessDeniedException: User: arn:aws:sts::1:assumed-role/mig-copy-mg-fun/x is not authorized to perform: dynamodb:GetItem on resource: table/mig-migration-common-iac"
runs = [run("COMPLETED", "2026-12-02T21:55:05Z"), run("FAILED", "2026-12-02T21:45:26Z")]
res = pt.classify_migration(runs, None, hist)
eq("latest COMPLETED is OK", res["status"], "OK")
eq("an earlier failure is kept", len(res["earlier"]), 1)
check("the earlier failure matches the mig-copy signature", pt.known_signature(res["earlier"][0]["error"]) is not None)
eq("latest FAILED is FAIL", pt.classify_migration([run("FAILED", "2026-12-02T21:55:05Z"), run("COMPLETED", "2026-12-01T21:55:05Z")], None, hist)["status"], "FAIL")
eq("PROCESSING waits", pt.classify_migration([run("PROCESSING", "2026-12-02T21:55:05Z")], None, hist)["status"], "WAIT")
eq("no runs waits", pt.classify_migration([], None, hist)["status"], "WAIT")
eq("runs before --since are ignored", pt.classify_migration([run("COMPLETED", "2026-12-01T00:00:00Z")], T("2026-12-02T00:00:00"), hist)["status"], "WAIT")
eq("UNDO_COMPLETED is FAIL", pt.classify_migration([run("UNDO_COMPLETED", "2026-12-02T21:55:05Z")], None, hist)["status"], "FAIL")
fallback = pt.classify_migration([run("FAILED", "2026-12-02T21:55:05Z", errorMessage=json.dumps({"errorType": "E", "errorMessage": "from table"}))], None, lambda r: None)
check("a missing history falls back to the table's errorMessage", "E: from table" in fallback["evidence"], fallback["evidence"])

# -- env state and exit code
R = lambda stage, env, status: pt.Row(stage, env, status, None, "", env=env)
done = [R("poller", "prod", "OK"), R("create", "prod", "OK"), R("migration", "prod", "OK"), R("account", "prod", "OK"), R("psp", "prod", "OK"), R("index", "prod", "WARN")]
eq("all required stages OK is DONE (an index WARN does not block)", pt.env_state(done), "DONE")
eq("any FAIL is FAILED", pt.env_state(done + [R("create", "prod", "FAIL")]), "FAILED")
eq("a WAIT is WAITING", pt.env_state(done + [R("psp", "prod", "WAIT")]), "WAITING")
eq("a SKIP is SKIPPED", pt.env_state(done + [R("psp", "prod", "SKIP")]), "SKIPPED")
eq("N-A counts as done", pt.env_state([R("poller", "dev", "OK"), R("create", "dev", "N-A")]), "DONE")
eq("exit 0 when every env is DONE", pt.exit_code({"prod": "DONE"}, []), 0)
eq("exit 1 beats everything", pt.exit_code({"prod": "FAILED", "qa": "SKIPPED", "dev": "WAITING"}, []), 1)
eq("exit 2 when a check was skipped", pt.exit_code({"prod": "SKIPPED", "qa": "WAITING"}, []), 2)
eq("exit 4 when still waiting", pt.exit_code({"prod": "WAITING"}, []), 4)
eq("exit 4 when the lake trigger is still WAIT", pt.exit_code({"prod": "DONE"}, [R("lake", None, "WAIT")]), 4)

def report(rows, states):
    return pt.Report(5, "t", ["prod"], "why", NOW, NOW, rows, states, 0, [1])
eq("settled: all DONE with no WAIT row", pt.settled(report(done, {"prod": "DONE"})), True)
eq("settled: a FAILED env is terminal too", pt.settled(report(done, {"prod": "FAILED"})), True)
eq("settled: a WAIT row anywhere (even the index) keeps watching", pt.settled(report(done + [R("index", "prod", "WAIT")], {"prod": "DONE"})), False)
eq("settled: a WAITING env keeps watching", pt.settled(report(done, {"prod": "WAITING"})), False)

# -- problems and known signatures
rows = [pt.Row("create", "qa", "FAIL", None, "ProspectAccountNotReadyError (no-account), 3 attempts", env="qa"),
        pt.Row("index", "qa", "WARN", None, "no row", env="qa", known=pt.INDEX_RULE_SIGNATURE),
        pt.Row("psp", "qa", "OK", None, "ok", env="qa", details=["! outbox delivery: unavailable (AWS AccessDenied)"])]
probs = pt.build_problems(rows)
eq("problems list FAIL, WARN and flagged details", [p["status"] for p in probs], ["FAIL", "WARN", "WARN"])
eq("a no-account FAIL gets the index-rule-source cause when the index is empty", probs[0]["known"], pt.INDEX_RULE_SIGNATURE)

# -- --watch change detection
a = pt.Row("psp", "prod", "OK", None, "act projection", env="prod",
           details=["gate activity: 40 calls", "work records: 2"], volatile=("gate activity", "denied=0"))
b = pt.Row("psp", "prod", "OK", None, "act projection", env="prod",
           details=["gate activity: 55 calls", "work records: 2"], volatile=("gate activity", "denied=0"))
c = pt.Row("psp", "prod", "OK", None, "act projection", env="prod",
           details=["gate activity: 55 calls", "work records: 3"], volatile=("gate activity", "denied=0"))
la, lb, lc = (pt.watch_lines([r], {"prod": "DONE"}) for r in (a, b, c))
eq("traffic counts alone are not a change", {k: v[0] for k, v in la.items()}, {k: v[0] for k, v in lb.items()})
check("a real value change is a change", {k: v[0] for k, v in lb.items()} != {k: v[0] for k, v in lc.items()})

# -- helpers
eq("since 90m", pt.parse_since("90m", NOW), NOW - timedelta(minutes=90))
eq("since 2d", pt.parse_since("2d", NOW), NOW - timedelta(days=2))
eq("since ISO Z", pt.parse_since("2026-12-02T10:00:00Z", NOW), T("2026-12-02T10:00:00"))
try:
    pt.parse_since("0h", NOW); check("since 0h is rejected", False)
except ValueError:
    check("since 0h is rejected", True)
eq("sql_quote doubles single quotes", pt.sql_quote("O'Neil's"), "O''Neil''s")
eq("athena output: status line then JSON", pt.parse_athena_output('athena-q: SUCCEEDED qid=x\n[{"a":"1"}]'), [{"a": "1"}])
eq("athena output: no rows", pt.parse_athena_output("athena-q: SUCCEEDED qid=x\n[]"), [])
eq("dms timestamps are read as UTC", pt.parse_dms("2026-12-02 22:08:55.000000"), T("2026-12-02T22:08:55"))
os.environ["AWS_SESSION_TOKEN"] = "t"; os.environ["AWS_PROFILE"] = "p"
check("clean_env strips AWS_SESSION_TOKEN and AWS_PROFILE", "AWS_SESSION_TOKEN" not in pt.clean_env() and "AWS_PROFILE" not in pt.clean_env())
check("profile map never uses an Admin role for qa/stage/prod/demo",
      all(pt.PROFILES[e][0].endswith("/ReadOnly") for e in ("qa", "stage", "prod", "demo")))
PY
)
UNIT_RC=$?
OUT="$UNIT"; ERR=""
while IFS= read -r line; do
  case "$line" in
    PASS*) PASS=$((PASS + 1)); echo "$line" ;;
    FAIL*) FAIL=$((FAIL + 1)); echo "$line" ;;
    "      "*) echo "$line" ;;
    *) [ -n "$line" ] && echo "      unit output: $line" ;;
  esac
done <<< "$UNIT"
if [ "$UNIT_RC" -ne 0 ]; then FAIL=$((FAIL + 1)); echo "FAIL  unit tests crashed (exit $UNIT_RC)"; fi
UNIT_PASSES=$(printf '%s\n' "$UNIT" | grep -c '^PASS')
if [ "$UNIT_PASSES" -ge 60 ]; then ok "unit tests ran to the end ($UNIT_PASSES checks)"; else bad "unit tests ran to the end" "only $UNIT_PASSES checks passed"; fi

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
