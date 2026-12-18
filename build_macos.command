#!/bin/bash
# build_macos.command
# macOS 双击即可执行的构建脚本:
#   1) 清理 build 目录
#   2) flutter build macos --release 编译
#   3) 复制 .app 到 dist/
#   4) 再次清理 build 目录(释放磁盘空间)
set -euo pipefail

# 切到脚本所在目录(项目根)
cd "$(dirname "$0")"

APP_NAME="commandcode_server"
DIST_DIR="dist"
BUILD_DIR_BASE="build/macos/Build/Products/Release"

echo "==> [1/4] 清理 build 目录"
rm -rf build
rm -rf ./.dart_tool/flutter_build

echo "==> [2/4] flutter build macos --release"
flutter build macos --release

# 构建时 Xcode 会写入真实 .app 文件名(macos/Flutter/ephemeral/.app_filename),优先采用
if [ -f "macos/Flutter/ephemeral/.app_filename" ]; then
  APP_NAME="$(xargs < macos/Flutter/ephemeral/.app_filename)"
fi
BUILD_APP="${BUILD_DIR_BASE}/${APP_NAME}"

if [ ! -d "${BUILD_APP}" ]; then
  echo "错误: 未找到构建产物 ${BUILD_APP}" >&2
  exit 1
fi

echo "==> [3/4] 复制 ${APP_NAME} 到 ${DIST_DIR}/"
rm -rf "${DIST_DIR}/${APP_NAME}"
mkdir -p "${DIST_DIR}"
cp -R "${BUILD_APP}" "${DIST_DIR}/"

echo "==> [4/4] 清理 build 缓存"
rm -rf build

echo "==> 完成: ${DIST_DIR}/${APP_NAME}"