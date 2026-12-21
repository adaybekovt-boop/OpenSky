#!/bin/bash
# Run locally on the Mac. Only the offscreen asset renderer needs a GUI session.
set -euo pipefail
cd "$(dirname "$0")"
src=$PWD
dest=$(cd .. && pwd)
d=$(mktemp -d)
echo "Render directory $d"
bash assets.sh "$d"
cp ../../../Resources/LogoMark.png "$d/mark.png"
cp ../../../Resources/Logo-source.png "$d/icon.png"
cd "$d"
./assets
test -s arrow.png
ffmpeg -loglevel error -i /System/Library/CoreServices/DefaultDesktop.heic -frames:v 1 DefaultDesktop.png
ffmpeg -loglevel error -i "/System/Library/Desktop Pictures/Sonoma.heic" -frames:v 1 Sonoma.png
ffmpeg -loglevel error -i DefaultDesktop.png -vf 'crop=3456:2160,scale=2880:1800' wall.jpg
ffmpeg -loglevel error -i DefaultDesktop.png -vf 'crop=3456:2160,scale=1440:900,gblur=sigma=18' -q:v 2 soft.jpg
ffmpeg -loglevel error -i Sonoma.png -vf 'crop=6016:3758,scale=1504:940' -q:v 2 son.jpg
python3 "$src/sound.py"
for mode in movie vertical; do
    name=SKYNT-Mac
    if [[ $mode = vertical ]]; then
        bash "$src/render.sh" "$d" vertical
        name=SKYNT-Mac-Vertical
    else
        bash "$src/render.sh" "$d"
    fi
    ffmpeg -loglevel error -y -i "$mode.mp4" -i master.wav -c:v copy -c:a aac -b:a 256k -movflags +faststart -metadata title="SKYNT — Новости" "$dest/$name.mp4"
    ffmpeg -loglevel error -y -ss 6.05 -i "$dest/$name.mp4" -frames:v 1 "$dest/$name.png"
done
