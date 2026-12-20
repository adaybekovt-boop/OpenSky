#!/usr/bin/env bash
# swift test with the Swift Testing macros plugin (Command Line Tools only, no Xcode).
set -euo pipefail
cd "$(dirname "$0")/.."
PLUGINS="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
exec swift test --no-parallel -Xswiftc -plugin-path -Xswiftc "$PLUGINS" "$@"
