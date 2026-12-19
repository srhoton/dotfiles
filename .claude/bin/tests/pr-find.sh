#!/bin/bash
#
# Tests for pr-find. `gh` is replaced through the GH env var by a stub that answers the search
# GraphQL query from a per-case world.json and logs every call with its time (no network).
# Everything here is made up: owners acme and globex, repos widgets/gadgets, keys RC-226, RC-2261,
# AB-7, ZZ-9. "fullbay" appears only as the default-owner string the script is expected to use.
#
# Usage: bin/tests/pr-find.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
FIND="$HERE/../pr-find"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
export PR_FIND_SLEEP=0 PR_FIND_BACKOFF=0

# Stub gh. $STUB_DIR/world.json:
#   {"prs": [{repo, number, state OPEN|MERGED|CLOSED, title, branch, body}...],   (search order)
#    "page": N          (hits per page, default 100)
#    "behave": {KEY: {"mode": "403"|"403plain"|"403hint"|"429"|"secondary"|"502"|"fatal"|"partial"|
#                             "partialreal"|"nullnode", "fail": K | "always"}}}
# The search is deliberately fuzzy like GitHub's: a PR is a hit for KEY when KEY appears anywhere
# in its title, branch or body as a substring, in any case (so RC-226 also returns RC-2261 and
# ARC-226). The user:OWNER, is:open, is:merged and "is:closed is:unmerged" qualifiers are honoured.
# "behave" makes the first K searches for KEY (or all of them) fail the given way before the
# search works. Each call is logged to $STUB_DIR/calls.log as "<epoch> <KEY> after=<cursor>", and
# the query text to queries.log. Any call that is not `api graphql`, or whose query mentions
# "mutation", exits 99 (read-only check). An issue-like hit with no PR fields ({}) is mixed in.
STUB="$WORK/gh"
cat > "$STUB" <<'EOS'
#!/usr/bin/env python3
import json, os, re, sys, time
d = os.environ["STUB_DIR"]
a = sys.argv[1:]
if a[:2] != ["api", "graphql"]:
    print("unexpected gh call: " + " ".join(a), file=sys.stderr); sys.exit(99)
f = {}
for i, x in enumerate(a):
    if x == "-f" and "=" in a[i + 1]:
        k, v = a[i + 1].split("=", 1); f[k] = v
if "mutation" in f["query"].lower():
    print("mutation sent: " + f["query"], file=sys.stderr); sys.exit(99)
q = f["q"]
key = re.search(r'"([^"]+)"', q).group(1)
after = f.get("after", "")
open(d + "/calls.log", "a").write("%.3f %s after=%s\n" % (time.time(), key, after))
open(d + "/queries.log", "a").write(q + "\n")
world = json.load(open(d + "/world.json"))
late = None
b = world.get("behave", {}).get(key)
if b is not None:
    cf = d + "/behave-" + key
    n = int(open(cf).read()) if os.path.exists(cf) else 0
    if b["fail"] == "always" or n < b["fail"]:
        open(cf, "w").write(str(n + 1))
        m = b["mode"]
        if m == "403":
            print("gh: API rate limit exceeded for user ID 1. (HTTP 403)", file=sys.stderr); sys.exit(1)
        if m == "429":
            print("gh: HTTP 429: Too Many Requests", file=sys.stderr); sys.exit(1)
        if m == "502":
            print("gh: HTTP 502: Bad Gateway", file=sys.stderr); sys.exit(1)
        if m == "secondary":
            print(json.dumps({"errors": [{"type": "RATE_LIMITED", "message": "You have exceeded a secondary rate limit. Please wait."}]}))
            sys.exit(1)
        if m == "fatal":
            print(json.dumps({"errors": [{"type": "UNPROCESSABLE", "message": "The listed users cannot be searched."}]}))
            sys.exit(1)
        if m == "403plain":
            print("gh: Resource not accessible by personal access token (HTTP 403)", file=sys.stderr); sys.exit(1)
        if m == "403hint":
            print("gh: HTTP 403: Forbidden\nRetry-After: 30", file=sys.stderr); sys.exit(1)
        late = m  # partial, partialreal, nullnode: the answer is built below, then spoiled
owner = re.search(r"user:(\S+)", q).group(1).lower()
want = None
if "is:open" in q: want = "OPEN"
if "is:merged" in q: want = "MERGED"
if "is:closed" in q and "is:unmerged" in q: want = "CLOSED"
hits = []
for p in world["prs"]:
    if p["repo"].split("/")[0].lower() != owner: continue
    text = " ".join([p.get("title", ""), p.get("branch", ""), p.get("body", "")]).lower()
    if key.lower() not in text: continue
    if want and p["state"] != want: continue
    hits.append(p)
page = world.get("page", 100)
off = int(after[1:]) if after else 0
chunk = hits[off:off + page]
nodes = [{"number": p["number"], "title": p.get("title", ""), "state": p["state"], "merged": p["state"] == "MERGED",
          "headRefName": p.get("branch", ""), "body": p.get("body", ""),
          "url": "https://github.example/%s/pull/%d" % (p["repo"], p["number"]),
          "repository": {"nameWithOwner": p["repo"]}} for p in chunk]
nodes.insert(0, {})
more = off + page < len(hits)
if late in ("partial", "partialreal"):  # GraphQL partial data: hits (or a null) plus errors, gh exits 1
    answer = {"data": {"search": {"pageInfo": {"hasNextPage": False, "endCursor": None},
                                  "nodes": [None] if late == "partial" else nodes}},
              "errors": [{"type": "FORBIDDEN", "message": "Resource not accessible by personal access token"}]}
    print(json.dumps(answer)); sys.exit(1)
if late == "nullnode":  # a null hit and no errors at all
    nodes.insert(1, None)
print(json.dumps({"data": {"search": {"pageInfo": {"hasNextPage": more, "endCursor": "c%d" % (off + page) if more else None}, "nodes": nodes}}}))
EOS
chmod +x "$STUB"

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $2"; }
expect() { if grep -Eq -- "$3" <<<"$2"; then ok "$1"; else bad "$1 (wanted /$3/)" "$2"; fi; }
reject() { if grep -Eq -- "$3" <<<"$2"; then bad "$1 (did not want /$3/)" "$2"; else ok "$1"; fi; }
rc_is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted exit $3)" "exit $2"; fi; }
eq()     { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (wanted '$3')" "'$2'"; fi; }

new_world() {  # NAME WORLD_JSON -> fresh STUB_DIR
  STUB_DIR="$WORK/$1"; mkdir -p "$STUB_DIR"; export STUB_DIR
  echo "$2" > "$STUB_DIR/world.json"
}
run() {  # args... -> OUT (stdout), ERR (stderr), RC; calls.log and queries.log hold this run only
  rm -f "$STUB_DIR/calls.log" "$STUB_DIR/queries.log"
  OUT=$(cd "$WORK" && GH="$STUB" "$FIND" "$@" 2>"$STUB_DIR/err.txt"); RC=$?
  ERR=$(cat "$STUB_DIR/err.txt")
}
calls() { cat "$STUB_DIR/calls.log" 2>/dev/null; }
ncalls() { calls | grep -c . ; }
jq_() {  # EXPR -> python expression over the parsed stdout (as d)
  printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"
}
row() { printf '%s\n' "$OUT" | grep -F -- "$1"; }
gaps_at_least() {  # MIN... -> yes when the logged calls are len(MIN)+1 and each gap between consecutive calls is >= its MIN
  python3 - "$STUB_DIR/calls.log" "$@" <<'EOS'
import sys
t = [float(l.split()[0]) for l in open(sys.argv[1]) if l.strip()]
need = [float(x) for x in sys.argv[2:]]
gaps = [b - a for a, b in zip(t, t[1:])]
print("yes" if len(gaps) == len(need) and all(g >= n for g, n in zip(gaps, need)) else "no: " + str(gaps))
EOS
}

# ---- token matching ---------------------------------------------------------------------------------
new_world match '{"prs": [
  {"repo": "acme/widgets", "number": 1, "state": "OPEN",   "title": "RC-226: fix the widget", "branch": "fix-it"},
  {"repo": "acme/widgets", "number": 2, "state": "OPEN",   "title": "RC-2261: another ticket", "branch": "RC-2261-x"},
  {"repo": "acme/gadgets", "number": 3, "state": "MERGED", "title": "chore: tidy", "branch": "feature/rc-226-tidy"},
  {"repo": "acme/gadgets", "number": 4, "state": "CLOSED", "title": "chore: more", "branch": "more", "body": "Closes RC-226."},
  {"repo": "acme/widgets", "number": 5, "state": "OPEN",   "title": "ARC-226: not ours", "branch": "arc"},
  {"repo": "acme/widgets", "number": 6, "state": "OPEN",   "title": "chore", "branch": "chore", "body": "see RC-2261 only"},
  {"repo": "globex/widgets", "number": 7, "state": "OPEN", "title": "RC-226: another owner", "branch": "x"},
  {"repo": "acme/widgets", "number": 8, "state": "OPEN",   "title": "RC-226 and RC-2261 together", "branch": "RC-226-and-more"},
  {"repo": "acme/widgets", "number": 9, "state": "OPEN",   "title": "chore", "branch": "chore2", "body": "RC-2261, RC-226x and Rc-226."},
  {"repo": "acme/widgets", "number": 10, "state": "OPEN",  "title": "chore", "branch": "RC-226_underscore"}
]}'
run --owner acme RC-226
rc_is "RC-226: exit 0" "$RC" 0
expect "header row" "$(printf '%s\n' "$OUT" | head -1)" '^KEY +PR +STATE +MATCH +BRANCH +TITLE$'
eq "the hits (6 PRs + header)" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" 7
expect "title match" "$(row 'acme/widgets#1 ')" '^RC-226 +acme/widgets#1 +OPEN +title +fix-it +RC-226: fix the widget$'
expect "branch match is case-insensitive and gets the merged state" "$(row 'acme/gadgets#3 ')" '^RC-226 +acme/gadgets#3 +MERGED +branch +feature/rc-226-tidy +chore: tidy$'
expect "body match" "$(row 'acme/gadgets#4 ')" '^RC-226 +acme/gadgets#4 +CLOSED +body +more +chore: more$'
expect "title wins over branch when both name the key" "$(row 'acme/widgets#8 ')" ' acme/widgets#8 +OPEN +title +RC-226-and-more '
expect "a body that has RC-226 as one token among others (Rc-226.) matches" "$(row 'acme/widgets#9 ')" ' acme/widgets#9 +OPEN +body '
expect "an underscore after the key is a token boundary" "$(row 'acme/widgets#10 ')" ' acme/widgets#10 +OPEN +branch +RC-226_underscore '
reject "RC-2261 is not RC-226 (title and branch)" "$OUT" 'acme/widgets#2 '
reject "RC-2261 in a body is not RC-226" "$OUT" 'acme/widgets#6 '
reject "ARC-226 is not RC-226" "$OUT" 'acme/widgets#5 '
reject "another owner's PR is not searched (user: qualifier)" "$OUT" 'globex'
eq "the search names the key, the owner, in:title,body and is:pr" "$(head -1 "$STUB_DIR/queries.log")" '"RC-226" is:pr user:acme in:title,body'
eq "an issue-like empty hit in the answer is skipped, not fatal (4 data rows above)" "$(ncalls)" 1

run --owner acme RC-2261
rc_is "RC-2261 alone" "$RC" 0
expect "  its title hit" "$OUT" 'acme/widgets#2 +OPEN +title +RC-2261-x '
expect "  its body hit" "$OUT" 'acme/widgets#6 +OPEN +body '
expect "  and the PR naming both" "$OUT" 'acme/widgets#8 +OPEN +title +RC-226-and-more '
reject "  RC-226 alone in a title is not RC-2261" "$OUT" 'acme/widgets#1 '
expect "  a body naming both RC-2261 and RC-226x/Rc-226 is a body hit" "$OUT" 'acme/widgets#9 +OPEN +body '

run RC-226
expect "the default owner is fullbay" "$(head -1 "$STUB_DIR/queries.log")" 'user:fullbay '

# ---- --state -------------------------------------------------------------------------------------------
run --owner acme --state open RC-226
expect "--state open: the open ones" "$OUT" 'acme/widgets#1 +OPEN'
reject "  no merged or closed" "$OUT" 'MERGED|CLOSED'
expect "  the query carries is:open" "$(tail -1 "$STUB_DIR/queries.log")" ' is:open$'
run --owner acme --state merged RC-226
eq "--state merged: only the merged PR" "$(printf '%s\n' "$OUT" | grep -c 'MERGED')" 1
reject "  nothing open" "$OUT" 'OPEN'
expect "  the query carries is:merged" "$(tail -1 "$STUB_DIR/queries.log")" ' is:merged$'
run --owner acme --state closed RC-226
expect "--state closed: the closed-unmerged PR" "$OUT" 'acme/gadgets#4 +CLOSED'
reject "  not the merged one" "$OUT" 'MERGED'
expect "  the query carries is:closed is:unmerged" "$(tail -1 "$STUB_DIR/queries.log")" ' is:closed is:unmerged$'
run --owner acme --state all RC-226
eq "--state all: all of them (6 PRs + header)" "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" 7
reject "  no state qualifier" "$(tail -1 "$STUB_DIR/queries.log")" 'is:open|is:merged|is:closed'
run --owner acme RC-226
reject "the default state is all" "$(tail -1 "$STUB_DIR/queries.log")" 'is:open|is:merged|is:closed'

# ---- keys with nothing, several keys, order ----------------------------------------------------------------
run --owner acme AB-7 RC-2261 ZZ-9
rc_is "keys with and without PRs: exit 0 (none is not a failure)" "$RC" 0
expect "a key with no PR is none" "$(row 'AB-7')" '^AB-7 +none$'
expect "  the last key too" "$(row 'ZZ-9')" '^ZZ-9 +none$'
eq "groups follow the order of the keys" "$(printf '%s\n' "$OUT" | awk 'NR>1{print $1}' | uniq | tr '\n' ' ')" "AB-7 RC-2261 ZZ-9 "
eq "one search per key" "$(ncalls)" 3
run --owner acme --json AB-7
eq "--json: a key with no PR is {key, state: none}" "$(jq_ 'd')" "[{'key': 'AB-7', 'state': 'none'}]"
run --owner acme RC-226 RC-226
eq "a repeated key is searched once" "$(ncalls)" 1

# ---- --json ---------------------------------------------------------------------------------------------------
run --owner acme --json RC-226
rc_is "--json: exit 0" "$RC" 0
eq "a JSON array of the 6 hits" "$(jq_ 'len(d)')" 6
eq "  fields" "$(jq_ 'list(d[0])')" "['key', 'repo', 'number', 'state', 'merged', 'headRefName', 'title', 'url', 'match']"
eq "  values of a title hit" "$(jq_ "[v for v in d if v['number']==1][0]")" "{'key': 'RC-226', 'repo': 'acme/widgets', 'number': 1, 'state': 'OPEN', 'merged': False, 'headRefName': 'fix-it', 'title': 'RC-226: fix the widget', 'url': 'https://github.example/acme/widgets/pull/1', 'match': 'title'}"
eq "  merged flag and match of the merged hit" "$(jq_ "[(v['state'], v['merged'], v['match']) for v in d if v['number']==3]")" "[('MERGED', True, 'branch')]"
eq "  order: repo, then number" "$(jq_ "[v['repo'] + '#' + str(v['number']) for v in d]")" "['acme/gadgets#3', 'acme/gadgets#4', 'acme/widgets#1', 'acme/widgets#8', 'acme/widgets#9', 'acme/widgets#10']"
eq "  no table in JSON mode" "$(printf '%s\n' "$OUT" | grep -c '^KEY ')" 0

# ---- pacing between keys --------------------------------------------------------------------------------------
new_world pace '{"prs": []}'
OUT=$(cd "$WORK" && PR_FIND_SLEEP=0.3 GH="$STUB" "$FIND" --owner acme AB-7 RC-226 ZZ-9 2>&1); RC=$?
rc_is "three keys paced at 0.3s: exit 0" "$RC" 0
eq "  three searches" "$(ncalls)" 3
eq "  each search after the first waited PR_FIND_SLEEP: two gaps, one between each pair of keys" "$(gaps_at_least 0.28 0.28)" yes
OUT=$(cd "$WORK" && PR_FIND_SLEEP=abc GH="$STUB" "$FIND" AB-7 2>&1); RC=$?
rc_is "PR_FIND_SLEEP not a number: exit 2" "$RC" 2
expect "  says which variable" "$OUT" 'PR_FIND_SLEEP must be a number'
OUT=$(cd "$WORK" && PR_FIND_BACKOFF=-1 GH="$STUB" "$FIND" AB-7 2>&1); RC=$?
rc_is "PR_FIND_BACKOFF negative: exit 2" "$RC" 2
for var in PR_FIND_SLEEP PR_FIND_BACKOFF; do
  for val in nan NaN inf -inf Infinity; do
    OUT=$(cd "$WORK" && env "$var=$val" GH="$STUB" "$FIND" AB-7 2>&1); RC=$?
    rc_is "$var=$val: exit 2" "$RC" 2
  done
done
expect "  the message says finite" "$OUT" 'PR_FIND_BACKOFF must be a finite number'
eq "  and no search was made (the log still holds only the 3 of the pacing run)" "$(ncalls)" 3

# ---- rate limits: retry, then unreadable ---------------------------------------------------------------------------
HIT='{"repo": "acme/widgets", "number": 1, "state": "OPEN", "title": "RC-226: x", "branch": "b"},
     {"repo": "acme/widgets", "number": 2, "state": "OPEN", "title": "AB-7: y", "branch": "c"}'
for mode in 403 429 secondary 502; do
  new_world "rl-$mode" "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"$mode\", \"fail\": 2}}}"
  run --owner acme RC-226 AB-7
  rc_is "$mode twice then success: exit 0" "$RC" 0
  eq "  the key was searched 3 times (2 retries), the next key once" "$(calls | awk '{print $2}' | tr '\n' ' ')" "RC-226 RC-226 RC-226 AB-7 "
  expect "  and its rows are there" "$OUT" 'acme/widgets#1 +OPEN +title'
done
new_world rl-three "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"403\", \"fail\": 3}}}"
run --owner acme RC-226
rc_is "three failures then success (the 3rd retry works): exit 0" "$RC" 0
eq "  four searches in all" "$(ncalls)" 4

new_world rl-always "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"403\", \"fail\": \"always\"}}}"
run --owner acme RC-226 AB-7
rc_is "a key that stays rate limited: exit 1" "$RC" 1
eq "  one search and three retries, then given up (4 for RC-226), AB-7 still searched once" "$(calls | awk '{print $2}' | tr '\n' ' ')" "RC-226 RC-226 RC-226 RC-226 AB-7 "
expect "  UNREADABLE with the reason, never an empty result" "$(row 'RC-226')" '^RC-226 +UNREADABLE +search rate limited after 3 retries: gh: API rate limit exceeded'
reject "  not reported as none" "$OUT" 'RC-226 +none'
expect "  the other key still reads" "$OUT" 'acme/widgets#2 +OPEN'
run --owner acme --json RC-226 AB-7
eq "  --json: state UNREADABLE with the error" "$(jq_ "[(v['key'], v['state'], 'rate limited' in v.get('error', '')) for v in d]")" "[('RC-226', 'UNREADABLE', True), ('AB-7', 'OPEN', False)]"
for mode in 429 secondary 502; do
  new_world "rl-always-$mode" "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"$mode\", \"fail\": \"always\"}}}"
  run --owner acme RC-226
  rc_is "$mode forever: exit 1" "$RC" 1
  eq "  4 searches" "$(ncalls)" 4
  expect "  UNREADABLE" "$OUT" 'RC-226 +UNREADABLE +search (rate limited|failed) after 3 retries'
done
new_world rl-backoff "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"403\", \"fail\": 3}}}"
OUT=$(cd "$WORK" && PR_FIND_BACKOFF=0.2 GH="$STUB" "$FIND" --owner acme RC-226 2>&1); RC=$?
rc_is "with a real backoff: exit 0" "$RC" 0
eq "  a retry waits PR_FIND_BACKOFF, doubled each time (0.2, 0.4, 0.8)" "$(gaps_at_least 0.18 0.38 0.78)" yes

new_world fatal "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"fatal\", \"fail\": \"always\"}}}"
run --owner acme RC-226 AB-7
rc_is "an error that is not a rate limit: exit 1" "$RC" 1
eq "  not retried (one search for RC-226)" "$(calls | grep -c ' RC-226 ')" 1
expect "  UNREADABLE with gh's message" "$(row 'RC-226')" '^RC-226 +UNREADABLE +search failed: The listed users cannot be searched\.$'
expect "  AB-7 still reads" "$OUT" 'acme/widgets#2 +OPEN'

new_world 403plain "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"403plain\", \"fail\": \"always\"}}}"
run --owner acme RC-226 AB-7
rc_is "a 403 with no rate-limit text (a permission error): exit 1" "$RC" 1
eq "  fails at once, no retries (one search for RC-226)" "$(calls | grep -c ' RC-226 ')" 1
expect "  UNREADABLE with gh's message" "$(row 'RC-226')" '^RC-226 +UNREADABLE +search failed: gh: Resource not accessible by personal access token \(HTTP 403\)$'
expect "  AB-7 still reads" "$OUT" 'acme/widgets#2 +OPEN'
new_world 403hint "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"403hint\", \"fail\": 2}}}"
run --owner acme RC-226
rc_is "a 403 with a Retry-After hint is a rate limit: retried, then exit 0" "$RC" 0
eq "  three searches" "$(ncalls)" 3

# partial data: GraphQL answered with hits (or a null) AND errors, or with a null hit alone
new_world partial "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"partial\", \"fail\": \"always\"}}}"
run --owner acme RC-226 AB-7
rc_is "nodes [null] with a FORBIDDEN error: exit 1" "$RC" 1
expect "  UNREADABLE with the first error message" "$(row 'RC-226')" '^RC-226 +UNREADABLE +search failed: Resource not accessible by personal access token$'
reject "  not reported as none" "$OUT" 'RC-226 +none'
eq "  a FORBIDDEN error is not retried" "$(calls | grep -c ' RC-226 ')" 1
expect "  AB-7 still reads" "$OUT" 'acme/widgets#2 +OPEN'
new_world partialreal "{\"prs\": [{\"repo\": \"acme/widgets\", \"number\": 1, \"state\": \"OPEN\", \"title\": \"RC-226: x\", \"branch\": \"b\", \"body\": \"hit a secondary rate limit\"}], \"behave\": {\"RC-226\": {\"mode\": \"partialreal\", \"fail\": \"always\"}}}"
run --owner acme RC-226
rc_is "real hits that came with errors are not used: exit 1" "$RC" 1
expect "  UNREADABLE, the hit is not listed" "$OUT" '^RC-226 +UNREADABLE +search failed: Resource not accessible'
reject "  the PR is not printed" "$OUT" 'acme/widgets#1'
eq "  PR text saying rate limit does not make it a rate limit (one search, no retry)" "$(ncalls)" 1
run --owner acme --json RC-226
eq "  --json: UNREADABLE with the error" "$(jq_ "[(v['state'], v['error'])  for v in d]")" "[('UNREADABLE', 'search failed: Resource not accessible by personal access token')]"
new_world nullnode "{\"prs\": [$HIT], \"behave\": {\"RC-226\": {\"mode\": \"nullnode\", \"fail\": \"always\"}}}"
run --owner acme RC-226
rc_is "a null hit with no errors: exit 1" "$RC" 1
expect "  UNREADABLE and says a hit was null" "$OUT" '^RC-226 +UNREADABLE +search failed: a hit could not be read \(null node\)$'
reject "  and the readable hit beside it is not shown as the whole answer" "$OUT" 'acme/widgets#1'

OUT=$(cd "$WORK" && GH="$WORK/no-such-gh" "$FIND" RC-226 2>&1); RC=$?
rc_is "gh not installed: exit 1, not a crash" "$RC" 1
expect "  UNREADABLE and says gh is missing" "$OUT" 'UNREADABLE +.*not installed'

# the PR column is as wide as UNREADABLE, so STATE, MATCH and the message line up
new_world widths '{"prs": [{"repo": "a/b", "number": 1, "state": "OPEN", "title": "RC-226: x", "branch": "b"}], "behave": {"AB-7": {"mode": "fatal", "fail": "always"}}}'
run --owner a RC-226 AB-7
eq "UNREADABLE row: its message starts in the STATE column" "$(printf '%s\n' "$OUT" | awk 'NR==1{h=index($0,"STATE")} NR==2{r=index($0,"OPEN")} NR==3{m=index($0,"search failed")} END{print (h==r && h==m) ? "aligned" : "h=" h " r=" r " m=" m}')" aligned

# ---- paging ----------------------------------------------------------------------------------------------------------
pages_world() {  # NAME HITS -> a world with that many hits for RC-226, two to a page
  new_world "$1" "$(python3 -c 'import json, sys; print(json.dumps({"page": 2, "prs": [{"repo": "acme/widgets", "number": n, "state": "OPEN", "title": "RC-226: p%d" % n, "branch": "b"} for n in range(1, int(sys.argv[1]) + 1)]}))' "$2")"
}
pages_world page2 5
run --owner acme --json RC-226
rc_is "5 hits in pages of 2: exit 0" "$RC" 0
eq "  all five read" "$(jq_ 'len(d)')" 5
eq "  three searches, the later ones with the cursor" "$(calls | awk '{print $3}' | tr '\n' ' ')" "after= after=c2 after=c4 "
pages_world pacepage 5
OUT=$(cd "$WORK" && PR_FIND_SLEEP=0.3 GH="$STUB" "$FIND" --owner acme RC-226 2>&1); RC=$?
rc_is "paged at 0.3s: exit 0" "$RC" 0
eq "  each page after the first waited PR_FIND_SLEEP (3 pages, 2 gaps)" "$(gaps_at_least 0.28 0.28)" yes
pages_world pagecut 10
run --owner acme RC-226
rc_is "more hits than 3 pages: exit 1, not a silently short list" "$RC" 1
expect "  says the search was cut off" "$(row 'RC-226')" '^RC-226 +UNREADABLE +search failed: more than 300 hits \(narrow it with --state\)'
eq "  three pages were read" "$(ncalls)" 3

# ---- usage --------------------------------------------------------------------------------------------------------------
new_world usage '{"prs": []}'
run
rc_is "no keys: exit 2" "$RC" 2
expect "  usage on stderr" "$ERR" 'usage: pr-find'
for bad_key in RC226 RC- RC-0x 226 'RC-226x' R-1 1A-2 'RC-226 ' 'RC 226' RC-226-1 AB--1 ''; do
  run "$bad_key"
  rc_is "bad key '$bad_key': exit 2" "$RC" 2
done
for bad_key in rc226 rc- 'rc-226x' 'r-1'; do
  run "$bad_key"
  rc_is "bad key '$bad_key' (lower case does not rescue it): exit 2" "$RC" 2
done
new_world lower '{"prs": [{"repo": "acme/widgets", "number": 1, "state": "OPEN", "title": "RC-226: x", "branch": "b"}]}'
run --owner acme rc-226 Rc-226 RC-226 --json
rc_is "lower and mixed case keys: exit 0" "$RC" 0
eq "  searched once, as RC-226" "$(calls | awk '{print $2}' | tr '\n' ' ')" "RC-226 "
eq "  reported under the upper-case key" "$(jq_ "[v['key'] for v in d]")" "['RC-226']"
run AB-7 bogus
rc_is "one good key and one bad: exit 2" "$RC" 2
expect "  names the bad key" "$ERR" 'bogus'
eq "  and makes no gh call" "$(ncalls)" 0
run --state bogus AB-7
rc_is "--state bogus: exit 2" "$RC" 2
run --state OPEN AB-7
rc_is "--state is lower case: OPEN exits 2" "$RC" 2
run --owner 'bad owner' AB-7
rc_is "an owner that is not a GitHub name: exit 2" "$RC" 2
run --owner 'a/b' AB-7
rc_is "an owner with a slash: exit 2" "$RC" 2
run --frobnicate AB-7
rc_is "an unknown option: exit 2" "$RC" 2
run AB-7 --owner
rc_is "--owner without a value: exit 2" "$RC" 2
run -h
rc_is "-h: exit 0" "$RC" 0
expect "  prints usage" "$OUT" 'usage: pr-find'
expect "  mentions the default owner" "$OUT" 'default fullbay'

# ---- read-only ---------------------------------------------------------------------------------------------------------------
new_world ro '{"prs": []}'
run --owner acme AB-7
eq "only queries are sent (the stub exits 99 on a mutation or a non-graphql call)" "$RC" 0
reject "  no stub complaint" "$ERR" 'unexpected gh call|mutation sent'

echo
echo "pr-find: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
