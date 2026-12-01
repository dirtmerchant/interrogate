# Adapter: any agent CLI, run as a configured command. Sourced by
# bin/interrogate.
#
# Use it for an agent that is not Claude Code: anything that takes a prompt
# (on stdin or as a file), works in its current directory with its own file
# and shell tools, and writes files. The runner can't sandbox such a tool the
# way it sandboxes Claude Code, so this adapter isolates it instead:
#
#   - Each step runs in a new detached git worktree at the pinned commit,
#     created for that step and removed after it. The agent sees the code as
#     committed, plus a copy of the notes directory (notes from earlier
#     steps and the metrics), and nothing an earlier step left elsewhere.
#   - Each step is a new process. Nothing but the notes files carries over.
#   - After the step, the adapter lists every file the agent changed outside
#     the notes directory (git status, including ignored files). Any such
#     write fails the step. Writes are detected after the fact, not prevented,
#     so a tool that writes outside the worktree (an absolute path, $HOME) is
#     not caught here; the runner's hash checks on its own records still are.
#   - Only notes files that are new or changed are copied back to the target.
#     The runner's records (run.json, citations.json, edges.json, metrics/)
#     are never copied back; a change to them in the worktree is reported as
#     a write outside the notes.
#
# Configuration is a JSON file, given with --adapter-config or
# $INTERROGATE_ADAPTER_CONFIG. See docs/adapters.md for every field. In short:
#
#   {
#     "name": "my-agent",
#     "command": ["my-agent", "run", "--model", "{model}", "--prompt-file", "{prompt_file}"],
#     "prompt_on_stdin": false,
#     "model": "model-id",
#     "provider": {"name": "example", "endpoint_host": "api.example.com", "region": null},
#     "capabilities": {"parallel_subagents": false, "max_context_tokens": 200000},
#     "healthcheck": ["my-agent", "--version"],
#     "required_env": ["EXAMPLE_API_KEY"]
#   }
#
# Bash 3.2 compatible. Needs git (2.5 or later, for worktrees) and jq.

COMMAND_ADAPTER_CONFIG="${ADAPTER_CONFIG:-${INTERROGATE_ADAPTER_CONFIG:-}}"

adapter_name() { echo command; }

# Print the validated config as compact JSON, or explain on stderr and fail.
command_config() {
  local f="$COMMAND_ADAPTER_CONFIG"
  if [ -z "$f" ]; then
    echo "the command adapter needs a config file: pass --adapter-config FILE or set INTERROGATE_ADAPTER_CONFIG (see docs/adapters.md)" >&2
    return 2
  fi
  [ -f "$f" ] || { echo "adapter config $f does not exist" >&2; return 2; }
  jq -e . "$f" >/dev/null 2>&1 || { echo "adapter config $f is not valid JSON" >&2; return 2; }
  local problem
  problem="$(jq -r '
    [ (if (.command | type) != "array" or (.command | length) == 0 or any(.command[]; type != "string")
         then "\"command\" must be a non-empty array of strings" else empty end),
      (if has("prompt_on_stdin") and (.prompt_on_stdin | type) != "boolean" then "\"prompt_on_stdin\" must be true or false" else empty end),
      (if has("model") and .model != null and (.model | type) != "string" then "\"model\" must be a string or null" else empty end),
      (if has("healthcheck") and ((.healthcheck | type) != "array" or any(.healthcheck[]; type != "string")) then "\"healthcheck\" must be an array of strings" else empty end),
      (if has("required_env") and ((.required_env | type) != "array" or any(.required_env[]; type != "string" or test("^[A-Za-z_][A-Za-z0-9_]*$") | not)) then "\"required_env\" must be an array of variable names" else empty end),
      (if has("capabilities") and (.capabilities | type) != "object" then "\"capabilities\" must be an object" else empty end),
      (.capabilities // {} | to_entries[]
         | if (.key == "filesystem_tools" or .key == "shell_tools" or .key == "parallel_subagents") then
             (if (.value | type) != "boolean" then "capabilities.\(.key) must be true or false" else empty end)
           elif .key == "max_context_tokens" then
             (if .value != null and (.value | type) != "number" then "capabilities.max_context_tokens must be a number or null" else empty end)
           else "capabilities.\(.key) is not a known capability (write_sandbox and runs_in are fixed for this adapter)" end)
    ] | join("; ")' "$f")"
  [ -z "$problem" ] || { echo "adapter config $f: $problem" >&2; return 2; }
  jq -c . "$f"
}

adapter_capabilities() {
  local cfg
  cfg="$(command_config)" || return 2
  jq -c '{filesystem_tools: true, shell_tools: true, parallel_subagents: false, max_context_tokens: null}
         + (.capabilities // {}) + {write_sandbox: "detected", runs_in: "worktree"}' <<<"$cfg"
}

adapter_detect_provider() {
  local cfg
  cfg="$(command_config)" || exit 2
  P_ID="$(jq -r '.provider.name // "unknown"' <<<"$cfg")"
  P_INCOMPLETE=1
  PROVIDER_JSON="$(jq -c --arg src "$COMMAND_ADAPTER_CONFIG" '{
      detected: (.provider.name // "unknown"),
      variant: (.provider.variant // null),
      unknown_reason: (if .provider.name then null else "the adapter config does not declare a provider" end),
      endpoint_host: (.provider.endpoint_host // null),
      endpoint_source: (if .provider.endpoint_host then "declared in the adapter config" else null end),
      region: (.provider.region // null),
      region_source: (if .provider.region then "declared in the adapter config" else null end),
      method: "declared in the adapter config; not detected or verified by the runner",
      sources_read: [$src],
      sources_not_read: ["the agent'"'"'s own configuration, which the runner cannot see"],
      detection_complete: false,
      notes: ["The provider was declared, not detected: the runner cannot see where this agent sends code."],
      required: null
    }' <<<"$cfg")"
}

adapter_require_provider() {
  echo "--require-provider $1: the command adapter cannot verify where the agent sends code, only record what its config declares ($P_ID). Refusing to start: no session was started and no code was read." >&2
  return 1
}

adapter_healthcheck() {
  local cfg bin v missing="" out
  ADAPTER_VERSION="unknown"
  cfg="$(command_config)" || return 2
  bin="$(jq -r '.command[0]' <<<"$cfg")"
  command -v "$bin" >/dev/null 2>&1 || { echo "the command adapter's program '$bin' is not on PATH ($COMMAND_ADAPTER_CONFIG)" >&2; return 127; }
  # Only whether each variable is set is checked. Values are never read.
  for v in $(jq -r '(.required_env // [])[]' <<<"$cfg"); do
    [ -n "${!v:-}" ] || missing="$missing $v"
  done
  [ -z "$missing" ] || { echo "the command adapter needs these environment variables, which are not set:$missing" >&2; return 2; }
  if jq -e '.healthcheck' <<<"$cfg" >/dev/null; then
    local hc=()
    while IFS= read -r v; do hc+=("$v"); done < <(jq -r '.healthcheck[]' <<<"$cfg")
    if ! out="$("${hc[@]}" </dev/null 2>&1)"; then
      echo "the command adapter's healthcheck failed: $(printf '%q ' "${hc[@]}")" >&2
      printf '%s\n' "$out" | head -n 5 | sed 's/^/  /' >&2
      return 2
    fi
    ADAPTER_VERSION="$(printf '%s\n' "$out" | head -n1)"
  fi
  ADAPTER_VERSION="$(jq -r '.name // "command"' <<<"$cfg") ${ADAPTER_VERSION}"
  command -v git >/dev/null 2>&1 || { echo "the command adapter needs git for its per-step worktree" >&2; return 127; }
}

# Fill COMMAND_ARGV from the config, replacing {prompt_file}, {system_file},
# {model}, {effort}, and {workdir} in each argument.
command_argv() {
  local cfg="$1" pf="$2" sf="$3" model="$4" effort="$5" wd="$6" a
  COMMAND_ARGV=()
  while IFS= read -r a; do
    a="${a//\{prompt_file\}/$pf}"; a="${a//\{system_file\}/$sf}"
    a="${a//\{model\}/$model}"; a="${a//\{effort\}/$effort}"; a="${a//\{workdir\}/$wd}"
    COMMAND_ARGV+=("$a")
  done < <(jq -r '.command[]' <<<"$cfg")
}

adapter_dry_run() {
  local req="$1" cfg model
  cfg="$(command_config)" || return 2
  model="$(jq -r --argjson c "$cfg" '.model // $c.model // ""' "$req")"
  command_argv "$cfg" "<prompt file>" "<system prompt file>" "$model" "$(jq -r '.effort // ""' "$req")" "<worktree at ${COMMIT_FOR_DRY_RUN:-the pinned commit}>"
  printf '+ (in a fresh worktree at the pinned commit)'; printf ' %q' "${COMMAND_ARGV[@]}"
  if jq -e '.prompt_on_stdin != false' <<<"$cfg" >/dev/null; then printf ' < <prompt file>'; fi
  printf '\n'
}

# Hash every file under a directory, as "relative-path<TAB>sha256" lines.
command_hash_tree() {
  local d="$1"
  [ -d "$d" ] || return 0
  (cd "$d" && find . -type f -print | sed 's#^\./##' | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s\t%s\n' "$f" "$(sha256_file "$f")"
  done)
}

adapter_run_step() {
  local req="$1" out="$2" cfg tmp wt wd notes target root prefix commit model effort arch_ok log usage
  local started ended rc=0 outside='[]' usage_json='{}' usage_note="" n stdin_mode
  cfg="$(command_config)" || return 2
  notes="$(jq -r '.notes_dir' "$req")"
  target="$(jq -r '.target_dir' "$req")"
  root="$(jq -r '.repo_root' "$req")"
  prefix="$(jq -r '.repo_prefix // ""' "$req")"
  commit="$(jq -r '.commit' "$req")"
  model="$(jq -r --argjson c "$cfg" '.model // $c.model // ""' "$req")"
  effort="$(jq -r '.effort // ""' "$req")"
  arch_ok="$(jq -r '.architecture_md_writable' "$req")"
  log="$(jq -r '.log_file' "$req")"

  tmp="$(mktemp -d "$(jq -r '.work_dir' "$req")/command.XXXXXX")"
  wt="$tmp/worktree"
  usage="$tmp/usage.json"
  if ! git -C "$root" worktree add --detach --quiet "$wt" "$commit" >"$tmp/wt.err" 2>&1; then
    echo "command adapter: could not create a worktree at ${commit:0:12}:" >&2
    sed 's/^/  /' "$tmp/wt.err" >&2
    return 1
  fi
  wd="$wt/${prefix%/}"; wd="${wd%/}"

  # The notes directory, minus the runner's records. Metrics are copied so
  # the agent can cite them; any change to them is caught below.
  mkdir -p "$wd/$notes"
  if [ -d "$target/$notes" ]; then
    cp -Rp "$target/$notes/." "$wd/$notes/"
    rm -f "$wd/$notes/run.json" "$wd/$notes/citations.json" "$wd/$notes/edges.json"
    rm -rf "$wd/$notes/logs"
  fi
  command_hash_tree "$wd/$notes/metrics" > "$tmp/metrics.before"

  # The prompt: the run notes first (generic agents have no separate system
  # prompt), then the step instructions.
  jq -r '.system_prompt' "$req" > "$tmp/system.md"
  { cat "$tmp/system.md"; printf '\n---\n\n'; cat "$(jq -r '.prompt_file' "$req")"; } > "$tmp/prompt.md"
  command_argv "$cfg" "$tmp/prompt.md" "$tmp/system.md" "$model" "$effort" "$wd"
  stdin_mode="$(jq -r 'if .prompt_on_stdin == false then "none" else "prompt" end' <<<"$cfg")"

  started="$(now_utc)"
  set +e
  (
    cd "$wd" || exit 1
    export INTERROGATE_STEP INTERROGATE_PART INTERROGATE_COMMIT INTERROGATE_NOTES_DIR INTERROGATE_PROMPT_FILE INTERROGATE_SYSTEM_PROMPT_FILE INTERROGATE_USAGE_FILE INTERROGATE_MODEL
    INTERROGATE_STEP="$(jq -r '.step' "$req")"
    INTERROGATE_PART="$(jq -r '.part // ""' "$req")"
    INTERROGATE_COMMIT="$commit"
    INTERROGATE_NOTES_DIR="$notes"
    INTERROGATE_PROMPT_FILE="$tmp/prompt.md"
    INTERROGATE_SYSTEM_PROMPT_FILE="$tmp/system.md"
    INTERROGATE_USAGE_FILE="$usage"
    INTERROGATE_MODEL="$model"
    if [ "$stdin_mode" = "prompt" ]; then
      "${COMMAND_ARGV[@]}" < "$tmp/prompt.md"
    else
      "${COMMAND_ARGV[@]}" < /dev/null
    fi
  ) > "$log" 2>&1
  rc=$?
  set -e
  ended="$(now_utc)"

  # Writes outside the notes directory (and ARCHITECTURE.md when the run may
  # write it). Ignored files count: a write is a write.
  local excl=(":(top,exclude)${prefix}${notes}")
  [ "$arch_ok" = "true" ] && excl+=(":(top,exclude)${prefix}ARCHITECTURE.md")
  outside="$(git -C "$wt" status --porcelain=v1 --untracked-files=all --ignored=matching -- "${excl[@]}" 2>/dev/null \
    | cut -c4- | jq -R -s -c 'split("\n") | map(select(length > 0))')"
  command_hash_tree "$wd/$notes/metrics" > "$tmp/metrics.after"
  if ! cmp -s "$tmp/metrics.before" "$tmp/metrics.after"; then
    outside="$(jq -c --arg p "$notes/metrics/" '. + [$p + " (runner records, changed in the worktree; not copied back)"]' <<<"$outside")"
  fi
  for n in run.json citations.json edges.json logs; do
    if [ -e "$wd/$notes/$n" ]; then
      outside="$(jq -c --arg p "$notes/$n" '. + [$p + " (runner record, written in the worktree; not copied back)"]' <<<"$outside")"
    fi
  done

  # Copy back notes that are new or changed. The runner sees them as written
  # by this step.
  (cd "$wd/$notes" && find . -type f ! -name '*.tmp.*' -print) | sed 's#^\./##' | LC_ALL=C sort | while IFS= read -r n; do
    case "$n" in metrics/*|logs/*|run.json|citations.json|edges.json) continue ;; esac
    if [ ! -f "$target/$notes/$n" ] || ! cmp -s "$wd/$notes/$n" "$target/$notes/$n"; then
      mkdir -p "$(dirname "$target/$notes/$n")"
      cp "$wd/$notes/$n" "$target/$notes/$n"
    fi
  done
  if [ "$arch_ok" = "true" ] && [ -f "$wd/ARCHITECTURE.md" ]; then
    if [ ! -f "$target/ARCHITECTURE.md" ] || ! cmp -s "$wd/ARCHITECTURE.md" "$target/ARCHITECTURE.md"; then
      cp "$wd/ARCHITECTURE.md" "$target/ARCHITECTURE.md"
    fi
  fi

  # Optional usage report from the agent (or a wrapper around it).
  if [ -s "$usage" ]; then
    if jq -e 'type == "object"' "$usage" >/dev/null 2>&1; then
      usage_json="$(jq -c . "$usage")"
    else
      usage_note="the agent wrote \$INTERROGATE_USAGE_FILE, but it is not a JSON object; ignored"
    fi
  fi

  git -C "$root" worktree remove --force "$wt" >/dev/null 2>&1 || true
  git -C "$root" worktree prune >/dev/null 2>&1 || true

  jq -n --argjson u "$usage_json" --argjson rc "$rc" --arg started "$started" --arg ended "$ended" \
    --argjson dur "$(duration_ms "$started" "$ended")" --arg model "$model" --arg log "$log" \
    --argjson outside "$outside" --arg unote "$usage_note" --arg name "$(jq -r '.name // "command"' <<<"$cfg")" \
    --arg result "$(tail -c 4000 "$log")" '
    def nz: if . == "" then null else . end;
    def num($k): if ($u[$k] | type) == "number" then $u[$k] else null end;
    {
      adapter: "command",
      agent: $name,
      exit_status: $rc,
      is_error: ($rc != 0),
      started_at: $started, ended_at: $ended, duration_ms: $dur,
      session_id: ($u.session_id // null),
      model_requested: ($model | nz),
      # Only a model the agent itself reported counts as the model used.
      model: ($u.model // "unknown"),
      model_source: (if $u.model then "reported by the agent in $INTERROGATE_USAGE_FILE" else "not reported by the agent" end),
      tokens: {
        source: (if ($u | has("input_tokens") or has("output_tokens")) then "reported by the agent" else null end),
        input: num("input_tokens"), output: num("output_tokens"),
        cache_read: num("cache_read_tokens"), cache_creation: num("cache_creation_tokens")
      },
      cost_usd: (num("cost_usd") // "unknown"),
      subagents_spawned: "unknown",
      provider_reported: [],
      provider_mismatch: false,
      usage_note: ($unote | nz),
      result_text: ($result | nz),
      log_file: $log,
      writes_outside_notes: $outside
    }' > "$out"
  rm -rf "$tmp"
}
