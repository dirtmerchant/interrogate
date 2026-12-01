#!/usr/bin/env bash
# The scripted demo, meant to run inside `asciinema rec` (see record.sh).
# Everything it runs is real: a real model session per step, the real
# checks. Captions are printed in amber; trim.sh keeps the pauses after
# captions and shortens the waits for the model.
#
#   demo/demo.sh FIXTURE-DIR
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="${1:?usage: demo.sh FIXTURE-DIR}"
MODEL="${DEMO_MODEL:-claude-sonnet-5-5}"
export PATH="$ROOT/bin:$PATH" GIT_PAGER=cat PAGER=cat
cd "$FIX"

A=$'\033[38;5;214m'; B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; R=$'\033[0m'

caption() { printf '\n%s# %s%s\n' "$A" "$1" "$R"; sleep "${2:-2.2}"; }
# Hold the screen. The empty dim sequence tells trim.sh this pause is meant.
hold() { printf '%s%s' "$D" "$R"; sleep "${1:-2}"; }
# Show a command being typed, then run CMD (defaults to the shown text).
run() {
  local shown="$1" cmd="${2:-$1}" i
  printf '%s$ %s' "$G" "$R"
  for ((i = 0; i < ${#shown}; i++)); do printf '%s' "${shown:i:1}"; sleep 0.018; done
  printf '\n'
  sleep 0.3
  eval "$cmd"
}
# Keep progress, checks, and stop messages; cut each line to the width.
progress() {
  awk '/^== (measuring|orient|patterns|boundaries|[a-z]+: checking)|^   \. |^citations: |^edges: |^check: |^verify: |^  (CHANGED|MISSING) |^interrogate: |^  FAIL / {
         if (/^   \. / && length($0) > 98) $0 = substr($0, 1, 97) "…"
         print; fflush() }'
}

clear
printf '%sinterrogate 0.1.0%s  architecture assessment for unfamiliar code\n' "$B" "$R"
printf '%sone fresh model session per step · every path:line citation checked · run pinned to a commit%s\n' "$D" "$R"
printf '%sReal run: %s, low effort. Model waits are cut short; output filtered to progress lines.%s\n' "$D" "$MODEL" "$R"
sleep 3

caption "A small repo. One planted problem: shop/db imports shop/api."
run "git log --oneline"
hold 1.5

caption "Run three steps. The runner pins the commit and measures it first, with no model."
run "interrogate --model $MODEL --effort low --steps orient,patterns,boundaries ." \
    "interrogate --model $MODEL --effort low --steps orient,patterns,boundaries . 2>&1 | progress"

hold 2
E=.interrogate/edges.json
if [ -f "$E" ] && [ "$(jq '.summary.violations_confirmed // 0' "$E")" -gt 0 ]; then
  caption "The boundaries notes name the violation; check-edges matched it against imports.tsv."
elif [ -f "$E" ] && [ "$(jq '.summary.violations // 0' "$E")" -gt 0 ]; then
  caption "The boundaries notes list a violation; check-edges could not match it to a measured import."
else
  caption "This run's boundaries notes list no violation. Model output varies between runs."
fi
run "sed -n '/findings-index: violations/,\$p' .interrogate/03-boundaries.md"
hold 3.5

clear
# A code file the notes actually cite in this take (not the one we break below).
CITED="$(grep -ohE 'shop/[a-z/_]+\.py:[0-9]' .interrogate/0*.md | cut -d: -f1 | grep -v '^shop/api/handlers.py$' | sort | uniq -c | sort -rn | awk 'NR == 1 { print $2 }')"
CITED="${CITED:-shop/util/money.py}"
N="$(grep -ohE "$CITED:[0-9]" .interrogate/0*.md | wc -l | tr -d ' ')"
if [ "$N" -gt 0 ]; then
  caption "HEAD moves on: delete $CITED, which the notes cite $N times. The check still resolves at the pinned commit."
else
  caption "HEAD moves on: delete $CITED. The check resolves against the pinned commit, not HEAD."
fi
run "git rm -q $CITED && git commit -qm 'drop ${CITED##*/}'"
run "interrogate check ." "interrogate check . 2>&1 | progress"
hold 2

caption "Now break a citation by hand."
run "echo 'See shop/api/handlers.py:99.' >> .interrogate/01-orient.md"
run "interrogate check ." "interrogate check . 2>&1 | progress"
run "interrogate verify ." "interrogate verify . 2>&1 | progress"
hold 2

caption "A pass means the cited line exists, not that it supports the claim." 1.5
printf '%sThe findings are still the model'"'"'s judgment. 0.1.0: critique and capture not yet run on a model.%s\n' "$D" "$R"
sleep 2.5
