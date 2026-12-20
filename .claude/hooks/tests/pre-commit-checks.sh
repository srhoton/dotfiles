#!/bin/bash
#
# Tests for the Gradle JDK selection in hooks/pre-commit-checks.sh. A fake
# java-select (JAVA_SELECT) and a stub gradlew record what the Gradle steps see.
# Synthetic inputs only; temp git repos are created and removed. No real Gradle.
# Usage: bash hooks/tests/pre-commit-checks.sh
# Override the hook under test with HOOK=/path/to/copy.sh (used for mutation checks
# and to run the suite against another copy of the hook).

HOOK="${HOOK:-$(cd "$(dirname "$0")/.." && pwd)/pre-commit-checks.sh}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
RUNS=0
PASS=0
FAIL=0

JSON='{"tool_name":"Bash","tool_input":{"command":"git commit -m x"}}'

# A JDK stand-in whose bin/java is what "the first java on PATH" resolves to once
# JAVA_HOME is applied, and a system java that comes first on PATH otherwise.
mkdir -p "$WORK/jdk21/bin" "$WORK/sysbin"
printf '#!/bin/bash\necho jdk21\n' >"$WORK/jdk21/bin/java"
printf '#!/bin/bash\necho system\n' >"$WORK/sysbin/java"
chmod +x "$WORK/jdk21/bin/java" "$WORK/sysbin/java"
BASE_PATH="$WORK/sysbin:$PATH"

# fake_select NAME EXIT_CODE [OUTPUT]: a java-select stand-in that logs its args
# to NAME.calls, prints OUTPUT, exits EXIT_CODE.
fake_select() {
  local name="$1" code="$2" out="${3:-}"
  cat >"$WORK/$name" <<EOF
#!/bin/bash
echo "\$@" >>"$WORK/$name.calls"
[ -n "$out" ] && echo "$out"
exit $code
EOF
  chmod +x "$WORK/$name"
  rm -f "$WORK/$name.calls"
}

# make_repo DIR gradle|nowrapper|plain: a temp git repo. "gradle" has build.gradle
# and a stub gradlew that appends one line per invocation to $REC.
make_repo() {
  local dir="$1" kind="$2"
  mkdir -p "$dir"
  git -C "$dir" init -q 2>/dev/null
  echo "# readme" >"$dir/README.md"
  case "$kind" in
    gradle | nowrapper) echo "// build" >"$dir/build.gradle" ;;
  esac
  if [ "$kind" = gradle ]; then
    cat >"$dir/gradlew" <<'EOF'
#!/bin/bash
echo "$1|JAVA_HOME=${JAVA_HOME:-}|JAVA=$(command -v java)|PATH=$PATH" >>"$REC"
exit 0
EOF
    chmod +x "$dir/gradlew"
  fi
}

# run_hook DIR [env assignments...] -> sets RC, ERR (stderr) and REC (record file).
# JAVA_HOME is removed from the environment unless an assignment sets it.
run_hook() {
  local dir="$1"
  shift
  RUNS=$((RUNS + 1))
  REC="$WORK/rec.$RUNS"
  rm -f "$REC"
  ERR=$(cd "$dir" && printf '%s' "$JSON" | env -u JAVA_HOME PATH="$BASE_PATH" REC="$REC" "$@" bash "$HOOK" 2>&1 >/dev/null)
  RC=$?
}

pass() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

expect_rc() { # NAME WANT_RC
  if [ "$RC" -eq "$2" ]; then pass "$1"; else fail "$1 (want exit $2, got $RC) $ERR"; fi
}

# expect_every_step NAME NEEDLE: both Gradle steps ran and every record line has NEEDLE.
expect_every_step() {
  local n bad
  n=$(grep -c . "$REC" 2>/dev/null)
  bad=$(grep -vcF -- "$2" "$REC" 2>/dev/null)
  if [ "${n:-0}" -eq 2 ] && [ "${bad:-1}" -eq 0 ]; then
    pass "$1"
  else
    fail "$1 (want 2 steps containing '$2'): $(cat "$REC" 2>/dev/null)"
  fi
}

expect_steps() { # NAME WANT_COUNT
  local n
  n=$(grep -c . "$REC" 2>/dev/null)
  if [ "${n:-0}" -eq "$2" ]; then pass "$1"; else fail "$1 (want $2 Gradle steps, got ${n:-0})"; fi
}

expect_stderr_has() { # NAME NEEDLE
  if printf '%s' "$ERR" | grep -qF -- "$2"; then pass "$1"; else fail "$1 (stderr lacks '$2'): $ERR"; fi
}

expect_stderr_lacks() { # NAME NEEDLE
  if printf '%s' "$ERR" | grep -qF -- "$2"; then fail "$1 (stderr has '$2'): $ERR"; else pass "$1"; fi
}

calls() { grep -c . "$WORK/$1.calls" 2>/dev/null || echo 0; }

# --- JAVA_HOME unset, java-select prints "<level> <path>" ---
make_repo "$WORK/g1" gradle
fake_select sel_ok 0 "21 $WORK/jdk21"
run_hook "$WORK/g1" JAVA_SELECT="$WORK/sel_ok"
expect_rc "unset + pick: hook passes" 0
expect_steps "unset + pick: spotlessApply and test both ran" 2
expect_every_step "unset + pick: both steps see JAVA_HOME" "JAVA_HOME=$WORK/jdk21|"
expect_every_step "unset + pick: both steps resolve java under JAVA_HOME" "JAVA=$WORK/jdk21/bin/java|"
expect_every_step "unset + pick: JAVA_HOME/bin is first on PATH" "PATH=$WORK/jdk21/bin:$BASE_PATH"
expect_stderr_has "unset + pick: names the chosen JDK" "pre-commit: JDK 21 via java-select"
expect_stderr_lacks "unset + pick: no missing note" "java-select not found"
if [ "$(calls sel_ok)" -eq 1 ] && grep -qxF -- "--with-level $WORK/g1" "$WORK/sel_ok.calls"; then
  pass "unset + pick: java-select called once with --with-level and the repo root"
else
  fail "unset + pick: java-select calls: $(cat "$WORK/sel_ok.calls" 2>/dev/null)"
fi

# a JDK path with a space survives intact
mkdir -p "$WORK/my jdk/bin"
printf '#!/bin/bash\necho spaced\n' >"$WORK/my jdk/bin/java"
chmod +x "$WORK/my jdk/bin/java"
fake_select sel_space 0 "21 $WORK/my jdk"
run_hook "$WORK/g1" JAVA_SELECT="$WORK/sel_space"
expect_every_step "path with a space: JAVA_HOME kept whole" "JAVA_HOME=$WORK/my jdk|"

# --- JAVA_HOME already set: the caller wins and java-select is not consulted ---
fake_select sel_unused 0 "21 $WORK/jdk21"
run_hook "$WORK/g1" JAVA_HOME=/caller/jdk JAVA_SELECT="$WORK/sel_unused"
expect_rc "set: hook passes" 0
expect_every_step "set: JAVA_HOME untouched" "JAVA_HOME=/caller/jdk|"
expect_every_step "set: PATH untouched" "PATH=$BASE_PATH"
expect_every_step "set: system java still first" "JAVA=$WORK/sysbin/java|"
expect_stderr_lacks "set: no JDK line" "via java-select"
if [ "$(calls sel_unused)" -eq 0 ]; then pass "set: java-select never called"; else fail "set: java-select was called"; fi

# an empty JAVA_HOME counts as unset
run_hook "$WORK/g1" JAVA_HOME= JAVA_SELECT="$WORK/sel_ok"
expect_every_step "empty JAVA_HOME: treated as unset" "JAVA_HOME=$WORK/jdk21|"

# --- java-select prints nothing / fails / prints garbage: environment unchanged ---
for case_spec in "sel_none:0:" "sel_fail:3:" "sel_nolevel:0:$WORK/jdk21"; do
  IFS=: read -r nm code out <<<"$case_spec"
  fake_select "$nm" "$code" "$out"
  run_hook "$WORK/g1" JAVA_SELECT="$WORK/$nm"
  expect_rc "$nm: hook passes" 0
  expect_steps "$nm: both steps ran" 2
  expect_every_step "$nm: JAVA_HOME still unset" "JAVA_HOME=|"
  expect_every_step "$nm: PATH unchanged" "PATH=$BASE_PATH"
  expect_stderr_lacks "$nm: no JDK line" "via java-select"
  expect_stderr_lacks "$nm: no missing note" "java-select not found"
done

# --- java-select missing: unchanged, with a one-line stderr note ---
run_hook "$WORK/g1" JAVA_SELECT="$WORK/does-not-exist"
expect_rc "missing: hook passes" 0
expect_every_step "missing: JAVA_HOME still unset" "JAVA_HOME=|"
expect_every_step "missing: PATH unchanged" "PATH=$BASE_PATH"
expect_stderr_has "missing: note on stderr" "pre-commit: java-select not found"
if [ "$(printf '%s\n' "$ERR" | grep -c 'java-select not found')" -eq 1 ]; then
  pass "missing: exactly one note"
else
  fail "missing: note count: $ERR"
fi

# the default path is $HOME-relative: with HOME pointing at an empty dir it is missing too
mkdir -p "$WORK/emptyhome"
run_hook "$WORK/g1" HOME="$WORK/emptyhome"
expect_stderr_has "default path: resolved under HOME" "java-select not found"

# a failing Gradle step still blocks the commit when a JDK was selected
cat >"$WORK/g1/gradlew" <<'EOF'
#!/bin/bash
echo "$1|JAVA_HOME=${JAVA_HOME:-}" >>"$REC"
[ "$1" = test ] && exit 1
exit 0
EOF
run_hook "$WORK/g1" JAVA_SELECT="$WORK/sel_ok"
expect_rc "failing test step: commit blocked (exit 2)" 2

# --- Gradle project without a wrapper: no Gradle step, java-select not called ---
make_repo "$WORK/g2" nowrapper
fake_select sel_nowrap 0 "21 $WORK/jdk21"
run_hook "$WORK/g2" JAVA_SELECT="$WORK/sel_nowrap"
expect_rc "no gradlew: hook passes" 0
if [ "$(calls sel_nowrap)" -eq 0 ]; then pass "no gradlew: java-select never called"; else fail "no gradlew: java-select was called"; fi

# --- non-Gradle repo: java-select never called, no JDK or missing note ---
make_repo "$WORK/p1" plain
fake_select sel_plain 0 "21 $WORK/jdk21"
run_hook "$WORK/p1" JAVA_SELECT="$WORK/sel_plain"
expect_rc "non-Gradle: hook passes" 0
if [ "$(calls sel_plain)" -eq 0 ]; then pass "non-Gradle: java-select never called"; else fail "non-Gradle: java-select was called"; fi
expect_stderr_lacks "non-Gradle: no JDK line" "via java-select"
run_hook "$WORK/p1" JAVA_SELECT="$WORK/does-not-exist"
expect_stderr_lacks "non-Gradle: no missing note" "java-select not found"

# --- a non-commit command is ignored entirely ---
JSON='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
fake_select sel_ls 0 "21 $WORK/jdk21"
run_hook "$WORK/g1" JAVA_SELECT="$WORK/sel_ls"
expect_rc "non-commit command: passes" 0
if [ "$(calls sel_ls)" -eq 0 ]; then pass "non-commit command: java-select never called"; else fail "non-commit command: java-select was called"; fi

echo
echo "Passed: $PASS, Failed: $FAIL"
[ "$FAIL" -eq 0 ]
