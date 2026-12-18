#!/bin/zsh
set -e

DEST_WF="$HOME/Library/Services/本地压缩图片.workflow"

echo "======================================"
echo "   PicPress（本地压缩图片）- 卸载工具"
echo "======================================"
echo ""

if [ -d "$DEST_WF" ]; then
  rm -rf "$DEST_WF"
  /System/Library/CoreServices/pbs -flush >/dev/null 2>&1 || true
  /System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true
  echo "✅ 已移除「本地压缩图片」右键快速操作。"
else
  echo "ℹ️ 当前系统中未安装「本地压缩图片」。"
fi

echo ""
read -k 1 "?按任意键关闭此窗口..."
echo ""
