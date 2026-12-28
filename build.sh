#!/usr/bin/env bash
# 构建 DisPlayLite.app 并安装到 /Applications（仅 Apple 芯片）。
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="DisPlayLite"
DEST="${1:-/Applications}"
APP="$DEST/$APP_NAME.app"
# 权限授权跟签名身份绑定：用固定证书签名，更新后才不用重新授权。
# 证书取自环境变量 SIGN_IDENTITY 或本地文件 .signing-identity（不提交），都没有就用临时签名。
IDENTITY="${SIGN_IDENTITY:-$(cat .signing-identity 2>/dev/null || echo -)}"

echo "==> 编译"
swift build -c release --arch arm64
BIN=$(swift build -c release --arch arm64 --show-bin-path)/$APP_NAME

[ -f Resources/AppIcon.icns ] || ./Tools/make-icon.sh

echo "==> 组装 $APP"
pkill -x "$APP_NAME" 2>/dev/null && sleep 1 || true
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [ "$IDENTITY" = "-" ]; then
  echo "==> 签名（临时签名，每次重新构建后可能需要重新授权）"
else
  echo "==> 签名"
fi
# 应用持有辅助功能和录音权限，开启 Hardened Runtime 防止其他程序注入代码借用这些权限。
codesign --force --options runtime --sign "$IDENTITY" "$APP"

echo "==> 完成: $APP"
