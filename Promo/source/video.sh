#!/bin/bash
# Run with bash video.sh, on macOS with FFmpeg, Python 3 and clang.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/film" "$tmp/music.wav"; rmdir "$tmp"' EXIT
clang++ -std=c++17 -O3 -fobjc-arc -framework AppKit -framework CoreText film.mm -o "$tmp/film"
python3 score.py "$tmp/music.wav"
render() {
 local name="$1" factor="$2" source="$3" size="$4"
 shift 4
 "$tmp/film" "$factor" 0 1080 1 "$@" | ffmpeg -hide_banner -loglevel error -stats -y -f rawvideo -pixel_format rgba -video_size "$source" -framerate 60 -i - -i "$tmp/music.wav" \
   -vf "scale=$size:flags=lanczos:out_color_matrix=bt709,format=yuv420p" -colorspace bt709 -color_trc bt709 -color_primaries bt709 \
   -c:v libx264 -crf 15 -threads 6 -preset fast -g 120 -c:a aac -b:a 256k -movflags +faststart -metadata title=SKYNT "../$name.mp4"
 ffmpeg -loglevel error -y -ss 15.8 -i "../$name.mp4" -frames:v 1 "../$name.png"
}
if [[ "${1:-}" != horizontal ]]; then render SKYNT-Vertical 1 1440x2560 1080:1920 portrait; fi
if [[ "${1:-}" != vertical ]]; then render SKYNT 1.5 2880x1620 1920:1080; fi
