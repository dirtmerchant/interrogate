#!/usr/bin/env bash
# Tests for the runner, the adapters, and the checks. No model and no
# network: sessions are played by tests/fake/fake-agent, against small git
# repositories built in a temporary directory.
#
#   tests/run.sh            run every test
#   tests/run.sh pinning    run tests whose name contains "pinning"
#
# Exits 0 when every test passes, 1 otherwise. Bash 3.2 compatible.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAKE_BIN="$ROOT/tests/fake/bin"
CONFIG="$ROOT/tests/fixtures/adapters/fake-command.json"
FILTER="${1:-}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/interrogate-tests.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CUR=""
CUR_OK=1

# ---------------------------------------------------------------------------
# Helpers.
# ---------------------------------------------------------------------------

# make_fixture DIR: a small Python repository, committed, with one import
# from app/api into app/db.
make_fixture() {
  local d="$1"
  mkdir -p "$d/app/api" "$d/app/db"
  (
    cd "$d" || exit 1
    git init -q
    git config user.email test@example.com
    git config user.name test
    git config commit.gpgsign false
    : > app/__init__.py; : > app/api/__init__.py; : > app/db/__init__.py
    printf 'from app.db import store\n\n\ndef get_user(i):\n    return store.load(i)\n' > app/api/users.py
    printf 'def load(i):\n    return {"id": i}\n' > app/db/store.py
    printf '# fixture\n' > README.md
    git add -A
    git commit -q -m init
  )
}

# interrogate ARGS...: run the runner with the fakes on PATH; output in $OUT_LOG.
OUT_LOG=""
RC=0
interrogate() {
  OUT_LOG="$TMP/out.$RANDOM.log"
  PATH="$FAKE_BIN:$PATH" FAKE_LOG="${FAKE_LOG:-$TMP/fake.log}" "$ROOT/bin/interrogate" "$@" > "$OUT_LOG" 2>&1
  RC=$?
}

assert_eq() { [ "$1" = "$2" ] || fail "${3:-} expected '$2', got '$1'"; }
assert_rc() {
  if [ "$RC" -ne "$1" ]; then
    fail "${2:-} exit $RC, expected $1. Output:"
    tail -n 15 "$OUT_LOG" | sed 's/^/      | /'
  fi
}
assert_out() { grep -q -- "$1" "$OUT_LOG" || fail "output lacks '$1'"; }
assert_jq() {
  # assert_jq FILE FILTER: FILTER must print true.
  local got
  got="$(jq -r "$2" "$1" 2>&1)"
  [ "$got" = "true" ] || fail "jq '$2' on ${1##*/} gave '$got'"
}

run_test() {
  local name="$1"
  case "$name" in *"$FILTER"*) ;; *) return 0 ;; esac
  CUR="$name"; CUR_OK=1
  local dir="$TMP/$name"
  mkdir -p "$dir"
  make_fixture "$dir/repo"
  rm -f "$TMP/fake.log"
  echo "  $name"
  ( cd "$dir/repo" && "test_$name" ) || CUR_OK=0
  # The subshell can't set CUR_OK for us; failures are re-read from a marker.
  if [ -f "$dir/failed" ] || [ "$CUR_OK" -eq 0 ]; then
    FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES $name"
  else
    PASS=$((PASS + 1))
  fi
}

# Inside a test (a subshell), record failure for run_test.
fail() {
  echo "    FAIL: $*"
  : > "$TMP/$CUR/failed"
}

# ---------------------------------------------------------------------------
# Commit pinning and run.json.
# ---------------------------------------------------------------------------

test_pinning_records_full_sha() {
  local sha
  sha="$(git rev-parse HEAD)"
  interrogate --steps orient .
  assert_rc 0
  local rj=.interrogate/run.json
  assert_jq "$rj" '.target.commit == "'"$sha"'"'
  assert_jq "$rj" '.schema_version == 1'
  assert_jq "$rj" '.interrogate_version == "0.1.0"'
  assert_jq "$rj" '.run_id | test("^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")'
  assert_jq "$rj" '.measurements.commit == .target.commit'
  assert_jq "$rj" '(.measurements.measure_sha256 | length) == 64'
  assert_jq "$rj" '.target.dirty_at_start == false'
  assert_jq "$rj" '.steps[0].adapter == "claude_cli" and .steps[0].model == "fake-model-1"'
  assert_jq "$rj" '.steps[0].tokens.input == 100 and .steps[0].tokens.output == 20'
  assert_jq "$rj" '(.steps[0].prompt.sha256 | length) == 64'
  assert_jq "$rj" '.steps[0].citations.failed == 0'
  assert_jq "$rj" '.invocations[0].adapter.name == "claude_cli" and .invocations[0].adapter.capabilities.parallel_subagents == true'
  assert_jq "$rj" '.about | test("unsigned")'
}

test_pinning_resume_keeps_run_id() {
  interrogate --steps orient .
  assert_rc 0
  local id
  id="$(jq -r .run_id .interrogate/run.json)"
  interrogate --steps patterns .
  assert_rc 0
  assert_eq "$(jq -r .run_id .interrogate/run.json)" "$id" "run_id after resume:"
  assert_jq .interrogate/run.json '(.invocations | length) == 2'
}

test_pinning_refuses_moved_head() {
  interrogate --steps orient .
  assert_rc 0
  echo "# more" >> README.md && git commit -qam more
  interrogate --steps patterns .
  assert_rc 1 "resume after HEAD moved:"
  assert_out "Resuming would mix findings from two revisions"
}

test_pinning_check_uses_pinned_commit_not_worktree() {
  interrogate --steps orient,patterns .
  assert_rc 0
  # Move HEAD: delete a cited file. The pinned commit still has it.
  git rm -q app/db/store.py && git commit -qm "remove store"
  interrogate check .
  assert_rc 0 "check after the cited file was deleted at HEAD:"
  assert_out "pinned in run.json"
  assert_jq .interrogate/run.json '.citation_checks[-1].scope == "check command" and .citation_checks[-1].failed == 0'
  # A line that exists only after the pinned commit must fail.
  printf 'x = 1\n' >> app/api/users.py && git commit -qam "grow users.py"
  echo "Later code: app/api/users.py:6." >> .interrogate/01-orient.md
  interrogate check .
  assert_rc 1 "check citing a line added after the pinned commit:"
  assert_jq .interrogate/run.json '.citation_checks[-1].failed == 1'
  # --check-policy warn reports the failure but exits 0.
  interrogate check --check-policy warn .
  assert_rc 0
  assert_out "check: failed"
}

test_pinning_dirty_tree_refused() {
  echo "edit" >> app/api/users.py
  interrogate --steps orient .
  assert_rc 1
  assert_out "uncommitted changes"
}

test_verify_subcommand() {
  interrogate --steps orient .
  assert_rc 0
  interrogate verify .
  assert_rc 0
  echo "edit" >> .interrogate/01-orient.md
  interrogate verify .
  assert_rc 1
  assert_out "CHANGED"
}

# ---------------------------------------------------------------------------
# Fresh context: one process per step, no session carried over, state only
# through the notes files.
# ---------------------------------------------------------------------------

test_fresh_context_claude_cli() {
  interrogate --steps orient,patterns .
  assert_rc 0
  local log="$TMP/fake.log"
  assert_eq "$(wc -l < "$log" | tr -d ' ')" "2" "sessions:"
  [ "$(jq -s '[.[].pid] | unique | length' "$log")" = "2" ] || fail "both steps ran in one process"
  [ "$(jq -s '[.[].args[] | select(test("^--(resume|continue|session-id|fork-session)$") or . == "-c" or . == "-r")] | length' "$log")" = "0" ] \
    || fail "a session-resuming flag was passed"
  [ "$(jq -s -r '.[0].system | test("treat them as leads")' "$log")" = "false" ] || fail "orient was told about earlier notes that don't exist"
  [ "$(jq -s -r '.[1].system | test("01-orient.md") and test("treat them as leads")' "$log")" = "true" ] \
    || fail "patterns wasn't told the orient notes are leads to confirm"
  [ "$(jq -s -r '.[1].system | test("pinned to commit [0-9a-f]{40}")' "$log")" = "true" ] || fail "patterns wasn't told the pinned commit"
}

test_fresh_context_command_isolation() {
  # Untracked in the target: not part of the commit, so a session pinned to
  # the commit must not see it.
  echo s > untracked-sentinel.txt
  interrogate --adapter command --adapter-config "$CONFIG" --allow-dirty --steps orient,patterns .
  assert_rc 0
  local log="$TMP/fake.log" target
  target="$(pwd -P)"
  [ "$(jq -s '[.[] | select(.sees_untracked_sentinel)] | length' "$log")" = "0" ] || fail "a session saw an untracked file in the target"
  [ "$(jq -s --arg t "$target" '[.[] | select(.cwd == $t)] | length' "$log")" = "0" ] || fail "a session ran in the target's working tree"
  [ "$(jq -s '[.[].cwd] | unique | length' "$log")" = "2" ] || fail "two steps shared a worktree"
  [ "$(jq -s -r '.[0].notes_seen' "$log")" = "metrics " ] || fail "orient saw notes: $(jq -s -r '.[0].notes_seen' "$log")"
  [ "$(jq -s -r '.[1].notes_seen | test("01-orient.md")' "$log")" = "true" ] || fail "patterns didn't get the orient notes"
  [ "$(jq -s -r --arg c "$(git rev-parse HEAD)" 'all(.[]; .env_commit == $c)' "$log")" = "true" ] || fail "INTERROGATE_COMMIT is not the pinned commit"
  assert_eq "$(git worktree list | wc -l | tr -d ' ')" "1" "worktrees left behind:"
  assert_jq .interrogate/run.json '.steps | all(.adapter == "command" and .model == "fake-cli-model" and .tokens.input == 50)'
  assert_jq .interrogate/run.json '.invocations[0].adapter.capabilities.runs_in == "worktree"'
  [ -s .interrogate/02-patterns.md ] || fail "patterns notes not copied back"
}

test_command_outside_write_fails_step() {
  FAKE_OUTSIDE=orient interrogate --adapter command --adapter-config "$CONFIG" --steps orient,patterns .
  assert_rc 1
  assert_out "changed files outside"
  [ ! -e scratch.txt ] || fail "the stray write reached the target"
  assert_jq .interrogate/run.json '.steps[0].status == "failed: wrote outside the notes" and .steps[0].writes_outside_notes == ["scratch.txt"]'
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "patterns")] | length == 0'
}

test_command_metrics_tamper_not_copied_back() {
  local before
  before="$(cd .interrogate 2>/dev/null && cat metrics/fanin.tsv 2>/dev/null)"
  FAKE_TAMPER=orient interrogate --adapter command --adapter-config "$CONFIG" --steps orient .
  assert_rc 1
  assert_jq .interrogate/run.json '.steps[0].writes_outside_notes | any(test("metrics"))'
  grep -q tampered .interrogate/metrics/fanin.tsv && fail "tampered metrics were copied back"
  interrogate verify .
  assert_rc 0 "verify after a refused metrics change:"
}

test_claude_outside_write_detected() {
  # Claude Code's permission rules would deny this write; the fake ignores
  # them, which is what the runner's own after-step check is for.
  FAKE_OUTSIDE=orient interrogate --steps orient,patterns .
  assert_rc 1
  assert_out "changed files outside"
  assert_jq .interrogate/run.json '.steps[0].writes_outside_notes == ["scratch.txt"]'
}

test_claude_tamper_run_json_stops() {
  FAKE_TAMPER=orient interrogate --steps orient,patterns .
  assert_rc 1
  assert_out "changed while the runner was not writing it"
}

# ---------------------------------------------------------------------------
# Capability fallback: boundaries without subagents.
# ---------------------------------------------------------------------------

test_fallback_command_adapter_no_subagents() {
  interrogate --adapter command --adapter-config "$CONFIG" --steps orient,patterns,boundaries .
  assert_rc 0
  assert_out "subagents not used"
  local rj=.interrogate/run.json
  assert_jq "$rj" '[.steps[] | select(.step == "boundaries" and (.part // "" | startswith("worker")))] | length == 2'
  assert_jq "$rj" '[.steps[] | select(.part == "worker 1/2")][0].modules == ["app/api"]'
  assert_jq "$rj" '[.steps[] | select(.step == "boundaries")] | last | .part == null and .fan_out == "separate sessions"'
  assert_jq "$rj" '[.steps[] | select(.step == "boundaries")] | last | .edges.summary.failed == 0'
  [ -s .interrogate/boundaries.parts/01.md ] && [ -s .interrogate/boundaries.parts/02.md ] || fail "worker reports missing"
  [ "$(jq -s -r '[.[] | select(.what == "boundaries")][0].prompt | test("boundaries.parts/01.md")' "$TMP/fake.log")" = "true" ] \
    || fail "the combining session wasn't told where the worker reports are"
}

test_fallback_max_workers_groups_modules() {
  interrogate --adapter command --adapter-config "$CONFIG" --max-workers 1 --steps orient,patterns,boundaries .
  assert_rc 0
  assert_jq .interrogate/run.json '[.steps[] | select(.part // "" | startswith("worker"))] | length == 1 and .[0].modules == ["app/api", "app/db"]'
}

test_fallback_claude_no_subagents_denies_agent_tool() {
  interrogate --no-subagents --steps orient,patterns,boundaries .
  assert_rc 0
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "boundaries")] | all(.disallowed_tools | index("Agent") != null)'
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "boundaries")] | length == 3'
  # Workers get rendered text; the combining session still uses the plugin command.
  [ "$(jq -s -r '[.[] | select(.what == "worker")][0].args[1] | test("^You are helping assess")' "$TMP/fake.log")" = "true" ] \
    || fail "worker prompt was not the rendered worker template"
}

test_subagents_used_when_supported() {
  interrogate --steps orient,patterns,boundaries .
  assert_rc 0
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "boundaries")] | length == 1 and .[0].fan_out == "subagents available to the session"'
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "boundaries")][0].disallowed_tools | index("Agent") == null'
}

# ---------------------------------------------------------------------------
# Citation and edge gates.
# ---------------------------------------------------------------------------

test_gate_citation_failure_stops() {
  FAKE_BAD_CITATION=orient interrogate --steps orient,patterns .
  assert_rc 1
  assert_out "citations that don't resolve"
  assert_jq .interrogate/run.json '.steps[0].citations.failed == 1'
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "patterns")] | length == 0'
  assert_jq .interrogate/citations.json '[.citations[] | select(.status == "fail") | .citation] == ["app/missing.py:9"]'
}

test_gate_citation_failure_warn_continues() {
  FAKE_BAD_CITATION=orient interrogate --check-policy warn --steps orient,patterns .
  assert_rc 0
  assert_out "warning (--check-policy warn"
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "patterns")] | length == 1'
  # Every later check fails too while the bad citation stays in the notes.
  assert_jq .interrogate/run.json '(.flagged_checks | length) == 2 and .flagged_checks[0].step == "orient" and (.flagged_checks | all(.check == "citations"))'
}

test_gate_edge_failure_stops() {
  FAKE_BAD_EDGE=1 interrogate --steps orient,patterns,boundaries,trace .
  assert_rc 1
  assert_out "contradict the measured imports"
  assert_jq .interrogate/edges.json '.summary.failed >= 1'
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "trace")] | length == 0'
}

test_gate_edge_failure_warn_continues() {
  FAKE_BAD_EDGE=1 interrogate --check-policy warn --steps orient,patterns,boundaries,trace .
  assert_rc 0
  assert_jq .interrogate/run.json '.flagged_checks | map(.check) == ["edges"]'
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "trace")] | length == 1'
}

test_gate_existing_bad_notes_checked_at_start() {
  interrogate --steps orient .
  assert_rc 0
  echo "See app/nope.py:1." >> .interrogate/01-orient.md
  interrogate --steps patterns .
  assert_rc 1
  assert_out "existing notes have citations"
}

test_gate_no_verify_records_skip() {
  FAKE_BAD_CITATION=orient interrogate --no-verify --steps orient .
  assert_rc 0
  assert_jq .interrogate/run.json '.steps[0].citations.skipped == true'
}

# ---------------------------------------------------------------------------
# Adapter loading, healthchecks, and other failure paths.
# ---------------------------------------------------------------------------

test_adapter_unknown_name() {
  interrogate --adapter nope --steps orient .
  assert_rc 2
  assert_out "no adapter 'nope'"
}

test_adapter_contract_enforced() {
  # A copy of the plugin with two broken adapters.
  local p="$TMP/plugin-copy"
  mkdir -p "$p"
  cp -R "$ROOT/bin" "$ROOT/lib" "$ROOT/skills" "$ROOT/prompts" "$ROOT/.claude-plugin" "$p/"
  printf 'adapter_name() { echo partial; }\n' > "$p/lib/adapters/partial.sh"
  { cat "$ROOT/lib/adapters/claude_cli.sh"; printf 'die() { echo hijacked; }\n'; } > "$p/lib/adapters/shadow.sh"
  OUT_LOG="$TMP/out.contract.log"
  PATH="$FAKE_BIN:$PATH" "$p/bin/interrogate" --adapter partial --steps orient . > "$OUT_LOG" 2>&1; RC=$?
  assert_rc 2
  assert_out "does not define adapter_capabilities"
  PATH="$FAKE_BIN:$PATH" "$p/bin/interrogate" --adapter shadow --steps orient . > "$OUT_LOG" 2>&1; RC=$?
  assert_rc 2
  assert_out "redefines runner functions: die"
}

test_adapter_command_needs_config() {
  INTERROGATE_ADAPTER_CONFIG="" interrogate --adapter command --steps orient .
  assert_rc 2
  assert_out "needs a config file"
}

test_adapter_command_bad_config() {
  printf '{"command": "not-an-array"}' > "$TMP/bad.json"
  interrogate --adapter command --adapter-config "$TMP/bad.json" --steps orient .
  assert_rc 2
  assert_out '"command" must be a non-empty array'
  printf '{"command": ["x"], "capabilities": {"write_sandbox": "enforced"}}' > "$TMP/bad2.json"
  interrogate --adapter command --adapter-config "$TMP/bad2.json" --steps orient .
  assert_rc 2
  assert_out "not a known capability"
}

test_adapter_command_missing_binary() {
  jq '.command = ["no-such-agent-binary"]' "$CONFIG" > "$TMP/missing.json"
  interrogate --adapter command --adapter-config "$TMP/missing.json" --steps orient .
  assert_rc 127
  assert_out "'no-such-agent-binary' is not on PATH"
  [ ! -e .interrogate/run.json ] || fail "run.json written although the adapter wasn't ready"
}

test_adapter_command_missing_env() {
  jq '.required_env = ["INTERROGATE_TEST_UNSET_VAR"]' "$CONFIG" > "$TMP/env.json"
  INTERROGATE_TEST_UNSET_VAR="" interrogate --adapter command --adapter-config "$TMP/env.json" --steps orient .
  assert_rc 2
  assert_out "INTERROGATE_TEST_UNSET_VAR"
}

test_adapter_command_refuses_require_provider() {
  interrogate --adapter command --adapter-config "$CONFIG" --require-provider anthropic --steps orient .
  assert_rc 1
  assert_out "cannot verify where the agent sends code"
}

test_adapter_claude_missing_binary() {
  # A PATH with git and jq but no claude.
  local bin="$TMP/nobin"
  mkdir -p "$bin"
  local t
  for t in git jq awk sed grep sort cut tr head tail wc find mktemp date od dirname basename cat mv rm mkdir cp cmp comm paste shasum sha256sum uname id env bash touch ls tee; do
    command -v "$t" >/dev/null 2>&1 && ln -sf "$(command -v "$t")" "$bin/$t"
  done
  OUT_LOG="$TMP/out.nobin.log"
  PATH="$bin" "$ROOT/bin/interrogate" --steps orient . > "$OUT_LOG" 2>&1
  RC=$?
  assert_rc 127
  assert_out "claude CLI is not on PATH"
}

test_adapter_failed_session_recorded() {
  FAKE_FAIL=orient interrogate --steps orient,patterns .
  assert_rc 1
  assert_out "session failed during step 'orient'"
  assert_jq .interrogate/run.json '.steps[0].status == "failed"'
}

test_adapter_no_notes_written() {
  FAKE_NO_NOTES=orient interrogate --adapter command --adapter-config "$CONFIG" --steps orient .
  assert_rc 1
  assert_out "finished without writing"
}

test_dry_run_both_adapters() {
  interrogate --dry-run --steps orient,boundaries .
  assert_rc 0
  assert_out "claude -p /interrogate:orient"
  interrogate --dry-run --adapter command --adapter-config "$CONFIG" --steps orient,boundaries .
  assert_rc 0
  assert_out "fresh worktree at the pinned commit"
  assert_out "worker 1/2"
  [ ! -e .interrogate/run.json ] || fail "dry run wrote run.json"
}

test_step_subcommand_reruns_one_step() {
  interrogate --steps orient .
  assert_rc 0
  interrogate step orient .
  assert_rc 0
  assert_jq .interrogate/run.json '[.steps[] | select(.step == "orient" and .status == "completed")] | length == 2'
  interrogate step bogus .
  assert_rc 2
}

test_capture_writes_architecture_md() {
  interrogate --adapter command --adapter-config "$CONFIG" --steps orient,patterns,boundaries,trace,hotspots,critique,capture .
  assert_rc 0
  [ -s ARCHITECTURE.md ] || fail "ARCHITECTURE.md not copied back from the worktree"
  assert_jq .interrogate/run.json '.architecture_md.written_by_run == true'
}

test_compare_runs_reads_new_records() {
  interrogate --run-dir .interrogate/runs/a --steps orient,patterns .
  assert_rc 0
  interrogate --adapter command --adapter-config "$CONFIG" --run-dir .interrogate/runs/b --steps orient,patterns .
  assert_rc 0
  OUT_LOG="$TMP/out.cmp.log"
  "$ROOT/bin/compare-runs" .interrogate/runs/a .interrogate/runs/b > "$OUT_LOG" 2>&1
  RC=$?
  assert_rc 0
  assert_out "patterns"
}

# ---------------------------------------------------------------------------

echo "interrogate tests ($(bash --version | head -n1 | sed 's/ (.*//'), fixtures in $TMP"
for t in $(declare -F | awk '{print $3}' | grep '^test_' | sed 's/^test_//'); do
  run_test "$t"
done
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || { echo "failed:$FAILED_NAMES"; exit 1; }
