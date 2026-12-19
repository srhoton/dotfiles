#!/bin/bash
#
# Tests for harness-mcp (the stdio wrapper) and harness-mcp-install. Everything runs
# against fakes and a temp HOME: `security` (SECURITY_BIN), `node` (NODE_BIN; it dumps its
# argv, its PATH and every HARNESS_* variable, masking nothing, so the test can assert the
# token IS in the server's environment and NOT anywhere else), `npm` (NPM_BIN), `claude`
# (CLAUDE_BIN) and a fake install prefix. The token is a made-up string. No keychain, npm
# registry, MCP registration or real server is touched.
#
# Usage: bin/tests/harness-mcp.sh        (exit 1 if any case fails)
# HARNESS_MCP_UNDER_TEST and HARNESS_MCP_INSTALL_UNDER_TEST point the same cases at other
# copies of the two scripts (mutation probes).

# the keychain command is searched for as literal text, with its "$USER" unexpanded
# shellcheck disable=SC2016
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
HM_PATH="${HARNESS_MCP_UNDER_TEST:-$HERE/../harness-mcp}"
HI_PATH="${HARNESS_MCP_INSTALL_UNDER_TEST:-$HERE/../harness-mcp-install}"
HM="$(cd "$(dirname "$HM_PATH")" && pwd)/$(basename "$HM_PATH")"
HI="$(cd "$(dirname "$HI_PATH")" && pwd)/$(basename "$HI_PATH")"
WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
OUT=""; ERR=""; RC=0

ok()  { PASS=$((PASS + 1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL  $1"; [ -n "${2:-}" ] && echo "      $2"; return 0; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "missing [$3] in: $(printf '%s' "$2" | head -c 600)"; fi; }
lacks() { if grep -qF -- "$3" <<<"$2"; then bad "$1" "unexpected [$3] in: $(printf '%s' "$2" | head -c 600)"; else ok "$1"; fi; }

TOKEN='pat.TESTACCT.sekrit0123456789.ABCxyz'
HOME_T="$WORK/home"
PREFIX="$WORK/prefix"
FAKE_DIR="$WORK/fake"
FAKEBIN="$WORK/fakebin"
ALTBIN="$WORK/altbin"
mkdir -p "$HOME_T" "$FAKE_DIR" "$FAKEBIN" "$ALTBIN"

cat > "$FAKEBIN/security" <<'EOF'
#!/bin/bash
# logs its argv; FAKE_SEC_FAIL=1 behaves like a missing keychain item; FAKE_PAT is the value
echo "$*" >> "$FAKE_DIR/security.log"
if [ "${FAKE_SEC_FAIL:-}" = 1 ]; then
  echo "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain." >&2
  exit 44
fi
printf '%s\n' "${FAKE_PAT-}"
EOF
cat > "$FAKEBIN/node" <<'EOF'
#!/bin/bash
# --version answers; anything else is "the server": dump argv, PATH and the HARNESS_ env
if [ "${1:-}" = "--version" ]; then echo v99.0.0; exit 0; fi
printf '%s\n' "$@" > "$FAKE_DIR/node.argv"
printf '%s' "$PATH" > "$FAKE_DIR/node.path"
env | grep '^HARNESS_' | sort > "$FAKE_DIR/node.env"
exit "${FAKE_NODE_RC:-0}"
EOF
cat > "$FAKEBIN/npm" <<'EOF'
#!/bin/bash
# logs its argv; on `install` writes <prefix>/node_modules/harness-mcp-v2/package.json at
# FAKE_NPM_VERSION (default: the version in the spec); FAKE_NPM_FAIL=1 fails
echo "$*" >> "$FAKE_DIR/npm.log"
[ "${FAKE_NPM_FAIL:-}" = 1 ] && { echo "npm ERR! fake failure" >&2; exit 1; }
prefix=""; spec=""
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift ;;
    harness-mcp-v2@*) spec="$1" ;;
  esac
  shift
done
ver="${FAKE_NPM_VERSION:-${spec#harness-mcp-v2@}}"
mkdir -p "$prefix/node_modules/harness-mcp-v2/build"
printf '{\n  "name": "harness-mcp-v2",\n  "version": "%s",\n  "main": "build/index.js"\n}\n' "$ver" > "$prefix/node_modules/harness-mcp-v2/package.json"
: > "$prefix/node_modules/harness-mcp-v2/build/index.js"
EOF
cat > "$FAKEBIN/claude" <<'EOF'
#!/bin/bash
# logs one line per call; FAKE_CLAUDE_REMOVE_FAIL / FAKE_CLAUDE_ADD_FAIL make that call fail
echo "$*" >> "$FAKE_DIR/claude.log"
if [ "${1:-} ${2:-}" = "mcp remove" ] && [ "${FAKE_CLAUDE_REMOVE_FAIL:-}" = 1 ]; then
  echo "No MCP server found with name: harness-mcp-server" >&2; exit 1
fi
if [ "${1:-} ${2:-}" = "mcp add" ] && [ "${FAKE_CLAUDE_ADD_FAIL:-}" = 1 ]; then
  echo "MCP server harness-mcp-server already exists" >&2; exit 1
fi
exit 0
EOF
cp "$FAKEBIN/node" "$ALTBIN/node"
chmod +x "$FAKEBIN"/* "$ALTBIN"/*

# install_fake VERSION : a fake prefix tree with the server at that version
install_fake() {
  rm -rf "$PREFIX"
  mkdir -p "$PREFIX/node_modules/harness-mcp-v2/build"
  printf '{\n  "name": "harness-mcp-v2",\n  "version": "%s"\n}\n' "$1" > "$PREFIX/node_modules/harness-mcp-v2/package.json"
  : > "$PREFIX/node_modules/harness-mcp-v2/build/index.js"
}
ENTRY="$PREFIX/node_modules/harness-mcp-v2/build/index.js"
reset() { rm -rf "$FAKE_DIR" "$HOME_T/.claude"; mkdir -p "$FAKE_DIR"; }
slurp() { if [ -f "$1" ]; then cat "$1"; else echo "<absent>"; fi; }

# run SCRIPT [VAR=val ...] -- ARGS... : a clean environment (env -i) with the fakes wired
# in; VAR=val pairs add to or replace the defaults (an empty VAR= is set to empty).
run() {
  local script="$1"; shift
  local -a envs=(HOME="$HOME_T" USER=tester PATH="/usr/bin:/bin" FAKE_DIR="$FAKE_DIR"
    FAKE_PAT="$TOKEN" SECURITY_BIN="$FAKEBIN/security" NODE_BIN="$FAKEBIN/node"
    NPM_BIN="$FAKEBIN/npm" CLAUDE_BIN="$FAKEBIN/claude" HARNESS_MCP_PREFIX="$PREFIX")
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  OUT=$(env -i "${envs[@]}" "$script" "$@" 2>"$WORK/stderr.txt" </dev/null)
  RC=$?
  ERR=$(cat "$WORK/stderr.txt")
}

# ---- help and syntax ----------------------------------------------------------------------------------------------------
run "$HM" -- --help
eq "harness-mcp --help exits 0" 0 "$RC"
has "harness-mcp --help shows usage" "$OUT" "Usage: harness-mcp"
run "$HI" -- -h
eq "harness-mcp-install -h exits 0" 0 "$RC"
has "harness-mcp-install -h shows usage" "$OUT" "Usage: harness-mcp-install"
run "$HI" -- --bogus
eq "harness-mcp-install: unknown flag exits 3" 3 "$RC"
run "$HI" HARNESS_MCP_VERSION='--registry=evil' --
eq "harness-mcp-install: a pin that is not a plain version exits 3" 3 "$RC"
eq "harness-mcp parses under /bin/bash" 0 "$(/bin/bash -n "$HM" 2>/dev/null; echo $?)"
eq "harness-mcp-install parses under /bin/bash" 0 "$(/bin/bash -n "$HI" 2>/dev/null; echo $?)"

# ---- the wrapper: the token ---------------------------------------------------------------------------------------------
install_fake 3.2.46

reset; run "$HM" FAKE_SEC_FAIL=1 --
eq "no token: exit 1" 1 "$RC"
has "no token: stderr gives the keychain command" "$ERR" 'security add-generic-password -s harness-mcp-pat -a "$USER" -w'
eq "no token: the server is not started" "<absent>" "$(slurp "$FAKE_DIR/node.argv")"

reset; run "$HM" FAKE_PAT= --
eq "empty token: exit 1" 1 "$RC"
has "empty token: stderr gives the keychain command" "$ERR" 'security add-generic-password -s harness-mcp-pat'
eq "empty token: the server is not started" "<absent>" "$(slurp "$FAKE_DIR/node.argv")"

reset; run "$HM" FAKE_PAT='   ' --
eq "blank token: exit 1" 1 "$RC"

reset; run "$HM" --
eq "happy path: exit 0 (the server's exit code)" 0 "$RC"
eq "the keychain is asked with the exact argv" "find-generic-password -s harness-mcp-pat -a tester -w" "$(slurp "$FAKE_DIR/security.log")"
has "the token reaches the server as HARNESS_API_KEY" "$(slurp "$FAKE_DIR/node.env")" "HARNESS_API_KEY=$TOKEN"
lacks "the token is not on the wrapper's stdout" "$OUT" "$TOKEN"
lacks "the token is not on the wrapper's stderr" "$ERR" "$TOKEN"
lacks "the token is not in the server's argv" "$(slurp "$FAKE_DIR/node.argv")" "$TOKEN"
lacks "the token is not in the server's PATH" "$(slurp "$FAKE_DIR/node.path")" "$TOKEN"
lacks "the token is not in any other server variable" "$(slurp "$FAKE_DIR/node.env" | grep -v '^HARNESS_API_KEY=')" "$TOKEN"
eq "the server gets only the entry as argv (stdio is its default)" "$ENTRY" "$(slurp "$FAKE_DIR/node.argv")"

reset; run "$HM" HARNESS_API_KEY=from-the-env --
has "a HARNESS_API_KEY in the environment is replaced by the keychain's" "$(slurp "$FAKE_DIR/node.env")" "HARNESS_API_KEY=$TOKEN"
lacks "the environment's HARNESS_API_KEY does not survive" "$(slurp "$FAKE_DIR/node.env")" "from-the-env"

# ---- the wrapper: defaults and overrides --------------------------------------------------------------------------------
reset; run "$HM" --
NENV=$(slurp "$FAKE_DIR/node.env")
has "default HARNESS_BASE_URL" "$NENV" "HARNESS_BASE_URL=https://app.harness.io"
has "default HARNESS_TOOLSETS" "$NENV" "HARNESS_TOOLSETS=pipelines,logs"
has "default HARNESS_MCP_LOG_FILE" "$NENV" "HARNESS_MCP_LOG_FILE=$HOME_T/.claude/scratch/harness-mcp.log"
lacks "HARNESS_AUTO_APPROVE_RISK is not set (writes ask first)" "$NENV" "HARNESS_AUTO_APPROVE_RISK"
lacks "HARNESS_READ_ONLY is not set" "$NENV" "HARNESS_READ_ONLY"
eq "the log directory is created" 1 "$([ -d "$HOME_T/.claude/scratch" ] && echo 1 || echo 0)"

reset; run "$HM" HARNESS_BASE_URL=https://example.test HARNESS_TOOLSETS=pipelines,logs,iacm HARNESS_MCP_LOG_FILE="$WORK/elsewhere/x.log" --
NENV=$(slurp "$FAKE_DIR/node.env")
has "HARNESS_BASE_URL from the environment wins" "$NENV" "HARNESS_BASE_URL=https://example.test"
has "HARNESS_TOOLSETS from the environment wins" "$NENV" "HARNESS_TOOLSETS=pipelines,logs,iacm"
has "HARNESS_MCP_LOG_FILE from the environment wins" "$NENV" "HARNESS_MCP_LOG_FILE=$WORK/elsewhere/x.log"
eq "the overridden log directory is the one created" 1 "$([ -d "$WORK/elsewhere" ] && echo 1 || echo 0)"
eq "the default log directory is not created then" 0 "$([ -d "$HOME_T/.claude/scratch" ] && echo 1 || echo 0)"

reset; run "$HM" HARNESS_BASE_URL= HARNESS_TOOLSETS= HARNESS_MCP_LOG_FILE= --
NENV=$(slurp "$FAKE_DIR/node.env")
has "an empty HARNESS_BASE_URL falls back to the default" "$NENV" "HARNESS_BASE_URL=https://app.harness.io"
has "an empty HARNESS_TOOLSETS falls back to the default" "$NENV" "HARNESS_TOOLSETS=pipelines,logs"
has "an empty HARNESS_MCP_LOG_FILE falls back to the default" "$NENV" "HARNESS_MCP_LOG_FILE=$HOME_T/.claude/scratch/harness-mcp.log"
reset; run "$HM" HARNESS_TOOLSETS= -- --check
has "--check: an empty HARNESS_TOOLSETS shows the default" "$OUT" "toolsets: pipelines,logs"

reset; run "$HM" HARNESS_READ_ONLY=true HARNESS_AUTO_APPROVE_RISK=none --
NENV=$(slurp "$FAKE_DIR/node.env")
has "an explicit HARNESS_READ_ONLY passes through" "$NENV" "HARNESS_READ_ONLY=true"
has "an explicit HARNESS_AUTO_APPROVE_RISK passes through" "$NENV" "HARNESS_AUTO_APPROVE_RISK=none"

reset; run "$HM" -- http --port 8080
eq "arguments are passed through to the server" "$ENTRY
http
--port
8080" "$(slurp "$FAKE_DIR/node.argv")"

reset; run "$HM" FAKE_NODE_RC=7 --
eq "the server's exit code is the wrapper's" 7 "$RC"

# ---- the wrapper: node --------------------------------------------------------------------------------------------------
reset; run "$HM" NODE_BIN="$ALTBIN/node" --
eq "node's directory is put first on PATH" "$ALTBIN:/usr/bin:/bin" "$(slurp "$FAKE_DIR/node.path")"

reset; run "$HM" NODE_BIN="" PATH="$ALTBIN:/usr/bin:/bin" --
eq "node is found with command -v when NODE_BIN is unset (the fake on PATH ran, not a real node)" 1 "$([ -f "$FAKE_DIR/node.argv" ] && echo 1 || echo 0)"

reset; run "$HM" NODE_BIN="$WORK/no-such-node" --
eq "missing node: exit 1" 1 "$RC"
has "missing node: stderr says so" "$ERR" "node not found"
eq "missing node: the token was never read" "<absent>" "$(slurp "$FAKE_DIR/security.log")"

# ---- the wrapper: the install -------------------------------------------------------------------------------------------
rm -rf "$PREFIX"
reset; run "$HM" --
eq "not installed: exit 1" 1 "$RC"
has "not installed: stderr names harness-mcp-install" "$ERR" "harness-mcp-install"
eq "not installed: the server is not started" "<absent>" "$(slurp "$FAKE_DIR/node.argv")"

install_fake 3.2.45
reset; run "$HM" --
eq "version mismatch: exit 1" 1 "$RC"
has "version mismatch: stderr names harness-mcp-install" "$ERR" "harness-mcp-install"
has "version mismatch: stderr names the pin" "$ERR" "3.2.46"
eq "version mismatch: the server is not started" "<absent>" "$(slurp "$FAKE_DIR/node.argv")"

reset; run "$HM" HARNESS_MCP_VERSION=3.2.45 --
eq "HARNESS_MCP_VERSION moves the pin" 0 "$RC"
eq "...and the server then starts" 1 "$([ -f "$FAKE_DIR/node.argv" ] && echo 1 || echo 0)"

install_fake 3.2.46
rm -f "$ENTRY"
reset; run "$HM" --
eq "package.json present but entry file missing: exit 1" 1 "$RC"
has "...naming harness-mcp-install" "$ERR" "harness-mcp-install"
install_fake 3.2.46

# ---- the wrapper: --check -----------------------------------------------------------------------------------------------
reset; run "$HM" -- --check
eq "--check, all good: exit 0" 0 "$RC"
has "--check: PAT present" "$OUT" "PAT: present"
has "--check: node path and version" "$OUT" "node: $FAKEBIN/node v99.0.0"
has "--check: installed version" "$OUT" "installed: 3.2.46"
has "--check: pin" "$OUT" "pin: 3.2.46"
has "--check: base url" "$OUT" "base url: https://app.harness.io"
has "--check: toolsets" "$OUT" "toolsets: pipelines,logs"
has "--check: log file" "$OUT" "log file: $HOME_T/.claude/scratch/harness-mcp.log"
lacks "--check: the token is not on stdout" "$OUT" "$TOKEN"
lacks "--check: the token is not on stderr" "$ERR" "$TOKEN"
eq "--check: the server is not started" "<absent>" "$(slurp "$FAKE_DIR/node.argv")"
eq "--check: nothing is created" 0 "$([ -d "$HOME_T/.claude/scratch" ] && echo 1 || echo 0)"

reset; run "$HM" FAKE_SEC_FAIL=1 -- --check
eq "--check, no token: exit 1" 1 "$RC"
has "--check, no token: says missing" "$OUT" "PAT: missing"
has "--check, no token: still reports the rest" "$OUT" "installed: 3.2.46"

install_fake 3.2.46
rm -f "$ENTRY"
reset; run "$HM" -- --check
eq "--check, partial install (package.json at the pin, no build/index.js): exit 1" 1 "$RC"
has "--check, partial install: says partial" "$OUT" "partial"
install_fake 3.2.45
reset; run "$HM" -- --check
eq "--check, version mismatch: exit 1" 1 "$RC"
has "--check, version mismatch: shows both versions" "$OUT" "installed: 3.2.45"
rm -rf "$PREFIX"
reset; run "$HM" -- --check
eq "--check, not installed: exit 1" 1 "$RC"
has "--check, not installed: says none" "$OUT" "installed: none"
reset; run "$HM" NODE_BIN="$WORK/no-such-node" -- --check
eq "--check, no node: exit 1" 1 "$RC"
has "--check, no node: says missing" "$OUT" "node: missing"
reset; run "$HM" -- --check extra
eq "--check with another argument: exit 3" 3 "$RC"

# ---- the installer ------------------------------------------------------------------------------------------------------
NPM_ARGV_PIN="install --prefix $PREFIX --no-fund --no-audit harness-mcp-v2@3.2.46"

install_fake 3.2.46
reset; run "$HI" --
eq "pin already installed: exit 0" 0 "$RC"
eq "pin already installed: says so" "already installed 3.2.46" "$OUT"
eq "pin already installed: npm is not called" "<absent>" "$(slurp "$FAKE_DIR/npm.log")"

rm -rf "$PREFIX"
reset; run "$HI" --
eq "not installed: exit 0 after npm" 0 "$RC"
eq "not installed: npm gets the pinned spec" "$NPM_ARGV_PIN" "$(slurp "$FAKE_DIR/npm.log")"
eq "not installed: the version is on disk afterwards" 1 "$([ -f "$PREFIX/node_modules/harness-mcp-v2/package.json" ] && echo 1 || echo 0)"
eq "not installed: claude is not called without --register" "<absent>" "$(slurp "$FAKE_DIR/claude.log")"

install_fake 3.2.46
rm -f "$ENTRY"
reset; run "$HI" --
eq "partial install (no build/index.js): npm is called to repair it" "$NPM_ARGV_PIN" "$(slurp "$FAKE_DIR/npm.log")"
eq "partial install: the entry file is back afterwards" 1 "$([ -f "$ENTRY" ] && echo 1 || echo 0)"
eq "partial install: not reported as already installed" "installed 3.2.46" "$OUT"

install_fake 3.2.45
reset; run "$HI" --
eq "another version installed: npm is called" "$NPM_ARGV_PIN" "$(slurp "$FAKE_DIR/npm.log")"

rm -rf "$PREFIX"
reset; run "$HI" HARNESS_MCP_VERSION=3.2.40 --
eq "HARNESS_MCP_VERSION moves the pin to npm" "install --prefix $PREFIX --no-fund --no-audit harness-mcp-v2@3.2.40" "$(slurp "$FAKE_DIR/npm.log")"

rm -rf "$PREFIX"
reset; run "$HI" FAKE_NPM_VERSION=3.2.45 --
eq "post-install version mismatch: exit 1" 1 "$RC"
has "post-install version mismatch: stderr names both versions" "$ERR" "installed version is 3.2.45, expected 3.2.46"

rm -rf "$PREFIX"
reset; run "$HI" FAKE_NPM_FAIL=1 -- --register
eq "npm failure: nonzero exit" 1 "$RC"
eq "npm failure: nothing is registered" "<absent>" "$(slurp "$FAKE_DIR/claude.log")"

# ---- the installer: --register ------------------------------------------------------------------------------------------
WRAPPER="$HOME_T/.claude/bin/harness-mcp"
mk_wrapper() { mkdir -p "$HOME_T/.claude/bin"; printf '#!/bin/bash\n' > "$WRAPPER"; chmod +x "$WRAPPER"; }

install_fake 3.2.46
reset; mk_wrapper; run "$HI" -- --register
CLOG=$(slurp "$FAKE_DIR/claude.log")
eq "--register: exit 0" 0 "$RC"
eq "--register: remove first, then the exact add argv" "mcp remove harness-mcp-server -s user
mcp add harness-mcp-server -s user -- $WRAPPER" "$CLOG"
lacks "--register: no -e flag, so no env reaches ~/.claude.json" "$CLOG" " -e "
lacks "--register: the token is not mentioned" "$CLOG$OUT$ERR" "$TOKEN"
eq "--register on an installed pin does not run npm" "<absent>" "$(slurp "$FAKE_DIR/npm.log")"

rm -rf "$PREFIX"
reset; mk_wrapper; run "$HI" -- --register
eq "--register after a fresh install: npm, then remove, then add" "install
mcp remove
mcp add" "$(slurp "$FAKE_DIR/npm.log" | cut -d' ' -f1; slurp "$FAKE_DIR/claude.log" | cut -d' ' -f1-2)"

install_fake 3.2.46
reset; mk_wrapper; run "$HI" FAKE_CLAUDE_REMOVE_FAIL=1 -- --register
eq "--register: a failing remove (not registered yet) is ignored" 0 "$RC"
has "--register: the add still runs" "$(slurp "$FAKE_DIR/claude.log")" "mcp add harness-mcp-server -s user -- $WRAPPER"

reset; mk_wrapper; run "$HI" FAKE_CLAUDE_ADD_FAIL=1 -- --register
eq "--register: a failing add is loud" 1 "$RC"

reset; run "$HI" -- --register
eq "--register without the wrapper in place: exit 1" 1 "$RC"
has "--register without the wrapper: stderr says so" "$ERR" "is not executable"
eq "--register without the wrapper: the old registration is not removed" "<absent>" "$(slurp "$FAKE_DIR/claude.log")"

# ---- the installer: --dry-run -------------------------------------------------------------------------------------------
rm -rf "$PREFIX"
reset; mk_wrapper; run "$HI" -- --dry-run --register
eq "--dry-run: exit 0" 0 "$RC"
eq "--dry-run: npm not run" "<absent>" "$(slurp "$FAKE_DIR/npm.log")"
eq "--dry-run: claude not run" "<absent>" "$(slurp "$FAKE_DIR/claude.log")"
eq "--dry-run: nothing installed" 0 "$([ -e "$PREFIX" ] && echo 1 || echo 0)"
has "--dry-run: prints the npm command" "$OUT" "would run: $FAKEBIN/npm install --prefix $PREFIX --no-fund --no-audit harness-mcp-v2@3.2.46"
has "--dry-run: prints the remove command" "$OUT" "would run: $FAKEBIN/claude mcp remove harness-mcp-server -s user"
has "--dry-run: prints the add command" "$OUT" "would run: $FAKEBIN/claude mcp add harness-mcp-server -s user -- $WRAPPER"

install_fake 3.2.46
reset; run "$HI" -- --dry-run
eq "--dry-run, already installed: says so, no npm line" "already installed 3.2.46" "$OUT"

echo
echo "harness-mcp tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
