#!/bin/bash
#
# Tests for java-select. Every case builds a synthetic Gradle repo in a temp dir and points
# JAVA_SELECT_JDK21 / JAVA_SELECT_JDK25 at fake JDK directories (a bin/java stub and an optional
# `release` file), so the result never depends on the JDKs installed on the machine running the tests.
# Fixtures are invented for these tests; nothing is copied from a real repository.
#
# Usage: bin/tests/java-select.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
JS="$HERE/../java-select"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "      stdout: $OUT" | head -5; echo "      stderr: $ERR" | head -5; }

assert_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
assert_err_has()   { if printf '%s\n' "$ERR" | grep -qF -- "$2"; then ok "$1"; else bad "$1" "stderr missing: $2"; fi; }
assert_err_empty() { if [ -z "$ERR" ]; then ok "$1"; else bad "$1" "stderr not empty"; fi; }

# A fake JDK: bin/java (executable) and, when a version is given, a release file as a real JDK has.
mkjdk() { # dir [major]
  mkdir -p "$1/bin"
  printf '#!/bin/sh\nexit 0\n' > "$1/bin/java"; chmod +x "$1/bin/java"
  if [ -n "${2:-}" ]; then printf 'JAVA_VERSION="%s.0.1"\n' "$2" > "$1/release"; fi
}
J21="$WORK/jdk21"; J25="$WORK/jdk25"
mkjdk "$J21" 21; mkjdk "$J25" 25

# run_js [args...] : stdout in OUT, stderr in ERR, exit status in RC. The fake JDKs are the only ones it can find.
run_js() {
  local ef="$WORK/err.txt"
  OUT=$(JAVA_SELECT_JDK21="${T21-$J21}" JAVA_SELECT_JDK25="${T25-$J25}" "$JS" "$@" 2>"$ef"); RC=$?
  ERR=$(cat "$ef")
}

# repo NAME WRAPPER-VERSION|none ROOT-BUILD-FILE-NAME BODY : a Gradle repo (wrapper version "none" = no wrapper files)
repo() {
  local d="$WORK/$1"
  mkdir -p "$d"
  if [ "$2" != none ]; then
    mkdir -p "$d/gradle/wrapper"
    printf 'distributionBase=GRADLE_USER_HOME\ndistributionUrl=https\\://services.gradle.org/distributions/gradle-%s-bin.zip\n' "$2" > "$d/gradle/wrapper/gradle-wrapper.properties"
    printf '#!/bin/sh\n' > "$d/gradlew"; chmod +x "$d/gradlew"
  fi
  printf '%s\n' "$4" > "$d/$3"
}

# ---- the required level ---------------------------------------------------------------------------------
repo r_src25 9.8.1 build.gradle "plugins { id 'java' }
sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_src25"
assert_eq "25 source level, wrapper 9.8.1 - JDK 25" "$J25" "$OUT"
assert_eq "25 source level, wrapper 9.8.1 - exit 0" 0 "$RC"
assert_err_empty "25 source level, wrapper 9.8.1 - no warning"

run_js --with-level "$WORK/r_src25"
assert_eq "--with-level prints the level and the home" "25 $J25" "$OUT"

repo r_tool 9.8.1 build.gradle "java { toolchain { languageVersion = JavaLanguageVersion.of(25) } }"
run_js "$WORK/r_tool"
assert_eq "toolchain-only 25 - JDK 21 (the toolchain provisions 25)" "$J21" "$OUT"
assert_err_empty "toolchain-only 25 - no warning"

repo r_old 8.14.5 build.gradle "sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_old"
assert_eq "25 source level, wrapper 8.14.5 - JDK 21" "$J21" "$OUT"
assert_eq "25 source level, wrapper 8.14.5 - exit 0" 0 "$RC"
assert_err_has "25 source level, wrapper 8.14.5 - warns" "cannot run on JDK 25"

repo r_91 9.1 build.gradle "sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_91"
assert_eq "wrapper 9.1 is the boundary - JDK 25" "$J25" "$OUT"
repo r_90 9.0.1 build.gradle "sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_90"
assert_eq "wrapper 9.0.1 is below the boundary - JDK 21" "$J21" "$OUT"
repo r_10 10.0 build.gradle "sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_10"
assert_eq "wrapper 10.0 - JDK 25" "$J25" "$OUT"
repo r_rc 9.2-rc-1 build.gradle "sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_rc"
assert_eq "wrapper 9.2-rc-1 - JDK 25" "$J25" "$OUT"
repo r_nowrap none build.gradle "sourceCompatibility = JavaVersion.VERSION_25"
run_js "$WORK/r_nowrap"
assert_eq "no wrapper properties, 25 level - JDK 21 and a warning" "$J21" "$OUT"
assert_err_has "no wrapper properties, 25 level - warns" "wrapper (unknown)"

repo r_21 9.8.1 build.gradle "sourceCompatibility = JavaVersion.VERSION_21"
run_js "$WORK/r_21"
assert_eq "21 source level on Gradle 9 - JDK 21" "$J21" "$OUT"
repo r_8 8.14.5 build.gradle "plugins { id 'java' }"
run_js "$WORK/r_8"
assert_eq "no level at all on Gradle 8 - JDK 21" "$J21" "$OUT"

# ---- syntax variants (each must read as 25) ------------------------------------------------------------
variant() { # name wrapper file body
  repo "v_$1" "$2" "$3" "$4"
  run_js "$WORK/v_$1"
  assert_eq "level 25 via $1" "$J25" "$OUT"
}
variant kts_compat 9.8.1 build.gradle.kts 'java { sourceCompatibility = JavaVersion.VERSION_25; targetCompatibility = JavaVersion.VERSION_25 }'
variant kts_target 9.8.1 build.gradle.kts 'java { targetCompatibility = JavaVersion.VERSION_25 }'
variant quoted 9.8.1 build.gradle "sourceCompatibility = '25'"
variant dquoted 9.8.1 build.gradle 'sourceCompatibility = "25"'
variant bare 9.8.1 build.gradle 'targetCompatibility = 25'
variant groovy_nospace 9.8.1 build.gradle "sourceCompatibility JavaVersion.VERSION_25"
variant toversion 9.8.1 build.gradle 'sourceCompatibility = JavaVersion.toVersion("25")'
variant release_eq 9.8.1 build.gradle 'tasks.withType(JavaCompile) { options.release = 25 }'
variant release_set 9.8.1 build.gradle.kts 'tasks.withType<JavaCompile> { options.release.set(25) }'
variant jvmtoolchain 9.8.1 build.gradle.kts 'kotlin { jvmToolchain(25) }'

# near misses that must NOT read as 25
novariant() { # name file body
  repo "n_$1" 9.8.1 "$2" "$3"
  run_js "$WORK/n_$1"
  assert_eq "not level 25: $1" "$J21" "$OUT"
}
novariant ver250 build.gradle 'sourceCompatibility = 250'
novariant ver25_1 build.gradle "sourceCompatibility = '25.1'"
novariant comment build.gradle '// sourceCompatibility = JavaVersion.VERSION_25'
novariant blockcomment build.gradle '/*
 * sourceCompatibility = JavaVersion.VERSION_25
 */'
novariant release_other build.gradle 'options.release = 21'
novariant jvmtoolchain_other build.gradle.kts 'kotlin { jvmToolchain(21) }'
novariant toolchain_kts build.gradle.kts 'java { toolchain { languageVersion.set(JavaLanguageVersion.of(25)) } }'

# ---- where the level may be set -----------------------------------------------------------------------
repo r_sub 9.8.1 build.gradle "plugins { id 'java' }"
mkdir -p "$WORK/r_sub/svc/api"; echo "sourceCompatibility = JavaVersion.VERSION_25" > "$WORK/r_sub/svc/api/build.gradle"
run_js "$WORK/r_sub"
assert_eq "a subproject build file sets 25" "$J25" "$OUT"

repo r_conv 9.8.1 build.gradle "apply from: 'gradle/java.gradle'"
echo "sourceCompatibility = JavaVersion.VERSION_25" > "$WORK/r_conv/gradle/java.gradle"
run_js "$WORK/r_conv"
assert_eq "a gradle/*.gradle convention script sets 25" "$J25" "$OUT"

repo r_bsrc 9.8.1 build.gradle "plugins { id 'java' }"
mkdir -p "$WORK/r_bsrc/buildSrc/src/main/groovy"
echo "java.sourceCompatibility = JavaVersion.VERSION_25" > "$WORK/r_bsrc/buildSrc/src/main/groovy/conv.gradle"
run_js "$WORK/r_bsrc"
assert_eq "a buildSrc convention plugin sets 25" "$J25" "$OUT"

repo r_nm 9.8.1 build.gradle "plugins { id 'java' }"
mkdir -p "$WORK/r_nm/node_modules/x" "$WORK/r_nm/build/tmp"
echo "sourceCompatibility = JavaVersion.VERSION_25" > "$WORK/r_nm/node_modules/x/build.gradle"
echo "sourceCompatibility = JavaVersion.VERSION_25" > "$WORK/r_nm/build/tmp/gen.gradle"
run_js "$WORK/r_nm"
assert_eq "node_modules and build output are not scanned" "$J21" "$OUT"

# ---- no Gradle, odd inputs ------------------------------------------------------------------------------
mkdir -p "$WORK/nogradle"; echo '{}' > "$WORK/nogradle/package.json"
run_js "$WORK/nogradle"
assert_eq "no Gradle - prints nothing" "" "$OUT"
assert_eq "no Gradle - exit 0" 0 "$RC"
assert_err_empty "no Gradle - no warning"

run_js "$WORK/does-not-exist"
assert_eq "a missing directory prints nothing" "" "$OUT"
assert_eq "a missing directory - exit 0" 0 "$RC"
assert_err_has "a missing directory - warns" "not a directory"

(cd "$WORK/r_src25" && OUT=$(JAVA_SELECT_JDK25="$J25" JAVA_SELECT_JDK21="$J21" "$JS" 2>/dev/null); echo "$OUT" > "$WORK/cwd.txt")
assert_eq "the default root is the cwd" "$J25" "$(cat "$WORK/cwd.txt")"

# ---- a JDK that cannot be found --------------------------------------------------------------------------
T25="$WORK/no-such-jdk" run_js "$WORK/r_src25"
assert_eq "missing JDK 25 - prints nothing" "" "$OUT"
assert_eq "missing JDK 25 - exit 0 (never fails the caller)" 0 "$RC"
assert_err_has "missing JDK 25 - warns" "no JDK 25 found"
T21="$WORK/no-such-jdk" run_js "$WORK/r_tool"
assert_eq "missing JDK 21 - prints nothing" "" "$OUT"
assert_eq "missing JDK 21 - exit 0" 0 "$RC"
assert_err_has "missing JDK 21 - warns" "no JDK 21 found"

# an override that is not executable is no JDK either
mkdir -p "$WORK/jdk-nobin/bin"; : > "$WORK/jdk-nobin/bin/java"
T25="$WORK/jdk-nobin" run_js "$WORK/r_src25"
assert_eq "a JDK whose bin/java is not executable - prints nothing" "" "$OUT"

# the release file's major version must match (java_home -v 17 answers with a 25)
mkjdk "$WORK/jdk-wrong" 17
T25="$WORK/jdk-wrong" run_js "$WORK/r_src25"
assert_eq "a JDK reporting the wrong major version - prints nothing" "" "$OUT"
assert_err_has "a JDK reporting the wrong major version - warns" "no JDK 25 found"
mkjdk "$WORK/jdk-norel"
T25="$WORK/jdk-norel" run_js "$WORK/r_src25"
assert_eq "a JDK with no release file is accepted" "$WORK/jdk-norel" "$OUT"

# ---- --print-level: the level alone, no JDK lookup (local-implement maps it to the container's own paths) ----
T21="$WORK/no-such-jdk" T25="$WORK/no-such-jdk" run_js --print-level "$WORK/r_src25"
assert_eq "--print-level: 25 without any JDK on the machine" "25" "$OUT"
assert_err_empty "--print-level: no missing-JDK warning (it never looks)"
T21="$WORK/no-such-jdk" T25="$WORK/no-such-jdk" run_js --print-level "$WORK/r_tool"
assert_eq "--print-level: toolchain-only 25 is 21" "21" "$OUT"
T21="$WORK/no-such-jdk" T25="$WORK/no-such-jdk" run_js --print-level "$WORK/r_old"
assert_eq "--print-level: a 25 level on Gradle 8.14.5 is 21" "21" "$OUT"
assert_err_has "--print-level: ...with the wrapper warning" "cannot run on JDK 25"
run_js --print-level "$WORK/nogradle"
assert_eq "--print-level: no Gradle prints nothing" "" "$OUT"
assert_eq "--print-level: exit 0" 0 "$RC"

# ---- help -----------------------------------------------------------------------------------------------
OUT=$("$JS" --help 2>&1); RC=$?
assert_eq "help - exit 0" 0 "$RC"
if printf '%s\n' "$OUT" | grep -qF "java-select [--with-level | --print-level] [repo-root]"; then ok "help - prints the header usage"; else bad "help - prints the header usage" "no usage line"; fi
if printf '%s\n' "$OUT" | grep -qF "set -u"; then bad "help - stops at end of header" "leaked code"; else ok "help - stops at end of header"; fi

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
