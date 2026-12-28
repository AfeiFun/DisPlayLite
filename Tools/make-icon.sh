#!/usr/bin/env bash
# 渲染 1024 源图，切成 iconset，组装 Resources/AppIcon.icns。
set -euo pipefail

cd "$(dirname "$0")/.."

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "==> 渲染源图"
swift Tools/MakeIcon.swift "$WORK"
SRC="$WORK/icon-1024.png"

echo "==> 生成 iconset"
SET="$WORK/AppIcon.iconset"
mkdir -p "$SET"
for spec in "16:16x16" "32:16x16@2x" "32:32x32" "64:32x32@2x" \
            "128:128x128" "256:128x128@2x" "256:256x256" "512:256x256@2x" \
            "512:512x512" "1024:512x512@2x"; do
  px="${spec%%:*}"
  name="${spec##*:}"
  sips -z "$px" "$px" "$SRC" --out "$SET/icon_$name.png" >/dev/null
done

echo "==> 组装 icns"
mkdir -p Resources
iconutil -c icns "$SET" -o Resources/AppIcon.icns

echo "==> 完成: Resources/AppIcon.icns"
