#!/bin/bash
set -eu
cd "$(dirname "$0")"
sed '/^void glass(/,$d' ../../source/film.mm > "$1/drawing.h"
clang++ -I"$1" -O3 -std=c++17 -fobjc-arc -framework AppKit -framework CoreText desktop.mm -o "$1/desktop"
