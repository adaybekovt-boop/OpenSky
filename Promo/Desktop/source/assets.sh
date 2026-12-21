#!/bin/bash
set -eu
cd "$(dirname "$0")"
src=../../../Sources/SkyDriveUI/StickerBoard.swift
{
 echo 'import SwiftUI'
 echo 'enum StickerBoard { static let width: CGFloat = 190 }'
 sed -n '/^final class StickerHover:/,/^}/p; /^struct StickerView:/,$p' "$src"
 cat ../../../Sources/SkyDriveCore/Library/TimerFormat.swift
 sed -n '/^final class PillState:/,/^}/p; /^struct PillView:/,/^}/p' ../../../Sources/SkyDriveUI/NotchPill.swift
 cat panel.swift assets.swift
} > "$1/assets.swift"
cd "$1"
swiftc -swift-version 6 -module-cache-path "$1/cache" assets.swift -o assets
