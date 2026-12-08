#!/bin/bash
#
# Tests for dotfiles-sync. Every case builds a throwaway "origin" (bare repo) and a
# dotfiles clone in a temp dir, plus a fake CLAUDE_DIR under a fake HOME; the real
# ~/.claude and the real dotfiles clone are never read or written. All fixture
# names and contents are invented. Live test suites are only run in the one case
# that provides its own fake bin/tests/*.sh; every other call passes --no-tests.
#
# Usage: bin/tests/dotfiles-sync.sh      (exit 1 if any case fails)
#        DOTFILES_SYNC=<path> bin/tests/dotfiles-sync.sh   (test another copy)

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DS=${DOTFILES_SYNC:-$HERE/../dotfiles-sync}
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/tmp"
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

# Isolate from the caller's git config; nothing prompts.
printf '[user]\n\tname = Test User\n\temail = test@example.test\n[init]\n\tdefaultBranch = master\n[commit]\n\tgpgsign = false\n[core]\n\texcludesFile = /dev/null\n' > "$WORK/gitconfig"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE

ok()  { PASS=$((PASS + 1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; echo "      got: $2"; echo "      stdout: $OUT" | head -12; echo "      stderr: $ERR" | head -5; }
eq() {  # CASE ACTUAL EXPECTED
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "'$2' (wanted '$3')"; fi
}
has() {  # CASE TEXT NEEDLE (fixed string)
  if printf '%s\n' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1 (wanted: $3)" "$2"; fi
}
lacks() {  # CASE TEXT NEEDLE (fixed string)
  if printf '%s\n' "$2" | grep -qF -- "$3"; then bad "$1 (did not want: $3)" "$2"; else ok "$1"; fi
}
exists()  { if [ -e "$2" ]; then ok "$1"; else bad "$1" "missing: $2"; fi; }
absent()  { if [ -e "$2" ] || [ -L "$2" ]; then bad "$1" "unexpectedly present: $2"; else ok "$1"; fi; }
content() {  # CASE FILE EXPECTED-TEXT
  eq "$1" "$(cat "$2" 2>/dev/null || echo '<unreadable>')" "$3"
}

NEXT=0
# mkenv -> E (env root), O (bare origin), D (dotfiles work tree), H (fake HOME), C (CLAUDE_DIR)
mkenv() {
  NEXT=$((NEXT + 1))
  E="$WORK/e$NEXT"; O="$E/origin.git"; D="$E/dot"; H="$E/home"; C="$H/.claude"
  mkdir -p "$H" "$C"
  git init -q --bare -b master "$O"
  git init -q -b master "$D"
  git -C "$D" remote add origin "$O"
}
# put PATH CONTENT : write a file in the dotfiles work tree
put() { mkdir -p "$(dirname "$D/$1")"; printf '%s\n' "$2" > "$D/$1"; }
# publish MSG : commit everything and push master; sets origin/HEAD
publish() {
  git -C "$D" add -A
  git -C "$D" commit -q -m "$1"
  git -C "$D" push -q origin master
  git -C "$D" remote set-head origin master >/dev/null
}
tip() { git -C "$D" rev-parse origin/master; }
# live PATH CONTENT : write a file in CLAUDE_DIR
live() { mkdir -p "$(dirname "$C/$1")"; printf '%s\n' "$2" > "$C/$1"; }
snapshot() { (cd "$C" && find . -type f -exec shasum {} + 2>/dev/null | sort; find . -type d | sort) | shasum | cut -d' ' -f1; }
summary() { printf '%s\n' "$OUT" | grep '^SUMMARY'; }
state() { sed -n 's/^last=//p' "$C/.dotfiles-sync-state" 2>/dev/null; }
state_applied() { sed -n 's/^applied=//p' "$C/.dotfiles-sync-state" 2>/dev/null; }

# ds [args...] : stdout -> OUT, stderr -> ERR, exit -> RC
ds() {
  local errf="$WORK/stderr.txt"
  OUT=$(HOME="$H" DOTFILES_DIR="$D" CLAUDE_DIR="$C" TMPDIR="$WORK/tmp" "$DS" "$@" 2>"$errf" < /dev/null)
  RC=$?
  ERR=$(cat "$errf")
}

# ---- 1. clean first sync --------------------------------------------------------------
mkenv
put .claude/CLAUDE.md "global rules"
put .claude/commands/deliver.md "deliver v1"
put .claude/commands/sub/nested.md "nested v1"
put .claude/rules/a.md "rule a"
put .claude/bin/tool "echo tool"
chmod +x "$D/.claude/bin/tool"
put .claude/notsynced/x.md "not a synced dir"
publish "first"
BEFORE=$(snapshot)
ds
eq "1 dry run exits 0" "$RC" 0
has "1 dry run lists NEW commands/deliver.md" "$OUT" "NEW commands/deliver.md"
has "1 dry run lists NEW commands/sub/nested.md" "$OUT" "NEW commands/sub/nested.md"
has "1 dry run lists NEW CLAUDE.md" "$OUT" "NEW CLAUDE.md"
has "1 dry run lists NEW rules/a.md" "$OUT" "NEW rules/a.md"
lacks "1 non-synced dir is not planned" "$OUT" "notsynced"
has "1 SUMMARY counts the new files" "$(summary)" "new=5 update=0 delete=0 keep=0 settings=same sfn-append=0 live_only=0 conflicts=0 target=$(git -C "$D" rev-parse --short origin/master) baseline=none"
has "1 no baseline warning" "$OUT" "no baseline: rename/delete handling skipped (pass --since <sha>)"
eq "1 dry run changed nothing" "$(snapshot)" "$BEFORE"
absent "1 dry run wrote no state file" "$C/.dotfiles-sync-state"
ds --apply --no-tests
eq "1 apply exits 0" "$RC" 0
content "1 nested file lands at commands/deliver.md" "$C/commands/deliver.md" "deliver v1"
absent "1 flattening regression: deliver.md is not in the root" "$C/deliver.md"
absent "1 flattening regression: nested.md is not in the root" "$C/nested.md"
content "1 deeper nesting preserved" "$C/commands/sub/nested.md" "nested v1"
content "1 single file CLAUDE.md at the root" "$C/CLAUDE.md" "global rules"
content "1 bin file copied" "$C/bin/tool" "echo tool"
if [ -x "$C/bin/tool" ]; then ok "1 exec bit preserved"; else bad "1 exec bit preserved" "not executable"; fi
absent "1 non-synced dir not copied" "$C/notsynced"
eq "1 state file advanced to the target" "$(state)" "$(tip)"
absent "1 no backup when nothing pre-existed" "$C/backups"
eq "1 temp dirs cleaned up" "$(find "$WORK/tmp" -mindepth 1 | wc -l | tr -d ' ')" 0

# ---- 2. second run with no changes ----------------------------------------------------
ds
eq "2 no-change dry run exits 0" "$RC" 0
has "2 SUMMARY all zero" "$(summary)" "new=0 update=0 delete=0 keep=0 settings=same sfn-append=0 live_only=0 conflicts=0"
has "2 baseline is the previous target" "$(summary)" "baseline=$(git -C "$D" rev-parse --short origin/master)"
lacks "2 no baseline warning" "$OUT" "no baseline"
ds --apply --no-tests
eq "2 apply with nothing to do exits 0" "$RC" 0
has "2 apply reports no backup" "$OUT" "BACKUP none"

# ---- 3. renames ------------------------------------------------------------------------
mkenv
put .claude/commands/old-a.md "alpha body"
put .claude/commands/old-b.md "bravo body"
publish "base"
ds --apply --no-tests
eq "3 base sync exits 0" "$RC" 0
BASE=$(state)
git -C "$D" mv .claude/commands/old-a.md .claude/commands/new-a.md
git -C "$D" mv .claude/commands/old-b.md .claude/commands/new-b.md
publish "rename both"
live commands/old-b.md "bravo body EDITED LIVE"
ds
eq "3 dry run with a live edit exits 2" "$RC" 2
has "3 unchanged old copy is planned for DELETE" "$OUT" "DELETE commands/old-a.md"
has "3 edited old copy is KEEP" "$OUT" "KEEP commands/old-b.md (edited live)"
has "3 SUMMARY counts delete, keep and the conflict" "$(summary)" "new=2 update=0 delete=1 keep=1"
has "3 SUMMARY conflicts=1" "$(summary)" "conflicts=1"
exists "3 dry run left the old file" "$C/commands/old-a.md"
ds --apply --no-tests
eq "3 apply with a conflict exits 2" "$RC" 2
absent "3 unchanged renamed-away file is deleted" "$C/commands/old-a.md"
content "3 new name present" "$C/commands/new-a.md" "alpha body"
content "3 edited old file untouched" "$C/commands/old-b.md" "bravo body EDITED LIVE"
content "3 non-conflicting new name still applied" "$C/commands/new-b.md" "bravo body"
eq "3 state not advanced with a conflict" "$(state)" "$BASE"
has "3 says the state was not advanced" "$OUT" "STATE not advanced"

# a deleted file whose directory becomes empty: the directory goes too, never CLAUDE_DIR
mkenv
put .claude/skills/gone/only.md "only file"
put .claude/commands/keep.md "stays"
publish "base"
ds --apply --no-tests
git -C "$D" rm -q -r .claude/skills/gone
publish "delete the skill"
ds --apply --no-tests
eq "3 deleting the last file exits 0" "$RC" 0
absent "3 deleted file is gone" "$C/skills/gone/only.md"
absent "3 a parent dir left empty by the delete is removed" "$C/skills/gone"
exists "3 CLAUDE_DIR itself is kept" "$C"
exists "3 other files kept" "$C/commands/keep.md"

# ---- 4. excluded and machine-local paths ----------------------------------------------
mkenv
put .claude/skills/foo/a.md "skill a"
put .claude/skills/foo/__pycache__/m.pyc "bytecode"
put .claude/skills/rex/x "source rex x"
put .claude/skills/synced/y "source synced y"
put .claude/bin/local-model.env "SRC_ENV=1"
put .claude/bin/local-model.key "SRC_KEY=1"
put .claude/bin/keep.sh "echo hi"
publish "base"
live local-model.env "LIVE_ENV=1"
live skills/rex/x "live rex x"
live skills/synced/y "live synced y"
live skills/rex/extra "live-only rex file"
ds
has "4 dry run does not plan skills/rex" "$OUT" "NEW skills/foo/a.md"
lacks "4 dry run has no skills/rex line" "$OUT" "skills/rex"
lacks "4 dry run has no skills/synced line" "$OUT" "skills/synced"
lacks "4 dry run has no __pycache__ line" "$OUT" "__pycache__"
lacks "4 dry run has no local-model line" "$OUT" "local-model"
ds --apply --no-tests
eq "4 apply exits 0" "$RC" 0
content "4 live skills/rex/x untouched" "$C/skills/rex/x" "live rex x"
content "4 live skills/synced/y untouched" "$C/skills/synced/y" "live synced y"
content "4 live skills/rex/extra untouched" "$C/skills/rex/extra" "live-only rex file"
content "4 live local-model.env untouched" "$C/local-model.env" "LIVE_ENV=1"
absent "4 __pycache__ not copied" "$C/skills/foo/__pycache__"
absent "4 local-model.env under a synced dir not copied" "$C/bin/local-model.env"
absent "4 local-model.key under a synced dir not copied" "$C/bin/local-model.key"
content "4 normal skill file copied" "$C/skills/foo/a.md" "skill a"
BASE=$(state)
git -C "$D" rm -q -r .claude/skills/synced .claude/skills/rex
git -C "$D" rm -q .claude/bin/local-model.env
publish "delete protected paths upstream"
live skills/synced/y "source synced y"
ds --apply --no-tests
eq "4 upstream deletes of protected paths exit 0" "$RC" 0
content "4 protected skills/synced file is not deleted even when identical to the baseline" "$C/skills/synced/y" "source synced y"
content "4 protected skills/rex file not deleted" "$C/skills/rex/x" "live rex x"
lacks "4 no DELETE for protected paths" "$OUT" "DELETE"

# ---- 5. settings.json merge -----------------------------------------------------------
mkenv
# A retired herdr hook can still sit in a live settings.json: it must be dropped, not resurrected.
HERDR_LIVE="bash '$C/hooks/herdr-agent-state.sh' session"
REX_CMD="/bin/sh -c 'rex __internal session-start --agent claude 2>/dev/null || true'"
jq -n '{
  model: "src-model", theme: "same", env: {A: "1"},
  hooks: {
    srcFlag: false,
    SessionStart: [
      {hooks: [{type: "command", command: "bash $HOME/.claude/hooks/a.sh"}]},
      {hooks: [{type: "command", command: "/Users/someone/.config/iterm2/cc-status"}]}
    ],
    Stop: [{hooks: [{type: "command", command: "/Users/someone/.config/iterm2/cc-status"}]}],
    Notification: [{hooks: [
      {type: "command", command: "/Users/someone/.config/iterm2/cc-status"},
      {type: "command", command: "bash $HOME/.claude/hooks/notify.sh"}]}]
  }
}' > "$WORK/src-settings.json"
jq -n --arg herdr "$HERDR_LIVE" --arg rex "$REX_CMD" '{
  model: "live-model", theme: "same",
  autoMode: {environment: ["x"]}, modelSettings: {m: {autoCompactWindow: "auto"}},
  hooks: {
    liveFlag: true,
    SessionStart: [
      {matcher: "*", hooks: [{type: "command", command: $herdr, timeout: 10}]},
      {hooks: [{type: "command", command: $rex, timeout: 5}]}
    ]
  }
}' > "$WORK/live-settings.json"
mkdir -p "$D/.claude"
cp "$WORK/src-settings.json" "$D/.claude/settings.json"
put .claude/hooks/a.sh "echo a"
put .claude/hooks/notify.sh "echo n"
publish "settings"
cp "$WORK/live-settings.json" "$C/settings.json"
ds
eq "5 dry run exits 0" "$RC" 0
has "5 dry run reports UPDATE settings.json" "$OUT" "UPDATE settings.json"
has "5 dry run shows a diff" "$OUT" "+++ merged/settings.json"
has "5 lists the live-only autoMode" "$OUT" "KEEP-LIVE-KEY autoMode"
has "5 lists the live-only modelSettings" "$OUT" "KEEP-LIVE-KEY modelSettings"
has "5 lists the differing model" "$OUT" "SOURCE-WINS model"
lacks "5 an equal key is not listed" "$OUT" "SOURCE-WINS theme"
has "5 SUMMARY settings=change" "$(summary)" "settings=change"
content "5 dry run left the live settings alone" "$C/settings.json" "$(cat "$WORK/live-settings.json")"
ds --apply --no-tests
eq "5 apply exits 0" "$RC" 0
S="$C/settings.json"
eq "5 merged has no cc-status hook" "$(jq '[.. | .command? // empty | select(contains("/.config/iterm2/cc-status"))] | length' "$S")" 0
eq "5 an event left empty is dropped" "$(jq '.hooks | has("Stop")' "$S")" false
# shellcheck disable=SC2016 # $HOME stays literal: it is the text of a hook command
eq "5 a group left empty is dropped, the other hook stays" "$(jq -c '[.hooks.Notification[].hooks[].command]' "$S")" '["bash $HOME/.claude/hooks/notify.sh"]'
eq "5 a live-only herdr hook is dropped, not preserved" "$(jq '[.. | .command? // empty | select(contains("herdr-agent-state.sh"))] | length' "$S")" 0
eq "5 rex hook group appended exactly once" "$(jq '[.hooks.SessionStart[].hooks[].command | select(contains("rex __internal session-start"))] | length' "$S")" 1
eq "5 rex hook keeps its timeout" "$(jq '[.hooks.SessionStart[].hooks[] | select(.command | contains("rex __internal")) | .timeout] | .[0]' "$S")" 5
# shellcheck disable=SC2016 # $HOME stays literal: it is the text of a hook command
eq "5 source hook kept" "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$S")" 'bash $HOME/.claude/hooks/a.sh'
eq "5 live autoMode kept" "$(jq -c '.autoMode' "$S")" '{"environment":["x"]}'
eq "5 live modelSettings kept" "$(jq -c '.modelSettings.m' "$S")" '{"autoCompactWindow":"auto"}'
eq "5 source wins for a differing key" "$(jq -r '.model' "$S")" "src-model"
eq "5 source-only key kept" "$(jq -c '.env' "$S")" '{"A":"1"}'
eq "5 non-array value under hooks from the source untouched" "$(jq -c '.hooks.srcFlag' "$S")" false
eq "5 non-array value under hooks from live kept" "$(jq -c '.hooks.liveFlag' "$S")" true
eq "5 no MISSING-HOOK when every hook file exists" "$(printf '%s\n' "$OUT" | grep -c '^MISSING-HOOK')" 0
ds
has "5 second run: settings.json: no change" "$OUT" "settings.json: no change"
has "5 second run: SUMMARY settings=same" "$(summary)" "settings=same"
eq "5 second run exits 0" "$RC" 0

# a hook command naming a hook file that does not exist under CLAUDE_DIR/hooks
mkenv
jq -n '{hooks: {SessionStart: [
  {hooks: [{type: "command", command: "bash $HOME/.claude/hooks/present.sh"}]},
  {hooks: [{type: "command", command: "bash $HOME/.claude/hooks/absent-one.sh"}]},
  {hooks: [{type: "command", command: "bash \"${HOME}/.claude/hooks/absent-two.sh\" arg"}]},
  {hooks: [{type: "command", command: "bash '"'"'/Users/other/.claude/hooks/absent-three.sh'"'"' session"}]}]}}' > "$WORK/s2.json"
mkdir -p "$D/.claude/hooks"
cp "$WORK/s2.json" "$D/.claude/settings.json"
put .claude/hooks/present.sh "echo p"
publish "settings with missing hooks"
ds --apply --no-tests
eq "5 missing hook files exit 2" "$RC" 2
has "5 MISSING-HOOK for a bare \$HOME path" "$OUT" "MISSING-HOOK absent-one.sh"
has "5 MISSING-HOOK for a \${HOME} path" "$OUT" "MISSING-HOOK absent-two.sh"
has "5 MISSING-HOOK for a quoted absolute path" "$OUT" "MISSING-HOOK absent-three.sh"
lacks "5 an existing hook file is not reported" "$OUT" "MISSING-HOOK present.sh"
eq "5 state not advanced when a hook is missing" "$(state)" ""
exists "5 settings.json was still written" "$C/settings.json"

# ---- 6. knowledge/sfn-failure-patterns.md ---------------------------------------------
mkenv
mkdir -p "$D/.claude/knowledge"
printf '%s\n' "# SFN patterns" "intro" "" "## A shared" "body a" "" "## B differs" "body b from source" "" "## C source only" "body c" "line c2" > "$D/.claude/knowledge/sfn-failure-patterns.md"
put .claude/knowledge/other.md "other knowledge"
publish "sfn"
# live file missing: copied whole
ds
has "6 missing live sfn file is NEW" "$OUT" "NEW knowledge/sfn-failure-patterns.md"
ds --apply --no-tests
eq "6 missing live sfn exits 0" "$RC" 0
eq "6 live sfn is a copy of the source" "$(cat "$C/knowledge/sfn-failure-patterns.md")" "$(cat "$D/.claude/knowledge/sfn-failure-patterns.md")"
content "6 other knowledge files are rsynced" "$C/knowledge/other.md" "other knowledge"
# live file with its own history
printf '%s\n' "# SFN patterns" "intro" "" "## A shared" "body a" "" "## B differs" "body b from LIVE" "" "## D live only" "body d" > "$C/knowledge/sfn-failure-patterns.md"
LIVE_BEFORE=$(cat "$C/knowledge/sfn-failure-patterns.md")
ds
eq "6 sfn conflict makes the dry run exit 2" "$RC" 2
has "6 source-only heading is an APPEND" "$OUT" "APPEND sfn ## C source only"
has "6 live-only heading is reported" "$OUT" "LIVE-ONLY sfn ## D live only (back-port to dotfiles)"
has "6 same heading with a different body is DIFFERS" "$OUT" "DIFFERS sfn ## B differs"
lacks "6 an identical section is silent" "$OUT" "## A shared"
has "6 SUMMARY sfn-append=1 conflicts=1" "$(summary)" "sfn-append=1 live_only=0 conflicts=1"
content "6 dry run leaves the live sfn file alone" "$C/knowledge/sfn-failure-patterns.md" "$LIVE_BEFORE"
ds --apply --no-tests
eq "6 apply exits 2 on DIFFERS" "$RC" 2
LIVE_AFTER=$(cat "$C/knowledge/sfn-failure-patterns.md")
has "6 applied: C appended" "$LIVE_AFTER" "## C source only"
has "6 applied: C body appended" "$LIVE_AFTER" "line c2"
has "6 applied: live-only D kept" "$LIVE_AFTER" "## D live only"
has "6 applied: live body of B kept" "$LIVE_AFTER" "body b from LIVE"
lacks "6 applied: source body of B not merged in" "$LIVE_AFTER" "body b from source"
eq "6 applied: A still appears once" "$(printf '%s\n' "$LIVE_AFTER" | grep -c '^## A shared')" 1
ds
eq "6 re-run: C is no longer an APPEND" "$(printf '%s\n' "$OUT" | grep -c 'APPEND sfn')" "0"
eq "6 re-run: the DIFFERS conflict remains" "$RC" 2

# ---- 7. dirty dotfiles tree / other branch --------------------------------------------
mkenv
put .claude/CLAUDE.md "from origin master"
put .claude/commands/c.md "c from origin"
publish "base"
git -C "$D" switch -q -c wip
echo "local uncommitted edit" > "$D/.claude/CLAUDE.md"
echo "untracked" > "$D/.claude/commands/untracked.md"
ds --apply --no-tests
eq "7 apply from a dirty tree on another branch exits 0" "$RC" 0
has "7 prints the note" "$OUT" "NOTE: dotfiles checkout is on branch wip and has uncommitted changes; syncing from origin/master"
content "7 live copy comes from the origin ref" "$C/CLAUDE.md" "from origin master"
absent "7 untracked file not copied" "$C/commands/untracked.md"
content "7 working tree edit untouched" "$D/.claude/CLAUDE.md" "local uncommitted edit"
eq "7 branch unchanged" "$(git -C "$D" rev-parse --abbrev-ref HEAD)" wip
eq "7 untracked file still there" "$(cat "$D/.claude/commands/untracked.md")" "untracked"
# a clean tree on master prints no note
git -C "$D" checkout -q -- .claude/CLAUDE.md
rm -f "$D/.claude/commands/untracked.md"
git -C "$D" switch -q master
ds
lacks "7 clean tree on the synced branch prints no note" "$OUT" "NOTE:"

# ---- 8. --ref ---------------------------------------------------------------------------
mkenv
put .claude/CLAUDE.md "master content"
publish "base"
git -C "$D" switch -q -c feature
put .claude/CLAUDE.md "feature content"
put .claude/commands/feat.md "feature only"
git -C "$D" add -A; git -C "$D" commit -q -m "feature work"; git -C "$D" push -q origin feature
git -C "$D" switch -q master
ds --apply --no-tests
content "8 default ref syncs master" "$C/CLAUDE.md" "master content"
absent "8 default ref has no feature file" "$C/commands/feat.md"
ds --ref feature --apply --no-tests
eq "8 --ref feature exits 0" "$RC" 0
content "8 --ref feature syncs that branch's content" "$C/CLAUDE.md" "feature content"
content "8 --ref feature copies its new file" "$C/commands/feat.md" "feature only"
eq "8 state is the feature tip" "$(state)" "$(git -C "$D" rev-parse origin/feature)"
ds --ref origin/feature
has "8 --ref accepts the origin/ prefix" "$(summary)" "target=$(git -C "$D" rev-parse --short origin/feature)"
ds --ref no-such-branch
eq "8 unknown --ref exits 2" "$RC" 2
has "8 unknown --ref says so" "$ERR" "origin/no-such-branch not found"
ds --ref
eq "8 --ref without a value exits 3" "$RC" 3

# ---- 9. test suites -------------------------------------------------------------------
mkenv
put .claude/CLAUDE.md "x"
publish "base"
mkdir -p "$C/bin/tests"
# ok.sh records whether the sync leaked its CLAUDE_DIR/DOTFILES_DIR into the suite
# shellcheck disable=SC2016 # the ${...} must reach ok.sh unexpanded
printf '#!/bin/bash\necho "${CLAUDE_DIR:-unset},${DOTFILES_DIR:-unset}" > "%s"\necho fine\nexit 0\n' "$WORK/suite-env.txt" > "$C/bin/tests/ok.sh"
printf '#!/bin/bash\necho "broken thing"\nexit 7\n' > "$C/bin/tests/bad.sh"
ds --apply
eq "9 a failing suite exits 1" "$RC" 1
has "9 passing suite reported" "$OUT" "TEST ok.sh PASS (exit 0)"
eq "9 suites run without CLAUDE_DIR/DOTFILES_DIR in their environment" "$(cat "$WORK/suite-env.txt" 2>/dev/null)" "unset,unset"
eq "9 a failed suite still records applied=<sha>" "$(state_applied)" "$(tip)"
has "9 failing suite reported with its exit code" "$OUT" "TEST bad.sh FAIL (exit 7)"
has "9 failing output is shown" "$OUT" "broken thing"
eq "9 state not advanced after a failing suite" "$(state)" ""
content "9 the sync itself was still applied" "$C/CLAUDE.md" "x"
rm -f "$C/bin/tests/bad.sh"
ds --apply
eq "9 all suites passing exits 0" "$RC" 0
has "9 ok.sh passes" "$OUT" "TEST ok.sh PASS (exit 0)"
eq "9 state is last=<sha> after green tests" "$(state)" "$(tip)"
eq "9 state also records applied=<sha>" "$(state_applied)" "$(tip)"
ds --apply --no-tests
lacks "9 --no-tests runs no suite" "$OUT" "TEST "

# ---- 10. usage, backups, baseline checks ---------------------------------------------
mkenv
put .claude/commands/a.md "new content"
put .claude/commands/same.md "unchanged"
publish "base"
ds --frobnicate
eq "10 unknown flag exits 3" "$RC" 3
has "10 unknown flag is named on stderr" "$ERR" "unknown argument: --frobnicate"
ds --apply --bogus
eq "10 unknown flag with --apply exits 3" "$RC" 3
ds --help
eq "10 --help exits 0" "$RC" 0
has "10 --help shows usage" "$OUT" "Usage:"
live commands/a.md "old content"
live commands/same.md "unchanged"
live settings.local.json '{"a":1}'
put .claude/settings.local.json '{"a":2}'
publish "settings.local"
ds --apply --no-tests
eq "10 apply with updates exits 0" "$RC" 0
BK=$(printf '%s\n' "$OUT" | sed -n 's/^BACKUP //p')
has "10 backup path is named like config-pre-dotfiles-sync-DATE-TIME.tgz" "$BK" "$C/backups/config-pre-dotfiles-sync-"
if printf '%s' "$BK" | grep -Eq 'config-pre-dotfiles-sync-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}(-[0-9]+)?\.tgz$'; then ok "10 backup name format"; else bad "10 backup name format" "$BK"; fi
exists "10 backup tgz created" "$BK"
eq "10 backup holds the pre-update file" "$(tar -xzOf "$BK" commands/a.md 2>/dev/null)" "old content"
eq "10 backup holds the pre-update root file" "$(tar -xzOf "$BK" settings.local.json 2>/dev/null)" '{"a":1}'
eq "10 backup holds only what changes" "$(tar -tzf "$BK" | sort | tr '\n' ',')" "commands/a.md,settings.local.json,"
content "10 file updated" "$C/commands/a.md" "new content"
content "10 root file updated at its own path" "$C/settings.local.json" '{"a":2}'
absent "10 root file not duplicated elsewhere" "$C/commands/settings.local.json"
# --since: a baseline the repo does not know is refused, nothing changes
ds --since 0123456789abcdef0123456789abcdef01234567
eq "10 unknown --since exits 2" "$RC" 2
has "10 unknown --since explained" "$ERR" "is not a commit known to"
# --since that is not an ancestor of the target is refused
git -C "$D" switch -q -c side
put .claude/commands/side.md "side"
git -C "$D" add -A; git -C "$D" commit -q -m "side"
SIDE=$(git -C "$D" rev-parse HEAD)
git -C "$D" switch -q master
ds --since "$SIDE"
eq "10 non-ancestor --since exits 2" "$RC" 2
has "10 non-ancestor --since explained" "$ERR" "is not an ancestor"
has "10 non-ancestor --since suggests the merge-base" "$ERR" "pass --since $(git -C "$D" merge-base "$SIDE" origin/master)"
# a corrupt-looking state file means no baseline, loudly
echo "garbage" > "$C/.dotfiles-sync-state"
ds
has "10 state file without last= means no baseline" "$OUT" "no baseline"
# fetch failure
git -C "$D" remote set-url origin "$E/does-not-exist.git"
ds
eq "10 fetch failure exits 2" "$RC" 2
has "10 fetch failure is explained" "$ERR" "git fetch origin failed"

# ---- 11. --since drives rename handling when there is no state file ---------------------
mkenv
put .claude/commands/before.md "moving"
publish "base"
BASE=$(tip)
git -C "$D" mv .claude/commands/before.md .claude/commands/after.md
publish "move"
live commands/before.md "moving"
ds --since "$BASE"
has "11 --since supplies the baseline for deletes" "$OUT" "DELETE commands/before.md"
has "11 SUMMARY shows the baseline" "$(summary)" "baseline=$(git -C "$D" rev-parse --short "$BASE")"
ds --since "$BASE" --apply --no-tests
absent "11 --since delete applied" "$C/commands/before.md"
content "11 renamed file present" "$C/commands/after.md" "moving"
eq "11 state set" "$(state)" "$(tip)"

# ---- 12. three-way guard, --force-update, LIVE-ONLY ------------------------------------
mkenv
put .claude/CLAUDE.md "root v1"
put .claude/commands/edited.md "edited v1"
put .claude/commands/pristine.md "pristine v1"
put .claude/commands/nested/deep.md "deep v1"
put '.claude/commands/we[i]rd*.md' "weird v1"
put .claude/commands/gone.md "gone v1"
publish "v1"
ds --apply --no-tests
eq "12 baseline sync exits 0" "$RC" 0
B=$(state)
BS=$(git -C "$D" rev-parse --short "$B")
put .claude/CLAUDE.md "root v2"
put .claude/commands/edited.md "edited v2"
put .claude/commands/pristine.md "pristine v2"
put .claude/commands/nested/deep.md "deep v2"
put '.claude/commands/we[i]rd*.md' "weird v2"
put .claude/commands/newup.md "newup v1"
put .claude/commands/clash.md "upstream clash"
git -C "$D" rm -q .claude/commands/gone.md
publish "v2"
live commands/edited.md "LIVE EDIT"
live 'commands/we[i]rd*.md' "LIVE EDIT W"
live CLAUDE.md "LIVE EDIT C"
live commands/clash.md "mine clash"
live bin/prospect-trace "live only tool"
live skills/rex/mine "rex mine"
live skills/foo/__pycache__/x.pyc "bytecode"
live commands/.DS_Store "junk"
live skills/.trash/123/SKILL.md "trashed skill"
live bin/.ruff_cache/0.1/abc "cache"
live local-model.env "LIVE_ENV=1"
live bin/local-model.key "k"
BEFORE=$(snapshot)
ds
eq "12 dry run with edited files exits 2" "$RC" 2
has "12 file unchanged since the baseline is an UPDATE" "$OUT" "UPDATE commands/pristine.md"
has "12 nested file unchanged since the baseline is an UPDATE" "$OUT" "UPDATE commands/nested/deep.md"
has "12 edited file is KEEP with the baseline" "$OUT" "KEEP commands/edited.md (edited live since $BS)"
has "12 edited file with glob characters is KEEP" "$OUT" "KEEP commands/we[i]rd*.md (edited live since $BS)"
has "12 edited root file is KEEP" "$OUT" "KEEP CLAUDE.md (edited live since $BS)"
has "12 a path absent from the baseline but present and different live is KEEP" "$OUT" "KEEP commands/clash.md (edited live)"
lacks "12 edited file is not also an UPDATE" "$OUT" "UPDATE commands/edited.md"
has "12 new upstream file is NEW" "$OUT" "NEW commands/newup.md"
has "12 unchanged-live delete still planned" "$OUT" "DELETE commands/gone.md"
has "12 live-only file listed" "$OUT" "LIVE-ONLY bin/prospect-trace (back-port to dotfiles)"
lacks "12 skills/rex not listed as live-only" "$OUT" "LIVE-ONLY skills/rex"
lacks "12 __pycache__ not listed as live-only" "$OUT" "LIVE-ONLY skills/foo/__pycache__"
lacks "12 .DS_Store not listed as live-only" "$OUT" ".DS_Store"
lacks "12 .trash not listed as live-only" "$OUT" ".trash"
lacks "12 tool caches not listed as live-only" "$OUT" ".ruff_cache"
lacks "12 local-model.* not listed as live-only" "$OUT" "local-model"
lacks "12 a file known to the baseline is not live-only" "$OUT" "LIVE-ONLY commands/gone.md"
lacks "12 a file in the target is not live-only" "$OUT" "LIVE-ONLY commands/edited.md"
has "12 SUMMARY counts" "$(summary)" "new=1 update=2 delete=1 keep=4 settings=same sfn-append=0 live_only=1 conflicts=4"
eq "12 dry run changed nothing" "$(snapshot)" "$BEFORE"
ds --apply --no-tests
eq "12 apply with KEEP conflicts exits 2" "$RC" 2
content "12 edited file untouched" "$C/commands/edited.md" "LIVE EDIT"
content "12 edited glob-named file untouched" "$C/commands/we[i]rd*.md" "LIVE EDIT W"
content "12 edited root file untouched" "$C/CLAUDE.md" "LIVE EDIT C"
content "12 clashing file untouched" "$C/commands/clash.md" "mine clash"
content "12 unchanged-live file updated" "$C/commands/pristine.md" "pristine v2"
content "12 nested unchanged-live file updated" "$C/commands/nested/deep.md" "deep v2"
content "12 new file copied" "$C/commands/newup.md" "newup v1"
absent "12 unchanged deleted file removed" "$C/commands/gone.md"
content "12 live-only file never deleted" "$C/bin/prospect-trace" "live only tool"
eq "12 state not advanced with KEEP conflicts" "$(state)" "$B"
BK=$(printf '%s\n' "$OUT" | sed -n 's/^BACKUP //p')
eq "12 backup holds the updated file, not the KEEP ones" "$(tar -tzf "$BK" | sort | tr '\n' ',')" "commands/gone.md,commands/nested/deep.md,commands/pristine.md,"
# the same run with --force-update
ds --apply --no-tests --force-update commands/edited.md --force-update 'commands/we[i]rd*.md' --force-update CLAUDE.md --force-update commands/clash.md --force-update commands/not-a-keep.md
eq "12 forced updates leave no conflict: exit 0" "$RC" 0
has "12 unmatched --force-update is reported" "$OUT" "WARN: --force-update commands/not-a-keep.md matched no KEEP"
content "12 forced edited file overwritten" "$C/commands/edited.md" "edited v2"
content "12 forced glob-named file overwritten" "$C/commands/we[i]rd*.md" "weird v2"
content "12 forced root file overwritten" "$C/CLAUDE.md" "root v2"
content "12 forced clashing file overwritten" "$C/commands/clash.md" "upstream clash"
BK=$(printf '%s\n' "$OUT" | sed -n 's/^BACKUP //p')
eq "12 forced file's live content is in the backup" "$(tar -xzOf "$BK" commands/edited.md 2>/dev/null)" "LIVE EDIT"
eq "12 forced root file's live content is in the backup" "$(tar -xzOf "$BK" CLAUDE.md 2>/dev/null)" "LIVE EDIT C"
eq "12 forced clash's live content is in the backup" "$(tar -xzOf "$BK" commands/clash.md 2>/dev/null)" "mine clash"
eq "12 state advanced once nothing conflicts" "$(state)" "$(tip)"
content "12 live-only file still there" "$C/bin/prospect-trace" "live only tool"
ds
has "12 live-only is still listed afterwards" "$OUT" "LIVE-ONLY bin/prospect-trace"
has "12 afterwards SUMMARY is quiet apart from live_only" "$(summary)" "new=0 update=0 delete=0 keep=0 settings=same sfn-append=0 live_only=1 conflicts=0"
eq "12 live-only does not change the exit code" "$RC" 0
ds --force-update
eq "12 --force-update without a path exits 3" "$RC" 3

# without a baseline an edited live file is still overwritten, with a warning
mkenv
put .claude/commands/x.md "x v1"
publish "v1"
live commands/x.md "LIVE EDIT"
live bin/mine "mine"
ds
has "12 no baseline: warns that live edits cannot be detected" "$OUT" "WARN: no baseline: files edited live since the last sync cannot be detected"
has "12 no baseline: UPDATE as before" "$OUT" "UPDATE commands/x.md"
lacks "12 no baseline: no KEEP" "$OUT" "KEEP"
lacks "12 no baseline: LIVE-ONLY not listed" "$OUT" "LIVE-ONLY bin/mine"
has "12 no baseline: SUMMARY live_only=0" "$(summary)" "live_only=0"
eq "12 no baseline: dry run exits 0" "$RC" 0

# ---- 13. applied=<sha>: files the tool copied while the baseline was held back ----------
mkenv
put .claude/commands/a.md "a v1"
put .claude/commands/b.md "b v1"
publish "c1"
ds --apply --no-tests
B1=$(tip)
eq "13 clean base sync: last and applied are the target" "$(state)/$(state_applied)" "$B1/$B1"
# c2 changes a and b, adds c, and adds an sfn section that differs from the live one
put .claude/commands/a.md "a v2"
put .claude/commands/b.md "b v2"
put .claude/commands/c.md "c v1"
put .claude/knowledge/sfn-failure-patterns.md $'## S\nsource body'
publish "c2"
C2=$(tip)
live knowledge/sfn-failure-patterns.md $'## S\nlive body'
ds --apply --no-tests
eq "13 apply with an sfn DIFFERS conflict exits 2" "$RC" 2
content "13 a was updated" "$C/commands/a.md" "a v2"
eq "13 last= is held back at the baseline" "$(state)" "$B1"
eq "13 applied= records what was copied" "$(state_applied)" "$C2"
# c3: a changes again; b and c are deleted. a, b, c now match c2, not the baseline.
put .claude/commands/a.md "a v3"
git -C "$D" rm -q .claude/commands/b.md .claude/commands/c.md
publish "c3"
C3=$(tip)
ds
has "13 a, updated by the tool earlier, is an UPDATE again" "$OUT" "UPDATE commands/a.md"
lacks "13 a is not a false KEEP" "$OUT" "KEEP commands/a.md"
has "13 b, updated by the tool earlier, is a DELETE" "$OUT" "DELETE commands/b.md"
lacks "13 b is not a false KEEP" "$OUT" "KEEP commands/b.md"
has "13 c, added by the tool earlier and deleted since, is a DELETE" "$OUT" "DELETE commands/c.md"
lacks "13 c is not reported as live-only" "$OUT" "LIVE-ONLY commands/c.md"
has "13 only the sfn conflict remains" "$(summary)" "new=0 update=1 delete=2 keep=0 settings=same sfn-append=0 live_only=0 conflicts=1"
ds --apply --no-tests
eq "13 apply still exits 2 for the sfn conflict" "$RC" 2
content "13 a updated to v3" "$C/commands/a.md" "a v3"
absent "13 b deleted" "$C/commands/b.md"
absent "13 c deleted" "$C/commands/c.md"
eq "13 last= still held back" "$(state)" "$B1"
eq "13 applied= moved to the new target" "$(state_applied)" "$C3"
# a real live edit is still caught
live commands/a.md "a LIVE EDIT"
put .claude/commands/a.md "a v4"
publish "c4"
ds
has "13 a genuine live edit is still KEEP" "$OUT" "KEEP commands/a.md (edited live since $(git -C "$D" rev-parse --short "$B1"))"
# an applied= naming an unknown commit is reported, then ignored
printf 'last=%s\napplied=0123456789abcdef0123456789abcdef01234567\n' "$B1" > "$C/.dotfiles-sync-state"
ds
has "13 unknown applied= is reported" "$OUT" "WARN: applied=0123456789abcdef0123456789abcdef01234567"
has "13 unknown applied= falls back to the baseline: a is KEEP" "$OUT" "KEEP commands/a.md"

# non-ASCII names go through the plan, the KEEP exclusion and the apply intact
mkenv
NA=$(printf 'caf\303\251.md')
put ".claude/commands/$NA" "latte v1"
put .claude/commands/plain.md "plain v1"
publish "v1"
ds --apply --no-tests
put ".claude/commands/$NA" "latte v2"
put .claude/commands/plain.md "plain v2"
publish "v2"
live "commands/$NA" "LIVE EDIT"
ds
has "13 non-ASCII KEEP is printed with the real name" "$OUT" "KEEP commands/$NA (edited live since"
ds --apply --no-tests
eq "13 apply exits 2" "$RC" 2
content "13 non-ASCII file stays untouched" "$C/commands/$NA" "LIVE EDIT"
content "13 the other file is updated" "$C/commands/plain.md" "plain v2"

# ---- 14. first sync with --since that is held back keeps its baseline -------------------
mkenv
put .claude/commands/a.md "a v1"
put .claude/commands/b.md "b v1"
publish "v1"
BV=$(tip)
put .claude/commands/a.md "a v2"
put .claude/commands/b.md "b v2"
publish "v2"
TV=$(tip)
live commands/a.md "a LIVE EDIT"
live commands/b.md "b v1"
ds --since "$BV" --apply --no-tests
eq "14 first --since --apply with a live edit exits 2" "$RC" 2
content "14 the live edit is intact" "$C/commands/a.md" "a LIVE EDIT"
content "14 the unedited file was updated" "$C/commands/b.md" "b v2"
eq "14 state keeps last=<the --since baseline>" "$(state)" "$BV"
eq "14 state records applied=<target>" "$(state_applied)" "$TV"
ds
eq "14 the next plain dry run still exits 2" "$RC" 2
has "14 the next plain dry run still shows the KEEP" "$OUT" "KEEP commands/a.md (edited live since $(git -C "$D" rev-parse --short "$BV"))"
lacks "14 the next plain dry run has a baseline" "$OUT" "no baseline"
ds --apply --no-tests
eq "14 a plain --apply still exits 2" "$RC" 2
content "14 a plain --apply leaves the live edit intact" "$C/commands/a.md" "a LIVE EDIT"
eq "14 last= is still the baseline" "$(state)" "$BV"
# --force-update accepts ./ in both spellings
ds --apply --no-tests --force-update=./commands/a.md
eq "14 --force-update=./PATH works: exit 0" "$RC" 0
content "14 --force-update=./PATH overwrote the file" "$C/commands/a.md" "a v2"
eq "14 last= advanced once nothing conflicts" "$(state)" "$TV"
live commands/a.md "a LIVE EDIT AGAIN"
put .claude/commands/a.md "a v3"
publish "v3"
ds --apply --no-tests --force-update ././commands/a.md
content "14 --force-update ././PATH overwrote the file" "$C/commands/a.md" "a v3"
# the same pair of writes when the run truly has no baseline: last= stays absent
mkenv
put .claude/commands/a.md "a v1"
publish "v1"
live commands/a.md "a LIVE EDIT"
ds --apply --no-tests
eq "14 no baseline: apply overwrites (exit 0) and advances" "$(state)" "$(tip)"

# ---- 15. missing tools, lock -----------------------------------------------------------
mkenv
put .claude/commands/a.md "a v1"
publish "v1"
mkdir -p "$WORK/emptybin"
OUT=$(PATH="$WORK/emptybin" HOME="$H" DOTFILES_DIR="$D" CLAUDE_DIR="$C" "$DS" 2>"$WORK/stderr.txt" < /dev/null); RC=$?
ERR=$(cat "$WORK/stderr.txt")
eq "15 a missing required tool exits 2" "$RC" 2
has "15 and names the tool" "$ERR" "required tool not found on PATH"
mkdir -p "$C/.dotfiles-sync.lock"
ds --apply --no-tests
eq "15 --apply with the lock held exits 2" "$RC" 2
has "15 and names the lock" "$ERR" "$C/.dotfiles-sync.lock"
absent "15 nothing was copied" "$C/commands/a.md"
exists "15 a lock held by someone else is not removed" "$C/.dotfiles-sync.lock"
ds
eq "15 a dry run ignores the lock" "$RC" 0
has "15 and still plans" "$OUT" "NEW commands/a.md"
rmdir "$C/.dotfiles-sync.lock"
ds --apply --no-tests
eq "15 --apply without the lock exits 0" "$RC" 0
absent "15 the lock is removed after the run" "$C/.dotfiles-sync.lock"
ds --apply --bogus
absent "15 a usage error takes no lock" "$C/.dotfiles-sync.lock"
ds --apply --ref no-such-branch
eq "15 a refused apply exits 2" "$RC" 2
absent "15 the lock is released when the run dies" "$C/.dotfiles-sync.lock"

# ---- 16. knowledge/repo-boards.json is machine-local --------------------------------------
mkenv
put .claude/knowledge/note.md "shared note"
put .claude/knowledge/repo-boards.json '{"version": 1, "repos": {}}'
publish "base with an empty repo-boards mirror"
ds
lacks "16 the repo-boards mirror is not planned as NEW" "$OUT" "repo-boards"
ds --apply --no-tests
eq "16 first apply exits 0" "$RC" 0
content "16 a normal knowledge file is copied" "$C/knowledge/note.md" "shared note"
absent "16 the repo-boards mirror is not copied to the live dir" "$C/knowledge/repo-boards.json"
LIVE_MAP='{"version": 1, "repos": {"widgets-svc": "WID"}}'
live knowledge/repo-boards.json "$LIVE_MAP"
ds
lacks "16 a live-edited repo-boards.json is not listed (no KEEP)" "$OUT" "repo-boards"
eq "16 and the dry run exits 0 (no conflict)" "$RC" 0
has "16 SUMMARY has no keep and no conflicts" "$(summary)" "keep=0"
put .claude/knowledge/repo-boards.json '{"version": 1, "repos": {"other-": "OTH"}}'
put .claude/knowledge/note.md "shared note v2"
publish "mirror changes upstream"
ds --apply --no-tests
eq "16 apply after an upstream mirror change exits 0" "$RC" 0
content "16 the live repo-boards.json is not overwritten" "$C/knowledge/repo-boards.json" "$LIVE_MAP"
content "16 the other knowledge file still updates" "$C/knowledge/note.md" "shared note v2"
lacks "16 no KEEP is reported for repo-boards.json" "$OUT" "KEEP"
ds --apply --no-tests --force-update knowledge/repo-boards.json
content "16 --force-update does not overwrite it either" "$C/knowledge/repo-boards.json" "$LIVE_MAP"
git -C "$D" rm -q .claude/knowledge/repo-boards.json
publish "delete the mirror upstream"
ds --apply --no-tests
eq "16 an upstream delete of the mirror exits 0" "$RC" 0
content "16 the live repo-boards.json is not deleted" "$C/knowledge/repo-boards.json" "$LIVE_MAP"
lacks "16 no DELETE for repo-boards.json" "$OUT" "DELETE"
lacks "16 it is not reported live-only" "$OUT" "LIVE-ONLY"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" = 0 ]
