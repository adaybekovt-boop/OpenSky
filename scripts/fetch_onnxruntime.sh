#!/usr/bin/env bash
# Puts ONNX Runtime (Microsoft, MIT) into Vendor/onnxruntime: GigaAM speech recognition loads it at run time.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="1.32.0"
DEST="$ROOT_DIR/Vendor/onnxruntime"
mkdir -p "$DEST"
TMP="$(mktemp -d)"
curl -fsSL "https://github.com/microsoft/onnxruntime/releases/download/v$VERSION/onnxruntime-osx-arm64-$VERSION.tgz" -o "$TMP/ort.tgz"
tar xzf "$TMP/ort.tgz" -C "$TMP"
cp "$TMP/onnxruntime-osx-arm64-$VERSION/lib/libonnxruntime.$VERSION.dylib" "$DEST/libonnxruntime.dylib"
rm -rf "$TMP"
echo "ONNX Runtime $VERSION → $DEST"
