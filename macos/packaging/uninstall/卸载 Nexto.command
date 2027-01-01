#!/bin/bash
# Nexto 完整卸载脚本（macOS）
# 删除应用本体 + 全部用户数据（含登录态、订阅配置、缓存、偏好设置）。
# 双击运行即可；也可在终端执行：bash "卸载 Nexto.command"

set -u

APP_NAME="Nexto"
BUNDLE_ID="com.appshub.bettbox"

echo "=============================================="
echo " Nexto 完整卸载"
echo "=============================================="
echo "将删除以下内容："
echo "  - /Applications/${APP_NAME}.app"
echo "  - ~/Library/Application Support/${BUNDLE_ID}"
echo "  - ~/Library/Preferences/${BUNDLE_ID}.plist"
echo "  - ~/Library/Caches/${BUNDLE_ID}"
echo "  - ~/Library/Logs/${APP_NAME}"
echo "  - 其他系统级缓存与状态文件"
echo ""
echo "此操作不可恢复，卸载后重装将回到全新登录界面。"
echo ""
read -r -p "确认继续？输入 y 回车确认，其他任意键取消: " ans
case "$ans" in
  y|Y) ;;
  *) echo "已取消，未做任何修改。"; exit 0 ;;
esac

echo ""
echo "[1/4] 退出正在运行的进程..."
osascript -e "quit app \"${APP_NAME}\"" >/dev/null 2>&1
pkill -f "${APP_NAME}.app/Contents/MacOS/${APP_NAME}" >/dev/null 2>&1
pkill -f "${APP_NAME}Core" >/dev/null 2>&1
pkill -f "${APP_NAME}Helper" >/dev/null 2>&1
sleep 1

echo "[2/4] 删除应用本体..."
for p in "/Applications/${APP_NAME}.app" "${HOME}/Applications/${APP_NAME}.app"; do
  if [ -d "$p" ]; then
    rm -rf "$p" && echo "  已删除 $p"
  fi
done

echo "[3/4] 删除用户数据与登录态..."
TARGETS=(
  "${HOME}/Library/Application Support/${BUNDLE_ID}"
  "${HOME}/Library/Application Support/${APP_NAME}"
  "${HOME}/Library/Preferences/${BUNDLE_ID}.plist"
  "${HOME}/Library/Preferences/${BUNDLE_ID}.plist.lockfile"
  "${HOME}/Library/Caches/${BUNDLE_ID}"
  "${HOME}/Library/Caches/${APP_NAME}"
  "${HOME}/Library/Logs/${APP_NAME}"
  "${HOME}/Library/Saved Application State/${BUNDLE_ID}.savedState"
  "${HOME}/Library/WebKit/${BUNDLE_ID}"
  "${HOME}/Library/Containers/${BUNDLE_ID}"
  "${HOME}/Library/HTTPStorages/${BUNDLE_ID}"
  "${HOME}/Library/HTTPStorages/${BUNDLE_ID}.binarycookies"
)
for t in "${TARGETS[@]}"; do
  if [ -e "$t" ]; then
    rm -rf "$t" && echo "  已删除 $t"
  fi
done

# 组容器与 LaunchAgents（存在才删）
for g in "${HOME}/Library/Group Containers/${BUNDLE_ID}"*; do
  [ -e "$g" ] && rm -rf "$g" && echo "  已删除 $g"
done
for l in "${HOME}/Library/LaunchAgents/${BUNDLE_ID}"*.plist; do
  [ -e "$l" ] && rm -f "$l" && echo "  已删除 $l"
done

echo "[4/4] 刷新 LaunchServices 缓存..."
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -kill -r -domain local -domain system -domain user >/dev/null 2>&1

echo ""
echo "=============================================="
echo " 卸载完成，所有数据已清除。"
echo "=============================================="
echo ""
read -r -p "按回车键关闭窗口..." _