# shellcheck shell=bash
# rex_env.sh - detect "am I inside Rex" for the launchers (deliver-session,
# pr-review-queue, pr-fix-queue). Source it; it defines one function and runs nothing.
#
# Rex 1.0.1 no longer exports $REX_SESSION into panes. A pane gets only REX_BLOCK
# (block:<uuid>), REX_SERVER and REX_BIN_DIR, so $REX_SESSION alone cannot be the
# test. `rex window ls -s <block> --json` accepts a block id wherever -s takes a
# session and returns the pane's session as .session_id; that is how it is found.
#
# rex_resolve_session PROG   (needs $REX_CMD set to the rex binary; PROG names the
#                             caller in messages)
#   $REX_SESSION non-empty   keep it (an explicit override), return 0. The caller keeps
#                            its own checks for rex and jq on this path.
#   else $REX_BLOCK non-empty  resolve the session from the block and `export
#                            REX_SESSION=<id>`, return 0. Every failure prints
#                            "PROG: inside Rex (REX_BLOCK set) but could not resolve its
#                            session: <reason>" to stderr and returns non-zero. It never
#                            reads as "not in Rex": the caller must stop, not fall back to
#                            running in the current terminal.
#   else                     return 1 (not inside Rex).
#
# Return codes: 0 in Rex ($REX_SESSION is set), 1 not in Rex, 2 inside Rex but the
# session could not be resolved (rex failed or answered with something unusable),
# 3 inside Rex but rex or jq is not installed.
#
# Test hook, read by the callers (not here): REX_ENV_LIB is the path of this file to
# source instead of the one next to the script (used for mutation probes).

rex_resolve_session() {
  local prog=$1 out errf rc sid reason
  if [ -n "${REX_SESSION:-}" ]; then return 0; fi
  if [ -z "${REX_BLOCK:-}" ]; then return 1; fi
  if ! command -v "$REX_CMD" >/dev/null 2>&1; then
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: '$REX_CMD' not found" >&2
    return 3
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: jq not found" >&2
    return 3
  fi
  errf=$(mktemp "${TMPDIR:-/tmp}/rex-env.XXXXXX") || {
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: mktemp failed" >&2
    return 2
  }
  out=$("$REX_CMD" window ls -s "$REX_BLOCK" --json </dev/null 2>"$errf"); rc=$?
  if [ "$rc" -ne 0 ]; then
    reason=$(head -n 1 "$errf")
    rm -f "$errf"
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: ${reason:-rex window ls exited $rc}" >&2
    return 2
  fi
  rm -f "$errf"
  if ! sid=$(printf '%s' "$out" | jq -r '.session_id // empty' 2>&1); then
    reason=$(printf '%s\n' "$sid" | head -n 1)
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: unreadable rex output ($reason)" >&2
    return 2
  fi
  if [ -z "$sid" ]; then
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: rex window ls -s $REX_BLOCK returned no session_id" >&2
    return 2
  fi
  # one single-line session id: a multi-document answer would give several lines, and
  # anything else would be handed to `rex ... -s` as a bogus session
  if [[ ! $sid =~ ^session:[^[:space:]]+$ ]]; then
    reason=$(printf '%s\n' "$sid" | head -n 1)
    echo "$prog: inside Rex (REX_BLOCK set) but could not resolve its session: rex window ls -s $REX_BLOCK returned an unexpected session_id (not a single 'session:...' line): $reason" >&2
    return 2
  fi
  export REX_SESSION="$sid"
  return 0
}
