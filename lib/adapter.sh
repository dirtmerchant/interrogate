# Agent adapter loader and the contract every adapter implements.
# Sourced, not executed. Bash 3.2 compatible.
#
# An adapter is the only part of the runner that knows how to start a model
# session. The runner decides what to assess, pins the commit, writes
# run.json, and runs the checks; the adapter runs one step in a fresh
# session and reports what happened. Adapters live in lib/adapters/<name>.sh
# and define these functions (see docs/adapters.md for the full contract):
#
#   adapter_name
#       Print the adapter's name.
#   adapter_capabilities
#       Print one JSON object:
#         filesystem_tools    bool  the session can read files itself
#         shell_tools         bool  the session can run read-only shell commands
#         parallel_subagents  bool  the session can fan out to subagents
#         write_sandbox       "enforced" (writes outside the notes are
#                             refused during the step) or "detected" (they are
#                             found after the step, and the step fails)
#         runs_in             "target" (the target's working tree) or
#                             "worktree" (a detached worktree at the commit)
#         max_context_tokens  int or null when not known
#   adapter_detect_provider
#       Set PROVIDER_JSON (an object with at least .detected and .method) and
#       P_ID. Must not start a session or read code.
#   adapter_require_provider NAME
#       Return 0 if the run may send code to provider NAME; otherwise print
#       why on stderr and return non-zero.
#   adapter_healthcheck
#       Check that the run can start (binary on PATH, config valid, required
#       variables set) without starting a session. Set ADAPTER_VERSION.
#       On failure print the reason on stderr and return non-zero.
#   adapter_dry_run REQUEST_JSON
#       Print what adapter_run_step would run, without running it.
#   adapter_run_step REQUEST_JSON RESULT_JSON
#       Run one step in a new session with no memory of any earlier step.
#       Write RESULT_JSON (see docs/adapters.md). Return 0 when a result was
#       written, even if the session itself failed (that is result
#       .exit_status); non-zero only when the adapter could not run at all.
#
# Adapter files may define their own helpers. load_adapter refuses an adapter
# that redefines a function the runner already has, so loading one never
# changes the runner's behavior behind its back. Prefix new helpers with the
# adapter's name.

ADAPTER_FUNCS="adapter_name adapter_capabilities adapter_detect_provider adapter_require_provider adapter_healthcheck adapter_dry_run adapter_run_step"

# load_adapter NAME ROOT: source ROOT/lib/adapters/NAME.sh and check that it
# implements the contract. Exits 2 with a message naming what is missing.
load_adapter() {
  local name="$1" root="$2" f fn caps
  case "$name" in
    ""|*[!a-z0-9_]*) echo "interrogate: adapter name '$name' must be lowercase letters, digits, and _" >&2; exit 2 ;;
  esac
  f="$root/lib/adapters/$name.sh"
  if [ ! -f "$f" ]; then
    echo "interrogate: no adapter '$name' (looked for $f). Available: $(list_adapters "$root")" >&2
    exit 2
  fi
  local before_names before_bodies clash=""
  before_names="$(declare -F | awk '{print $3}')"
  before_bodies="$(declare -f)"
  # shellcheck disable=SC1090
  . "$f"
  for fn in $before_names; do
    case " $ADAPTER_FUNCS " in *" $fn "*) continue ;; esac
    # The body as it was before sourcing, cut out of the full listing.
    if [ "$(declare -f "$fn")" != "$(printf '%s\n' "$before_bodies" | awk -v n="$fn" '$0 == n " () " { on = 1 } on { print } on && $0 == "}" { exit }')" ]; then
      clash="$clash $fn"
    fi
  done
  [ -z "$clash" ] || { echo "interrogate: adapter '$name' ($f) redefines runner functions:$clash" >&2; exit 2; }
  for fn in $ADAPTER_FUNCS; do
    declare -F "$fn" >/dev/null || { echo "interrogate: adapter '$name' does not define $fn ($f)" >&2; exit 2; }
  done
  caps="$(adapter_capabilities)" || { echo "interrogate: adapter '$name': adapter_capabilities failed" >&2; exit 2; }
  jq -e '
    (.filesystem_tools | type) == "boolean" and (.shell_tools | type) == "boolean"
    and (.parallel_subagents | type) == "boolean"
    and (.write_sandbox == "enforced" or .write_sandbox == "detected")
    and (.runs_in == "target" or .runs_in == "worktree")
    and ((.max_context_tokens | type) == "number" or .max_context_tokens == null)' <<<"$caps" >/dev/null 2>&1 \
    || { echo "interrogate: adapter '$name' reported invalid capabilities: $caps" >&2; exit 2; }
  ADAPTER_CAPS="$caps"
}

list_adapters() {
  local f out=""
  for f in "$1"/lib/adapters/*.sh; do
    [ -f "$f" ] || continue
    f="${f##*/}"; out="$out ${f%.sh}"
  done
  printf '%s' "${out# }"
}

# render_skill FILE ARGS: print a SKILL.md without its frontmatter, with
# $ARGUMENTS replaced, the way Claude Code expands a skill. Adapters that
# can't load plugin skills send this text as the prompt.
render_skill() {
  local file="$1" args="$2" body
  body="$(awk 'NR == 1 && /^---[ \t]*$/ { fm = 1; next } fm && /^---[ \t]*$/ { fm = 0; next } !fm' "$file")"
  printf '%s\n' "${body//\$ARGUMENTS/$args}"
}

# fill_template TEXT KEY VALUE [KEY VALUE ...]: replace {{KEY}} with VALUE.
fill_template() {
  local text="$1"; shift
  while [ $# -ge 2 ]; do
    text="${text//\{\{$1\}\}/$2}"
    shift 2
  done
  printf '%s\n' "$text"
}

# Duration in milliseconds between two now_utc timestamps, or null.
duration_ms() {
  jq -n --arg a "$1" --arg b "$2" '((($b | fromdateiso8601) - ($a | fromdateiso8601)) * 1000) // null' 2>/dev/null || echo null
}
