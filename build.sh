#!/usr/bin/env bash
set -euo pipefail

# 进入工程根目录
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="GPU VRAM Monitor.app"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MOD_CACHE="/tmp/gpu-vram-monitor-swift-cache"

echo "1. 清理并初始化构建目录..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$MOD_CACHE"

echo "2. 编译主程序 (Swift + Cocoa + IOKit)..."
swiftc -swift-version 5 -O \
  -module-cache-path "$MOD_CACHE" \
  -Xcc -fmodules-cache-path="$MOD_CACHE" \
  -framework Cocoa -framework IOKit \
  src/main.swift -o "$MACOS_DIR/GPUVRAMMonitor"

echo "3. 复制资源与配置..."
cp Info.plist "$CONTENTS_DIR/Info.plist"
cp assets/GPUVRAMMonitor.icns "$RESOURCES_DIR/GPUVRAMMonitor.icns"

echo "4. 执行本地 Ad-hoc 签名并校验..."
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "构建完成：$APP_BUNDLE"
