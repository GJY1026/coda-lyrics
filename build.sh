#!/bin/bash
# 构建 CodaLyrics dylib —— v7 纯 Objective-C（无 Swift、无内存扫描）
set -e
cd "$(dirname "$0")"

SDK_SIM=$(xcrun --sdk iphonesimulator --show-sdk-path)
SDK_DEV=$(xcrun --sdk iphoneos --show-sdk-path)
SRC=src
OUT=build

build() {
    local TARGET=$1 SDK=$2 NAME=$3
    local O=$OUT/$NAME
    rm -rf "$O"; mkdir -p "$O"
    xcrun clang -target $TARGET -isysroot $SDK -arch arm64 \
        -fobjc-arc -O2 -fmodules \
        -dynamiclib -install_name @rpath/CodaLyrics.dylib \
        -framework Foundation -framework UIKit -framework MediaPlayer \
        -lobjc \
        $SRC/thin.m -o "$O/CodaLyrics.dylib"
    /opt/homebrew/bin/ldid -S "$O/CodaLyrics.dylib" 2>/dev/null \
      && echo "built: $O/CodaLyrics.dylib (signed)" \
      || echo "built: $O/CodaLyrics.dylib (UNSIGNED!)"
    echo "--- 依赖检查（不应出现 swift）:"
    otool -L "$O/CodaLyrics.dylib" | tail -n +2 | sed 's/^/    /'
}

case "${1:-all}" in
    sim) build arm64-apple-ios16.0-simulator $SDK_SIM sim ;;
    dev) build arm64-apple-ios16.0 $SDK_DEV dev ;;
    all) build arm64-apple-ios16.0 $SDK_DEV dev; build arm64-apple-ios16.0-simulator $SDK_SIM sim ;;
esac
