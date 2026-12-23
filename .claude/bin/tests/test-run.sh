#!/bin/bash
#
# Tests for test-run. Every case builds a synthetic git repo in a temp dir with a stub gradlew, or
# stub pnpm / mise on PATH (TEST_RUN_FAKE_BIN), so no real build, install or token fetch happens.
# The stubs write the result XML or JSON report a real runner would. All names are invented.
#
# Usage: bin/tests/test-run.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
TR="$HERE/../test-run"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/tmp" "$WORK/gradle-home"
PASS=0; FAIL=0
OUT=""; RC=0

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
unset ORG_GRADLE_PROJECT_codeartifactToken AWS_CODEARTIFACT_TOKEN JAVA_HOME
export GRADLE_USER_HOME="$WORK/gradle-home"
export TMPDIR="$WORK/tmp"
printf '#!/bin/bash\nexit 0\n' > "$WORK/no-java-select"; chmod +x "$WORK/no-java-select"
export TEST_RUN_JAVA_SELECT="$WORK/no-java-select"
cat > "$WORK/ca-token" <<'EOF'
#!/bin/bash
echo "ca $*" >> "$STUB_LOG"
if [ -n "${CA_FAIL:-}" ]; then echo "ca-token: run: aws sso login --profile synthetic" >&2; exit 4; fi
case "$2" in
  gradle) echo "export ORG_GRADLE_PROJECT_codeartifactToken='SECRET-TOKEN-123'" ;;
  npm) echo "export AWS_CODEARTIFACT_TOKEN='SECRET-TOKEN-123'" ;;
esac
EOF
chmod +x "$WORK/ca-token"
export TEST_RUN_CA_TOKEN="$WORK/ca-token"

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "$OUT" | sed 's/^/      | /' | head -40; }
eq()    { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has()   { if grep -qF -- "$2" <<<"$OUT"; then ok "$1"; else bad "$1" "output missing: $2"; fi; }
lacks() { if grep -qF -- "$2" <<<"$OUT"; then bad "$1" "output unexpectedly has: $2"; else ok "$1"; fi; }
file_has() { if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1" "$2 missing: $3"; fi; }

# run REPO [args...] : runs test-run with the repo's stub directory on PATH
run() {
  local name=$1; shift
  : > "$WORK/bin-$name/calls.log"
  OUT=$(cd "$WORK" && TEST_RUN_FAKE_BIN="$WORK/bin-$name" STUB_LOG="$WORK/bin-$name/calls.log" "$TR" -C "$WORK/$name" "$@" 2>&1)
  RC=$?
}
logpath() { printf '%s\n' "$OUT" | sed -n 's/^log: //p' | tail -1; }

newrepo() {
  mkdir -p "$WORK/$1" "$WORK/bin-$1"
  git -C "$WORK/$1" init -q
}

# ---- Gradle stub ----------------------------------------------------------------
# GW_XML: space-separated scenarios to write (pass fail skip), GW_OUT: text to print, GW_RC: exit code.
gradle_repo() {
  newrepo "$1"
  : > "$WORK/$1/build.gradle"
  cat > "$WORK/$1/gradlew" <<'EOF'
#!/bin/bash
echo "gradlew $*" >> "$STUB_LOG"
echo "token-env=${ORG_GRADLE_PROJECT_codeartifactToken:-unset}" >> "$STUB_LOG"
echo "using token ${ORG_GRADLE_PROJECT_codeartifactToken:-none}"
args=("$@")
for i in $(seq 0 $(($# - 1))); do
  if [ "${args[$i]}" = --init-script ]; then cp "${args[$((i + 1))]}" "$(dirname "$STUB_LOG")/init.gradle"; fi
done
mkdir -p build/test-results/test
for s in ${GW_XML:-}; do
  f=build/test-results/test/TEST-$s.xml
  case "$s" in
    pass) echo '<testsuite tests="3" failures="0" errors="0" skipped="0"><testcase classname="a.B" name="ok()"/></testsuite>' > $f ;;
    skip) echo '<testsuite tests="2" failures="0" errors="0" skipped="2"><testcase classname="a.S" name="x()"><skipped/></testcase></testsuite>' > $f ;;
    fail) printf '<testsuite tests="1" failures="1" errors="0" skipped="0"><testcase classname="a.Widget" name="renders()"><failure message="expected: 1 but was: 2">expected: 1 but was: 2\n\tat app//org.junit.jupiter.api.Assertions.fail(Assertions.java:1)\n\tat a.Widget.renders(Widget.java:7)</failure></testcase></testsuite>\n' > $f ;;
  esac
done
[ -z "${GW_OUT:-}" ] || cat "$GW_OUT"
exit "${GW_RC:-0}"
EOF
  chmod +x "$WORK/$1/gradlew"
}

gradle_repo g
GW_XML=pass run g 'a.BTest' '*Other*'
eq "gradle pass: exit 0" 0 "$RC"
has "gradle pass: totals" "gradle test: 3 tests, 0 failures, 0 errors, 0 skipped"
has "gradle pass: verdict last line" "TEST-RUN: PASS"
eq "gradle pass: verdict is the final line" "TEST-RUN: PASS" "$(tail -1 <<<"$OUT")"
file_has "each filter becomes --tests" "$WORK/bin-g/calls.log" "gradlew test --tests a.BTest --tests *Other* --init-script"
file_has "init script forces the test tasks to run" "$WORK/bin-g/init.gradle" "outputs.upToDateWhen { false }"
file_has "init script keeps them out of the build cache" "$WORK/bin-g/init.gradle" "outputs.doNotCacheIf"
file_has "init script lets a task with no match pass" "$WORK/bin-g/init.gradle" "failOnNoMatchingTests = false"
file_has "init script disables coverage verification" "$WORK/bin-g/init.gradle" "JacocoCoverageVerification"

# the XML from the run above is still there; this run writes nothing
run g 'a.NoSuchTest'
eq "old XML is never counted: exit 1" 1 "$RC"
has "old XML is never counted: zero tests" "0 tests, 0 failures"
has "nothing matched is reported" "no tests matched: a.NoSuchTest"
has "nothing matched is a FAIL" "TEST-RUN: FAIL"

GW_XML=fail run g 'a.WidgetTest'
eq "only this run's XML: 1 test although pass XML exists: exit 1" 1 "$RC"
has "failure totals" "1 tests, 1 failures"
has "failing test name" "a.Widget.renders()"
has "first failure message" "expected: 1 but was: 2"
has "the repo's own frame is kept" "at a.Widget.renders(Widget.java:7)"
lacks "library frames are dropped" "org.junit.jupiter.api.Assertions.fail"
eq "the message is printed once" 1 "$(grep -c 'expected: 1 but was: 2' <<<"$OUT")"

GW_XML=skip run g 'a.SkippedTest'
eq "all skipped is a FAIL" 1 "$RC"
has "all skipped is said" "all 2 matched test(s) are skipped"

GW_XML=pass GW_RC=1 run g 'a.BTest'
eq "tests passed but gradle failed: exit 1" 1 "$RC"
has "gradle exit code shown" "gradle exit 1"

printf '%s\n' '> Task :compileTestJava FAILED' '/x/src/test/java/a/BTest.java:4: error: incompatible types' '    int x = "no";' '            ^' '1 error' '' 'FAILURE: Build failed with an exception.' '/x/src/test/java/a/BTest.java:4: error: incompatible types' > "$WORK/compile.out"
GW_OUT="$WORK/compile.out" GW_RC=1 run g 'a.BTest'
eq "compile error: exit 1" 1 "$RC"
has "compile errors section" "Compile errors:"
has "the error line" "BTest.java:4: error: incompatible types"
eq "gradle's repeat of the error is not shown" 1 "$(grep -c 'error: incompatible types' <<<"$OUT")"

GW_XML=pass run g --task dynamoLocalTest 'a.BTest'
has "--task names the task in the summary" "gradle dynamoLocalTest: 3 tests"
file_has "--task runs that task" "$WORK/bin-g/calls.log" "gradlew dynamoLocalTest --tests a.BTest"

GW_XML=pass run g --full-log 'a.BTest'
has "--full-log prints the runner output" "using token none"

# java-select
printf '#!/bin/bash\necho "25 %s/jdk25"\n' "$WORK" > "$WORK/js"; chmod +x "$WORK/js"
GW_XML=pass TEST_RUN_JAVA_SELECT="$WORK/js" run g 'a.BTest'
has "JDK from java-select is labelled" "gradle test (JDK 25)"

# CodeArtifact token
gradle_repo gca
echo 'repositories { maven { url "https://x.codeartifact.example/maven" } }' > "$WORK/gca/build.gradle"
GW_XML=pass run gca --full-log 'a.BTest'
eq "token repo: exit 0" 0 "$RC"
file_has "ca-token asked for a gradle token" "$WORK/bin-gca/calls.log" "ca --env gradle"
file_has "gradlew got the token" "$WORK/bin-gca/calls.log" "token-env=SECRET-TOKEN-123"
lacks "the token is never printed" "SECRET-TOKEN-123"
if grep -q SECRET-TOKEN-123 "$(logpath)"; then bad "token blanked in the log" "token in $(logpath)"; else ok "token blanked in the log"; fi

CA_FAIL=1 GW_XML=pass run gca 'a.BTest'
eq "token fetch fails: exit 1" 1 "$RC"
has "token fetch fails: login hint" "aws sso login --profile synthetic"
has "token fetch fails: verdict" "TEST-RUN: FAIL"
if grep -q '^gradlew' "$WORK/bin-gca/calls.log"; then bad "gradle not run without a token" "gradlew was called"; else ok "gradle not run without a token"; fi

echo 'codeartifactToken=stored' > "$GRADLE_USER_HOME/gradle.properties"
printf '%s\n' '> Could not GET https://x.codeartifact.example/maven/a.pom. Received status code 401 from server: Unauthorized' > "$WORK/401.out"
GW_OUT="$WORK/401.out" GW_RC=1 run gca 'a.BTest'
if grep -q '^ca ' "$WORK/bin-gca/calls.log"; then bad "a token in gradle.properties means no fetch" "ca-token called"; else ok "a token in gradle.properties means no fetch"; fi
has "401: says the token is likely stale" "token is likely stale"
has "401: names gradle.properties" "~/.gradle/gradle.properties"
has "401: how to refresh" 'eval "$(~/.claude/bin/ca-token --env gradle --refresh)"'
rm "$GRADLE_USER_HOME/gradle.properties"
GW_OUT="$WORK/compile.out" GW_RC=1 run g 'a.BTest'
lacks "no 401 hint on an ordinary failure" "likely stale"

# ---- Node stubs -----------------------------------------------------------------
# NODE_REPORT: the JSON report to write; NODE_RC: runner exit; INSTALL_OUT / INSTALL_RC: pnpm install.
node_repo() { # name package-json
  newrepo "$1"
  printf '%s\n' "$2" > "$WORK/$1/package.json"
  : > "$WORK/$1/pnpm-lock.yaml"
  cat > "$WORK/bin-$1/pnpm" <<'EOF'
#!/bin/bash
echo "pnpm $*" >> "$STUB_LOG"
if [ "$1" = install ]; then
  mkdir -p node_modules; : > node_modules/.modules.yaml
  [ -z "${INSTALL_OUT:-}" ] || cat "$INSTALL_OUT"
  exit "${INSTALL_RC:-0}"
fi
echo "env TZ=${TZ:-} NODE_OPTIONS=${NODE_OPTIONS:-}" >> "$STUB_LOG"
for a in "$@"; do
  case "$a" in --outputFile=*) out=${a#*=} ;; --outputFile.json=*) out=${a#*=} ;; esac
done
echo "runner output"
if [ -n "${NODE_REPORT:-}" ]; then cp "$NODE_REPORT" "$out"; fi
exit "${NODE_RC:-0}"
EOF
  chmod +x "$WORK/bin-$1/pnpm"
}
installed() { mkdir -p "$WORK/$1/node_modules"; touch -t 202001010000 "$WORK/$1/pnpm-lock.yaml"; : > "$WORK/$1/node_modules/.modules.yaml"; }
report() { printf '%s\n' "$2" > "$WORK/$1.json"; }
report pass '{"numTotalTests":4,"numPassedTests":4,"numFailedTests":0,"testResults":[{"name":"/r/src/a.test.ts","status":"passed","assertionResults":[]}]}'
report fail '{"numTotalTests":2,"numPassedTests":1,"numFailedTests":1,"testResults":[{"name":"/r/src/a.test.ts","status":"failed","assertionResults":[{"status":"failed","fullName":"widget renders","failureMessages":["Error: expected 1 to be 2\n    at src/a.test.ts:3:1\n    at x (/r/node_modules/j/i.js:1:1)"]}]}]}'
report none '{"numTotalTests":0,"numPassedTests":0,"numFailedTests":0,"testResults":[]}'
report skip '{"numTotalTests":3,"numPassedTests":0,"numFailedTests":0,"testResults":[{"name":"/r/src/a.test.ts","status":"passed","assertionResults":[]}]}'
report suite '{"numTotalTests":0,"numPassedTests":0,"numFailedTests":0,"testResults":[{"name":"/r/src/b.test.ts","status":"failed","message":"Cannot find module ./nope","assertionResults":[]}]}'

node_repo j '{"scripts":{"test":"tsc --noEmit && TZ=UTC NODE_OPTIONS=--x jest --config jest.unit.js --coverage --runInBand"}}'
installed j
NODE_REPORT="$WORK/pass.json" run j src/a
eq "jest pass: exit 0" 0 "$RC"
has "jest pass: totals" "jest: 4 tests, 4 passed, 0 failed, 0 skipped"
file_has "jest runs itself with the script's config and flags, coverage off" "$WORK/bin-j/calls.log" "pnpm exec jest --config jest.unit.js --runInBand --passWithNoTests=false --coverage=false --json"
file_has "jest gets the filter" "$WORK/bin-j/calls.log" " src/a"
file_has "the script's env settings are applied" "$WORK/bin-j/calls.log" "env TZ=UTC NODE_OPTIONS=--x"
if grep -q install "$WORK/bin-j/calls.log"; then bad "current node_modules: no install" "installed"; else ok "current node_modules: no install"; fi

NODE_REPORT="$WORK/fail.json" NODE_RC=1 run j src/a
eq "jest fail: exit 1" 1 "$RC"
has "jest fail: name" "widget renders"
has "jest fail: message" "expected 1 to be 2"
lacks "jest fail: node_modules frames dropped" "node_modules/j/i.js"

NODE_REPORT="$WORK/none.json" NODE_RC=1 run j nothing
eq "no match: exit 1" 1 "$RC"
has "no match: said" "no tests matched: nothing"

NODE_REPORT="$WORK/skip.json" run j src/a
eq "all skipped: exit 1" 1 "$RC"
has "all skipped: said" "all 3 matched test(s) are skipped"

NODE_REPORT="$WORK/suite.json" NODE_RC=1 run j src/b
eq "suite that cannot load: exit 1" 1 "$RC"
has "suite error message" "Cannot find module ./nope"

NODE_RC=1 run j src/a
eq "runner wrote no report: exit 1 even with an old report around" 1 "$RC"
has "no report is said" "no test report"

NODE_REPORT="$WORK/pass.json" NODE_RC=1 run j src/a
eq "all passed but the runner failed: exit 1" 1 "$RC"

node_repo v '{"scripts":{"test":"npm run lint && pnpm run unit","unit":"vitest run --config vitest.unit.ts --coverage"},"devDependencies":{"vitest":"1"}}'
installed v
NODE_REPORT="$WORK/pass.json" run v a.test
eq "vitest pass: exit 0" 0 "$RC"
file_has "vitest: delegated script's config, coverage off, json report" "$WORK/bin-v/calls.log" "pnpm exec vitest run --config vitest.unit.ts --passWithNoTests=false --coverage.enabled=false --reporter=default --reporter=json"

node_repo i '{"scripts":{"test":"jest"}}'
echo '//x.codeartifact.example/:_authToken=${AWS_CODEARTIFACT_TOKEN}' > "$WORK/i/.npmrc"
NODE_REPORT="$WORK/pass.json" run i a
eq "missing node_modules: installs, exit 0" 0 "$RC"
file_has "install is frozen" "$WORK/bin-i/calls.log" "pnpm install --frozen-lockfile"
file_has "install fetched an npm token" "$WORK/bin-i/calls.log" "ca --env npm"

rm -rf "$WORK/i/node_modules"
printf 'Error: ERR_PNPM_IGNORED_BUILDS\n' > "$WORK/ignored.out"
INSTALL_OUT="$WORK/ignored.out" INSTALL_RC=1 NODE_REPORT="$WORK/pass.json" run i a
eq "ignored build scripts do not stop the run" 0 "$RC"
has "and are noted" "ERR_PNPM_IGNORED_BUILDS"

rm -rf "$WORK/i/node_modules"
printf 'ERR_PNPM_FETCH_401 GET https://x.codeartifact.example/npm/a: 401 Unauthorized\n' > "$WORK/npm401.out"
INSTALL_OUT="$WORK/npm401.out" INSTALL_RC=1 NODE_REPORT="$WORK/pass.json" run i a
eq "install failure: exit 1" 1 "$RC"
has "install failure: verdict" "TEST-RUN: FAIL"
has "install 401: hint with the npm kind" 'ca-token --env npm --refresh'
if grep -q 'exec jest' "$WORK/bin-i/calls.log"; then bad "no tests after a failed install" "ran"; else ok "no tests after a failed install"; fi

rm -rf "$WORK/i/node_modules"
printf 'request with PRESET-TOKEN-456 refused\n' > "$WORK/leak.out"
AWS_CODEARTIFACT_TOKEN=PRESET-TOKEN-456 INSTALL_OUT="$WORK/leak.out" INSTALL_RC=1 run i a
has "preset token: the install tail is shown" "request with *** refused"
lacks "preset token: not printed when the install fails" "PRESET-TOKEN-456"
if grep -q PRESET-TOKEN-456 "$(logpath)"; then bad "preset token blanked in the install log" "token in $(logpath)"; else ok "preset token blanked in the install log"; fi

# ---- both kinds, usage ----------------------------------------------------------
gradle_repo both
echo '{"scripts":{"test":"jest"}}' > "$WORK/both/package.json"
: > "$WORK/both/pnpm-lock.yaml"; cp "$WORK/bin-j/pnpm" "$WORK/bin-both/pnpm"; installed both
NODE_REPORT="$WORK/pass.json" run both src/a.test.ts
has "both: a file path picks node" "jest: 4 tests"
GW_XML=pass run both a.BTest
has "both: a class name picks gradle" "gradle test: 3 tests"

run g
eq "no filter is a usage error" 2 "$RC"
run g --bogus x
eq "unknown flag is a usage error" 2 "$RC"
run j --task x a
eq "--task on a node repo is a usage error" 2 "$RC"
newrepo empty
run empty a
eq "no project is exit 2" 2 "$RC"
OUT=$("$TR" --help); RC=$?
eq "--help exits 0" 0 "$RC"
has "--help shows usage" "Usage:"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
