# Adapter: Claude Code CLI (claude -p). Sourced by bin/interrogate.
#
# This is the runner's original behavior, moved here unchanged: each step is a
# new `claude -p` process (the headless equivalent of /clear), loading this
# plugin's skills with --plugin-dir, in --permission-mode dontAsk with an
# allow list that only permits writes under the notes directory and deny
# rules for the runner's own records. No --resume, --continue, or
# --session-id flag is ever passed, so no step sees another's conversation.
#
# Bash 3.2 compatible. Needs the claude CLI and jq.

adapter_name() { echo claude_cli; }

adapter_capabilities() {
  # Claude Code's context limit depends on the model; the runner doesn't
  # guess it.
  echo '{"filesystem_tools":true,"shell_tools":true,"parallel_subagents":true,"write_sandbox":"enforced","runs_in":"target","max_context_tokens":null}'
}

adapter_detect_provider() { detect_provider; }

adapter_require_provider() {
  local want="$1"
  if [ "$P_ID" != "$want" ]; then
    echo "--require-provider $want, but the detected provider is $P_ID. Refusing to start: no session was started and no code was read." >&2
    return 1
  fi
  if [ "$P_INCOMPLETE" -eq 1 ]; then
    echo "--require-provider $want, but a settings source the runner cannot read is present (see above). Refusing to start: no session was started and no code was read." >&2
    return 1
  fi
}

adapter_healthcheck() {
  ADAPTER_VERSION="unknown"
  if ! command -v claude >/dev/null 2>&1; then
    echo "the claude CLI is not on PATH. Install Claude Code, or choose another adapter with --adapter." >&2
    return 127
  fi
  ADAPTER_VERSION="$(claude --version 2>/dev/null | head -n1 || true)"
  ADAPTER_VERSION="${ADAPTER_VERSION:-unknown}"
}

# Build the claude argv for a request into the CLAUDE_ARGV array.
claude_cli_argv() {
  local req="$1" prompt allow deny sys model effort trust
  prompt="$(jq -r '.slash_command // empty' "$req")"
  if [ -z "$prompt" ]; then
    prompt="$(cat "$(jq -r '.prompt_file' "$req")")"
  fi
  allow="$(jq -r '.allow | join(",")' "$req")"
  deny="$(jq -r '.deny | join(",")' "$req")"
  sys="$(jq -r '.system_prompt' "$req")"
  model="$(jq -r '.model // empty' "$req")"
  effort="$(jq -r '.effort // empty' "$req")"
  trust="$(jq -r '.trust_project' "$req")"
  CLAUDE_ARGV=(claude -p "$prompt" --plugin-dir "$(jq -r '.plugin_root' "$req")" --permission-mode dontAsk
    --allowedTools "$allow" --disallowedTools "$deny" --output-format stream-json --verbose)
  if [ "$trust" != "true" ]; then CLAUDE_ARGV+=(--setting-sources user); fi
  if [ -n "$model" ]; then CLAUDE_ARGV+=(--model "$model"); fi
  if [ -n "$effort" ]; then CLAUDE_ARGV+=(--effort "$effort"); fi
  CLAUDE_ARGV+=(--append-system-prompt "$sys")
}

adapter_dry_run() {
  claude_cli_argv "$1"
  printf '+'; printf ' %q' "${CLAUDE_ARGV[@]}"; printf '\n'
}

# Compare the provider the run reported with the static detection.
# modelUsage[].provider is not a documented field; it was observed in Claude
# Code 2.1.332 as "firstParty" for the Anthropic API.
claude_cli_provider_mismatch() {
  local reported="$1"
  [ "$reported" != "[]" ] || return 1
  case "$P_ID" in
    anthropic) jq -e 'any(. != "firstParty")' <<<"$reported" >/dev/null ;;
    bedrock|google-cloud|foundry) jq -e 'any(. == "firstParty")' <<<"$reported" >/dev/null ;;
    *) return 1 ;;
  esac
}

adapter_run_step() {
  local req="$1" out="$2" log root started ended rc init result reported mismatch=false
  claude_cli_argv "$req"
  log="$(jq -r '.log_file' "$req")"
  root="$(jq -r '.target_dir' "$req")/"
  started="$(now_utc)"

  # stream-json: the system/init event names the model the session actually
  # ran on; the final result event carries the session ID, cost, per-model
  # usage, and the result text. Tool calls are echoed as progress.
  local rcs
  set +e
  "${CLAUDE_ARGV[@]}" </dev/null | tee "$log" | jq -rR --unbuffered --arg root "$root" '
    fromjson? | select(.type == "assistant") | .message.content[]? | select(.type == "tool_use")
    | (.input.file_path // .input.path // .input.pattern // .input.command // .input.description // "" | tostring) as $a
    | "   . \(.name) \(if ($a | startswith($root)) then $a[($root | length):] else $a end | if . == "" then "." else . end | .[0:110])"'
  rcs=("${PIPESTATUS[@]}")
  set -e
  rc="${rcs[0]}"
  ended="$(now_utc)"

  # Select inside jq, not with head: subagents emit their own init events,
  # and head closing the pipe early would fail the step under pipefail.
  # The session's own init event is the first one.
  init="$(jq -cRn '[inputs | fromjson? | select(.type == "system" and .subtype == "init")] | first // empty' "$log")"
  result="$(jq -cRn '[inputs | fromjson? | select(.type == "result")] | last // empty' "$log")"
  [ -n "$init" ] || init='{}'
  [ -n "$result" ] || result='{}'

  reported="$(jq -c '[(.modelUsage // {})[] | .provider // empty] | unique' <<<"$result")"
  if claude_cli_provider_mismatch "$reported"; then mismatch=true; fi

  jq -n \
    --argjson init "$init" --argjson result "$result" --argjson rc "$rc" \
    --arg started "$started" --arg ended "$ended" --argjson dur "$(duration_ms "$started" "$ended")" \
    --arg model_req "$(jq -r '.model // ""' "$req")" --arg log "$log" \
    --argjson reported "$reported" --argjson mismatch "$mismatch" '
    def nz: if . == "" then null else . end;
    # jq'"'"'s // treats false as missing, so booleans are read with has().
    def field($o; $k; $d): if ($o | has($k)) then $o[$k] else $d end;
    def tok($k): [($result.modelUsage // {})[] | .[$k] // empty] | if length > 0 then add else null end;
    {
      adapter: "claude_cli",
      exit_status: $rc,
      is_error: field($result; "is_error"; "unknown"),
      started_at: $started, ended_at: $ended, duration_ms: $dur,
      session_id: ($result.session_id // $init.session_id // "unknown"),
      model_requested: ($model_req | nz),
      model: ($init.model // "unknown"),
      model_source: "the session'"'"'s own init event",
      # Summed over every model in modelUsage, so subagents are included.
      tokens: {
        source: (if ($result.modelUsage // {}) == {} then null else "modelUsage, all models" end),
        input: tok("inputTokens"), output: tok("outputTokens"),
        cache_read: tok("cacheReadInputTokens"), cache_creation: tok("cacheCreationInputTokens")
      },
      cost_usd: ($result.total_cost_usd // "unknown"),
      subagents_spawned: ($result.subagent_stats.spawned // "unknown"),
      # Another model in modelUsage with no subagents may mean a fallback
      # model answered. Small background calls can also cause this, hence
      # "suspected".
      other_models: ((($result.modelUsage // {}) | keys) - [$init.model // ""]),
      model_fallback_suspected: (((($result.modelUsage // {}) | keys) - [$init.model // ""] | length) > 0
                                 and (($result.subagent_stats.spawned // 0) == 0)),
      models_used: (($result.modelUsage // {}) | with_entries(.value |= {cost_usd: .costUSD, provider: (.provider // "unknown")})),
      provider_reported: $reported,
      provider_mismatch: $mismatch,
      served_by_anthropic: field($init; "served_by_anthropic"; "unknown"),
      permission_denials: (($result.permission_denials // []) | map({tool: .tool_name, command: (.tool_input.command // .tool_input.file_path // null | if type == "string" then .[0:300] else . end)})),
      result_text: ($result.result // null),
      log_file: $log,
      writes_outside_notes: []
    }' > "$out"
}

# ---------------------------------------------------------------------------
# Provider detection. Runs before anything else so that --require-provider
# refuses before any model session starts and before any code is read.
#
# Claude Code picks its provider from environment variables, which can also
# come from the env block of settings files. Settings-file values override the
# shell, and managed settings override everything
# (code.claude.com/docs/en/settings, /env-vars, /amazon-bedrock,
# /google-vertex-ai, /microsoft-foundry, /llm-gateway). This is a static
# reading of those sources. Where it can't see a source, or the docs don't
# say how a conflict resolves, it records unknown rather than guessing. After
# each step the runner also compares it with what the run itself reported.
#
# Only variable names, host names, and region strings are ever recorded.
# Credential variables are never read.
# ---------------------------------------------------------------------------
PROVIDER_KEYS='["CLAUDE_CODE_USE_BEDROCK","CLAUDE_CODE_USE_MANTLE","CLAUDE_CODE_USE_VERTEX","CLAUDE_CODE_USE_FOUNDRY","CLAUDE_CODE_USE_ANTHROPIC_AWS","CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD","CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST","ANTHROPIC_BASE_URL","ANTHROPIC_BEDROCK_BASE_URL","ANTHROPIC_BEDROCK_MANTLE_BASE_URL","ANTHROPIC_VERTEX_BASE_URL","ANTHROPIC_GOOGLE_CLOUD_BASE_URL","ANTHROPIC_FOUNDRY_BASE_URL","ANTHROPIC_FOUNDRY_RESOURCE","ANTHROPIC_AWS_BASE_URL","AWS_REGION","AWS_DEFAULT_REGION","AWS_PROFILE","CLOUD_ML_REGION"]'
# Keep only the keys above (and Vertex per-model region overrides).
ENV_FILTER='with_entries(select(.key as $k | (($keys | index($k)) != null) or ($k | startswith("VERTEX_REGION_CLAUDE_"))) | .value |= tostring)'

P_ENV='{}'
P_SOURCES='[]'
P_UNREAD='[]'
P_NOTES='[]'

# Show a path under $HOME as ~/..., so labels don't carry the home directory.
tildify() {
  case "$1" in
    "$HOME"/*) printf '~%s' "${1#"$HOME"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

jarr_add() { jq -c --arg v "$2" '. + [$v]' <<<"$1"; }

# Merge one settings file's env block over what we have. Later layers win.
add_env_layer() {
  local label="$1" file="$2" layer
  [ -e "$file" ] || return 0
  if [ ! -r "$file" ]; then P_UNREAD="$(jarr_add "$P_UNREAD" "$label (not readable)")"; return 0; fi
  if layer="$(jq -c --argjson keys "$PROVIDER_KEYS" "(.env // {}) | $ENV_FILTER" "$file" 2>/dev/null)"; then
    P_ENV="$(jq -c -n --argjson a "$P_ENV" --argjson b "$layer" '$a + $b')"
    P_SOURCES="$(jarr_add "$P_SOURCES" "$label")"
  else
    P_UNREAD="$(jarr_add "$P_UNREAD" "$label (not valid JSON)")"
  fi
}

penv() { jq -r --arg k "$1" '.[$k] // ""' <<<"$P_ENV"; }

# on, off, or ambiguous. The docs treat an empty value as unset.
flag_state() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    "") echo off ;;
    1|true|yes|on) echo on ;;
    0|false|no|off) echo off ;;
    *) echo ambiguous ;;
  esac
}

# host[:port] from a URL. Drops scheme, user info, path, query, and fragment,
# so a token in a query string or user info can never be recorded.
url_host() {
  printf '%s' "$1" | sed -E 's#^[A-Za-z][A-Za-z0-9+.-]*://##; s#[/?\#].*$##; s#^.*@##'
}

# Region for an AWS profile, from the shared credentials file and then the
# config file (the order the Bedrock docs give). Prints nothing if not set.
aws_profile_region() {
  local prof="$1" f sec r
  for f in "${AWS_SHARED_CREDENTIALS_FILE:-$HOME/.aws/credentials}" "${AWS_CONFIG_FILE:-$HOME/.aws/config}"; do
    [ -r "$f" ] || continue
    sec="$prof"
    case "$f" in *config) [ "$prof" = "default" ] || sec="profile $prof" ;; esac
    r="$(awk -v want="$sec" '
      /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]*\[[[:space:]]*|[[:space:]]*\][[:space:]]*$/, "", s); insec = (s == want); next }
      insec && /^[[:space:]]*region[[:space:]]*=/ { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]*$/, "", v); print v; exit }
    ' "$f")"
    if [ -n "$r" ]; then echo "$r	$f"; return 0; fi
  done
}

detect_provider() {
  local cfg managed d f
  P_ENV="$(jq -c -n --argjson keys "$PROVIDER_KEYS" "env | $ENV_FILTER")"
  P_SOURCES='["process environment"]'

  cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  add_env_layer "$(tildify "$cfg")/settings.json (user)" "$cfg/settings.json"
  if [ "$TRUST" -eq 1 ]; then
    add_env_layer ".claude/settings.json (project)" ".claude/settings.json"
    add_env_layer ".claude/settings.local.json (local)" ".claude/settings.local.json"
  fi
  case "$(uname -s)" in
    Darwin) managed="/Library/Application Support/ClaudeCode" ;;
    *)      managed="/etc/claude-code" ;;
  esac
  add_env_layer "$managed/managed-settings.json (managed)" "$managed/managed-settings.json"
  if [ -d "$managed/managed-settings.d" ]; then
    for f in "$managed/managed-settings.d"/*.json; do
      [ -f "$f" ] && add_env_layer "$f (managed drop-in)" "$f"
    done
  fi
  # Sources the runner cannot read. A macOS configuration profile outranks
  # the managed file. The path checked is the standard macOS managed
  # preferences location, which the Claude Code docs do not state.
  P_INCOMPLETE=0
  for d in "/Library/Managed Preferences/com.anthropic.claudecode.plist" "/Library/Managed Preferences/$(id -un)/com.anthropic.claudecode.plist"; do
    if [ -e "$d" ]; then
      P_UNREAD="$(jarr_add "$P_UNREAD" "macOS configuration profile at $d (present, not parsed)")"
      P_INCOMPLETE=1
    fi
  done
  P_UNREAD="$(jarr_add "$P_UNREAD" "server-managed settings, if any (fetched by Claude Code at startup; not visible to the runner)")"

  local b m v gc fo aws groups="" n=0 amb=""
  b="$(flag_state "$(penv CLAUDE_CODE_USE_BEDROCK)")"
  m="$(flag_state "$(penv CLAUDE_CODE_USE_MANTLE)")"
  v="$(flag_state "$(penv CLAUDE_CODE_USE_VERTEX)")"
  gc="$(flag_state "$(penv CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD)")"
  fo="$(flag_state "$(penv CLAUDE_CODE_USE_FOUNDRY)")"
  aws="$(flag_state "$(penv CLAUDE_CODE_USE_ANTHROPIC_AWS)")"
  for pair in "CLAUDE_CODE_USE_BEDROCK:$b" "CLAUDE_CODE_USE_MANTLE:$m" "CLAUDE_CODE_USE_VERTEX:$v" "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD:$gc" "CLAUDE_CODE_USE_FOUNDRY:$fo" "CLAUDE_CODE_USE_ANTHROPIC_AWS:$aws"; do
    case "$pair" in *:ambiguous) amb="$amb ${pair%:*}" ;; esac
  done
  if [ "$b" = on ] || [ "$m" = on ]; then groups="$groups bedrock"; n=$((n + 1)); fi
  if [ "$v" = on ];  then groups="$groups vertex"; n=$((n + 1)); fi
  if [ "$gc" = on ]; then groups="$groups google-cloud-anthropic"; n=$((n + 1)); fi
  if [ "$fo" = on ]; then groups="$groups foundry"; n=$((n + 1)); fi
  if [ "$aws" = on ]; then groups="$groups claude-platform-aws"; n=$((n + 1)); fi

  P_ID="unknown"; P_VARIANT=""; P_REASON=""
  P_HOST=""; P_HOST_SRC=""; P_REGION=""; P_REGION_SRC=""; P_EXTRA='{}'
  if [ -n "$(penv CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST)" ]; then
    P_REASON="CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST is set: the host application chooses the provider, which the runner cannot see"
  elif [ -n "$amb" ]; then
    P_REASON="neither on nor off:$amb"
  elif [ "$n" -gt 1 ]; then
    P_REASON="more than one provider selected:$groups; the docs don't say which wins"
  else
    case "$groups" in
      " bedrock")
        P_ID="bedrock"
        if [ "$b" = on ] && [ "$m" = on ]; then
          P_VARIANT="invoke+mantle"
          P_NOTES="$(jarr_add "$P_NOTES" "Bedrock and Mantle are both on: Mantle-format model IDs go to Mantle, all others to the Invoke API")"
        elif [ "$m" = on ]; then
          P_VARIANT="mantle"
        fi
        if [ "$P_VARIANT" = "mantle" ]; then
          set_host ANTHROPIC_BEDROCK_MANTLE_BASE_URL
        else
          set_host ANTHROPIC_BEDROCK_BASE_URL
          if [ "$P_VARIANT" = "invoke+mantle" ] && [ -n "$(penv ANTHROPIC_BEDROCK_MANTLE_BASE_URL)" ]; then
            P_EXTRA="$(jq -c -n --arg h "$(url_host "$(penv ANTHROPIC_BEDROCK_MANTLE_BASE_URL)")" '{mantle_endpoint_host: $h, mantle_endpoint_source: "ANTHROPIC_BEDROCK_MANTLE_BASE_URL"}')"
          fi
        fi
        set_aws_region ;;
      " claude-platform-aws")
        P_ID="other"; P_VARIANT="claude-platform-aws"
        if [ -n "$(penv ANTHROPIC_AWS_BASE_URL)" ]; then
          set_host ANTHROPIC_AWS_BASE_URL; set_aws_region
        else
          set_aws_region
          P_HOST="aws-external-anthropic.$P_REGION.api.aws"
          P_HOST_SRC="documented default for Claude Platform on AWS, built from the region"
        fi ;;
      " vertex")
        P_ID="google-cloud"; P_VARIANT="vertex"
        set_host ANTHROPIC_VERTEX_BASE_URL
        if [ -n "$(penv CLOUD_ML_REGION)" ]; then
          P_REGION="$(penv CLOUD_ML_REGION)"; P_REGION_SRC="CLOUD_ML_REGION"
        else
          P_REGION="us-east5"; P_REGION_SRC="documented fallback when CLOUD_ML_REGION is unset"
        fi
        P_EXTRA="$(jq -c '{region_overrides: (with_entries(select(.key | startswith("VERTEX_REGION_CLAUDE_"))))}' <<<"$P_ENV")" ;;
      " google-cloud-anthropic")
        P_ID="google-cloud"; P_VARIANT="anthropic-managed"
        set_host ANTHROPIC_GOOGLE_CLOUD_BASE_URL
        P_REGION="unknown"; P_REGION_SRC="not determined: the runner does not know how this variant sets a region" ;;
      " foundry")
        P_ID="foundry"
        if [ -n "$(penv ANTHROPIC_FOUNDRY_BASE_URL)" ]; then
          set_host ANTHROPIC_FOUNDRY_BASE_URL
        elif [ -n "$(penv ANTHROPIC_FOUNDRY_RESOURCE)" ]; then
          case "$(penv ANTHROPIC_FOUNDRY_RESOURCE)" in
            *[!A-Za-z0-9-]*) P_HOST="unknown"; P_HOST_SRC="ANTHROPIC_FOUNDRY_RESOURCE is not a plain resource name" ;;
            *) P_HOST="$(penv ANTHROPIC_FOUNDRY_RESOURCE).services.ai.azure.com"
               P_HOST_SRC="derived from ANTHROPIC_FOUNDRY_RESOURCE, using the URL form in the Foundry setup docs" ;;
          esac
        else
          P_HOST="unknown"; P_HOST_SRC="neither ANTHROPIC_FOUNDRY_BASE_URL nor ANTHROPIC_FOUNDRY_RESOURCE is set"
        fi
        P_REGION_SRC="n/a: Foundry has no region setting; the resource determines it" ;;
      "")
        if [ -n "$(penv ANTHROPIC_BASE_URL)" ]; then
          set_host ANTHROPIC_BASE_URL
          if [ "$P_HOST" = "api.anthropic.com" ]; then
            P_ID="anthropic"
          else
            P_ID="other"; P_VARIANT="gateway"
          fi
        else
          P_ID="anthropic"
          P_HOST_SRC="provider default (no endpoint override set)"
        fi
        P_REGION_SRC="n/a" ;;
    esac
    if [ "$P_ID" != "anthropic" ] && [ "$P_ID" != "other" ] && [ -n "$(penv ANTHROPIC_BASE_URL)" ]; then
      P_NOTES="$(jarr_add "$P_NOTES" "ANTHROPIC_BASE_URL is also set (host $(url_host "$(penv ANTHROPIC_BASE_URL)")); the runner does not know whether $P_ID uses it")"
    fi
  fi

  PROVIDER_JSON="$(jq -c -n \
    --arg id "$P_ID" --arg variant "$P_VARIANT" --arg reason "$P_REASON" \
    --arg host "$P_HOST" --arg hsrc "$P_HOST_SRC" \
    --arg region "$P_REGION" --arg rsrc "$P_REGION_SRC" \
    --argjson sources "$P_SOURCES" --argjson unread "$P_UNREAD" --argjson notes "$P_NOTES" \
    --argjson extra "$P_EXTRA" --argjson incomplete "$P_INCOMPLETE" \
    --arg required "$REQUIRE_PROVIDER" \
    --argjson vars "$(jq -c 'keys' <<<"$P_ENV")" '
    def nz: if . == "" then null else . end;
    {
      detected: $id,
      variant: ($variant | nz),
      unknown_reason: ($reason | nz),
      endpoint_host: ($host | nz),
      endpoint_source: ($hsrc | nz),
      region: ($region | nz),
      region_source: ($rsrc | nz),
      method: "static reading of environment and settings files before the run",
      variables_seen: $vars,
      sources_read: $sources,
      sources_not_read: $unread,
      detection_complete: ($incomplete == 0),
      notes: $notes,
      required: ($required | nz)
    } + $extra')"
}

set_host() {
  local var="$1" val
  val="$(penv "$var")"
  if [ -n "$val" ]; then
    P_HOST="$(url_host "$val")"; P_HOST_SRC="$var"
  else
    P_HOST=""; P_HOST_SRC="provider default ($var not set; the docs don't state the default host)"
  fi
}

set_aws_region() {
  local pr
  if [ -n "$(penv AWS_REGION)" ]; then
    P_REGION="$(penv AWS_REGION)"; P_REGION_SRC="AWS_REGION"
  elif [ -n "$(penv AWS_DEFAULT_REGION)" ]; then
    P_REGION="$(penv AWS_DEFAULT_REGION)"; P_REGION_SRC="AWS_DEFAULT_REGION"
  else
    local prof
    prof="$(penv AWS_PROFILE)"; prof="${prof:-default}"
    pr="$(aws_profile_region "$prof")"
    if [ -n "$pr" ]; then
      P_REGION="${pr%%	*}"; P_REGION_SRC="AWS profile '$prof' in $(tildify "${pr#*	}")"
    else
      P_REGION="us-east-1"; P_REGION_SRC="documented fallback: no AWS_REGION, AWS_DEFAULT_REGION, or profile region"
    fi
  fi
}
