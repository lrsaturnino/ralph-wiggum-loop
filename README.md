# ralph-wiggum-loop

A headless [Ralph Wiggum](https://ghuntley.com/ralph/)-style iterative AI loop that runs across any agentic model CLI — Claude, GPT/Codex, Gemini, or OSS models. Same prompt, fresh model invocation each iteration, self-reference via the filesystem and git.

This is a [Claude Code skill](https://docs.anthropic.com/en/docs/claude-code/skills), but the runner is a plain bash script and can be invoked directly without Claude Code.

## How it works

Each iteration splits into two roles:

- **Implementer** writes code. It reads the task prompt, which directs it to first read `.ralph/LAST_RUN.md` — the curated review left by the previous iteration's helper. It never judges completion.
- **Helper** reviews the implementation after each iteration and writes a structured review to `.ralph/LAST_RUN.md`: implementation summary, trajectory versus prior iterations (fixed / persisting / regressed issues), issues found with file:line references, and recommended actions. That review is the next iteration's primary input.

The two roles can run on different providers and tiers — for example a fast, cheap implementer paired with a stronger reviewer.

Three completion modes:

| Mode | Trigger | Stop condition |
|---|---|---|
| promise | no oracle flag | helper writes `.ralph/COMPLETION.yaml` with `status: done` |
| auto-stop | `--completion-cmd SHELL` | the command exits 0 |
| advisory | `--completion-cmd-advisory SHELL` | helper writes `status: done`, gated on tests passing AND no quality regression |

Advisory mode is the best of both: a test command grounds the helper empirically, but the helper can keep the loop going past green tests if it spots silent assertion drops, hacks masking failures, or unaddressed issues.

See [SKILL.md](SKILL.md) for the full specification — per-iteration flow, artifacts, resilience behavior (retries, timeouts, failure caps), and all flags.

## Install

As a Claude Code skill:

```bash
git clone https://github.com/lrsaturnino/ralph-wiggum-loop ~/.claude/skills/ralph-run
```

## Backend wrappers (not included)

The runner never calls a model CLI directly. Every model invocation — implementer and helper alike — goes through a per-backend wrapper script. The wrappers are not part of this repo on purpose: they are thin, environment-specific adapters where auth method, model ids, subscriptions, and CLI flags differ per machine, while the loop logic in `ralph-run.sh` stays vendor-neutral. You write a wrapper once for each backend you use; the loop never needs to know which vendor CLI sits behind a backend name.

A wrapper's whole job is: take a prompt file, run one non-interactive **agentic** model session in the current working directory, leave the model's final response in an output file, and exit with a meaningful code.

### Where they live

Paths are resolved relative to the skill's install location: the script climbs three directories up from `scripts/` and looks in `bin/`. Installed at `~/.claude/skills/ralph-run`, that means:

```
~/.claude/bin/run-claude
~/.claude/bin/run-gpt
~/.claude/bin/run-gemini
~/.claude/bin/run-oss
~/.claude/bin/run-oss-local
```

Only the wrappers for backends you actually pass via `--backend` / `--helper-backend` need to exist. The runner checks they are executable at startup and exits with a clear error otherwise.

### Input — how the runner invokes a wrapper

For every model call the runner executes, with the working directory set to the target repo (`--cwd`):

```
run-<backend> <prompt-file> <output-file> --tier <1|2|3|4|5>
```

| Input | Meaning |
|---|---|
| working directory | the target repo; the model's file edits happen here |
| `<prompt-file>` | absolute path to the prompt (`prompt.md` for the implementer, `review_prompt.md` for the helper); read-only, constant across iterations |
| `<output-file>` | absolute path the wrapper must write the model's final response to (`iter-NNN.impl.out` / `iter-NNN.helper.out` in the run's log dir) |
| `--tier` | capability tier, `1` (strongest) through `5` (smallest); the wrapper maps it to a concrete model id |
| environment | inherited from the runner; reference wrappers also source `~/.claude/models.env` for model ids |

The runner wraps each call in GNU `timeout` when `--wrapper-timeout` is active, so a hung wrapper receives SIGTERM and surfaces as exit 124.

**Tier-1 auto-relax:** when either role runs `--tier 1` and you didn't pass `--wrapper-timeout` / `--max-wrapper-failures` explicitly, both auto-default to `0` (disabled) — every backend's tier 1 is a top-end reasoner that routinely runs past the default per-attempt timeout on hard tasks, so the timeout would keep SIGTERM-ing real progress and the resulting false failures would accumulate into a false abort. Tiers 2–5 keep the safety net; an explicit value always wins.

### Output — what the runner expects back

| Channel | Contract |
|---|---|
| `<output-file>` | the model's final response text. Must be non-empty on success — exit 0 with a 0-byte output file is treated as a failure |
| exit code | 0 = success, non-zero = failure. Pass the underlying CLI's exit code through; don't mask it. Reference wrappers use 2 for usage/config errors and 127 for a missing CLI; 124 is reserved for the runner's timeout |
| stderr | leave it alone. Diagnostics (rate limits, auth failures, HTTP errors) must flow to the caller so they land in the runner's logs and are debuggable |
| side effects | all real work — the implementer's code edits, the helper's `.ralph/LAST_RUN.md` and `.ralph/COMPLETION.yaml` writes — happens through the model's own file tools inside the session, not through the wrapper |

On failure (non-zero exit or empty output) the runner retries the call up to `--wrapper-attempts` times with a 5-second backoff, and counts consecutive fully-failed calls toward `--max-wrapper-failures`.

This contract implies two hard requirements for whatever CLI the wrapper drives:

1. **Fully unattended** — no confirmation prompts, no pagers, no first-run trust dialogs. Permission/sandbox bypass flags must be set by the wrapper.
2. **Agentic** — the model must have file read/write and shell tools operating on the working directory. A chat-only invocation can't implement anything, and a helper without a write tool can't leave the review the next iteration depends on.

### Tier resolution and models.env

The reference wrappers source `~/.claude/models.env`, a file of conditional assignments (`VAR="${VAR:-default}"`) so anything already in the environment wins. Tiers form a per-family capability ladder: `1` (strongest, most expensive) through `5` (smallest, cheapest). Tier resolution ladder, highest first: `--tier` flag, then a backend-specific env override (`CLAUDE_TIER`, `GPT_TIER`, `GEMINI_TIER`, `OSS_TIER`, `OSS_LOCAL_TIER`, each holding `1`–`5`), then `DEFAULT_TIER`, then `1`.

The resolved tier selects a model id from a variable named `<BACKEND>_TIER<N>_MODEL` — backend uppercased, dashes to underscores: `CLAUDE_TIER1_MODEL`, `GPT_TIER3_MODEL`, `GEMINI_TIER2_MODEL`, `OSS_TIER1_MODEL`, `OSS_LOCAL_TIER3_MODEL`, and so on. Wrappers fail loudly if the selected variable is unset rather than silently substituting a default. The runner itself reads the same variables (when `models.env` exists) only to log which concrete model each role resolved to.

### What each reference wrapper does

These are descriptions of the private reference implementations — enough to rebuild equivalents for your own environment.

**run-claude** — drives the `claude` CLI in print mode (`-p`) with `--dangerously-skip-permissions`, the tier's model pinned via `--model`, optional per-tier reasoning effort (`CLAUDE_TIER<N>_EFFORT`, default `max`), and `--output-format text` with stdout redirected to the output file. It unsets `ANTHROPIC_API_KEY` (and `CLAUDECODE`) before invoking so the CLI authenticates through its own OAuth session — an inherited key from a parent Claude Code session would otherwise override OAuth and fail when stale.

**run-gpt** — drives `codex exec` with `--dangerously-bypass-approvals-and-sandbox` (the single official flag for fully unattended runs — combining `--sandbox` with `--full-auto` silently clamps back to workspace-write) and `--skip-git-repo-check`. Reasoning effort is set via a config override (`GPT_REASONING_EFFORT`, default `xhigh`). The prompt is fed on stdin; codex writes the response to the output file itself via `-o`, so the wrapper discards stdout (progress chatter).

**run-gemini** — drives the `gemini` CLI with `--approval-mode=yolo` and `--skip-trust`, `--output-format text`, stdout redirected to the output file. Because gemini restricts file reads to the working directory by default, the wrapper extends the workspace allowlist to `$HOME` via `--include-directories` (overridable with `GEMINI_INCLUDE_DIRS`) so prompts referencing paths outside the repo still work.

**run-oss** — the most involved wrapper: drives open-weight models through [pi (pi-coding-agent)](https://github.com/badlogic/pi-mono), which supplies the agentic tool set (`read,bash,edit,write,grep,find,ls` by default, narrowable via `--tools` or `PI_TOOLS`). Two small registries map a canonical model id to its provider family and OpenRouter slug, and the family to its first-party endpoint, auth env var, and API dialect. Routing: the official first-party API when its key is present, else OpenRouter (with a stderr warning); `OSS_FORCE_OPENROUTER=1` forces OpenRouter. On an official-route runtime failure it makes exactly one sequential fall-through attempt via OpenRouter (`OSS_SOFT_FALLBACK`, default on) — a single extra attempt, not a retry loop. It runs pi in JSONL streaming mode rather than plain text for two reasons: reasoning models that work exclusively through tool calls emit no content tokens (text mode would leave the output file empty despite real work), and pi swallows provider errors by exiting 0 — the wrapper inspects the stream's final `stopReason` and forces a non-zero exit when the session errored without landing any write/edit tool call, while keeping success if file writes happened before the error (the work is already on disk).

**run-oss-local** — a deliberately minimal sibling of run-oss: pi pointed at a local Ollama daemon (`http://localhost:11434/v1`), with **no cloud fallback by design** — if the local route fails, it fails. Before invoking, it preflights that the daemon responds and that the requested model tag is actually present, failing fast with a clear message instead of a mid-stream HTTP error. Ollama ignores auth headers, but pi refuses to dispatch with an empty API key, so the wrapper exports a placeholder. Same JSONL error detection as run-oss.

## Optional integration

`~/.claude/skills/notify/scripts/send.py` — a Telegram notifier invoked on completion when `--notify telegram` is passed. Skipped gracefully when absent. Not included in this repo; any script that takes a message string as its first argument can stand in.

## Usage

```bash
# Default — gpt tier 3 for both roles; helper judges completion
bash ~/.claude/skills/ralph-run/scripts/ralph-run.sh \
  "Refactor the auth module to use the new API. Done when all auth tests pass."

# Fast implementer, strong reviewer, test oracle with quality gate
bash ~/.claude/skills/ralph-run/scripts/ralph-run.sh \
  "Build the URL shortener spec'd in spec.md." \
  --backend gpt --tier 3 \
  --helper-backend claude --helper-tier 1 \
  --completion-cmd-advisory "bun test && bun run typecheck" \
  --max-iterations 25
```

Inside Claude Code, the skill is invoked as `/ralph-run`.

## Credits

The technique is Geoffrey Huntley's [Ralph Wiggum pattern](https://ghuntley.com/ralph/). This implementation adds the two-model implementer/reviewer split and the three completion modes.
