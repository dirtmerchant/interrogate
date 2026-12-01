# Adapters

`bin/interrogate` doesn't start model sessions itself. An **adapter** does. The runner pins the commit, measures it, decides which steps run, writes `run.json`, and runs the checks. The adapter runs one step in a fresh session and reports what happened.

Two adapters ship with 0.1.0:

| | `claude_cli` (default) | `command` |
| :- | :- | :- |
| Starts | `claude -p` with this plugin's skills | any agent CLI you configure |
| Runs in | the target's working tree | a new detached `git worktree` at the pinned commit, one per step |
| Write sandbox | **enforced**: Claude Code permission rules allow writes only under the notes directory | **detected**: after the step, any change outside the notes fails the step and isn't copied back |
| Subagents | yes (`boundaries` fans out natively) | declared in the config, default no |
| Provider | detected from Claude Code's settings and env, cross-checked with what the session reports | declared in the config, **not verified** |
| `--require-provider` | supported | refused: the runner can't see where the agent sends code |
| Tested | against a real model (orient to hotspots, small fixtures), and against a fake `claude` in `tests/` | **only against the fake agent in `tests/`**. No real non-Claude agent has been run through it yet |

## Running steps with each adapter

```bash
# Claude Code, as before. These are equivalent:
bin/interrogate ~/src/svc
bin/interrogate run --adapter claude_cli ~/src/svc

# Any agent CLI, described by a config file
bin/interrogate --adapter command --adapter-config ~/agents/my-agent.json ~/src/svc

# Re-run one step (replaces its notes)
bin/interrogate step boundaries --adapter command --adapter-config ~/agents/my-agent.json ~/src/svc

# Re-check the notes against the pinned commit, with no model
bin/interrogate check ~/src/svc
```

Run a different adapter in its own `--run-dir` if you want to compare it with a Claude run of the same commit using `bin/compare-runs`. `run.json` records the adapter per invocation and per step. Resuming one run directory with a different adapter works, but the record then mixes the two.

## The `command` adapter config

```json
{
  "name": "my-agent",
  "command": ["my-agent", "exec", "--model", "{model}", "--prompt-file", "{prompt_file}"],
  "prompt_on_stdin": false,
  "model": "model-id",
  "provider": {"name": "example", "endpoint_host": "api.example.com", "region": "us-east-1"},
  "capabilities": {"filesystem_tools": true, "shell_tools": true, "parallel_subagents": false, "max_context_tokens": 200000},
  "healthcheck": ["my-agent", "--version"],
  "required_env": ["EXAMPLE_API_KEY"]
}
```

| Field | Required | Meaning |
| :- | :- | :- |
| `command` | yes | argv to run in the step's worktree. Placeholders: `{prompt_file}`, `{system_file}`, `{model}`, `{effort}`, `{workdir}`. |
| `prompt_on_stdin` | no (default `true`) | Send the prompt on stdin. Set `false` if the command reads `{prompt_file}`. |
| `model` | no | Model to request. `--model` overrides it. Recorded as `model_requested`. |
| `provider` | no | Where you say the agent sends code. Recorded as declared, never as detected. |
| `capabilities` | no | Overrides for `filesystem_tools`, `shell_tools`, `parallel_subagents`, and `max_context_tokens`. `write_sandbox` and `runs_in` are fixed for this adapter. |
| `healthcheck` | no | argv run before the first step. It must not start a session. Its first output line is recorded as the version. |
| `required_env` | no | Variables that must be set. Only whether each is set is checked; values are never read. |

The agent's environment includes `INTERROGATE_STEP`, `INTERROGATE_PART` (for example `worker 1/3`), `INTERROGATE_COMMIT` (the pinned SHA), `INTERROGATE_NOTES_DIR`, `INTERROGATE_PROMPT_FILE`, `INTERROGATE_SYSTEM_PROMPT_FILE`, `INTERROGATE_MODEL`, and `INTERROGATE_USAGE_FILE`.

**Model and tokens.** The runner records only what it can see. If the agent, or a wrapper script around it, writes JSON like `{"model": "...", "input_tokens": 0, "output_tokens": 0, "cache_read_tokens": 0, "cost_usd": 0, "session_id": "..."}` to `$INTERROGATE_USAGE_FILE`, those values are recorded with `model_source: "reported by the agent"`. Otherwise `model` is `"unknown"` and token counts are `null`. The configured model is never recorded as the model used.

**The prompt.** Agents other than Claude Code can't load plugin skills, so the runner renders `skills/<step>/SKILL.md` the way Claude Code expands it: frontmatter removed, `$ARGUMENTS` replaced. It puts the session notes in front (unattended-run rules, citation form, pinned commit, and earlier notes labeled as leads), because generic CLIs have no separate system prompt. The skills still say things like "run `/clear`" at the end. A non-Claude agent can ignore that.

**What isolation covers, and what it doesn't.** Each step gets a new process and a new worktree. The worktree holds the code at the pinned commit plus a copy of the notes directory without the runner's records. So nothing an earlier step wrote outside the notes is visible, and neither are uncommitted or untracked files in your checkout. After the step, `git status --ignored` in the worktree lists every changed file outside the notes. Any such file fails the step, and only new or changed notes are copied back. This **detects** writes inside the worktree; it doesn't **prevent** them. An agent that writes to an absolute path, to `$HOME`, or to the network is outside what the runner can see. The runner also compares `git status` of your checkout before and after each step, for every adapter, and stops on a new change outside the notes. Run untrusted agents in a container or VM.

## Boundaries without subagents

The `boundaries` skill tells the session to start one subagent per top-level package. When the adapter's `parallel_subagents` is `false`, or you pass `--no-subagents`, the runner does the fan-out itself:

1. It takes the modules from `metrics/files.tsv`: top-level directories of measured code, descending while there's only one (so `src/app/{api,db}` gives `src/app/api` and `src/app/db`). It splits them into at most `--max-workers` groups (default 6).
2. It runs one fresh session per group, **sequentially**, with `prompts/boundaries-worker.md`. Each writes `<run-dir>/boundaries.parts/NN.md`.
3. It runs the normal `boundaries` step, with a note (`prompts/boundaries-combine.md`) telling it to use those reports in place of subagents. For `claude_cli` it also denies the `Agent` and `Task` tools.

Each worker is recorded in `run.json` as a `boundaries` step entry with `part: "worker i/n"` and its `modules`. The combining session's entry has `fan_out: "separate sessions"`. With subagents available it is `"subagents available to the session"`: whether the session used them is `subagents_spawned`, and on a small repository it may not. Worker reports aren't checked by `check-citations`: only the combined `03-boundaries.md` is, along with `check-edges`. The module split is a heuristic, and a step that would have grouped the modules differently can't.

## The contract

An adapter is `lib/adapters/<name>.sh`, sourced by the runner, defining:

| Function | Does |
| :- | :- |
| `adapter_name` | prints the name |
| `adapter_capabilities` | prints JSON: `filesystem_tools`, `shell_tools`, `parallel_subagents` (bools), `write_sandbox` (`enforced` or `detected`), `runs_in` (`target` or `worktree`), `max_context_tokens` (number or `null`) |
| `adapter_detect_provider` | sets `PROVIDER_JSON` and `P_ID` without starting a session or reading code |
| `adapter_require_provider NAME` | returns 0 if the run may send code to `NAME`, else explains on stderr |
| `adapter_healthcheck` | checks the run can start (binary, config, variables); sets `ADAPTER_VERSION`; explains failures on stderr |
| `adapter_dry_run REQUEST` | prints what it would run |
| `adapter_run_step REQUEST RESULT` | runs one step in a new session; writes `RESULT` |

`load_adapter` (in `lib/adapter.sh`) refuses an adapter that is missing a function, reports invalid capabilities, or redefines one of the runner's own functions.

**Request** (JSON file): `step`, `part`, `commit` (the full pinned SHA), `target_dir`, `repo_root`, `repo_prefix`, `notes_dir`, `slash_command` (for adapters that load plugin skills, else `null`), `prompt_file` (the rendered instructions), `system_prompt`, `allow`, `deny` (Claude Code permission rules), `model`, `effort`, `trust_project`, `architecture_md_writable`, `plugin_root`, `work_dir` (temporary, removed at exit), `log_file`.

**Result** (JSON file): `exit_status`, `is_error`, `started_at`, `ended_at`, `duration_ms`, `session_id`, `model_requested`, `model`, `model_source`, `tokens` (`input`, `output`, `cache_read`, `cache_creation`, `source`; `null` when unknown), `cost_usd`, `provider_reported`, `provider_mismatch`, `result_text`, `log_file`, `writes_outside_notes` (paths), plus any adapter-specific fields. They are recorded in the step's `run.json` entry.

`adapter_run_step` returns non-zero only if it couldn't run at all. A session that ran and failed is `exit_status` in the result. The runner, not the adapter, hashes outputs, runs the checks, and decides whether to continue.

## `run.json` fields added for adapters

`run.json` is still `schema_version: 1`. The additions are additive, so older records still resume, and `--verify` and `compare-runs` read both.

| Requested name | Where it is in `run.json` |
| :- | :- |
| `run_id` | `run_id` (added to older records on their next invocation) |
| `interrogate_version` | `interrogate_version`, and per invocation `plugin.version` |
| `repo.path` | `target.path` |
| `repo.commit_sha` | `target.commit` (full SHA, resolved once at the start) |
| `repo.dirty_worktree` | `target.dirty_at_start`, and per invocation `target_state.dirty_paths` |
| measurements checksum | `measurements.outputs[].sha256`, and `measurements.measure_sha256` (the `bin/measure` script) |
| adapter | per invocation `adapter` (`name`, `version`, `capabilities`, `config_sha256`); per step `adapter` |
| model | per step `model_requested`, `model`, `model_source` |
| provider / region | per invocation `provider` (detected for `claude_cli`, declared for `command`) |
| prompt hash | per step `prompt.sha256` (rendered instructions), `prompt.system_prompt_sha256`, `skill_sha256` |
| timestamps | per step `started_at`, `ended_at`, `duration_ms` |
| tokens | per step `tokens` |
| output note path | per step `outputs[]` (path and SHA-256 of every file written) |
| check results | per step `citations` and `edges`; all checks in `citation_checks[]` and `edge_checks[]`; `flagged_checks[]` under `--check-policy warn` |
| logs | per step `log` (path and hash) with `--keep-logs`, otherwise `null` |

`run.json` is **unsigned**. It records what the runner did and catches accidental drift: `--verify` reports any recorded file whose hash no longer matches. It doesn't protect against deliberate tampering, because anyone who can edit a notes file can also edit the hash recorded for it.
