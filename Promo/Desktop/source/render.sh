#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bash compile.sh "$1"
cd "$1"
size=1920x1080
output=movie
if [[ "${2:-}" == vertical ]]; then size=1080x1920; output=vertical; fi
shift
./desktop 1 0 1320 1 "$@" | ffmpeg -loglevel error -stats -y -f rawvideo -pixel_format rgba -video_size "$size" -framerate 60 -i - -vf 'scale=iw:ih:out_color_matrix=bt709,format=yuv420p' -colorspace bt709 -color_trc bt709 -color_primaries bt709 -c:v libx264 -crf 15 -threads 6 -preset fast -g 120 "$output.mp4"
