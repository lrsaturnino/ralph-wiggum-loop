---
name: ralph-run
description: >
  Run a Ralph Wiggum-style iterative AI loop headless across any registered agentic model
  provider (Claude, GPT/Codex, Gemini, OSS via pi — first-party APIs with OpenRouter fallback). Two-model architecture: an
  IMPLEMENTER writes code each iter; a HELPER (reviewer) reads the implementation + any
  test output and writes a curated review to .ralph/LAST_RUN.md that guides the next
  iteration's implementer. In promise-mode the helper is also the judge of completion (signals via .ralph/COMPLETION.yaml).
  Implements the Huntley technique: same prompt, fresh model invocation, self-reference via
  filesystem + git. Use when the user asks to "run ralph", "ralph headless", "ralph loop",
  "iterative loop on codex/claude/gemini", "run a task in a loop until done", "iterate
  until tests pass", "ralph-run", "headless ralph", or any request to run a model in a
  while-loop against a specific task. Defaults to codex tier 3 so iteration is cheap and fast.
argument-hint: "<task> [--backend claude|gpt|gemini|oss|oss-local] [--tier 1|2|3|4|5] [--helper-backend claude|gpt|gemini|oss|oss-local] [--helper-tier 1|2|3|4|5] [--cwd PATH] [--max-iterations N] [--iter-delay SEC] [--max-wrapper-failures N] [--completion-cmd SHELL | --completion-cmd-advisory SHELL] [--between-iters-cmd SHELL] [--log-dir PATH] [--notify telegram|none] [--detach] [--prompt-file PATH]"
allowed-tools: Bash(bash *)
---

# Ralph Run

Two-model headless Ralph runner. Each iter splits into two roles:

- **IMPLEMENTER** (`--backend` / `--tier`, default tier `3`) — writes code. Reads `prompt.md` (task body + STEP 0 directive pointing to the sticky note). Never judges completion.
- **HELPER** (`--helper-backend` / `--helper-tier`, defaults to the implementer's) — reviews the implementation after each iter. Reads `review_prompt.md` (task embedded + review instructions + mandatory constraints). Writes a curated review to `$CWD/.ralph/LAST_RUN.md` — that review is what the next iter's implementer reads first. In promise-mode and advisory-mode the helper is the judge and writes `$CWD/.ralph/COMPLETION.yaml` with `status: done` when it decides the work is complete.

Invokes `.claude/bin/run-{claude,gpt,gemini,oss}` for both roles. Loop stops when any of: (a) `--completion-cmd` rc=0 (auto-stop only), (b) helper writes `.ralph/COMPLETION.yaml` with `status: done` (promise-mode and advisory-mode), (c) `--max-iterations` hit.

## Completion modes

The completion-mode is determined by which oracle flag (if any) you pass. The helper's role and the loop's stop condition shift accordingly:

| Mode | Trigger | rc=0 stops loop | Helper runs | Helper is judge | Reads prior cmd logs | Cost |
|---|---|---|---|---|---|---|
| **promise** | (neither cmd flag) | n/a | every iter | yes | no (none exist) | ~2× helper-runs |
| **auto-stop** | `--completion-cmd` | yes | only on rc≠0 | no | yes (regression) | helper skipped on pass |
| **advisory** | `--completion-cmd-advisory` | **no** — helper still judges | every iter | yes | yes (regression + quality gate) | ~2× helper-runs every iter |

`auto-stop` is fastest when tests passing is sufficient; `advisory` is best-of-both — a test oracle grounds the helper, but the helper can keep iterating past `rc=0` if it spots quality regressions (silent assertion drops, hacked-in `setTimeout`, weakened asserts) or unaddressed issues. `promise` has no oracle to ground in. The two cmd flags are mutually exclusive.

## What this is

Ralph = same prompt → fresh model → self-reference via filesystem. Adding a dedicated REVIEWER role gives the implementer a curated, written guidance channel instead of a raw dump. The implementer is a pure worker; the helper is the guide (and judge, in promise-mode).

This is the external-loop realization of the technique (the Huntley pattern), not a wrapper around the `ralph-wiggum` Claude Code plugin — the plugin is Claude-Code-only (Stop-hook based) and can't run against codex/gemini/oss.

## Defaults

| Flag | Default | Notes |
|---|---|---|
| `--backend` | `gpt` | Implementer backend. codex via `run-gpt` |
| `--tier` | `3` | Implementer tier, `1` (strongest) … `5` (smallest). On the default backend tier 3 resolves to `gpt-5.6-luna`. Override any slot via env, e.g. `GPT_TIER3_MODEL=gpt-5.4-mini /ralph-run …`. Note: GPT tier 4 (`gpt-5.3-codex-spark`) is **ChatGPT Pro only**. |
| `--helper-backend` | same as `--backend` | Helper backend. Choose a different provider if you want heterogeneous review (e.g., gpt implementer + claude reviewer). |
| `--helper-tier` | same as `--tier` | Helper tier. Use a stronger (lower-numbered) tier than the implementer if you want the reviewer to be smarter (helps weak implementers converge). |
| `--max-iterations` | `20` | Hard safety cap. |
| `--iter-delay` | `10` | Seconds to sleep between iterations. Absorbs provider rate-limit / connection-pool hiccups. Set `0` to disable (hammer back-to-back). |
| `--max-wrapper-failures` | `3` | Abort the loop after N **consecutive** wrapper failures (rc ≠ 0 OR empty output). Fail-fast defensive cap for stale/dropped CLIs. A fully-successful iter resets the counter. Set `0` to disable. **Auto-defaults to `0` when the implementer OR helper runs `--tier 1` (any backend) and you didn't pass this flag** — see the tier-1 note below `--wrapper-timeout`. |
| `--wrapper-attempts` | `3` | **Max attempts per wrapper call within one iter** (first try + retries). 5s backoff between attempts. First attempt that succeeds (rc=0 AND non-empty output) wins; only counts as an iter-level failure toward `--max-wrapper-failures` if ALL attempts fail. |
| `--wrapper-timeout` | `2400` | **Per-attempt timeout** in seconds (40 min). Each wrapper call wrapped in `timeout $WRAPPER_TIMEOUT`; on timeout SIGTERM is sent, wrapper subtree dies, rc=124 captured, triggers retry. Set `0` to disable. Requires GNU `timeout` (Linux native) or `gtimeout` (macOS: `brew install coreutils`). If neither is found, ralph prints a warning and runs without timeout. **Auto-defaults to `0` when the implementer OR helper runs `--tier 1` (any backend) and you didn't pass this flag** — see the tier-1 note below. |
|  |  | **Tier-1 auto-relax:** every backend's tier 1 is a top-end reasoner at max/xhigh effort (fable, gpt-5.6-sol, gemini-3.1-pro, fugu-ultra, gemma4:31b), and these routinely run past the 2400s timeout on hard tasks (a fugu-ultra impl pass alone is ~55 min). The per-attempt timeout would then keep SIGTERM-ing real progress (rc=124), and those false failures accumulate into a false `--max-wrapper-failures` abort. So when **either role** is `--tier 1` and you haven't set them explicitly, ralph disables BOTH knobs and logs `(auto-relaxed …)` at startup. Tiers 2–5 keep the safety net. Pass either flag explicitly to override the auto-relax (an explicit value always wins). |
| `--completion-cmd` | none | Auto-stop oracle. Shell cmd run in `$CWD` each iter AFTER the implementer + `--between-iters-cmd`. rc=0 stops the loop (helper is skipped when tests pass). rc≠0: stdout+stderr land in `$CWD/.ralph/_LAST_TEST_RAW.log` for the helper to synthesize into `.ralph/LAST_RUN.md`. Helper is NOT a judge in this mode. Archive copy to `$LOG_DIR/iter-NNN.completion.log`. Mutually exclusive with `--completion-cmd-advisory`. |
| `--completion-cmd-advisory` | none | Advisory oracle. Same cmd lifecycle as `--completion-cmd` (raw output to `_LAST_TEST_RAW.log`, archived to `iter-NNN.completion.log`), but rc=0 alone does NOT stop the loop. Helper ALWAYS runs and IS the judge — it gates `status: done` on (1) cmd rc=0 this iter, (2) no regression vs prior iters' archived completion logs, (3) no remaining quality issues. Best-of-both: empirical test grounding + helper quality gate. Mutually exclusive with `--completion-cmd`. Cost ≈ 2× helper-runs every iter (helper not skipped on test pass). |
| `--between-iters-cmd` | none | Shell cmd run in `$CWD` after each implementer call, before the completion check. Failures are logged but do not abort the loop. Output captured to `iter-NNN.between.log`. |
| `--cwd` | `$(pwd)` | Target repo. Both implementer and helper run here. |
| `--log-dir` | `$CWD/.ralph/logs/<ts>-ralph-<backend>-<tier>/` | Per-run dir with `prompt.md`, `review_prompt.md`, `iter-NNN.impl.out`, `iter-NNN.helper.out`, `run.log`. Lives under `.ralph/` so it's gitignored alongside the sticky note + raw-test log. |
| `--notify` | `none` | Pass `telegram` to ping via the `notify` skill on completion/cap. |
| `--detach` | off | Re-exec via `nohup` into the background; return PID and log path. |

## Supported backends

| Backend | Wrapper | Agentic (edits files) |
|---|---|---|
| `claude` | `run-claude` (claude -p with skip-permissions) | yes |
| `gpt` (default) | `run-gpt` (codex exec) | yes |
| `gemini` | `run-gemini` (gemini -p yolo) | yes |
| `oss` | `run-oss` (pi → first-party OSS providers; OpenRouter fall-through) | yes |
| `oss-local` | `run-oss-local` (pi → Ollama at http://localhost:11434/v1; **no cloud fallback**) | yes |

## Per-iter flow

```
Phase A — IMPLEMENTER
  Reads $LOG_DIR/prompt.md (task body + STEP 0)
  STEP 0 tells it to read $CWD/.ralph/LAST_RUN.md first (if present)
  Modifies files in $CWD

Phase B — --between-iters-cmd (optional)
  Runs in $CWD (lint, format, commit, etc). Non-fatal.

Phase C — completion-cmd / completion-cmd-advisory (optional oracle)
  Runs in $CWD. Stdout+stderr → $CWD/.ralph/_LAST_TEST_RAW.log
  Archive copy → $LOG_DIR/iter-NNN.completion.log (read by future iters)
  Mode-dependent:
    auto-stop (--completion-cmd): rc=0 → STOP (helper skipped)
                                  rc≠0 → continue to Phase D
    advisory  (--completion-cmd-advisory): rc=0 does NOT stop alone
                                  Always continue to Phase D — helper judges

Phase D — HELPER (reviewer)
  Reads $LOG_DIR/review_prompt.md (reviewer instructions + task embedded)
  Reads PRIOR ITERS' curated reviews from $LOG_DIR/iter-NNN.helper.out
    to track progression / regression — issues fixed, persisting, or
    re-introduced across iterations
  In cmd modes (auto-stop or advisory):
    Reads $CWD/.ralph/_LAST_TEST_RAW.log (this iter's raw cmd output)
    Reads last 1-2 prior $LOG_DIR/iter-NNN.completion.log files for raw
      regression detection (assertion drops, suite flips, hidden hacks)
  Inspects current state of $CWD
  Writes curated review to $CWD/.ralph/LAST_RUN.md (structured markdown
    with compact `suites: ...` line + per-suite delta vs prior iter)
  MUST NOT edit code files
  In promise-mode and advisory-mode: may write $CWD/.ralph/COMPLETION.yaml
    with `status: done` (advisory gates on tests + quality + regression)

Phase D-snapshot — REVIEW HISTORY
  After helper returns, ralph snapshots $CWD/.ralph/LAST_RUN.md (if newer
  than this iter's sentinel) over $LOG_DIR/iter-NNN.helper.out, replacing
  the wrapper's chat-style stdout with the actual review content. This
  preserves a per-iter history of curated reviews — future iters' helpers
  read these snapshots in Phase D to detect implementer regression /
  progression patterns. Iters where the helper failed to update
  LAST_RUN.md leave the wrapper stdout in helper.out (sparse file =
  honest signal that this iter had no review).

Phase E — completion-yaml check (promise-mode and advisory-mode)
  If $CWD/.ralph/COMPLETION.yaml exists AND contains a line matching
  `^status:[[:space:]]+done[[:space:]]*$` → STOP
  (file is wiped at the start of every iter — verdict cannot carry forward)
  Skipped in auto-stop completion-cmd mode (helper isn't the judge there).
```

## Artifacts per iter

All under `$CWD/.ralph/` (gitignored).

**Live feedback channel** (read/written during each iter):
- `$CWD/.ralph/LAST_RUN.md` — **curated review** written by the helper; read by the next iter's implementer via STEP 0
- `$CWD/.ralph/_LAST_TEST_RAW.log` — raw `--completion-cmd` output; read only by the same-iter helper to synthesize findings
- `$CWD/.ralph/COMPLETION.yaml` — **promise-mode verdict** written by the helper to signal `status: done`; wiped by ralph at the start of every iter so a stale verdict cannot carry forward. Ignored entirely in `--completion-cmd` mode.

**Per-run log dir** `$CWD/.ralph/logs/<ts>-ralph-<backend>-<tier>/` (override with `--log-dir`):
- `prompt.md` — implementer prompt (constant across iters)
- `review_prompt.md` — helper prompt (constant across iters; embeds the absolute log dir path so the helper can read prior iters' review snapshots)
- `run.log` — timestamped event log
- `iter-NNN.impl.out` — implementer's stdout
- `iter-NNN.helper.out` — **per-iter review snapshot.** When the helper updates `.ralph/LAST_RUN.md`, ralph copies that curated review over this file (replacing the wrapper's chat-style stdout). When the helper failed to update LAST_RUN.md, the wrapper stdout is left in place — a sparse / non-review file is an honest "this iter had no review" signal. Future iters' helpers read all prior `iter-NNN.helper.out` files in this dir to detect implementer regression / progression patterns. Verdict (in promise-mode) is in `.ralph/COMPLETION.yaml`, not here.
- `iter-NNN.between.log` — `--between-iters-cmd` output (if used)
- `iter-NNN.completion.log` — `--completion-cmd` output archive (if used)
- `ralph-run.stdout` — only when `--detach` is used

## Usage

Invoke:

```bash
bash ~/.claude/skills/ralph-run/scripts/ralph-run.sh $ARGUMENTS
```

After the loop exits, report:
1. Whether the helper signaled done via `.ralph/COMPLETION.yaml` or `--completion-cmd` rc=0 (exit 0), or max-iterations was hit (exit 1).
2. Final iteration count.
3. Log directory path so the user can inspect `iter-NNN.impl.out` / `iter-NNN.helper.out` artifacts.

## Examples

```bash
# Default — gpt tier 3 for both roles; helper is judge
/ralph-run "Refactor the auth module to use the new API. Done when all auth tests pass."

# Heterogeneous: fast implementer, strong reviewer
/ralph-run "Fix the failing unit tests in src/auth/." \
  --backend gpt --tier 3 \
  --helper-backend claude --helper-tier 2 \
  --between-iters-cmd "bun run lint --fix" \
  --completion-cmd "bun test" \
  --max-iterations 15

# Long prompt from file, telegram-notified background run
/ralph-run --prompt-file ./task.md \
  --backend gpt --tier 2 \
  --helper-backend claude --helper-tier 1 \
  --completion-cmd "bun test && bun run typecheck" \
  --between-iters-cmd "git add -A && git commit -m 'iter' --allow-empty" \
  --detach --notify telegram

# Promise-mode — no test oracle, helper judges completion
# (helper writes .ralph/COMPLETION.yaml with `status: done` to stop)
/ralph-run "Write docstrings for every public function in src/." \
  --backend gemini --tier 3 \
  --helper-backend claude --helper-tier 2

# Advisory mode — best-of-both: tests ground the helper, helper still gates
# on quality (stops only on rc=0 AND no regression AND no remaining issues)
/ralph-run "Build the URL shortener spec'd in spec.md." \
  --backend gpt --tier 3 \
  --helper-backend claude --helper-tier 1 \
  --completion-cmd-advisory "bun test && bun run typecheck && bun run e2e" \
  --max-iterations 25
```

## LAST_RUN.md — the curated sticky note

The helper writes each iter's review using exactly this structure:

```markdown
# Review — iter N

## Implementation summary
(what was done this iter, in the helper's words — 1–5 bullets)

## Trajectory vs prior iters
(present ONLY when prior iter snapshots exist — be empirical, citing
 prior reviews AND any prior raw cmd logs read; up to ~5 bullets across:
 - Fixed this iter: <issue + file:line, now resolved>
 - Persists: <issue still present after N iters; cite earliest iter>
 - Regressed: <issue marked fixed in iter K reappeared in K+M>
   OR <quality regression, e.g. "iter 1 had 117 expect() calls, iter 2
   has 113 — 4 assertions removed without test deletions">
 - Quality concerns despite passing tests: <hack/timeout/skip masking
   the underlying bug, with file:line>)

## Issues found
(bugs, gaps, with file:line references)

## Recommended actions
(specific, actionable items for next iter's implementer)

## Test results
(present only when --completion-cmd or --completion-cmd-advisory is set —
 first line MUST be a compact `suites: ...` summary so future helpers can
 compute deltas at a glance, e.g.
   `suites: api 42/42, data 6/6, cache 7/7, telemetry 8/8, concurrency 4/4, e2e 7/8`
 then specific failures with file:line + assertion message,
 then per-suite delta vs the previous iter when prior iters exist)
```

This is NOT a raw test/build/log dump. The helper synthesizes findings, which means weak implementer models get clear direction instead of having to parse verbose tool output.

The helper is told to read all prior `iter-NNN.helper.out` snapshots in the per-run log dir before producing this iter's review. Those snapshots are the curated reviews from past iters (not raw stdout) — the trajectory section calls out concrete progression / regression so the next iter's implementer knows which fixes are real vs which keep getting reverted.

In cmd modes (auto-stop and advisory) the helper additionally reads the most recent 1–2 `iter-NNN.completion.log` files (raw cmd output archives) to detect quality-of-fix regressions that the synthesized "Test results" line might miss — silent assertion drops, weakened tests, suite removals, hack-induced timeout patterns.

## Role split — strictly enforced by prompt

| | Implementer | Helper |
|---|---|---|
| Reads `prompt.md` | ✅ | ❌ (reads `review_prompt.md`) |
| Reads `.ralph/LAST_RUN.md` | ✅ (its primary input via STEP 0) | ❌ (it writes this file) |
| Reads `.ralph/_LAST_TEST_RAW.log` | ❌ | ✅ (when `--completion-cmd` set) |
| Edits code | ✅ | ❌ **FORBIDDEN** by prompt |
| Writes `.ralph/COMPLETION.yaml` | ❌ (no completion footer in its prompt) | ✅ in promise-mode and advisory-mode; never in auto-stop completion-cmd mode |

The "helper must not edit code" rule is enforced only by the prompt — agentic models could technically still do it, but the review prompt is emphatic about it. If you see the helper writing code, treat it as a bug in the prompt and report it.

## Feedback behavior (always on for `--completion-cmd` mode, and for promise-mode too)

The helper always runs, because the sticky note IS the feedback mechanism and (in promise-mode) the helper is the judge. There is no opt-out. This replaces the old `--no-feedback` flag — the two-model design makes feedback structural, not optional.

**Preflight in `$CWD`** runs unconditionally:
- `git init` if not a repo (plus empty "initial (pre-ralph)" commit for rollback)
- Append canonical ignore set to `.gitignore` (idempotent — existing lines are never duplicated):

  ```
  .ralph/
  node_modules/
  __pycache__/
  *.pyc
  .venv/
  venv/
  .pytest_cache/
  .mypy_cache/
  .ruff_cache/
  target/
  dist/
  build/
  .DS_Store
  ```

  `.ralph/` covers the sticky note, raw-test log, and per-run log dirs under `$CWD/.ralph/logs/`. All ralph machinery, one gitignore entry.

- Create `.ralph/` directory

## Constraints and caveats

- **Prompts are constant across iterations.** Both `prompt.md` and `review_prompt.md` are written once at init time and re-used unchanged. Do not mutate them mid-run.
- **Implementer never signals completion.** Footer removed from its prompt. The helper is the sole judge in promise-mode.
- **Completion is a structured file write, not stdout.** In promise-mode, the helper writes `$CWD/.ralph/COMPLETION.yaml` and ralph reads `^status:[[:space:]]+done[[:space:]]*$` (case-sensitive) on any line. The helper's review prose is never parsed for the verdict — discussing the protocol in the review is harmless.
- **Verdict cannot carry forward.** Ralph wipes `.ralph/COMPLETION.yaml` at the start of every iter. The helper must rewrite the file each iter to maintain a "done" verdict — a one-time write does not stop subsequent iterations.
- **`--completion-promise` flag was removed.** Promise-mode is implied by absence of `--completion-cmd`; there is no tag to customize anymore. Legacy invocations using `--completion-promise TEXT` exit immediately with an error directing the user here.
- **No cost tracking.** `--max-iterations` is the only safety cap. Two models per iter ≈ 2× token cost vs. one-model loops — pick tiers accordingly.
- **No auto-commit built in.** For per-iter commits, use `--between-iters-cmd "git add -A && git commit -m 'iter' --allow-empty"`.
- **`--completion-cmd` suppresses the helper-as-judge protocol.** When set, the helper judges nothing — loop stops purely on cmd rc=0. Helper still runs (to curate the sticky note on failure), but `.ralph/COMPLETION.yaml` is not consulted.
- **`--completion-cmd-advisory` keeps the helper as judge AND runs the cmd.** rc=0 alone does NOT stop the loop — only the helper's `.ralph/COMPLETION.yaml` `status: done` does. Cost ≈ 2× helper-runs every iter (helper not skipped on test pass). Use when "tests pass" is necessary but not sufficient — when you also want the helper to flag silent assertion drops, hacks, or unaddressed quality issues before stopping.
- **Helper-failure window for COMPLETION.yaml verdicts.** Phase E gates the verdict read on `HELPER_OK=1`. Agentic helpers that wrote `.ralph/COMPLETION.yaml` via Write tool then returned empty stdout (rare; flagged as wrapper failure) will have their "done" verdict ignored that iter — acceptable because the file is wiped at the start of the next iter and the helper rewrites it.
- **`--between-iters-cmd` is non-fatal.** A non-zero rc is logged but never aborts the loop — it's a best-effort hook (lint/format/commit). If you need failures to stop the run, put the critical check in `--completion-cmd`.
- **Helper is forbidden from editing code.** This is stated emphatically in the review prompt. Agentic models with file-write tools CAN technically violate this — if observed, file a bug.
- **Helper writes `.ralph/LAST_RUN.md` via its agentic file tools.** If the helper's CLI doesn't actually have file-write tools (rare), the sticky note won't appear and the implementer's STEP 0 will be a no-op next iter.
- **Resilience: wrapper failure is counted and capped.** A wrapper call counts as "failed" if rc ≠ 0 OR its output file is 0 bytes (silent CLI failures where the wrapper returned 0 but produced nothing). Consecutive failures across implementer + helper are tallied; when the count hits `--max-wrapper-failures` the loop aborts (exit 1). A fully-successful iter (both roles produced non-empty output, or implementer succeeded + completion-cmd passed) resets the counter. **Tier-1 caveat:** a tier-1 reasoner (any backend) can legitimately exceed the 2400s per-attempt timeout on a hard task, and each such rc=124 counts as a failure — three in a row would falsely abort a run that's actually progressing. To prevent that, ralph auto-disables both `--wrapper-timeout` and `--max-wrapper-failures` when the implementer OR helper is `--tier 1` and you didn't set them explicitly (see the flags table). The tradeoff: a genuinely wedged tier-1 run rides to `--max-iterations` instead of aborting early — cap it there, or pass explicit values to restore fail-fast. When the implementer fails, the rest of the iter (between-iters, completion-cmd, helper) is skipped — there's no useful code to review. Pair with `--iter-delay` (recommended `5`–`15` s) to absorb transient provider hiccups, especially on `oss`/pi where CLI session state and OpenRouter connection pools can go stale under back-to-back invocations.
- **Review history grows linearly with iter count.** The helper reads every prior `iter-NNN.helper.out` snapshot to detect regression / progression. By iter 20 that's ~19 prior reviews on top of the task prompt and source tree. Small-tier helpers (tier 3 and below) may compress poorly under that load on long runs; if you expect more than ~15 iters and care about review quality, pair a tier-3 implementer with a stronger helper (`--helper-tier 2` or `--helper-tier 1`) so the reviewer has the headroom to actually use the trajectory data.
- **Snapshot decoupled from wrapper success.** The post-helper snapshot of `.ralph/LAST_RUN.md` to `iter-NNN.helper.out` runs independently of `wrapper_ok` — agentic helpers can write the review via their Write tool then exit with empty stdout (which `wrapper_ok` flags as failure). Filesystem state is the truth: if `LAST_RUN.md` is non-empty AND newer than this iter's sentinel, the snapshot fires regardless of stdout. Iters where `LAST_RUN.md` was not touched leave the wrapper's chat-style stdout in `iter-NNN.helper.out`, signaling "no review this iter" honestly to future readers.
