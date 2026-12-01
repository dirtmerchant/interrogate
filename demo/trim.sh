#!/usr/bin/env bash
# Shorten the waits in an asciicast v3 recording (one interval per event).
# A gap longer than MAX seconds becomes CUT seconds, except a gap that
# follows a caption (amber) or a dim title line: those are deliberate pauses.
#
#   demo/trim.sh IN.cast OUT.cast [MAX=0.8] [CUT=0.25]
set -euo pipefail
in="${1:?usage: trim.sh IN.cast OUT.cast}" out="${2:?}" max="${3:-0.8}" cut="${4:-0.25}"
head -n1 "$in" | jq -e '.version == 3' >/dev/null || { echo "trim: $in is not an asciicast v3 file" >&2; exit 2; }
jq -c -n --argjson max "$max" --argjson cut "$cut" '
  input,
  foreach inputs as $e ({keep: false, ev: null};
    .ev = (if ($e[0] > $max) and (.keep | not) then [$cut] + $e[1:] else $e end)
    | if $e[1] == "o" then .keep = ($e[2] | test("\u001b\\[38;5;214m|\u001b\\[2m")) else . end;
    .ev)' "$in" > "$out"
awk 'NR > 1' "$in" | jq -s 'map(.[0]) | add | floor' | xargs printf 'trim: %ss recorded -> '
awk 'NR > 1' "$out" | jq -s 'map(.[0]) | add | floor' | xargs printf '%ss after trimming\n'
