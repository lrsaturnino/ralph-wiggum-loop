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

## Requirements — backend wrappers (not included)

The script does not call model CLIs directly. It invokes per-backend wrapper scripts that you must provide, resolved relative to the skill's location at `~/.claude/bin/`:

```
~/.claude/bin/run-claude
~/.claude/bin/run-gpt
~/.claude/bin/run-gemini
~/.claude/bin/run-oss
~/.claude/bin/run-oss-local
```

Only the wrappers for the backends you actually pass via `--backend` / `--helper-backend` need to exist.

The wrapper contract:

```
run-<backend> <prompt-file> <output-file> --tier <heavy|lite|tiny>
```

- Invoked with the working directory set to the target repo (`--cwd`).
- Must run the model **agentically** (able to read and edit files in the working directory) with the contents of `<prompt-file>` as the prompt — e.g. `claude -p` with permissions skipped, `codex exec`, `gemini -p` in yolo mode.
- Must write the model's final output to `<output-file>` and exit 0 on success. Exit code 0 with an empty output file is treated as a failure.

Optional integrations, skipped gracefully when absent:

- `~/.claude/models.env` — sourced if present to resolve canonical model names (variables like `CLAUDE_HEAVY_MODEL`, `GPT_TINY_MODEL`) for run logs.
- `~/.claude/skills/notify/scripts/send.py` — a Telegram notifier invoked on completion when `--notify telegram` is passed.

## Usage

```bash
# Default — gpt tiny for both roles; helper judges completion
bash ~/.claude/skills/ralph-run/scripts/ralph-run.sh \
  "Refactor the auth module to use the new API. Done when all auth tests pass."

# Fast implementer, strong reviewer, test oracle with quality gate
bash ~/.claude/skills/ralph-run/scripts/ralph-run.sh \
  "Build the URL shortener spec'd in spec.md." \
  --backend gpt --tier tiny \
  --helper-backend claude --helper-tier heavy \
  --completion-cmd-advisory "bun test && bun run typecheck" \
  --max-iterations 25
```

Inside Claude Code, the skill is invoked as `/ralph-run`.

## Credits

The technique is Geoffrey Huntley's [Ralph Wiggum pattern](https://ghuntley.com/ralph/). This implementation adds the two-model implementer/reviewer split and the three completion modes.
