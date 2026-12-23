#!/bin/bash
#
# Tests for jar-peek, against a synthetic Gradle cache under a temp GRADLE_USER_HOME. The jars are
# zips of empty .class entries; javap is a stub that prints its arguments. All names are invented.
#
# Usage: bin/tests/jar-peek.sh        (exit 1 if any case fails)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
JP="$HERE/../jar-peek"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0; OUT=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      $2"; echo "$OUT" | sed 's/^/      | /' | head -20; }
eq()    { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has()   { if grep -qF -- "$2" <<<"$OUT"; then ok "$1"; else bad "$1" "output missing: $2"; fi; }
lacks() { if grep -qF -- "$2" <<<"$OUT"; then bad "$1" "output unexpectedly has: $2"; else ok "$1"; fi; }

export GRADLE_USER_HOME="$WORK/gh"
CACHE="$GRADLE_USER_HOME/caches/modules-2/files-2.1"
mkjar() { # group artifact version hash filename entry...
  local d="$CACHE/$1/$2/$3/$4" name=$5
  shift 5
  mkdir -p "$d"
  python3 -c 'import sys,zipfile
with zipfile.ZipFile(sys.argv[1],"w") as z:
    for e in sys.argv[2:]: z.writestr(e,"")' "$d/$name" "$@"
}
mkjar com.acme widget-core 1.2.0 h1 widget-core-1.2.0.jar com/acme/Widget.class 'com/acme/Widget$Builder.class' com/acme/other/Gear.class META-INF/versions/21/com/acme/Widget.class module-info.class
mkjar com.acme widget-core 1.10.0 h2 widget-core-1.10.0.jar com/acme/Widget.class com/acme/util/Gear.class com/acme/other/Gear.class
mkjar com.acme widget-core 1.10.0 h3 widget-core-1.10.0-sources.jar com/acme/SourcesOnly.class
mkjar org.other widget-core 9.0 h4 widget-core-9.0.jar org/other/Thing.class
mkjar com.acme widget-extras 1.0 h5 widget-extras-1.0.jar com/acme/Extra.class
# a jar with more classes than the listing cap
many=(); for i in $(seq 1 200); do many+=("com/acme/big/C$i.class"); done
mkjar com.acme big 1.0 h6 big-1.0.jar "${many[@]}"

mkdir -p "$WORK/jdk/bin"
printf '#!/bin/sh\necho "javap $*"\n' > "$WORK/jdk/bin/javap"; chmod +x "$WORK/jdk/bin/javap"
export JAVA_HOME="$WORK/jdk"
jp() { OUT=$("$JP" "$@" 2>&1); RC=$?; }

jp widget-core
eq "list: exit 0" 0 "$RC"
has "list: all groups with that artifact id" "org.other:widget-core:9.0"
has "list: versions sorted as versions" "classes in com.acme:widget-core:1.10.0"
has "list: class names" "com.acme.Widget\$Builder"
lacks "list: sources jar left out" "sources.jar"
lacks "list: no module-info" "module-info"
lacks "list: other artifacts not included" "widget-extras"
eq "list: 1.2.0 comes before 1.10.0" "1.2.0 1.10.0" "$(grep -o '^com.acme:widget-core:[0-9.]*' <<<"$OUT" | cut -d: -f3 | tr '\n' ' ' | sed 's/ $//')"

jp big
has "cap: says how many more" "and 50 more class(es)"
eq "cap: 150 classes listed" 150 "$(grep -c '^  com.acme.big' <<<"$OUT")"

jp com.acme:widget-core:1.2.0 Widget
eq "simple name in one version: exit 0" 0 "$RC"
has "javap -p on the fully qualified name" "javap -p -cp $CACHE/com.acme/widget-core/1.2.0/h1/widget-core-1.2.0.jar com.acme.Widget"
lacks "no -c without --code" " -c "

jp widget-core:1.2.0 com.acme.Widget --code
has "--code adds -c" "javap -p -c -cp"
jp widget-core:1.2.0 Widget.Builder
has "nested class by dotted name" 'com.acme.Widget$Builder'
jp widget-core:1.2.0 com/acme/Widget
eq "slashed name works" 0 "$RC"

jp widget-core Widget
eq "class in two versions: exit 1" 1 "$RC"
has "listed, not guessed" "2 matches for Widget"
has "each with its version" "com.acme:widget-core:1.2.0"
lacks "javap not run" "javap -p"

jp widget-core:1.10.0 Gear
eq "same simple name in two packages: exit 1" 1 "$RC"
has "both packages listed" "com.acme.util.Gear"
jp widget-core:1.10.0 util.Gear
eq "a partial package settles it" 0 "$RC"

jp widget-core:1.2.0 Nothing
eq "no such class: exit 1" 1 "$RC"
jp widget-core:1.2.0 SourcesOnly
eq "a class only in sources is not found" 1 "$RC"
jp widget-cor
eq "no such artifact: exit 1" 1 "$RC"
has "similar artifacts suggested" "com.acme:widget-core"
jp org.other:widget-core
has "group filter" "org.other.Thing"
lacks "group filter excludes others" "com.acme.Widget"
jp "$CACHE/com.acme/widget-extras/1.0/h5/widget-extras-1.0.jar" Extra
has "a jar path is used directly" "com.acme.Extra"

jp;                      eq "no arguments: exit 2" 2 "$RC"
jp widget-core --code;   eq "--code without a class: exit 2" 2 "$RC"
jp --bogus widget-core;  eq "unknown flag: exit 2" 2 "$RC"
jp --help;               eq "--help: exit 0" 0 "$RC"; has "--help: usage" "jar-peek <artifact"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
