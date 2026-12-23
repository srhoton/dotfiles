#!/bin/bash
#
# Tests for pr-respond. `gh` is a stub (GH env var) that answers from env variables, logs every call
# and keeps the JSON payload it was given; nothing reaches GitHub. All names are invented.
#
# Usage: bin/tests/pr-respond.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PRR="$HERE/../pr-respond"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0; OUT=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "$OUT" | sed 's/^/      | /' | head; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$2" <<<"$OUT"; then ok "$1"; else bad "$1" "output missing: $2"; fi; }

cat > "$WORK/gh" <<'EOS'
#!/bin/bash
echo "$*" >> "$WORK/calls"
case "$*" in
  "repo view"*) echo '{"nameWithOwner":"acme/widgets"}' ;;
  "api graphql"*)
    node='{"state":"OPEN"}'
    printf '{"data":{"repository":{"p5":%s}}}\n' "${PR_NODE:-$node}" ;;
  "api repos/acme/widgets/pulls/comments/"*)
    printf '{"pull_request_url":"https://api.github.com/repos/acme/widgets/pulls/%s"%s}\n' "${COMMENT_PR:-5}" "${COMMENT_EXTRA:-}" ;;
  "api --method"*)
    while [ $# -gt 0 ]; do if [ "$1" = --input ]; then cp "$2" "$WORK/payload.json"; fi; shift; done
    [ -z "${POST_FAIL:-}" ] || { echo "gh: HTTP 422: synthetic" >&2; exit 1; }
    echo '{"html_url":"https://github.example/acme/widgets/pull/5#posted"}' ;;
  *) echo "stub gh: unexpected call: $*" >&2; exit 99 ;;
esac
EOS
chmod +x "$WORK/gh"
export GH="$WORK/gh" WORK

printf 'Line one\n"quoted" and @someone and `code` $HOME\n' > "$WORK/text.md"
printf '  \n\n' > "$WORK/blank.md"
: > "$WORK/empty.md"
prr() { : > "$WORK/calls"; rm -f "$WORK/payload.json"; OUT=$("$PRR" "$@" 2>&1); RC=$?; }
posted() { grep -c '^api --method' "$WORK/calls"; }
payload_is_file() { python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))=={"body":open(sys.argv[2]).read()} else 1)' "$WORK/payload.json" "$WORK/text.md"; }

prr body 5 --file "$WORK/text.md"
eq "body: exit 0" 0 "$RC"
eq "body: prints the URL" "https://github.example/acme/widgets/pull/5#posted" "$OUT"
has_call() { if grep -qF -- "$2" "$WORK/calls"; then ok "$1"; else bad "$1" "no call: $2 (calls: $(cat "$WORK/calls"))"; fi; }
has_call "body: PATCHes the pull" "api --method PATCH repos/acme/widgets/pulls/5 --input"
if payload_is_file; then ok "body: payload is the file's text, verbatim"; else bad "body: payload" "$(cat "$WORK/payload.json")"; fi
has_call "repo comes from gh repo view" "repo view --json nameWithOwner"

prr comment 5 --file "$WORK/text.md" -R acme/widgets
eq "comment: exit 0" 0 "$RC"
has_call "comment: POSTs an issue comment" "api --method POST repos/acme/widgets/issues/5/comments --input"
if grep -q '^repo view' "$WORK/calls"; then bad "-R: no repo view" "called"; else ok "-R: no repo view"; fi

prr reply 5 --comment 900 --file "$WORK/text.md"
eq "reply: exit 0" 0 "$RC"
has_call "reply: looks the comment up" "api repos/acme/widgets/pulls/comments/900"
has_call "reply: POSTs to the replies endpoint" "api --method POST repos/acme/widgets/pulls/5/comments/900/replies --input"

COMMENT_EXTRA=',"in_reply_to_id":800' prr reply 5 --comment 900 --file "$WORK/text.md"
has_call "reply to a reply goes to the thread's first comment" "pulls/5/comments/800/replies"

COMMENT_PR=55 prr reply 5 --comment 900 --file "$WORK/text.md"
eq "comment of another PR: exit 1" 1 "$RC"
has "comment of another PR: said" "does not belong to acme/widgets#5"
eq "comment of another PR: nothing posted" 0 "$(posted)"

for state in MERGED CLOSED; do
  for action in "body" "comment" "reply --comment 900"; do
    # shellcheck disable=SC2086
    PR_NODE="{\"state\":\"$state\"}" prr $action 5 --file "$WORK/text.md"
    eq "$action on a $state PR: exit 1" 1 "$RC"
    eq "$action on a $state PR: nothing posted" 0 "$(posted)"
  done
done
has "the state is named" "CLOSED, not OPEN"

PR_NODE=null prr body 5 --file "$WORK/text.md"
eq "no such PR: exit 1" 1 "$RC"
eq "no such PR: nothing posted" 0 "$(posted)"

for f in blank empty missing; do
  prr body 5 --file "$WORK/$f.md"
  eq "$f file: exit 1" 1 "$RC"
  eq "$f file: nothing posted" 0 "$(posted)"
done

POST_FAIL=1 prr body 5 --file "$WORK/text.md"
eq "gh post fails: exit 1" 1 "$RC"
has "gh post fails: its message" "HTTP 422"

prr body 5;                                          eq "no --file: exit 2" 2 "$RC"
prr body 5 --body "inline";                          eq "inline text is not accepted: exit 2" 2 "$RC"
prr reply 5 --file "$WORK/text.md";                  eq "reply without --comment: exit 2" 2 "$RC"
prr body 5 --comment 1 --file "$WORK/text.md";       eq "--comment on body: exit 2" 2 "$RC"
prr body x --file "$WORK/text.md";                   eq "non-numeric PR: exit 2" 2 "$RC"
prr merge 5 --file "$WORK/text.md";                  eq "unknown action: exit 2" 2 "$RC"
eq "usage errors call gh not at all" "" "$(cat "$WORK/calls")"
prr --help
eq "--help: exit 0" 0 "$RC"
has "--help: usage" "pr-respond reply"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
