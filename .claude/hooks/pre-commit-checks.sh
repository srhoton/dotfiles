#!/bin/bash
#
# pre-commit-checks.sh - PreToolUse hook for Claude Code
#
# Intercepts `git commit` Bash commands and runs formatters + tests
# before allowing the commit to proceed.
#
# Reads tool input JSON from stdin. Exit 0 allows; **exit 2 blocks**.
# NOTE: Claude Code only treats exit 2 as blocking for PreToolUse — exit 1 is a
# non-blocking error and the tool call proceeds anyway. This script used to
# exit 1, which meant every gate below was silently advisory.
#

shopt -s extglob 2>/dev/null

# Read the tool input from stdin
INPUT=$(cat 2>/dev/null) || exit 0
[ -z "$INPUT" ] && exit 0

# Extract the command from the JSON input
COMMAND=$(printf '%s' "$INPUT" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    ti = d.get('tool_input') or d.get('input') or {}
    print(ti.get('command', ''))
except Exception:
    pass
" 2>/dev/null) || exit 0

# If we couldn't parse, pass through
[ -z "$COMMAND" ] && exit 0

# Only intercept git commit commands, including compound forms like
# `cd repo && git commit ...` (not git notes, git commit-tree, etc.)
if ! echo "$COMMAND" | grep -qE '(^|[;&|])[[:space:]]*git[[:space:]]+commit\b'; then
  exit 0
fi

echo "Pre-commit hook: Running formatters and tests..." >&2

# Detect project type and run appropriate checks
FAILED=0

if [ -f "build.gradle" ] || [ -f "build.gradle.kts" ]; then
  # Java/Gradle project
  echo "Detected Java/Gradle project. Running spotlessApply..." >&2
  if [ -f "./gradlew" ]; then
    # Gradle must run on the JDK the repo needs, not whatever /usr/bin/java picks
    # (the highest installed JDK when JAVA_HOME is unset, which breaks
    # google-java-format and Lombok on JDK 25). java-select makes the per-repo
    # choice, as repo-gate does. A JAVA_HOME the caller already set is respected;
    # no pick leaves the environment as it is.
    if [ -z "${JAVA_HOME:-}" ]; then
      JAVA_SELECT_BIN="${JAVA_SELECT:-$HOME/.claude/bin/java-select}"
      if [ -x "$JAVA_SELECT_BIN" ]; then
        # stdout "<level> <JAVA_HOME>", or nothing; its warnings go to our stderr.
        JDK_PICK=$("$JAVA_SELECT_BIN" --with-level "$PWD" </dev/null) || JDK_PICK=""
        JDK_LEVEL="${JDK_PICK%% *}"
        JDK_HOME="${JDK_PICK#* }"
        if [ -n "$JDK_PICK" ] && [ "$JDK_LEVEL" != "$JDK_PICK" ] && [ -n "$JDK_HOME" ]; then
          export JAVA_HOME="$JDK_HOME"
          export PATH="$JAVA_HOME/bin:$PATH"
          echo "pre-commit: JDK $JDK_LEVEL via java-select" >&2
        fi
      else
        echo "pre-commit: java-select not found; Gradle runs on the default JDK." >&2
      fi
    fi

    if ./gradlew spotlessApply 2>&1 >&2; then
      echo "Spotless formatting applied." >&2
      git add -u 2>/dev/null || true
    else
      echo "ERROR: spotlessApply failed." >&2
      FAILED=1
    fi

    if [ $FAILED -eq 0 ]; then
      echo "Running tests..." >&2
      if ! ./gradlew test 2>&1 >&2; then
        echo "ERROR: Tests failed. Fix test failures before committing." >&2
        FAILED=1
      fi
    fi
  fi

elif [ -f "package.json" ]; then
  # Node project
  if [ -f "bun.lockb" ] || [ -f "bun.lock" ]; then
    RUNNER="bun"
  elif [ -f "pnpm-lock.yaml" ]; then
    RUNNER="pnpm"
  else
    RUNNER="npm"
  fi

  # TypeScript compile gate — runs before tests since a type error (e.g. TS2741
  # from a missing field) is a cheaper, earlier signal than a full test run.
  # Only for actual TS projects (tsconfig.json present); prefer a project script
  # over a bare tsc so path mappings / project references are respected.
  if [ -f "tsconfig.json" ]; then
    echo "Detected TypeScript project. Type-checking..." >&2
    if grep -q '"typecheck"' package.json; then
      TS_CMD=("$RUNNER" run typecheck)
    elif grep -q '"type-check"' package.json; then
      # Repos here overwhelmingly use the hyphenated name; without this branch
      # the gate fell through to "build" and ran a full esbuild transpile.
      TS_CMD=("$RUNNER" run type-check)
    elif grep -q '"build"' package.json; then
      TS_CMD=("$RUNNER" run build)
    elif command -v npx >/dev/null 2>&1; then
      TS_CMD=(npx --no-install tsc --noEmit)
    else
      TS_CMD=()
    fi
    if [ "${#TS_CMD[@]}" -gt 0 ]; then
      if ! "${TS_CMD[@]}" 2>&1 >&2; then
        echo "ERROR: TypeScript compile (tsc --noEmit) failed. Fix type errors before committing." >&2
        FAILED=1
      fi
    fi
  fi

  # Deterministic checks on the staged diff (eslint errors + ReDoS heuristic).
  # Runs before tests because it is the cheapest signal, and it is scoped to
  # changed files so pre-existing lint debt elsewhere cannot block a commit.
  if [ $FAILED -eq 0 ] && [ -x "$HOME/.claude/bin/vet-diff" ]; then
    if ! "$HOME/.claude/bin/vet-diff" --staged 2>&1 >&2; then
      echo "ERROR: vet-diff found issues in the staged diff (see above)." >&2
      FAILED=1
    fi
  fi

  if [ $FAILED -eq 0 ]; then
    echo "Detected Node project (using $RUNNER). Running tests..." >&2
    if ! "$RUNNER" test 2>&1 >&2; then
      echo "ERROR: Tests failed. Fix test failures before committing." >&2
      FAILED=1
    fi
  fi

elif [ -f "go.mod" ]; then
  # Go project
  echo "Detected Go project. Running gofmt and tests..." >&2
  command -v gofmt >/dev/null 2>&1 && gofmt -w . 2>&1 >&2 || true
  git add -u 2>/dev/null || true

  if ! go test ./... 2>&1 >&2; then
    echo "ERROR: Tests failed. Fix test failures before committing." >&2
    FAILED=1
  fi

elif [ -f "pyproject.toml" ] || [ -f "requirements.txt" ]; then
  # Python project. A uv-managed repo (uv.lock present) is checked with the
  # project's own environment via `uv run`, so tools and dependencies match
  # the lockfile rather than whatever pytest/ruff happen to be on PATH.
  if [ -f "uv.lock" ] && command -v uv >/dev/null 2>&1; then
    echo "Detected uv project. Running ruff format and pytest via uv run..." >&2
    RUN=(uv run --frozen)
  else
    echo "Detected Python project. Running ruff format and pytest..." >&2
    RUN=()
  fi

  # Format only when the repo has adopted ruff, and only the staged .py files:
  # `ruff format .` plus `git add -u` reformatted and staged every file of a
  # repo that never used ruff (qa-coverage-tools, DP-536).
  uses_ruff() {
    [ -f "ruff.toml" ] || [ -f ".ruff.toml" ] ||
      { [ -f "pyproject.toml" ] && grep -q '^\[tool\.ruff' pyproject.toml; }
  }
  if uses_ruff && { [ "${#RUN[@]}" -gt 0 ] || command -v ruff >/dev/null 2>&1; }; then
    STAGED_PY=()
    while IFS= read -r -d '' f; do STAGED_PY+=("$f"); done \
      < <(git diff --cached --name-only --diff-filter=ACMR -z -- '*.py')
    if [ "${#STAGED_PY[@]}" -gt 0 ]; then
      "${RUN[@]}" ruff format -- "${STAGED_PY[@]}" 2>&1 >&2 || true
      git add -- "${STAGED_PY[@]}" 2>/dev/null || true
    fi
  fi

  # Run pytest only in a repo set up for it. Script-style suites (each test_*.py
  # runs its checks at import and exits) crash pytest's collection, so for a repo
  # with no pytest configuration and no pytest dependency the hook says loudly
  # that it did not run the tests rather than blocking or passing silently.
  uses_pytest() {
    [ "${#RUN[@]}" -gt 0 ] || [ -f "pytest.ini" ] || [ -f "conftest.py" ] || [ -f "tests/conftest.py" ] ||
      { [ -f "pyproject.toml" ] && grep -qE '^\[tool\.pytest|pytest' pyproject.toml; } ||
      { [ -f "setup.cfg" ] && grep -q '^\[tool:pytest\]' setup.cfg; } ||
      { [ -f "tox.ini" ] && grep -q '^\[pytest\]' tox.ini; } ||
      grep -qiE '^pytest' requirements*.txt 2>/dev/null
  }
  if uses_pytest; then
    if [ "${#RUN[@]}" -gt 0 ] || command -v pytest >/dev/null 2>&1; then
      "${RUN[@]}" pytest 2>&1 >&2
      PYTEST_RC=$?
      # 5 = no tests collected: nothing to fail.
      if [ $PYTEST_RC -ne 0 ] && [ $PYTEST_RC -ne 5 ]; then
        echo "ERROR: Tests failed. Fix test failures before committing." >&2
        FAILED=1
      fi
    fi
  else
    echo "NOTICE: no pytest configuration or dependency; this hook did not run the tests. Run the repo's own test runner (see its README)." >&2
  fi

elif [ -f "main.tf" ] || compgen -G "*.tf" >/dev/null 2>&1; then
  # Terraform project
  echo "Detected Terraform project. Running fmt and validate..." >&2
  if command -v terraform >/dev/null 2>&1; then
    terraform fmt -recursive 2>&1 >&2 || true
    git add -u 2>/dev/null || true

    if ! terraform validate 2>&1 >&2; then
      echo "ERROR: Terraform validation failed. Fix before committing." >&2
      FAILED=1
    fi
  fi

else
  # Unknown project type, pass through
  exit 0
fi

if [ $FAILED -ne 0 ]; then
  echo "" >&2
  echo "Pre-commit checks FAILED. Commit blocked." >&2
  exit 2
fi

echo "Pre-commit checks passed." >&2
exit 0
