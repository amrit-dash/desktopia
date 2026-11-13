#!/bin/bash
# 从源码构建 macOS 版 Deskland Preview：只需要 Xcode 命令行工具（swiftc），不需要 Xcode 工程。
#   host-mac/build.sh            构建 host-mac/build/Deskland Preview.app（页面复制进包内）
#   host-mac/build.sh --dev      页面用符号链接指向仓库里的 prototype/，改主题后菜单"重新载入"即可
#   host-mac/build.sh --universal  同时编译 arm64 和 x86_64
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
DEV=0; UNIVERSAL=0
for a in "$@"; do
  case "$a" in
    --dev) DEV=1 ;;
    --universal) UNIVERSAL=1 ;;
    *) echo "未知参数：$a"; exit 2 ;;
  esac
done

VERSION="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["version"])' "$ROOT/tools/version.json")"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "版本号无效：$VERSION"; exit 1; }
BUNDLE_ID="app.deskland.preview.mac"
APP="build/Deskland Preview.app"
MIN_OS="13.0"
SOURCES=(Support.swift Desktop.swift Web.swift Wallpaper.swift SettingsWindow.swift AppController.swift main.swift)

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj

compile() {  # $1 = arch
  swiftc -O -swift-version 5 -target "$1-apple-macos$MIN_OS" -module-name Deskland \
    -framework AppKit -framework WebKit -framework Carbon -framework ServiceManagement -framework ApplicationServices \
    -o "build/obj/Deskland-$1" "${SOURCES[@]}"
}
if [[ $UNIVERSAL == 1 ]]; then
  compile arm64; compile x86_64
  lipo -create -output "$APP/Contents/MacOS/Deskland" build/obj/Deskland-arm64 build/obj/Deskland-x86_64
else
  ARCH="$(uname -m)"; compile "$ARCH"
  cp "build/obj/Deskland-$ARCH" "$APP/Contents/MacOS/Deskland"
fi

sed -e "s/__VERSION__/$VERSION/g" -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" -e "s/__MIN_OS__/$MIN_OS/g" Info.plist > "$APP/Contents/Info.plist"

# 图标：由 Windows 版的 .ico 生成 .icns
ICONSET="build/obj/AppIcon.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
sips -s format png "$ROOT/host/DesklandPreview.ico" --out build/obj/icon.png >/dev/null
for s in 16 32 128 256; do
  sips -z $s $s build/obj/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); sips -z $d $d build/obj/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# 主题页面
if [[ $DEV == 1 ]]; then
  ln -s "$ROOT/prototype" "$APP/Contents/Resources/prototype"
else
  rsync -a --delete --exclude '.DS_Store' --exclude 'serve.mjs' "$ROOT/prototype/" "$APP/Contents/Resources/prototype/"
fi

# 本地签名（ad-hoc）。指定固定的指定要求，让重新构建后"辅助功能 / 自动化"授权尽量保持有效
codesign --force --sign - --identifier "$BUNDLE_ID" \
  --requirements "=designated => identifier \"$BUNDLE_ID\"" \
  --options runtime --entitlements entitlements.plist "$APP"

echo "构建完成：host-mac/$APP（版本 $VERSION）"
