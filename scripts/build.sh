#!/bin/zsh
set -euo pipefail

# PicPress 一键构建与打包脚本
# 用法：./scripts/build.sh [--tag arm64_sequoia]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_WF="$ROOT_DIR/build/本地压缩图片.workflow"
RES_DIR="$BUILD_WF/Contents/Resources"
ARCH="$(uname -m)"
PKG_DIR="$ROOT_DIR/dist/PicPress-macOS"
ZIP_PATH="$ROOT_DIR/dist/PicPress-macOS-${ARCH}.zip"

echo "=== 1/5 准备 .workflow 模板 ==="
rm -rf "$BUILD_WF"
mkdir -p "$RES_DIR"
cp -R "$ROOT_DIR/workflow/本地压缩图片.workflow/Contents/Info.plist" "$BUILD_WF/Contents/"
cp -R "$ROOT_DIR/workflow/本地压缩图片.workflow/Contents/document.wflow" "$BUILD_WF/Contents/"

echo "=== 2/5 编译 Swift 主程序 ==="
swiftc -O -parse-as-library \
  "$ROOT_DIR/src/LocalImageCompressor.swift" \
  -o "$RES_DIR/LocalImageCompressor"
/usr/bin/codesign --force --sign - "$RES_DIR/LocalImageCompressor"

echo "=== 3/5 生成应用图标 ==="
swift "$ROOT_DIR/src/generate_icon.swift" "$RES_DIR/AppIcon.png"

echo "=== 4/5 拉取并重定位内置压缩引擎 ==="
python3 "$ROOT_DIR/scripts/bundle_engines.py" "$@"

echo "=== 5/5 组装分发包与压缩归档 ==="
rm -rf "$PKG_DIR" "$ZIP_PATH"
mkdir -p "$PKG_DIR"
/usr/bin/ditto "$BUILD_WF" "$PKG_DIR/本地压缩图片.workflow"
cp "$ROOT_DIR/installer/点我安装.command" "$PKG_DIR/"
cp "$ROOT_DIR/installer/点我卸载.command" "$PKG_DIR/"
cp "$ROOT_DIR/installer/使用说明.txt" "$PKG_DIR/"
chmod +x "$PKG_DIR/点我安装.command" "$PKG_DIR/点我卸载.command"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$PKG_DIR" "$ZIP_PATH"

echo ""
echo "✅ 构建完成！"
echo "   分发目录：$PKG_DIR"
echo "   压缩包：  $ZIP_PATH ($(du -h "$ZIP_PATH" | awk '{print $1}'))"
