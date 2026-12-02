#!/bin/bash
# Sandbox entrypoint (runs under tini). Links /opt/claude into the tmpfs home so the implementer prompt's
# ~/.claude/{bin,rules} paths resolve. With no arguments it runs `sleep infinity` so the container outlives
# the process that is exec'd into it ("${@:-sleep infinity}" would pass one word and exit).
mkdir -p "$HOME/.claude" 2>/dev/null \
  && ln -sfn /opt/claude/bin "$HOME/.claude/bin" \
  && ln -sfn /opt/claude/rules "$HOME/.claude/rules"
[ $# -eq 0 ] && set -- sleep infinity
exec "$@"
