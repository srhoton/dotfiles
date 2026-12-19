#!/bin/bash
#
# Tests for aws-as. A fake `aws` (AWS_AS_AWS for the wrapped call, AWS_TARGET_AWS for
# aws-target's sts check) records every call's argv as [arg][arg]... one line per call
# and answers the sts check from FAKE_ACCOUNT / FAKE_FAIL_MSG. No real AWS call is made;
# the real aws-target is used, so the profile map under test is its own.
#
# Usage: bin/tests/aws-as.sh        (exit 1 if any case fails)
#        AWS_AS_SCRIPT=/path/to/aws-as bin/tests/aws-as.sh   (mutation probes; the
#        aws-target next to that copy is used)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
AS="${AWS_AS_SCRIPT:-$HERE/../aws-as}"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/tmp"
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "      stdout: $OUT" | head -5; echo "      stderr: $ERR" | head -5; }

assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_err_has()   { if grep -qF -- "$2" <<< "$ERR"; then ok "$1"; else bad "$1" "stderr missing: $2"; fi; }
assert_err_lacks() { if grep -qF -- "$2" <<< "$ERR"; then bad "$1" "stderr unexpectedly has: $2"; else ok "$1"; fi; }
assert_out_has()   { if grep -qF -- "$2" <<< "$OUT"; then ok "$1"; else bad "$1" "stdout missing: $2"; fi; }

# Fake aws. The sts check from aws-target starts with `sts`; the wrapped call starts
# with `--profile` (aws-as puts it first).
FAKE_AWS="$WORK/fake-aws"
cat > "$FAKE_AWS" <<'EOF'
#!/bin/bash
line=""
for a in "$@"; do line="$line[$a]"; done
echo "$line" >> "$FAKE_ARGV_LOG"
if [ "${1:-}" = "sts" ]; then
  if [ -n "${FAKE_FAIL_MSG:-}" ]; then echo "$FAKE_FAIL_MSG" >&2; exit "${FAKE_FAIL_RC:-255}"; fi
  printf '{\n    "UserId": "AROAFAKE:someone",\n    "Account": "%s"\n}\n' "$FAKE_ACCOUNT"
  exit 0
fi
echo "wrapped-stdout"
echo "wrapped-stderr" >&2
exit "${FAKE_WRAP_RC:-0}"
EOF
chmod +x "$FAKE_AWS"

ARGV_LOG="$WORK/none.argv"
CACHE="$WORK/cache"
new_case() { # name : fresh argv log and cache dir
  ARGV_LOG="$WORK/aws-$1.argv"; rm -f "$ARGV_LOG"
  CACHE="$WORK/cache-$1"; rm -rf "$CACHE"
}
sts_calls()  { if [ -f "$ARGV_LOG" ]; then grep -c '^\[sts\]' "$ARGV_LOG"; else echo 0; fi; }
wrap_calls() { if [ -f "$ARGV_LOG" ]; then grep -c '^\[--profile\]' "$ARGV_LOG"; else echo 0; fi; }
all_calls()  { if [ -f "$ARGV_LOG" ]; then wc -l < "$ARGV_LOG" | tr -d ' '; else echo 0; fi; }
last_call()  { tail -1 "$ARGV_LOG"; }
now() { date +%s; }

# run_as [args...] : stdout -> OUT, stderr -> ERR, exit -> RC.
run_as() {
  local errf="$WORK/stderr.txt"
  OUT=$(AWS_AS_AWS="${AS_AWS:-$FAKE_AWS}" AWS_TARGET_AWS="$FAKE_AWS" FAKE_ARGV_LOG="$ARGV_LOG" \
        AWS_AS_CACHE_DIR="${AS_CACHE:-$CACHE}" TMPDIR="$WORK/tmp" "$AS" "$@" 2>"$errf" < /dev/null)
  RC=$?
  ERR=$(cat "$errf")
}

stamp_write() { # env profile account epoch
  mkdir -p "$CACHE"
  printf '%s %s %s\n' "$2" "$3" "$4" > "$CACHE/$1.ok"
}

# A clean HOME, so a ~/.aws/cli/alias on the machine running the tests cannot matter.
mkdir -p "$WORK/home-clean"
export HOME="$WORK/home-clean"

unset AWS_AS_AWS AWS_TARGET_AWS AWS_AS_TTL AWS_AS_TARGET AWS_AS_CACHE_DIR AWS_REGION AWS_DEFAULT_REGION AWS_PROFILE XDG_CACHE_HOME AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE

# ---- 1. profile is injected from aws-target's map for each env -----------------------
check_env() { # env profile account
  new_case "map-$1"
  FAKE_ACCOUNT="$3" run_as "$1" -- sts get-caller-identity --query Account
  assert_eq "$1 - exit 0" 0 "$RC"
  assert_eq "$1 - wrapped call has --profile $2 and the default region first" "[--profile][$2][--region][us-west-2][sts][get-caller-identity][--query][Account]" "$(last_call)"
  assert_eq "$1 - one sts check, one wrapped call" "1 1" "$(sts_calls) $(wrap_calls)"
  assert_eq "$1 - the check is aws-target's own" "[sts][get-caller-identity][--profile][$2][--output][json]" "$(head -1 "$ARGV_LOG")"
  assert_eq "$1 - wrapped stdout relayed" "wrapped-stdout" "$OUT"
  assert_err_has "$1 - wrapped stderr relayed" "wrapped-stderr"
  assert_err_lacks "$1 - no aws-target status line on success" "aws-target:"
}
check_env dev      fb-dev-non-prod/Admin       147997133155
check_env qa       fb-qa-non-prod/ReadOnly     343218192518
check_env stage    fb-stage-non-prod/ReadOnly  528757793739
check_env prod     fb-live-us-prod/ReadOnly    211125509520
check_env demo     fb-demo-us-prod/ReadOnly    979667334065
check_env datalake fb-datalake-prod/Admin      230514136789

new_case admin
for e in qa stage prod demo; do FAKE_ACCOUNT=0 run_as "$e" -- s3 ls; done
assert_eq "qa/stage/prod/demo - Admin never reaches aws" 0 "$(grep -c '/Admin' "$ARGV_LOG")"
assert_eq "qa/stage/prod/demo - mismatch everywhere, so no wrapped call at all" 0 "$(wrap_calls)"

# ---- 2. region -----------------------------------------------------------------------
new_case region
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "region - default us-west-2" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2][s3][ls]" "$(last_call)"
AWS_DEFAULT_REGION=eu-west-1 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "region - AWS_DEFAULT_REGION" "[--profile][fb-dev-non-prod/Admin][--region][eu-west-1][s3][ls]" "$(last_call)"
AWS_REGION=ap-south-1 AWS_DEFAULT_REGION=eu-west-1 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "region - AWS_REGION beats AWS_DEFAULT_REGION" "[--profile][fb-dev-non-prod/Admin][--region][ap-south-1][s3][ls]" "$(last_call)"
AWS_REGION=ap-south-1 FAKE_ACCOUNT=147997133155 run_as dev --region us-east-1 -- s3 ls
assert_eq "region - --region beats the environment" "[--profile][fb-dev-non-prod/Admin][--region][us-east-1][s3][ls]" "$(last_call)"
FAKE_ACCOUNT=147997133155 run_as dev --region=us-east-2 -- s3 ls
assert_eq "region - --region=R form" "[--profile][fb-dev-non-prod/Admin][--region][us-east-2][s3][ls]" "$(last_call)"
FAKE_ACCOUNT=147997133155 run_as --region us-east-1 dev -- s3 ls
assert_eq "region - --region before the env" "[--profile][fb-dev-non-prod/Admin][--region][us-east-1][s3][ls]" "$(last_call)"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls --region ca-central-1
assert_eq "region - a --region in the aws args is the later one and stays" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2][s3][ls][--region][ca-central-1]" "$(last_call)"
run_as dev --region
assert_eq "region - --region without a value - exit 3" 3 "$RC"
new_case region-bad
for bad_region in --profile -x ""; do
  FAKE_ACCOUNT=147997133155 run_as dev --region "$bad_region" -- s3 ls
  assert_eq "region - '--region $bad_region' - exit 3" 3 "$RC"
  assert_err_has "region - '--region $bad_region' - says it needs a region name" "--region needs a region name"
  FAKE_ACCOUNT=147997133155 run_as dev "--region=$bad_region" -- s3 ls
  assert_eq "region - '--region=$bad_region' - exit 3" 3 "$RC"
done
assert_eq "region - a bad --region never reaches aws" 0 "$(all_calls)"

# ---- 3. --profile in the aws args is refused -----------------------------------------
new_case profile
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls --profile fb-qa-non-prod/Admin
assert_eq "--profile - exit 3" 3 "$RC"
assert_eq "--profile - nothing on stdout" "" "$OUT"
assert_eq "--profile - aws never called (no check, no exec)" 0 "$(all_calls)"
assert_err_has "--profile - says the environment picks the profile" "the environment (prod) picks the profile"
FAKE_ACCOUNT=211125509520 run_as prod -- --profile=fb-live-us-prod/Admin s3 ls
assert_eq "--profile=P form - exit 3" 3 "$RC"
assert_eq "--profile=P form - aws never called" 0 "$(all_calls)"
stamp_write prod fb-live-us-prod/ReadOnly 211125509520 "$(now)"
FAKE_ACCOUNT=211125509520 run_as prod -- --profile other s3 ls
assert_eq "--profile - refused even with a fresh stamp" 3 "$RC"
assert_eq "--profile - fresh stamp, still no aws call" 0 "$(all_calls)"
FAKE_ACCOUNT=211125509520 run_as prod --profile x -- s3 ls
assert_eq "--profile before -- is an unknown argument - exit 3" 3 "$RC"
assert_eq "--profile before -- - aws never called" 0 "$(all_calls)"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls --profile-name-not-an-option
assert_eq "--profile-prefixed other flag is not refused" 0 "$RC"

# aws CLI v2 accepts any unambiguous prefix of a long option, so `--prof X` overrides
# the injected --profile. Every prefix of three or more characters, bare or =value,
# is refused, in any position, even with a fresh stamp.
new_case abbrev
stamp_write prod fb-live-us-prod/ReadOnly 211125509520 "$(now)"
for opt in --p --pr --pro --prof --profi --profil --profile; do
  FAKE_ACCOUNT=211125509520 run_as prod -- "$opt" fb-live-us-prod/Admin s3 ls
  assert_eq "$opt X - exit 3" 3 "$RC"
  assert_eq "$opt X - nothing on stdout" "" "$OUT"
  assert_err_has "$opt X - refused as a profile option" "picks the profile"
  FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls "$opt=fb-live-us-prod/Admin"
  assert_eq "$opt=X - exit 3" 3 "$RC"
  FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls "$opt"
  assert_eq "$opt as the last arg - exit 3" 3 "$RC"
done
assert_eq "abbreviations - aws never called, wrapped or checked" 0 "$(all_calls)"
for opt in --no-sign-request --no-sign-reques --no-sig --no-s; do
  FAKE_ACCOUNT=211125509520 run_as prod -- "$opt" s3 ls
  assert_eq "$opt - exit 3" 3 "$RC"
  assert_err_has "$opt - names the verified-profile reason" "must run as the verified profile"
done
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls --no-sign-request=true
assert_eq "--no-sign-request=V - exit 3" 3 "$RC"
assert_eq "--no-sign-request - aws never called" 0 "$(all_calls)"
# Not refused: options that merely start the same way, and short or empty heads.
for opt in --page-size --paginate --payload --parameters --no-paginate --no-verify-ssl --no- --no --output --query -p -- --endpoint-url; do
  new_case abbrev-ok
  stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(now)"
  FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls "$opt"
  assert_eq "$opt is not refused - exit 0" 0 "$RC"
  assert_eq "$opt is not refused - passed to aws untouched" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2][s3][ls][$opt]" "$(last_call)"
done

# `aws configure ...` can rewrite the verified profile: only list, get and
# list-profiles, directly after `configure`, are allowed.
new_case configure
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(now)"
cfg_refused() { # label args...
  local label="$1"; shift
  FAKE_ACCOUNT=147997133155 run_as dev -- "$@"
  assert_eq "configure refused: $label - exit 3" 3 "$RC"
  assert_eq "configure refused: $label - nothing on stdout" "" "$OUT"
  assert_err_has "configure refused: $label - says why" "is not allowed: it can rewrite the profile"
}
cfg_refused "set" configure set sso_role_name Admin
cfg_refused "set with profile key" configure set fb-live-us-prod/ReadOnly.sso_role_name Admin
cfg_refused "sso" configure sso
cfg_refused "sso-session" configure sso-session
cfg_refused "import" configure import --csv file://creds.csv
cfg_refused "export-credentials" configure export-credentials
cfg_refused "add-model" configure add-model --service-model file://m.json --service-name x
cfg_refused "bare configure (prompts and writes)" configure
cfg_refused "unknown subcommand" configure frobnicate
cfg_refused "global option before configure" --output json configure set region x
cfg_refused "option between configure and the subcommand" configure --query list set region x
cfg_refused "option after configure" configure --output json
cfg_refused "list as a value of an earlier option" configure --query list set region x
cfg_refused "configure as an option value (fails closed)" s3 ls --query configure
cfg_refused "configure twice, second is a writer" configure list configure set region x
cfg_refused "list-like but not exact" configure listing
cfg_refused "case variant is not the allow-list" configure LIST
assert_eq "configure refused - aws never called (no check, no exec)" 0 "$(all_calls)"
cfg_allowed() { # label expected-tail args...
  local label="$1" want="$2"; shift 2
  FAKE_ACCOUNT=147997133155 run_as dev -- "$@"
  assert_eq "configure allowed: $label - exit 0" 0 "$RC"
  assert_eq "configure allowed: $label - argv untouched" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2]$want" "$(last_call)"
}
cfg_allowed "list" "[configure][list]" configure list
cfg_allowed "get" "[configure][get][region]" configure get region
cfg_allowed "list-profiles" "[configure][list-profiles]" configure list-profiles
cfg_allowed "global option before configure list" "[--output][json][configure][list]" --output json configure list
cfg_allowed "get with a dotted key" "[configure][get][sso_role_name]" configure get sso_role_name
cfg_allowed "configure-like service names" "[configservice][describe-config-rules]" configservice describe-config-rules
cfg_allowed "configure-prefixed other word" "[s3][ls][configure-me]" s3 ls configure-me

# `aws login` writes credentials into the profile; `sso login` stays allowed.
new_case login
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(now)"
login_refused() { # label args...
  local label="$1"; shift
  FAKE_ACCOUNT=147997133155 run_as dev -- "$@"
  assert_eq "login refused: $label - exit 3" 3 "$RC"
  assert_err_has "login refused: $label - says why" "'login' is not allowed outside 'sso login'"
}
login_refused "bare login" login
login_refused "login --remote" login --remote
login_refused "login --redirect-port" login --redirect-port 8080
login_refused "global option before login" --output json login
login_refused "login as an option value (fails closed)" s3 ls --query login
login_refused "second login after sso login" sso login login
login_refused "codeartifact login (over-refused on purpose)" codeartifact login --tool npm
assert_eq "login refused - aws never called" 0 "$(all_calls)"
FAKE_ACCOUNT=147997133155 run_as dev -- sso login
assert_eq "sso login - allowed" 0 "$RC"
assert_eq "sso login - argv untouched" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2][sso][login]" "$(last_call)"
FAKE_ACCOUNT=147997133155 run_as dev -- sso login --no-browser
assert_eq "sso login --no-browser - allowed" 0 "$RC"
FAKE_ACCOUNT=147997133155 run_as dev -- sso logout
assert_eq "sso logout - allowed" 0 "$RC"
FAKE_ACCOUNT=147997133155 run_as dev -- logout
assert_eq "top-level logout - allowed" 0 "$RC"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls login-bucket
assert_eq "an arg that only starts with login - allowed" 0 "$RC"

# An alias file is expanded by the CLI after aws-as checked the args.
new_case alias
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(now)"
mkdir -p "$WORK/home-alias/.aws/cli"; printf '[toplevel]\nwhoami = !aws --profile x sts get-caller-identity\n' > "$WORK/home-alias/.aws/cli/alias"
HOME="$WORK/home-alias" FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "alias file exists - exit 3" 3 "$RC"
assert_eq "alias file exists - nothing on stdout" "" "$OUT"
assert_err_has "alias file exists - names the file" "$WORK/home-alias/.aws/cli/alias exists"
assert_eq "alias file exists - aws never called" 0 "$(all_calls)"
mkdir -p "$WORK/home-alias-empty/.aws/cli"; : > "$WORK/home-alias-empty/.aws/cli/alias"
HOME="$WORK/home-alias-empty" FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "empty alias file - still exit 3" 3 "$RC"
mkdir -p "$WORK/home-noalias/.aws/cli"
HOME="$WORK/home-noalias" FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "no alias file - runs" 0 "$RC"

# A region from the environment must not look like an option either.
new_case region-env
for var in AWS_REGION AWS_DEFAULT_REGION; do
  case "$var" in
    AWS_REGION) AWS_REGION=--profile FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls ;;
    *) AWS_DEFAULT_REGION=-x FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls ;;
  esac
  assert_eq "$var starting with - - exit 3" 3 "$RC"
  assert_err_has "$var starting with - - says it needs a region name" "the region must be a region name"
done
assert_eq "bad region from the environment - aws never called" 0 "$(all_calls)"
AWS_REGION='' FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "empty AWS_REGION - falls back to the default" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2][s3][ls]" "$(last_call)"

# The test hooks announce themselves on stderr.
new_case hooks
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_err_has "hooks - AWS_AS_AWS set warns" "warning: AWS_AS_AWS is set"
assert_err_has "hooks - AWS_AS_CACHE_DIR set warns" "warning: AWS_AS_CACHE_DIR is set"
assert_err_has "hooks - the warning says they are test hooks" "are test hooks"
assert_err_lacks "hooks - AWS_AS_TARGET not set, no warning for it" "warning: AWS_AS_TARGET"
AWS_AS_TARGET="$(cd "$(dirname "$AS")" && pwd)/aws-target" FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_err_has "hooks - AWS_AS_TARGET set warns" "warning: AWS_AS_TARGET is set"
assert_eq "hooks - a warning is not a failure" 0 "$RC"
ERR=$(env -u AWS_AS_AWS -u AWS_AS_TARGET -u AWS_AS_CACHE_DIR "$AS" --help 2>&1 >/dev/null)
assert_eq "hooks - none set, no warning" "" "$ERR"
ERR=$(env -u AWS_AS_TARGET -u AWS_AS_CACHE_DIR AWS_AS_AWS=x "$AS" --help 2>&1 >/dev/null)
assert_err_has "hooks - one set, it is named" "warning: AWS_AS_AWS is set"

# The config and credentials file variables could redefine the verified profile.
new_case envfiles
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(now)"
AWS_CONFIG_FILE=/nonexistent/config FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "AWS_CONFIG_FILE set - exit 3" 3 "$RC"
assert_eq "AWS_CONFIG_FILE set - nothing on stdout" "" "$OUT"
assert_err_has "AWS_CONFIG_FILE set - names the variable" "AWS_CONFIG_FILE is set"
AWS_SHARED_CREDENTIALS_FILE=/nonexistent/creds FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "AWS_SHARED_CREDENTIALS_FILE set - exit 3" 3 "$RC"
assert_err_has "AWS_SHARED_CREDENTIALS_FILE set - names the variable" "AWS_SHARED_CREDENTIALS_FILE is set"
AWS_CONFIG_FILE='' FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "AWS_CONFIG_FILE set but empty - still exit 3" 3 "$RC"
assert_eq "env files - aws never called" 0 "$(all_calls)"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "neither variable set - runs" 0 "$RC"

# ---- 4. account mismatch: nothing exec'd ---------------------------------------------
new_case mismatch
FAKE_ACCOUNT=211125509520 run_as demo -- s3 ls
assert_eq "mismatch - exit 1" 1 "$RC"
assert_eq "mismatch - nothing on stdout" "" "$OUT"
assert_err_has "mismatch - names the expected account" "expected 979667334065"
assert_err_has "mismatch - names the actual account" "got 211125509520"
assert_eq "mismatch - the wrapped command was not run" 0 "$(wrap_calls)"
assert_eq "mismatch - only the sts check ran" 1 "$(all_calls)"
assert_eq "mismatch - no stamp written" "no" "$([ -e "$CACHE/demo.ok" ] && echo yes || echo no)"

# ---- 5. expired or missing session ---------------------------------------------------
new_case expired
FAKE_FAIL_MSG="The SSO session associated with this profile has expired or is otherwise invalid." run_as stage -- s3 ls
assert_eq "expired - exit 2" 2 "$RC"
assert_eq "expired - nothing on stdout" "" "$OUT"
assert_err_has "expired - exact login line" "run: aws sso login --profile fb-stage-non-prod/ReadOnly"
assert_err_has "expired - aws message relayed" "has expired"
assert_eq "expired - the wrapped command was not run" 0 "$(wrap_calls)"
assert_eq "expired - no stamp written" "no" "$([ -e "$CACHE/stage.ok" ] && echo yes || echo no)"
FAKE_FAIL_MSG="Unable to locate credentials" run_as dev -- s3 ls
assert_eq "no credentials - exit 2" 2 "$RC"
assert_err_has "no credentials - login line names the dev profile" "run: aws sso login --profile fb-dev-non-prod/Admin"

# ---- 6. cache ------------------------------------------------------------------------
new_case cache-hit
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls
assert_eq "cache - first call checks" 1 "$(sts_calls)"
read -r sp sa se < "$CACHE/prod.ok"
assert_eq "cache - stamp is 'profile account epoch'" "fb-live-us-prod/ReadOnly 211125509520" "$sp $sa"
case "${se:-}" in ''|*[!0-9]*) bad "cache - stamp epoch is numeric" "epoch=[${se:-}]" ;; *) ok "cache - stamp epoch is numeric" ;; esac
assert_eq "cache - one line in the stamp" 1 "$(wc -l < "$CACHE/prod.ok" | tr -d ' ')"
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls
assert_eq "cache hit - exit 0" 0 "$RC"
assert_eq "cache hit - no second sts call" 1 "$(sts_calls)"
assert_eq "cache hit - both wrapped calls ran" 2 "$(wrap_calls)"
FAKE_ACCOUNT=0 run_as prod -- s3 ls
assert_eq "cache hit - a now-wrong sts answer is not even asked" 0 "$RC"
assert_eq "cache hit - still one sts call" 1 "$(sts_calls)"

new_case cache-pre
stamp_write prod fb-live-us-prod/ReadOnly 211125509520 "$(( $(now) - 10 ))"
FAKE_ACCOUNT=0 run_as prod -- s3 ls
assert_eq "fresh pre-written stamp (10s) - exit 0" 0 "$RC"
assert_eq "fresh pre-written stamp - sts skipped" 0 "$(sts_calls)"
stamp_write prod fb-live-us-prod/ReadOnly 211125509520 "$(( $(now) - 299 ))"
FAKE_ACCOUNT=0 run_as prod -- s3 ls
assert_eq "stamp at 299s - still a hit" 0 "$(sts_calls)"

new_case cache-stale
stamp_write prod fb-live-us-prod/ReadOnly 211125509520 "$(( $(now) - 301 ))"
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls
assert_eq "stale stamp (301s) - exit 0" 0 "$RC"
assert_eq "stale stamp - re-checked" 1 "$(sts_calls)"
read -r sp sa se < "$CACHE/prod.ok"
if [ "${se:-0}" -ge "$(( $(now) - 30 ))" ]; then ok "stale stamp - refreshed after a passing re-check"; else bad "stale stamp - refreshed after a passing re-check" "epoch=${se:-}"; fi

new_case cache-stale-fail
stamp_write prod fb-live-us-prod/ReadOnly 211125509520 "$(( $(now) - 400 ))"
before=$(cat "$CACHE/prod.ok")
FAKE_FAIL_MSG="expired" run_as prod -- s3 ls
assert_eq "stale stamp, session now expired - exit 2" 2 "$RC"
assert_eq "stale stamp, session now expired - not exec'd" 0 "$(wrap_calls)"
assert_eq "stale stamp, check failed - stamp left alone" "$before" "$(cat "$CACHE/prod.ok")"
FAKE_ACCOUNT=1 run_as prod -- s3 ls
assert_eq "stale stamp, account now wrong - exit 1" 1 "$RC"
assert_eq "stale stamp, account now wrong - not exec'd" 0 "$(wrap_calls)"

new_case cache-other-profile
stamp_write prod fb-live-us-prod/Admin 211125509520 "$(now)"
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls
assert_eq "stamp for another profile - re-checked" 1 "$(sts_calls)"
assert_eq "stamp for another profile - the Admin profile is never used" 0 "$(grep -c '/Admin' "$ARGV_LOG")"
assert_eq "stamp for another profile - rewritten with the mapped profile" "fb-live-us-prod/ReadOnly 211125509520" "$(cut -d' ' -f1,2 "$CACHE/prod.ok")"
stamp_write prod fb-live-us-prod/ReadOnly 999999999999 "$(now)"
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls
assert_eq "stamp with another account - re-checked" 2 "$(sts_calls)"

new_case cache-other-env
stamp_write qa fb-qa-non-prod/ReadOnly 343218192518 "$(now)"
FAKE_ACCOUNT=211125509520 run_as prod -- s3 ls
assert_eq "another env's stamp does not serve this env - re-checked" 1 "$(sts_calls)"

new_case cache-missing
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "missing stamp - checked" 1 "$(sts_calls)"
assert_eq "missing stamp - cache dir created, stamp written" "yes" "$([ -f "$CACHE/dev.ok" ] && echo yes || echo no)"

new_case cache-garbage
for g in "" "garbage" "fb-dev-non-prod/Admin 147997133155" "fb-dev-non-prod/Admin 147997133155 notanumber" "fb-dev-non-prod/Admin 147997133155 $(now) extra"; do
  mkdir -p "$CACHE"; printf '%s\n' "$g" > "$CACHE/dev.ok"
  rm -f "$ARGV_LOG"
  FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
  assert_eq "malformed stamp [$g] - re-checked" 1 "$(sts_calls)"
done
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(( $(now) + 1000 ))"
rm -f "$ARGV_LOG"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "stamp dated in the future - re-checked" 1 "$(sts_calls)"

new_case cache-failures
FAKE_ACCOUNT=1 run_as dev -- s3 ls
assert_eq "failure (mismatch) - exit 1" 1 "$RC"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "after a mismatch, the next call checks again" 2 "$(sts_calls)"
assert_eq "after a mismatch, the next call passes" 0 "$RC"
new_case cache-failures2
FAKE_FAIL_MSG=expired run_as dev -- s3 ls
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "after an expired session, the next call checks again" 2 "$(sts_calls)"
assert_eq "after an expired session, the next call passes" 0 "$RC"

new_case cache-ttl
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(( $(now) - 10 ))"
AWS_AS_TTL=0 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "AWS_AS_TTL=0 - always re-checks" 1 "$(sts_calls)"
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(( $(now) - 500 ))"
rm -f "$ARGV_LOG"
AWS_AS_TTL=1000 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "AWS_AS_TTL=1000, stamp 500s old - hit" 0 "$(sts_calls)"
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(( $(now) - 20 ))"
AWS_AS_TTL=5 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "AWS_AS_TTL=5, stamp 20s old - re-checked" 1 "$(sts_calls)"
stamp_write dev fb-dev-non-prod/Admin 147997133155 "$(( $(now) - 10 ))"
rm -f "$ARGV_LOG"
AWS_AS_TTL=abc FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "non-numeric AWS_AS_TTL falls back to 300 - hit at 10s" 0 "$(sts_calls)"

new_case cache-default-dir
mkdir -p "$WORK/xdg" "$WORK/home"
ARGV_LOG="$WORK/aws-default-dir.argv"; rm -f "$ARGV_LOG"
OUT=$(env -u AWS_AS_CACHE_DIR AWS_AS_AWS="$FAKE_AWS" AWS_TARGET_AWS="$FAKE_AWS" FAKE_ARGV_LOG="$ARGV_LOG" FAKE_ACCOUNT=147997133155 \
      XDG_CACHE_HOME="$WORK/xdg" HOME="$WORK/home" TMPDIR="$WORK/tmp" "$AS" dev -- s3 ls 2>/dev/null < /dev/null); RC=$?
assert_eq "XDG_CACHE_HOME - stamp under <xdg>/aws-as/<env>.ok" "yes" "$([ -f "$WORK/xdg/aws-as/dev.ok" ] && echo yes || echo no)"
OUT=$(env -u AWS_AS_CACHE_DIR -u XDG_CACHE_HOME AWS_AS_AWS="$FAKE_AWS" AWS_TARGET_AWS="$FAKE_AWS" FAKE_ARGV_LOG="$ARGV_LOG" FAKE_ACCOUNT=147997133155 \
      HOME="$WORK/home" TMPDIR="$WORK/tmp" "$AS" dev -- s3 ls 2>/dev/null < /dev/null); RC=$?
assert_eq "no XDG_CACHE_HOME - stamp under \$HOME/.cache/aws-as/<env>.ok" "yes" "$([ -f "$WORK/home/.cache/aws-as/dev.ok" ] && echo yes || echo no)"

new_case cache-unwritable
mkdir -p "$WORK/ro"; : > "$WORK/ro/blocker"
AS_CACHE="$WORK/ro/blocker/sub" FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "cache dir that cannot be created - still runs" 0 "$RC"
assert_eq "cache dir that cannot be created - wrapped call ran" 1 "$(wrap_calls)"
unset AS_CACHE

# ---- 7. exit code and streams of the wrapped command ---------------------------------
new_case exitcode
FAKE_WRAP_RC=7 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "wrapped exit 7 passes through" 7 "$RC"
FAKE_WRAP_RC=255 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "wrapped exit 255 passes through" 255 "$RC"
FAKE_WRAP_RC=0 FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "wrapped exit 0 passes through" 0 "$RC"
assert_out_has "wrapped stdout reaches the caller" "wrapped-stdout"

# ---- 8. args are passed through exactly ----------------------------------------------
new_case args
# shellcheck disable=SC2016  # the single-quoted $HOME and backticks are literal on purpose
FAKE_ACCOUNT=147997133155 run_as dev -- dynamodb query --filter-expression 'a = :v and b' --expression-attribute-values '{"x": {"S": "it'\''s"}}' "" '*' '$HOME' --query 'Items[?name==`a b`]'
# shellcheck disable=SC2016
assert_eq "args with spaces, quotes, empty, glob and \$ are preserved" \
  '[--profile][fb-dev-non-prod/Admin][--region][us-west-2][dynamodb][query][--filter-expression][a = :v and b][--expression-attribute-values][{"x": {"S": "it'\''s"}}][][*][$HOME][--query][Items[?name==`a b`]]' "$(last_call)"
FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls -- --not-ours
assert_eq "a second -- is passed to aws untouched" "[--profile][fb-dev-non-prod/Admin][--region][us-west-2][s3][ls][--][--not-ours]" "$(last_call)"

# ---- 9. usage ------------------------------------------------------------------------
new_case usage
run_as
assert_eq "no env - exit 3" 3 "$RC"
run_as --
assert_eq "no env, bare -- - exit 3" 3 "$RC"
run_as sandbox -- s3 ls
assert_eq "unknown env - exit 3" 3 "$RC"
assert_err_has "unknown env - named" "unknown environment: sandbox"
run_as ../../etc -- s3 ls
assert_eq "path-like env - exit 3" 3 "$RC"
run_as dev
assert_eq "no -- and no aws args - exit 3" 3 "$RC"
run_as dev s3 ls
assert_eq "two positionals instead of -- - exit 3" 3 "$RC"
run_as dev --
assert_eq "-- with nothing after - exit 3" 3 "$RC"
run_as dev prod -- s3 ls
assert_eq "two envs - exit 3" 3 "$RC"
run_as dev --bogus -- s3 ls
assert_eq "unknown flag - exit 3" 3 "$RC"
assert_eq "usage errors never call aws" 0 "$(all_calls)"
AS_AWS="$WORK/no-such-aws" FAKE_ACCOUNT=147997133155 run_as dev -- s3 ls
assert_eq "missing aws - exit 3" 3 "$RC"
assert_err_has "missing aws - says so" "aws CLI not found"
OUT=$("$AS" --help 2>&1); RC=$?
assert_eq "help - exit 0" 0 "$RC"
assert_out_has "help - prints header usage" "aws-as <dev|qa|stage|prod|demo|datalake> [--region R] -- <aws args...>"
if grep -qF "set -uo pipefail" <<< "$OUT"; then bad "help - stops at end of header" "printed the script body"; else ok "help - stops at end of header"; fi

# ---- 10. symlinked install resolves its siblings -------------------------------------
new_case symlink
mkdir -p "$WORK/link"
ln -sf "$(cd "$(dirname "$AS")" && pwd)/$(basename "$AS")" "$WORK/link/aws-as"
OUT=$(AWS_AS_AWS="$FAKE_AWS" AWS_TARGET_AWS="$FAKE_AWS" FAKE_ARGV_LOG="$ARGV_LOG" FAKE_ACCOUNT=147997133155 \
      AWS_AS_CACHE_DIR="$CACHE" TMPDIR="$WORK/tmp" "$WORK/link/aws-as" dev -- s3 ls 2>"$WORK/stderr.txt" < /dev/null); RC=$?
ERR=$(cat "$WORK/stderr.txt")
assert_eq "symlinked aws-as - finds the sibling aws-target, exit 0" 0 "$RC"
assert_eq "symlinked aws-as - wrapped call ran" 1 "$(wrap_calls)"
OUT=$("$WORK/link/aws-as" --help 2>&1); RC=$?
assert_out_has "symlinked aws-as - help reads the real script header" "aws-as <dev|qa|stage|prod|demo|datalake> [--region R] -- <aws args...>"

# ---- 11. the err temp file is removed even when aws-as is killed mid-check ----------
new_case trap
mkdir -p "$WORK/trap-tmp"; rm -f "$WORK/trap-tmp"/*
SLOW_TARGET="$WORK/slow-target"
cat > "$SLOW_TARGET" <<'EOF'
#!/bin/bash
if [ "${2:-}" = "--map" ]; then echo "fb-dev-non-prod/Admin 147997133155"; exit 0; fi
kill -TERM "$PPID"
sleep 1
exit 0
EOF
chmod +x "$SLOW_TARGET"
OUT=$(AWS_AS_TARGET="$SLOW_TARGET" AWS_AS_AWS="$FAKE_AWS" FAKE_ARGV_LOG="$ARGV_LOG" AWS_AS_CACHE_DIR="$CACHE" \
      TMPDIR="$WORK/trap-tmp" "$AS" dev -- s3 ls 2>/dev/null < /dev/null); RC=$?
assert_eq "killed mid-check - aws-as did not exec the command" 0 "$(wrap_calls)"
assert_eq "killed mid-check - not a success" "yes" "$([ "$RC" -ne 0 ] && echo yes || echo no)"
assert_eq "killed mid-check - no aws-as-err temp file left behind" 0 "$(find "$WORK/trap-tmp" -name 'aws-as-err.*' | wc -l | tr -d ' ')"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
