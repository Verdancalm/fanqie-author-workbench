#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
architecture="$(uname -m)"
app="$project_dir/build/番茄作者工作台.app"
contents="$app/Contents"
executable="$contents/MacOS/FanqieWorkbench"

if [[ "$architecture" != arm64 && "$architecture" != x86_64 ]]; then
    printf '不支持的架构：%s\n' "$architecture" >&2
    exit 1
fi

mkdir -p "$contents/MacOS"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -O \
    -target "${architecture}-apple-macos14.0" \
    "$project_dir/Sources/Workbench.swift" -o "$executable"
cp "$project_dir/Sources/Info.plist" "$contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '构建完成：%s\n' "$app"
