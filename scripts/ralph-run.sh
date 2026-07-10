#!/usr/bin/env bash
# ralph-run — headless Ralph Wiggum loop across any agentic model provider.
#
# Usage:
#   ralph-run.sh "<task>" [options]
#   ralph-run.sh --prompt-file PATH [options]
#
# Options (defaults in parens):
#   --backend             claude|gpt|gemini|oss|oss-local   (gpt)
#   --tier                1|2|3|4|5           (3)   1=strongest .. 5=smallest
#   --cwd PATH            target repo dir     ($(pwd))
#   --max-iterations N                        (20)
#   --iter-delay SEC                          sleep between iters; absorbs provider rate-limit / connection-pool hiccups (10)
#   --max-wrapper-failures N                  abort loop after N consecutive wrapper failures (rc!=0 OR empty output); 0 = disabled (3)
#   --wrapper-attempts N                      max attempts per wrapper call within one iter (1st try + retries); 5s backoff between (3)
#   --wrapper-timeout SEC                     per-attempt timeout for wrappers (SIGTERM then rc=124); 0 = disabled; requires `timeout` or `gtimeout` (2400)
#   NOTE: whenever the implementer OR helper runs --tier 1 (ANY backend),
#         --wrapper-timeout and --max-wrapper-failures each auto-default to 0
#         (disabled) UNLESS set explicitly — every backend's tier 1 is a
#         top-end reasoner at max/xhigh effort (fable / gpt-5.6-sol /
#         gemini-pro / fugu-ultra) that routinely runs past the 2400s timeout
#         on hard tasks, so the per-attempt timeout would repeatedly SIGTERM
#         real progress (rc=124) and thrash the loop into a false abort.
#         Tiers 2-5 keep it.
#   --helper-backend      claude|gpt|gemini|oss|oss-local   (defaults to --backend)
#   --helper-tier         1|2|3|4|5           (defaults to --tier)
#   --completion-cmd SHELL                    shell cmd run in $CWD each iter as the oracle; rc=0 stops loop. Its stdout+stderr are captured to $CWD/.ralph/_LAST_TEST_RAW.log and fed to the helper for review (helper synthesizes into $CWD/.ralph/LAST_RUN.md). Suppresses the helper-as-judge protocol footer. Absent: promise-mode (helper signals completion via $CWD/.ralph/COMPLETION.yaml).
#   --completion-cmd-advisory SHELL           shell cmd run in $CWD each iter as ADVISORY oracle; rc=0 does NOT stop the loop on its own — helper still runs and is the judge (writes $CWD/.ralph/COMPLETION.yaml with `status: done` only when tests pass AND no quality/regression issues remain). Mutually exclusive with --completion-cmd.
#   --between-iters-cmd SHELL                 shell cmd run in $CWD after each model call, before completion check. Failures logged, not fatal.
#   --log-dir PATH                            ($CWD/.ralph/logs/<ts>-ralph-<backend>-<tier>/)
#   --notify              telegram|none       (none)
#   --detach                                  fork into background via nohup
#   --prompt-file PATH                        read prompt from file instead of positional arg
#
# See SKILL.md in this directory for the full spec and rationale.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
BIN_DIR="$CLAUDE_ROOT/bin"
NOTIFY_SCRIPT="$CLAUDE_ROOT/skills/notify/scripts/send.py"

# Source models.env so we can resolve the canonical model name for each
# (backend, tier) combo and log it alongside the wrapper-level identifiers.
# Same conditional-assignment file the wrappers source — shell env wins.
if [ -f "$CLAUDE_ROOT/models.env" ]; then
  . "$CLAUDE_ROOT/models.env"
fi

# Resolve the canonical model name for a (backend, tier) pair by reading the
# matching env var (e.g. CLAUDE_TIER1_MODEL, OSS_TIER3_MODEL). Returns the
# value, or "<unset:$VAR>" if the env var is missing — telling rather than
# silently logging an empty value.
resolve_model() {
  local backend="$1" tier="$2" var
  case "$backend" in
    claude)    var="CLAUDE_TIER${tier}_MODEL" ;;
    gpt)       var="GPT_TIER${tier}_MODEL" ;;
    gemini)    var="GEMINI_TIER${tier}_MODEL" ;;
    oss)       var="OSS_TIER${tier}_MODEL" ;;
    oss-local) var="OSS_LOCAL_TIER${tier}_MODEL" ;;
    *)         printf '<unknown-backend:%s>' "$backend"; return 1 ;;
  esac
  printf '%s' "${!var:-<unset:$var>}"
}

# Capture original argv so --detach can re-exec cleanly.
ORIG_ARGS=("$@")

BACKEND="gpt"
TIER="3"
HELPER_BACKEND=""
HELPER_TIER=""
CWD=""
MAX_ITER=20
ITER_DELAY=10
MAX_WRAPPER_FAILURES=3
MAX_WRAPPER_FAILURES_SET=0   # 1 once the operator passes --max-wrapper-failures
WRAPPER_ATTEMPTS=3
WRAPPER_TIMEOUT=2400
WRAPPER_TIMEOUT_SET=0        # 1 once the operator passes --wrapper-timeout
TIMEOUT_CMD=""
LOG_DIR=""
NOTIFY="none"
DETACH=0
PROMPT_FILE=""
COMPLETION_CMD=""
COMPLETION_CMD_ADVISORY=""
COMPLETION_MODE=""
BETWEEN_ITERS_CMD=""
POSITIONAL=()

print_help() {
  # Print the whole header comment block (line 2 up to the first non-comment
  # line) so the option list can't go stale when the header grows.
  sed -n '2,/^[^#]/p' "$0" | sed '$d'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --backend)             BACKEND="$2"; shift 2 ;;
    --tier)                TIER="$2"; shift 2 ;;
    --helper-backend)      HELPER_BACKEND="$2"; shift 2 ;;
    --helper-tier)         HELPER_TIER="$2"; shift 2 ;;
    --cwd)                 CWD="$2"; shift 2 ;;
    --max-iterations)      MAX_ITER="$2"; shift 2 ;;
    --iter-delay)          ITER_DELAY="$2"; shift 2 ;;
    --max-wrapper-failures) MAX_WRAPPER_FAILURES="$2"; MAX_WRAPPER_FAILURES_SET=1; shift 2 ;;
    --wrapper-attempts)    WRAPPER_ATTEMPTS="$2"; shift 2 ;;
    --wrapper-timeout)     WRAPPER_TIMEOUT="$2"; WRAPPER_TIMEOUT_SET=1; shift 2 ;;
    --completion-promise)  echo "error: --completion-promise is removed; promise mode now uses .ralph/COMPLETION.yaml (helper writes status: done). See SKILL.md." >&2; exit 2 ;;
    --log-dir)             LOG_DIR="$2"; shift 2 ;;
    --notify)              NOTIFY="$2"; shift 2 ;;
    --detach)              DETACH=1; shift ;;
    --prompt-file)         PROMPT_FILE="$2"; shift 2 ;;
    --completion-cmd)      COMPLETION_CMD="$2"; shift 2 ;;
    --completion-cmd-advisory) COMPLETION_CMD_ADVISORY="$2"; shift 2 ;;
    --between-iters-cmd)   BETWEEN_ITERS_CMD="$2"; shift 2 ;;
    -h|--help)             print_help; exit 0 ;;
    --)                    shift; while [ $# -gt 0 ]; do POSITIONAL+=("$1"); shift; done ;;
    -*)
      # A detached loop that silently ignores a typo'd flag runs for up to
      # --max-iterations of paid model calls at the DEFAULT value of the
      # misspelled knob, with the stray flag text leaking into every prompt.
      echo "error: unknown option '$1' (see --help; use -- before a task that starts with '-')" >&2
      exit 2 ;;
    *)                     POSITIONAL+=("$1"); shift ;;
  esac
done

# Validate backend
case "$BACKEND" in
  claude|gpt|gemini|oss|oss-local) ;;
  *)
    echo "error: unknown backend '$BACKEND' (use: claude|gpt|gemini|oss|oss-local)" >&2
    exit 2 ;;
esac

# Validate tier (accept the spelled-out "tier-N" form too)
TIER="${TIER#tier-}"
case "$TIER" in
  [1-5]) ;;
  heavy|lite|tiny)
    echo "error: tier '$TIER' was renamed — tiers are now 1..5 (heavy→1, lite→2, tiny→3)" >&2; exit 2 ;;
  *) echo "error: unknown tier '$TIER' (use: 1|2|3|4|5)" >&2; exit 2 ;;
esac

# Helper defaults to same backend/tier as implementer. Validate overrides if set.
HELPER_BACKEND="${HELPER_BACKEND:-$BACKEND}"
HELPER_TIER="${HELPER_TIER:-$TIER}"
case "$HELPER_BACKEND" in
  claude|gpt|gemini|oss|oss-local) ;;
  *) echo "error: unknown --helper-backend '$HELPER_BACKEND' (use: claude|gpt|gemini|oss|oss-local)" >&2; exit 2 ;;
esac
HELPER_TIER="${HELPER_TIER#tier-}"
case "$HELPER_TIER" in
  [1-5]) ;;
  heavy|lite|tiny)
    echo "error: --helper-tier '$HELPER_TIER' was renamed — tiers are now 1..5 (heavy→1, lite→2, tiny→3)" >&2; exit 2 ;;
  *) echo "error: unknown --helper-tier '$HELPER_TIER' (use: 1|2|3|4|5)" >&2; exit 2 ;;
esac

# Validate max-iterations
if ! [[ "$MAX_ITER" =~ ^[0-9]+$ ]] || [ "$MAX_ITER" -lt 1 ]; then
  echo "error: --max-iterations must be a positive integer (got: '$MAX_ITER')" >&2
  exit 2
fi

# Validate iter-delay (non-negative integer seconds)
if ! [[ "$ITER_DELAY" =~ ^[0-9]+$ ]]; then
  echo "error: --iter-delay must be a non-negative integer (got: '$ITER_DELAY')" >&2
  exit 2
fi

# Auto-relax the resilience knobs whenever a tier-1 reasoner is in the loop.
# Every backend's tier 1 is a top-end reasoner at max/xhigh effort
# (fable / gpt-5.6-sol / gemini-3.1-pro / fugu-ultra / gemma4:31b), and these
# legitimately run past the default per-attempt timeout on hard tasks — measured
# ~55min for a fugu-ultra impl pass, well over the 2400s default. Repeated rc=124
# timeouts would otherwise accumulate into a false --max-wrapper-failures abort
# while the model is still making real progress. When the operator has NOT set
# these flags explicitly, disable both if EITHER role is tier 1: the timeout is a
# global per-attempt knob applied to both implementer and helper calls, and both
# feed the same CONSEC_FAILS counter, so a tier-1 helper thrashes just like a
# tier-1 implementer. Tiers 2-5 keep the safety net (they finish fast).
# (single-shot run-* wrappers own no retries; this loop owns resilience.)
# Runs before the validation + timeout-binary probe below so WRAPPER_TIMEOUT=0
# cleanly skips them. Re-derived identically on --detach re-exec (keys off argv).
WRAPPER_AUTORELAX=0
if [ "$TIER" = "1" ] || [ "$HELPER_TIER" = "1" ]; then
  if [ "$WRAPPER_TIMEOUT_SET" -eq 0 ]; then WRAPPER_TIMEOUT=0; WRAPPER_AUTORELAX=1; fi
  if [ "$MAX_WRAPPER_FAILURES_SET" -eq 0 ]; then MAX_WRAPPER_FAILURES=0; WRAPPER_AUTORELAX=1; fi
fi

# Validate max-wrapper-failures (non-negative integer; 0 = disabled)
if ! [[ "$MAX_WRAPPER_FAILURES" =~ ^[0-9]+$ ]]; then
  echo "error: --max-wrapper-failures must be a non-negative integer (got: '$MAX_WRAPPER_FAILURES')" >&2
  exit 2
fi

# Validate wrapper-attempts (positive integer — must try at least once)
if ! [[ "$WRAPPER_ATTEMPTS" =~ ^[0-9]+$ ]] || [ "$WRAPPER_ATTEMPTS" -lt 1 ]; then
  echo "error: --wrapper-attempts must be a positive integer (got: '$WRAPPER_ATTEMPTS')" >&2
  exit 2
fi

# Validate wrapper-timeout (non-negative integer seconds; 0 = disabled)
if ! [[ "$WRAPPER_TIMEOUT" =~ ^[0-9]+$ ]]; then
  echo "error: --wrapper-timeout must be a non-negative integer (got: '$WRAPPER_TIMEOUT')" >&2
  exit 2
fi

# Resolve timeout binary (GNU `timeout` or `gtimeout` from coreutils on macOS)
if [ "$WRAPPER_TIMEOUT" -gt 0 ]; then
  if command -v timeout >/dev/null 2>&1; then
    TIMEOUT_CMD="timeout"
  elif command -v gtimeout >/dev/null 2>&1; then
    TIMEOUT_CMD="gtimeout"
  else
    echo "warning: --wrapper-timeout=$WRAPPER_TIMEOUT set but neither 'timeout' nor 'gtimeout' found on PATH; install coreutils to enable (brew install coreutils). Disabling timeout for this run." >&2
    WRAPPER_TIMEOUT=0
  fi
fi

# Validate notify
case "$NOTIFY" in
  telegram|none) ;;
  *) echo "error: --notify must be 'telegram' or 'none' (got: '$NOTIFY')" >&2; exit 2 ;;
esac

# Reject whitespace-only cmd values (would be `bash -c ""` → rc=0 → instant stop)
if [ -n "$COMPLETION_CMD" ] && [ -z "${COMPLETION_CMD//[[:space:]]/}" ]; then
  echo "error: --completion-cmd cannot be empty/whitespace-only" >&2
  exit 2
fi
if [ -n "$COMPLETION_CMD_ADVISORY" ] && [ -z "${COMPLETION_CMD_ADVISORY//[[:space:]]/}" ]; then
  echo "error: --completion-cmd-advisory cannot be empty/whitespace-only" >&2
  exit 2
fi
if [ -n "$BETWEEN_ITERS_CMD" ] && [ -z "${BETWEEN_ITERS_CMD//[[:space:]]/}" ]; then
  echo "error: --between-iters-cmd cannot be empty/whitespace-only" >&2
  exit 2
fi

# --completion-cmd and --completion-cmd-advisory are mutually exclusive: a
# single oracle cmd serves one mode at a time.
if [ -n "$COMPLETION_CMD" ] && [ -n "$COMPLETION_CMD_ADVISORY" ]; then
  echo "error: --completion-cmd and --completion-cmd-advisory are mutually exclusive (pick one)" >&2
  exit 2
fi

# Resolve completion mode and unify the cmd string. From here on, $COMPLETION_CMD
# holds the cmd to run (in both auto-stop and advisory modes) and $COMPLETION_MODE
# selects branch behavior. Branches MUST switch on $COMPLETION_MODE (not on
# `[ -z "$COMPLETION_CMD" ]`) since $COMPLETION_CMD is non-empty in advisory too.
#   none      — promise-mode: no oracle; helper is the sole judge via COMPLETION.yaml
#   auto-stop — --completion-cmd: rc=0 stops loop; helper runs only on rc≠0; helper is NOT a judge
#   advisory  — --completion-cmd-advisory: rc=0 alone does NOT stop; helper ALWAYS runs and IS the judge
#               (writes COMPLETION.yaml `status: done` only when rc=0 AND no quality/regression issues)
if [ -n "$COMPLETION_CMD_ADVISORY" ]; then
  COMPLETION_CMD="$COMPLETION_CMD_ADVISORY"
  COMPLETION_MODE="advisory"
elif [ -n "$COMPLETION_CMD" ]; then
  COMPLETION_MODE="auto-stop"
else
  COMPLETION_MODE="none"
fi

# Resolve cwd
CWD="${CWD:-$(pwd)}"
if [ ! -d "$CWD" ]; then
  echo "error: --cwd does not exist: $CWD" >&2
  exit 2
fi
CWD="$(cd "$CWD" && pwd)"

# --- feedback preflight: ensure git repo + .gitignore entry + .ralph/ dir in $CWD ---
# Always runs — the helper ALWAYS writes $CWD/.ralph/LAST_RUN.md as the guidance
# channel for the next iter's implementer, so the dir + gitignore must exist.
(
  cd "$CWD"
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git init >/dev/null
    git commit --allow-empty -m "initial (pre-ralph)" >/dev/null 2>&1 || true
  fi
  touch .gitignore
  # Ralph working dir (.ralph/ holds sticky note, raw-test log, and per-run logs)
  # plus common installed-package / build-artifact patterns that should never be
  # committed by --between-iters-cmd "git add -A".
  # Each entry is appended only if the exact line is missing (idempotent).
  RALPH_IGNORES=(
    '.ralph/'
    'node_modules/'
    '__pycache__/'
    '*.pyc'
    '.venv/'
    'venv/'
    '.pytest_cache/'
    '.mypy_cache/'
    '.ruff_cache/'
    'target/'
    'dist/'
    'build/'
    '.DS_Store'
  )
  gi_changed=0
  for pat in "${RALPH_IGNORES[@]}"; do
    if ! grep -qxF "$pat" .gitignore; then
      echo "$pat" >> .gitignore
      gi_changed=1
    fi
  done
  if [ "$gi_changed" = "1" ]; then
    git add .gitignore >/dev/null 2>&1 || true
    git diff --cached --quiet 2>/dev/null \
      || git commit -m "pre-ralph: gitignore ralph + installed packages" >/dev/null 2>&1 \
      || true
  fi
  mkdir -p .ralph
) || {
  echo "error: preflight failed in $CWD" >&2
  exit 2
}

# Resolve implementer + helper wrappers
WRAPPER="$BIN_DIR/run-$BACKEND"
if [ ! -x "$WRAPPER" ]; then
  echo "error: implementer wrapper not executable: $WRAPPER" >&2
  exit 2
fi
HELPER_WRAPPER="$BIN_DIR/run-$HELPER_BACKEND"
if [ ! -x "$HELPER_WRAPPER" ]; then
  echo "error: helper wrapper not executable: $HELPER_WRAPPER" >&2
  exit 2
fi

# Resolve log dir
TS="$(date -u +%Y%m%dT%H%M%SZ)"
if [ -z "$LOG_DIR" ]; then
  # Default: per-run dir inside $CWD/.ralph/logs/ (preflight already created .ralph/)
  LOG_DIR="$CWD/.ralph/logs/${TS}-ralph-${BACKEND}-${TIER}"
fi
mkdir -p "$LOG_DIR"
LOG_DIR="$(cd "$LOG_DIR" && pwd)"

# Validate the task source BEFORE the detach fork below — otherwise a doomed
# run reports a successful detach (rc=0, pid printed) and dies instantly in
# the background where nobody sees the error.
if [ -n "$PROMPT_FILE" ] && [ ! -f "$PROMPT_FILE" ]; then
  echo "error: prompt file not found: $PROMPT_FILE" >&2
  exit 2
fi
if [ -z "$PROMPT_FILE" ] && [ "${#POSITIONAL[@]}" -eq 0 ]; then
  echo "error: no task provided. Pass as positional arg or via --prompt-file PATH." >&2
  exit 2
fi

# --- detach: re-exec in background ---
if [ "$DETACH" = "1" ]; then
  FILTERED=()
  for a in "${ORIG_ARGS[@]}"; do
    [ "$a" = "--detach" ] || FILTERED+=("$a")
  done
  # Ensure the child uses the same log dir we just reported.
  saw_log_dir=0
  for a in "${ORIG_ARGS[@]}"; do
    if [ "$a" = "--log-dir" ]; then saw_log_dir=1; break; fi
  done
  if [ "$saw_log_dir" = "0" ]; then
    FILTERED+=("--log-dir" "$LOG_DIR")
  fi
  nohup bash "$0" "${FILTERED[@]}" > "$LOG_DIR/ralph-run.stdout" 2>&1 &
  PID=$!
  disown || true
  cat <<EOF
ralph-run: detached (pid=$PID)
  implementer: $BACKEND / $TIER
  helper:      ${HELPER_BACKEND:-$BACKEND} / ${HELPER_TIER:-$TIER}
  cwd:         $CWD
  log dir:     $LOG_DIR
  tail:        tail -f $LOG_DIR/ralph-run.stdout
EOF
  exit 0
fi

# --- resolve prompt body ---
if [ -n "$PROMPT_FILE" ]; then
  if [ ! -f "$PROMPT_FILE" ]; then
    echo "error: prompt file not found: $PROMPT_FILE" >&2
    exit 2
  fi
  PROMPT_BODY="$(cat "$PROMPT_FILE")"
elif [ "${#POSITIONAL[@]}" -gt 0 ]; then
  PROMPT_BODY="${POSITIONAL[*]}"
else
  echo "error: no task provided. Pass as positional arg or via --prompt-file PATH." >&2
  exit 2
fi

# Use grep (C-speed) instead of ${var//pat/} — macOS bash 3.2 has catastrophic
# O(n²) behavior on large-string pattern substitution, which hangs on 20KB+ prompts.
# Feed grep via a here-string rather than `printf '%s' ... | grep`: under
# `set -o pipefail`, a body larger than the ~64KB pipe buffer lets `grep -q` match
# and close the pipe before printf finishes writing, so printf dies with SIGPIPE and
# pipefail reports the whole pipeline as failed — a false "empty" verdict that blocks
# any prompt file over ~64KB (deterministic under the bash 3.2 this script runs on).
# A here-string has no upstream pipe command for pipefail to catch.
if ! grep -q '[^[:space:]]' <<<"$PROMPT_BODY"; then
  echo "error: prompt body is empty after trimming." >&2
  exit 2
fi

# --- build canonical prompt files (constant across iterations) ---
# Two files now:
#   prompt.md         — fed to the IMPLEMENTER each iter (task body + STEP 0
#                       directive to read the helper's curated sticky note).
#                       Implementer never sees a completion-protocol footer —
#                       it never signals completion (helper-only role).
#   review_prompt.md  — fed to the HELPER each iter (reviewer instructions,
#                       task embedded, constraints, + completion protocol
#                       footer in promise-mode only — helper writes
#                       .ralph/COMPLETION.yaml to signal done).

PROMPT_PATH="$LOG_DIR/prompt.md"
REVIEW_PROMPT_PATH="$LOG_DIR/review_prompt.md"

# Implementer prompt: STEP 0 + task body. No completion footer (helper-only).
{
  cat <<'STEP0_EOF'
STEP 0 — PRIOR-ITERATION FEEDBACK (read before anything else)

Check for `.ralph/LAST_RUN.md`:

  - If it exists: read it completely. It is a curated review from the HELPER
    model summarizing what was done last iteration, issues found, and
    recommended actions. Treat its "Recommended actions" as your primary
    targets this iteration — address them before anything else.
  - If it does not exist: this is iteration 1 — proceed to the task.

Do not touch code until Step 0 is complete.

You are the IMPLEMENTER. You write code. You do NOT judge whether the task is
complete — a separate HELPER model does that after you run. Just implement.

---

STEP0_EOF
  printf '%s\n' "$PROMPT_BODY"
} > "$PROMPT_PATH"

# Helper (reviewer) prompt: constant across iters. Embeds the task body and
# instructs the helper to review + write curated findings to .ralph/LAST_RUN.md.
# Step 3 and the footer are mode-aware:
#   none      (promise) — filesystem-only review; helper is sole judge.
#   advisory  — read this iter's + prior cmd logs; helper is judge with quality bar.
#   auto-stop — read this iter's + prior cmd logs; helper is NOT a judge.
{
  cat <<'HELPER_HEAD_EOF'
You are the REVIEWER in a Ralph Wiggum iterative coding loop. Your job is NOT
to write, edit, or delete any code — it is to guide the IMPLEMENTER model on
the next iteration by producing a curated review.

ORIGINAL TASK (what the implementer is working on):
---
HELPER_HEAD_EOF
  printf '%s\n' "$PROMPT_BODY"
  cat <<'HELPER_MID_PART1_EOF'
---

YOUR JOB EACH ITERATION:

1. Read the current state of files in the repo (your cwd). Understand what
   the implementer attempted this iteration vs the ORIGINAL TASK above.
2. Read PRIOR-ITERATION REVIEWS to track the implementer's trajectory.
   Each past iter's curated review is snapshotted (post-helper) to:
HELPER_MID_PART1_EOF
  printf '     %s/iter-NNN.helper.out\n' "$LOG_DIR"
  cat <<'HELPER_MID_PART2_EOF'
   (NNN = 001, 002, ...; one file per completed past iter.) Read ALL of
   them in order. Caveat: in iters where the helper failed to update
   `.ralph/LAST_RUN.md`, the snapshot is absent and the file holds the
   wrapper's chat-style stdout instead of a review — skim and skip those.
   Use the real reviews to detect:
     - Issues recurring across iters (implementer is stuck on them).
     - Issues marked fixed in iter K but reappearing in iter K+M (regression).
     - Steady reduction in issue count (progression).
     - QUALITY-of-fix regressions even when issue counts drop: silent
       assertion drops, hacks/skips/sleeps masking real failures, code
       paths bypassed instead of fixed.
   In THIS iter's review, call out trajectory explicitly: what was fixed,
   what persists, what regressed. Sharper "Recommended actions" prevent
   the implementer from thrashing on the same fixes.
   If no prior iter files exist, this is iter 1 — skip this step.
HELPER_MID_PART2_EOF

  # Step 3 — mode-aware. In cmd modes (auto-stop or advisory) the helper has
  # a raw cmd log to synthesize plus prior cmd logs to compare against. In
  # promise-mode there is no oracle — helper relies on filesystem state alone.
  if [ "$COMPLETION_MODE" = "none" ]; then
    cat <<'HELPER_STEP3_PROMISE_EOF'
3. (Promise-mode: no completion-cmd is configured. There is no test oracle
   to read — inspect filesystem state and source directly for behavioral
   evidence.)
HELPER_STEP3_PROMISE_EOF
  else
    cat <<'HELPER_STEP3_CMD_PART1_EOF'
3. Read `.ralph/_LAST_TEST_RAW.log` — this iter's completion-check stdout+
   stderr (test runner, build, lint, etc.). Synthesize its findings; never
   dump it verbatim. Then, if prior iters exist, also read the most recent
   1-2 archived completion logs at:
HELPER_STEP3_CMD_PART1_EOF
    printf '     %s/iter-NNN.completion.log\n' "$LOG_DIR"
    cat <<'HELPER_STEP3_CMD_PART2_EOF'
   (NNN = previous iter numbers.) Bound to the most recent 1-2 to control
   context cost; rely on prior helpers' synthesized "Test results" sections
   in iter-NNN.helper.out for older iters. Compare structured signals across
   iters:
     - Total pass/fail counts and per-suite counts (e.g., e2e 7/8 -> 8/8).
     - Assertion / expect() counts. A drop without a corresponding test
       removal in the diff is a regression — the implementer relaxed asserts
       to make tests pass.
     - Specific failing tests by name and file:line.
     - Suite-level pass->fail or fail->pass flips.
     - Duration spikes (instability or hidden retries).
   Use these to detect quality-of-fix regressions even when tests pass —
   the implementer hacking past a check (setTimeout, skip, weakened assert,
   try/catch swallow, hardcoded fixture) is a regression even if rc=0 this
   iter.
HELPER_STEP3_CMD_PART2_EOF
  fi

  cat <<'HELPER_MID_PART3_EOF'
4. Identify, concretely:
   - What was implemented correctly this iter
   - Bugs, gaps, or missing pieces (cite file:line where possible)
   - For test/check failures: specific failing tests, assertion messages,
     call sites
   - Trajectory vs prior iters: what's fixed / persists / regressed,
     including QUALITY-of-fix regressions (silent assertion drops, hacks
     that pass tests but degrade design, skipped or relaxed checks)
   - Actionable guidance for the next iteration

5. WRITE a curated review to `.ralph/LAST_RUN.md` using EXACTLY this structure:

   # Review — iter N
   ## Implementation summary
   (what was done this iter, in your words — 1-5 bullets)
   ## Trajectory vs prior iters
   (present ONLY if prior iter reviews exist — be empirical, citing prior
    reviews AND any prior raw cmd logs you read; up to ~5 bullets across
    these sub-categories, each with concrete evidence:
      - Fixed this iter: <issue + file:line, now resolved>
      - Persists: <issue still present after N iters; cite earliest iter>
      - Regressed: <issue marked fixed in iter K reappeared in K+M> OR
        <quality regression, e.g. "iter 1 had 117 expect() calls, iter 2
         has 113 — 4 assertions removed without test deletions">
      - Quality concerns despite passing tests: <e.g. "tests pass but
        src/routes/links.ts uses setTimeout to mask the race flagged in
        iter 2; the underlying lock is still wrong">)
   ## Issues found
   (bugs, gaps, with file:line references — be specific)
   ## Recommended actions
   (specific, actionable items the next iter's implementer should do)
   ## Test results
   (present ONLY if you read .ralph/_LAST_TEST_RAW.log — synthesize, do
    not dump raw output. Use this exact compact format on the FIRST line
    so future helpers can quickly compute deltas:
      `suites: <name1> <pass>/<total>, <name2> <pass>/<total>, ...`
    Example:
      `suites: api 42/42, data 6/6, cache 7/7, telemetry 8/8, concurrency 4/4, e2e 7/8`
    Then list specific failures with file:line and assertion message. If
    prior iters exist, add one bullet calling out the per-suite delta vs
    the previous iter — e.g. "e2e: was 6/8 last iter, now 7/8 (+1)".
    Also note total expect()/assertion count and any drop vs prior iters.)

MANDATORY CONSTRAINTS — DO NOT VIOLATE:
- DO NOT edit, create, or delete any code files. You are a reviewer only.
  The implementer will act on your guidance next iteration.
- DO NOT modify any file other than `.ralph/LAST_RUN.md` (and, in promise-
  mode or advisory-mode, `.ralph/COMPLETION.yaml`).
- DO NOT dump raw test output into LAST_RUN.md. Synthesize into findings.
- DO NOT write code snippets as solutions — describe the fix, don't write it.
- DO NOT pad with praise or filler. Be surgical.
HELPER_MID_PART3_EOF

  # Completion protocol footer — three modes:
  #   none      — promise-mode: helper is sole judge; quality assessment is
  #               its only signal (no cmd output to ground in).
  #   advisory  — helper is judge AND has cmd output: gate on rc=0 + no
  #               quality regression + no unaddressed issues. Stronger
  #               than promise because the helper grounds on raw cmd data.
  #   auto-stop — helper is NOT a judge: rc=0 stops the loop in Phase C
  #               before the helper runs; when this branch is reached the
  #               cmd has rc!=0 and the helper is just curating LAST_RUN.md
  #               for next iter's implementer. No footer.
  case "$COMPLETION_MODE" in
    none)
      cat <<'COMPLETION_PROMISE_EOF'

---

COMPLETION PROTOCOL — PROMISE MODE

You are the sole judge of whether the implementation is complete. The verdict
channel is a YAML file you write — your prose review is NEVER parsed for
completion. The loop re-invokes you until you signal done or the iter cap
is hit.

If, after your review, the implementation unequivocally satisfies the
ORIGINAL TASK with no meaningful issues remaining, write this exact file:

  Path:    .ralph/COMPLETION.yaml
  Minimum content (single line, exact match required):

    status: done

You MAY include richer telemetry — only the `status:` field gates the loop:

    status: done
    reason: "all spec requirements met; cache + telemetry verified"
    blocking_issues: []

If the implementation is NOT done, do one of:
  - Omit the file entirely (preferred).
  - OR write `status: incomplete` with optional `reason:` / `blocking_issues:`
    for telemetry.

Rules:
- Discuss the protocol freely in your review prose — only the file is read.
- Only the regex `^status:[[:space:]]+done[[:space:]]*$` (case-sensitive) on
  any line of `.ralph/COMPLETION.yaml` stops the loop.
- The file is wiped at the start of every iter — a stale "done" cannot
  carry forward; you MUST rewrite it each iter to maintain the verdict.
COMPLETION_PROMISE_EOF
      ;;
    advisory)
      cat <<'COMPLETION_ADVISORY_EOF'

---

COMPLETION PROTOCOL — ADVISORY MODE

You are the judge of whether the implementation is COMPLETE WITH QUALITY. A
completion-cmd ran this iter and its output is in `.ralph/_LAST_TEST_RAW.log`,
but rc=0 alone does NOT stop the loop. You decide. The verdict channel is a
YAML file you write — your prose review is NEVER parsed for completion.

You may write `status: done` ONLY when ALL THREE of the following hold:
  1. Tests/checks pass — this iter's `_LAST_TEST_RAW.log` shows the cmd
     succeeded (rc=0; typically an "all passing" / "exit code 0" signal).
  2. No regression vs prior iters — no silent assertion drop, no suite
     removed/skipped, no test relaxed to mask a bug, no hack/timeout/sleep
     masking a real failure flagged in an earlier iter. Ground this in the
     prior iter-NNN.completion.log files you read in step 3.
  3. No remaining "Issues found" or "Recommended actions" of meaningful
     severity. The bar is "would a careful reviewer ship this?" — not
     "tests are green".

If any of (1), (2), (3) fails, do one of:
  - Omit `.ralph/COMPLETION.yaml` entirely (preferred when tests fail).
  - OR write `status: incomplete` with `reason:` and `blocking_issues:` for
    telemetry. Particularly useful when tests pass but quality blocks
    completion — record exactly which of (2) or (3) is unmet.

Path:    .ralph/COMPLETION.yaml
Minimum content (single line, exact match required) when DONE:

    status: done

Richer telemetry is allowed — only the `status:` field gates the loop:

    status: done
    reason: "tests pass; no regression; no remaining quality issues"
    blocking_issues: []

Rules:
- A passing test suite alone is NOT a free pass. Do not write
  `status: done` if you found quality regressions or unaddressed issues.
- Discuss the protocol freely in your review prose — only the file is read.
- Only the regex `^status:[[:space:]]+done[[:space:]]*$` (case-sensitive) on
  any line of `.ralph/COMPLETION.yaml` stops the loop.
- The file is wiped at the start of every iter — a stale "done" cannot
  carry forward; you MUST rewrite it each iter to maintain the verdict.
COMPLETION_ADVISORY_EOF
      ;;
    auto-stop)
      ;;
  esac
} > "$REVIEW_PROMPT_PATH"

# --- logging helpers ---
RUN_LOG="$LOG_DIR/run.log"
: > "$RUN_LOG"

log() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$RUN_LOG"
}

notify() {
  [ "$NOTIFY" = "telegram" ] || return 0
  if [ ! -f "$NOTIFY_SCRIPT" ]; then
    log "notify: send.py not found at $NOTIFY_SCRIPT — skipping"
    return 0
  fi
  if ! uv run --with requests "$NOTIFY_SCRIPT" "$1" >/dev/null 2>&1; then
    log "notify: failed to send message"
  fi
}

IMPL_MODEL="$(resolve_model "$BACKEND" "$TIER")"
HELPER_MODEL="$(resolve_model "$HELPER_BACKEND" "$HELPER_TIER")"

log "ralph-run start"
log "  implementer:       $BACKEND / $TIER ($IMPL_MODEL)"
log "  helper:            $HELPER_BACKEND / $HELPER_TIER ($HELPER_MODEL)"
log "  cwd:               $CWD"
log "  max_iter:          $MAX_ITER"
log "  iter_delay:        ${ITER_DELAY}s"
log "  max_wrapper_fails: $MAX_WRAPPER_FAILURES (0 = disabled)"
log "  wrapper_attempts:  $WRAPPER_ATTEMPTS (retries within one iter; 5s backoff)"
log "  wrapper_timeout:   ${WRAPPER_TIMEOUT}s (0 = disabled${TIMEOUT_CMD:+; using $TIMEOUT_CMD})"
if [ "$WRAPPER_AUTORELAX" -eq 1 ]; then
  log "  (auto-relaxed wrapper_timeout/max_wrapper_fails: tier 1 in loop; pass --wrapper-timeout/--max-wrapper-failures to override)"
fi
case "$COMPLETION_MODE" in
  none)
    log "  completion-mode:   none — promise (helper is sole judge via .ralph/COMPLETION.yaml)" ;;
  auto-stop)
    log "  completion-mode:   auto-stop — rc=0 stops loop; helper runs only on rc!=0 and is NOT a judge" ;;
  advisory)
    log "  completion-mode:   advisory — rc=0 does NOT stop alone; helper ALWAYS runs and IS judge (gates on tests + quality + regression via .ralph/COMPLETION.yaml)" ;;
esac
log "  completion-cmd:    ${COMPLETION_CMD:-<none>}"
log "  between-iters-cmd: ${BETWEEN_ITERS_CMD:-<none>}"
log "  log_dir:           $LOG_DIR"
log "  impl prompt:       $PROMPT_PATH"
log "  helper prompt:     $REVIEW_PROMPT_PATH"

# --- iteration loop ---
# Per-iter flow (mode-dependent at C and E):
#   A. IMPLEMENTER runs (reads prompt.md → STEP 0 → .ralph/LAST_RUN.md if any)
#      → if all wrapper attempts fail, increment CONSEC_FAILS but proceed
#        (agentic implementers can still have written via tool calls).
#   B. --between-iters-cmd (optional; lint/format/commit). Non-fatal.
#   C. --completion-cmd / --completion-cmd-advisory (optional oracle).
#      Raw output → $CWD/.ralph/_LAST_TEST_RAW.log + archive iter-NNN.completion.log.
#      → auto-stop mode: rc=0 stops loop, helper skipped.
#      → advisory  mode: rc=0 alone does NOT stop; helper still runs and judges.
#   D. HELPER runs (reads review_prompt.md → writes curated $CWD/.ralph/LAST_RUN.md;
#      in promise-mode and advisory-mode also writes $CWD/.ralph/COMPLETION.yaml
#      with `status: done` to signal completion).
#      → if wrapper rc!=0 OR output empty, increment CONSEC_FAILS.
#   E. Completion decision:
#      → auto-stop: handled in C (rc=0 already broke the loop).
#      → promise / advisory: read COMPLETION.yaml; `status: done` stops the loop.
#   F. Sleep $ITER_DELAY seconds before next iter.
#
# Resilience: CONSEC_FAILS tracks consecutive wrapper failures across roles.
# A fully successful iter (impl non-empty + helper non-empty OR impl non-empty +
# test rc=0 in auto-stop) resets the counter to 0. Hitting MAX_WRAPPER_FAILURES aborts.

iter=1
DETECTED=0
ABORTED=0
CONSEC_FAILS=0

# Helper: check wrapper rc + output non-empty. Returns 0 if call succeeded
# usefully, 1 otherwise. Logs the empty-output warning when applicable.
wrapper_ok() {
  local role="$1" rc="$2" out="$3"
  if [ "$rc" -ne 0 ]; then
    return 1
  fi
  if [ ! -s "$out" ]; then
    log "iter $iter: $role rc=0 but output is empty ($out) → treating as failure"
    return 1
  fi
  return 0
}

# Check if CONSEC_FAILS has hit the cap; set ABORTED=1 and break if so.
# Caller must run after incrementing CONSEC_FAILS.
check_failure_cap() {
  if [ "$MAX_WRAPPER_FAILURES" -gt 0 ] && [ "$CONSEC_FAILS" -ge "$MAX_WRAPPER_FAILURES" ]; then
    log "iter $iter: hit --max-wrapper-failures=$MAX_WRAPPER_FAILURES (consecutive failures: $CONSEC_FAILS) → aborting"
    ABORTED=1
    return 1
  fi
  return 0
}

# Run a wrapper with in-iter retries. Tries up to WRAPPER_ATTEMPTS times, each
# wrapped in `timeout $WRAPPER_TIMEOUT` if available. Sleeps 5s between attempts.
# First attempt that succeeds (rc=0 AND non-empty output) wins.
#
# Args: role wrapper prompt out tier
# Returns: 0 if any attempt succeeded, 1 if all failed
# Side effects: sets WRAPPER_FINAL_RC (last attempt's rc) and WRAPPER_FINAL_DUR (last attempt's duration)
run_wrapper_attempts() {
  local role="$1" wrapper="$2" prompt="$3" out="$4" tier="$5"
  local attempt=0 rc=0 start dur reason
  WRAPPER_FINAL_RC=0
  WRAPPER_FINAL_DUR=0
  while [ "$attempt" -lt "$WRAPPER_ATTEMPTS" ]; do
    attempt=$((attempt + 1))
    log "iter $iter: $role attempt $attempt/$WRAPPER_ATTEMPTS → $out"
    start=$(date +%s)
    rc=0
    if [ "$WRAPPER_TIMEOUT" -gt 0 ]; then
      ( cd "$CWD" && "$TIMEOUT_CMD" "$WRAPPER_TIMEOUT" "$wrapper" "$prompt" "$out" --tier "$tier" ) || rc=$?
    else
      ( cd "$CWD" && "$wrapper" "$prompt" "$out" --tier "$tier" ) || rc=$?
    fi
    dur=$(( $(date +%s) - start ))
    WRAPPER_FINAL_RC="$rc"
    WRAPPER_FINAL_DUR="$dur"
    # Success: rc=0 AND output non-empty
    if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
      log "iter $iter: $role attempt $attempt/$WRAPPER_ATTEMPTS succeeded in ${dur}s"
      return 0
    fi
    # Classify failure for the log line
    if [ "$rc" -eq 124 ] && [ "$WRAPPER_TIMEOUT" -gt 0 ]; then
      reason="TIMEOUT after ${WRAPPER_TIMEOUT}s"
    elif [ "$rc" -ne 0 ]; then
      reason="rc=$rc"
    else
      reason="rc=0 but output is 0 bytes"
    fi
    log "iter $iter: $role attempt $attempt/$WRAPPER_ATTEMPTS FAILED ($reason, ${dur}s)"
    # The run-* wrappers reserve rc=2 for usage/config errors (bad tier, bad
    # args, unset model var) and the shell returns rc=127 for a missing
    # wrapper/CLI binary. Both are deterministic — retrying cannot change the
    # outcome, and a tier-1 auto-relaxed loop would otherwise ride them to a
    # false "hit max iterations" while spending nothing but wall-clock.
    if [ "$rc" -eq 2 ] || [ "$rc" -eq 127 ]; then
      log "iter $iter: $role FATAL non-retryable wrapper error (rc=$rc) — aborting run; fix the invocation/config and relaunch"
      notify "ralph-run (impl=$BACKEND/$TIER helper=$HELPER_BACKEND/$HELPER_TIER): FATAL $role wrapper config error rc=$rc at iter $iter · $CWD"
      exit 2
    fi
    if [ "$attempt" -lt "$WRAPPER_ATTEMPTS" ]; then
      log "iter $iter: $role retrying in 5s..."
      sleep 5
    fi
  done
  return 1
}

while [ "$iter" -le "$MAX_ITER" ]; do
  PAD=$(printf '%03d' "$iter")
  IMPL_OUT="$LOG_DIR/iter-$PAD.impl.out"
  HELPER_OUT="$LOG_DIR/iter-$PAD.helper.out"
  IMPL_OK=0
  HELPER_OK=0
  COMP_PASSED=0

  # Wipe last iter's COMPLETION.yaml in modes where the helper is the judge
  # (promise + advisory) so a stale "done" cannot carry forward — the helper
  # must rewrite the file each iter to maintain the verdict. No-op in
  # auto-stop completion-cmd mode (helper isn't the judge there).
  if [ "$COMPLETION_MODE" != "auto-stop" ]; then
    rm -f "$CWD/.ralph/COMPLETION.yaml"
  fi

  # --- Phase A: implementer (with in-iter retries + per-attempt timeout) ---
  log "iter $iter/$MAX_ITER: implementer ($BACKEND/$TIER) → $IMPL_OUT"
  if run_wrapper_attempts "implementer" "$WRAPPER" "$PROMPT_PATH" "$IMPL_OUT" "$TIER"; then
    IMPL_OK=1
  else
    CONSEC_FAILS=$((CONSEC_FAILS + 1))
    log "iter $iter: implementer FAILED after $WRAPPER_ATTEMPTS attempt(s) — consecutive wrapper failures: $CONSEC_FAILS"
    if ! check_failure_cap; then break; fi
    # Don't skip the rest of the iter: agentic implementers (pi/oss) write
    # substantive code via tool calls even when their stdout is empty or the
    # wrapper times out mid-stream. Helper (Phase D) inspects $CWD filesystem
    # state, not the implementer's stdout, so it can review whatever landed
    # on disk. Same reasoning for between-iters (Phase B — port cleanup,
    # formatters) and completion-cmd (Phase C — test grader works against
    # whatever's on disk). The CONSEC_FAILS counter still increments so the
    # max-wrapper-failures abort path triggers when impl is truly broken.
    log "iter $iter: implementer failed; proceeding to between-iters/completion-cmd/helper (filesystem may hold tool-use work)"
  fi

  # --- Phase B: between-iters hook (lint/format/commit; non-fatal) ---
  if [ -n "$BETWEEN_ITERS_CMD" ]; then
    BETWEEN_LOG="$LOG_DIR/iter-$PAD.between.log"
    b_start=$(date +%s)
    b_rc=0
    ( cd "$CWD" && bash -c "$BETWEEN_ITERS_CMD" ) > "$BETWEEN_LOG" 2>&1 || b_rc=$?
    b_dur=$(( $(date +%s) - b_start ))
    log "iter $iter: between-iters rc=$b_rc dur=${b_dur}s → $BETWEEN_LOG"
  fi

  # --- Phase C: completion-cmd (if set). Raw output feeds the helper. ---
  if [ -n "$COMPLETION_CMD" ]; then
    TEST_RAW="$CWD/.ralph/_LAST_TEST_RAW.log"
    COMP_LOG="$LOG_DIR/iter-$PAD.completion.log"
    c_start=$(date +%s)
    c_rc=0
    ( cd "$CWD" && mkdir -p .ralph && bash -c "$COMPLETION_CMD" > "$TEST_RAW" 2>&1 ) || c_rc=$?
    c_dur=$(( $(date +%s) - c_start ))
    cp "$TEST_RAW" "$COMP_LOG" 2>/dev/null || true
    log "iter $iter: completion-cmd rc=$c_rc dur=${c_dur}s → $TEST_RAW (archive: $COMP_LOG)"
    if [ "$c_rc" -eq 0 ]; then
      if [ "$COMPLETION_MODE" = "auto-stop" ]; then
        log "iter $iter: completion-cmd succeeded → stop (auto-stop mode; helper skipped)"
        CONSEC_FAILS=0
        COMP_PASSED=1
        DETECTED=1
        break
      else
        # Advisory mode: rc=0 alone does NOT stop. Helper still runs and IS the
        # judge — it must gate on tests + quality + regression and write
        # COMPLETION.yaml `status: done` for the loop to stop in Phase E.
        log "iter $iter: completion-cmd rc=0 (advisory mode: helper will judge quality + regression)"
        COMP_PASSED=1
      fi
    fi
  fi

  # --- Phase D: helper (reviewer) (with in-iter retries + per-attempt timeout) ---
  # Sentinel marker: touched right before the helper runs so we can detect
  # whether $CWD/.ralph/LAST_RUN.md was actually written by THIS invocation
  # (mtime newer than sentinel) vs left over from a prior iter.
  LAST_RUN_PATH="$CWD/.ralph/LAST_RUN.md"
  HELPER_START_MARKER="$CWD/.ralph/_helper_started"
  : > "$HELPER_START_MARKER"

  log "iter $iter: helper ($HELPER_BACKEND/$HELPER_TIER) → $HELPER_OUT"
  if run_wrapper_attempts "helper" "$HELPER_WRAPPER" "$REVIEW_PROMPT_PATH" "$HELPER_OUT" "$HELPER_TIER"; then
    HELPER_OK=1
  else
    CONSEC_FAILS=$((CONSEC_FAILS + 1))
    log "iter $iter: helper FAILED after $WRAPPER_ATTEMPTS attempt(s) — consecutive wrapper failures: $CONSEC_FAILS"
    if ! check_failure_cap; then break; fi
  fi

  # Snapshot the curated review to iter-N.helper.out for cross-iter history.
  # Decoupled from HELPER_OK on purpose: agentic helpers (pi/oss) can write
  # LAST_RUN.md via their Write tool then exit with empty stdout (which
  # wrapper_ok classifies as failure). Filesystem state is the truth — if
  # LAST_RUN.md is non-empty AND newer than this iter's sentinel, the helper
  # produced a real review, regardless of stdout. Replacing $HELPER_OUT with
  # the review gives future iters' helpers a history channel to detect
  # progression vs regression. If LAST_RUN.md was NOT touched this iter,
  # we leave $HELPER_OUT as the wrapper stdout — sparse files in the history
  # signal "helper failed to review this iter" honestly to future readers.
  if [ -s "$LAST_RUN_PATH" ] && [ "$LAST_RUN_PATH" -nt "$HELPER_START_MARKER" ]; then
    cp "$LAST_RUN_PATH" "$HELPER_OUT"
    log "iter $iter: snapshotted LAST_RUN.md → $HELPER_OUT (review history preserved)"
  fi
  rm -f "$HELPER_START_MARKER"

  # --- Reset counter on fully-successful iter ---
  if [ "$IMPL_OK" = "1" ] && [ "$HELPER_OK" = "1" ]; then
    CONSEC_FAILS=0
  fi

  # --- Phase E: completion-yaml check (promise-mode + advisory-mode) ---
  # Reads $CWD/.ralph/COMPLETION.yaml for `status: done` (case-sensitive, on
  # any line). Structured file write (not stdout grep) eliminates the false-
  # positive class where helpers quote the verdict in their review prose.
  # Skipped in auto-stop completion-cmd mode (helper isn't the judge there).
  # Known limitation: HELPER_OK gate means agentic helpers that wrote
  # COMPLETION.yaml via tools then returned empty stdout (rare; flagged as
  # wrapper failure) will have their verdict ignored this iter — acceptable
  # because the file is wiped next iter and the helper rewrites it.
  if [ "$COMPLETION_MODE" != "auto-stop" ] && [ "$HELPER_OK" = "1" ]; then
    COMPLETION_YAML="$CWD/.ralph/COMPLETION.yaml"
    if [ -f "$COMPLETION_YAML" ] && grep -qE "^status:[[:space:]]+done[[:space:]]*$" "$COMPLETION_YAML"; then
      log "iter $iter: helper signaled done via .ralph/COMPLETION.yaml → stop ($COMPLETION_MODE mode)"
      DETECTED=1
      break
    fi
  fi

  # --- Phase F: inter-iter sleep (rate-limit / connection-pool buffer) ---
  if [ "$ITER_DELAY" -gt 0 ]; then
    log "iter $iter: sleeping ${ITER_DELAY}s before next iter"
  fi
  sleep "$ITER_DELAY"

  iter=$((iter + 1))
done

if [ "$DETECTED" = "1" ]; then
  log "ralph-run: complete at iter $iter/$MAX_ITER"
  notify "ralph-run (impl=$BACKEND/$TIER helper=$HELPER_BACKEND/$HELPER_TIER): completed at iter $iter/$MAX_ITER · $CWD"
  exit 0
elif [ "$ABORTED" = "1" ]; then
  log "ralph-run: ABORTED after $CONSEC_FAILS consecutive wrapper failures (--max-wrapper-failures=$MAX_WRAPPER_FAILURES) at iter $iter/$MAX_ITER"
  notify "ralph-run (impl=$BACKEND/$TIER helper=$HELPER_BACKEND/$HELPER_TIER): ABORTED after $CONSEC_FAILS consecutive wrapper failures at iter $iter/$MAX_ITER · $CWD"
  exit 1
else
  log "ralph-run: hit max iterations ($MAX_ITER) without completion"
  notify "ralph-run (impl=$BACKEND/$TIER helper=$HELPER_BACKEND/$HELPER_TIER): hit max iterations ($MAX_ITER) · $CWD"
  exit 1
fi
