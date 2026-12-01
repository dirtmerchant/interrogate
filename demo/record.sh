#!/usr/bin/env bash
# Record the demo: build a fresh fixture, record demo.sh with asciinema,
# trim the model waits, and render demo.gif and demo.mp4 (1920x1080).
# Runs real model sessions: three steps cost roughly $0.35 with the default
# model at low effort.
#
#   demo/record.sh OUT-DIR
# Needs asciinema 3, agg, ffmpeg, and everything bin/interrogate needs.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="${1:?usage: record.sh OUT-DIR}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
for t in asciinema agg ffmpeg; do command -v "$t" >/dev/null || { echo "record: $t is not installed" >&2; exit 127; }; done
rm -rf "$out/fixture"
"$ROOT/demo/make-fixture.sh" "$out/fixture"
asciinema rec --overwrite --quiet -f asciicast-v3 --window-size 100x30 \
  -c "$ROOT/demo/demo.sh $out/fixture" "$out/raw.cast"
"$ROOT/demo/trim.sh" "$out/raw.cast" "$out/demo.cast"
agg --font-family "Menlo" --font-size 26 --theme monokai --last-frame-duration 4 "$out/demo.cast" "$out/demo.gif"
ffmpeg -y -loglevel error -i "$out/demo.gif" \
  -vf "scale=1840:1020:force_original_aspect_ratio=decrease:flags=lanczos,scale=trunc(iw/2)*2:trunc(ih/2)*2,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:color=0x272822,fps=30,format=yuv420p" \
  -movflags +faststart -c:v libx264 -crf 20 "$out/demo.mp4"
ffprobe -v error -show_entries format=duration -of csv=p=0 "$out/demo.mp4" | xargs printf 'record: %s/demo.mp4, %ss\n' "$out"
