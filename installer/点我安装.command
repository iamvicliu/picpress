#!/bin/zsh
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_WF="$SCRIPT_DIR/本地压缩图片.workflow"
DEST_DIR="$HOME/Library/Services"
DEST_WF="$DEST_DIR/本地压缩图片.workflow"

echo "======================================"
echo "   PicPress（本地压缩图片）- Mac 安装"
echo "======================================"
echo ""

ARCH="$(uname -m)"
if [ "$ARCH" != "arm64" ]; then
  echo "❌ 当前安装包仅支持 Apple Silicon（M1 / M2 / M3 / M4 等 arm64 Mac）。"
  echo "   检测到本机芯片架构为：$ARCH"
  echo ""
  read -k 1 "?按任意键退出..."
  exit 1
fi

OS_VER="$(sw_vers -productVersion)"
OS_MAJOR="${OS_VER%%.*}"
if [ "$OS_MAJOR" -lt 15 ] 2>/dev/null; then
  echo "❌ 当前 macOS 版本为 $OS_VER，内置引擎需要 macOS 15（Sequoia）或更高版本。"
  echo ""
  read -k 1 "?按任意键退出..."
  exit 1
fi

if [ ! -d "$SRC_WF" ]; then
  echo "❌ 找不到安装包内的「本地压缩图片.workflow」，请确保先完整解压压缩包。"
  echo ""
  read -k 1 "?按任意键退出..."
  exit 1
fi

echo "正在安装到：$DEST_WF"
mkdir -p "$DEST_DIR"
rm -rf "$DEST_WF"
/usr/bin/ditto "$SRC_WF" "$DEST_WF"

echo "正在解除系统下载安全隔离标记..."
/usr/bin/xattr -dr com.apple.quarantine "$DEST_WF" 2>/dev/null || true

echo "正在刷新系统右键快速操作缓存..."
/System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
/System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true

echo ""
echo "✅ 安装完成！"
echo ""
echo "使用方法："
echo "  1. 在「访达」中选中 1 张或多张图片（支持 PNG / JPG / WebP / HEIC / GIF）"
echo "  2. 右键 →「快速操作」→「本地压缩图片」"
echo "  3. 压缩后的新图片会直接保存在原图同目录（文件名自动加 _tiny，不覆盖原图）"
echo ""
echo "💡 如果「快速操作」子菜单里暂未显示，点一下「快速操作 → 自定义…」勾选即可。"
echo ""

read -r "ANS?是否立即重启一次访达（Finder）以立刻刷新图标与菜单？[y/N] "
case "$ANS" in
  [yY]|[yY][eE][sS])
    killall Finder 2>/dev/null || true
    echo "已刷新访达。"
    ;;
  *)
    echo "跳过重启访达（如稍后右键菜单图标未更新，可按 Option + 右键点击程序坞访达图标 → 重新开启）。"
    ;;
esac

echo ""
read -k 1 "?按任意键关闭此窗口..."
echo ""
