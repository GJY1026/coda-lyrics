#!/bin/bash
# 从只读原版 IPA 出发，注入指定 dylib 并重新签名打包；原版 IPA 永不被修改。
# 每次都全新解压，杜绝在已注入二进制上叠加改动。
# 用法: pack_ipa.sh <dylib 路径> <输出标签>
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PRISTINE="$HOME/Documents/Coda-iOS-0.1.6.ipa"
OUT_ROOT="$HOME/coda-ipa-build/v016"
PSCHECK="$HOME/coda-lyrics-build/ps_check.py"

DYLIB="${1:?用法: pack_ipa.sh <dylib 路径> <输出标签>}"
LABEL="${2:?需要输出标签，例如 1.22}"

# ---- 安全护栏 ----
[ -f "$PRISTINE" ] || { echo "找不到原版 IPA: $PRISTINE" >&2; exit 1; }
[ -f "$DYLIB" ]    || { echo "找不到 dylib: $DYLIB" >&2; exit 1; }
case "$DYLIB" in
  "$PRISTINE") echo "禁止把原版 IPA 当作注入目标" >&2; exit 1 ;;
esac

WORK="$(mktemp -d "$OUT_ROOT/work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# 1) 从原版全新解压
unzip -q "$PRISTINE" -d "$WORK"
APP="$(find "$WORK" -maxdepth 2 -name '*.app' | head -1)"
[ -n "$APP" ] || { echo "IPA 内未找到 .app" >&2; exit 1; }
EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"

# 2) 放入 dylib 并强制 adhoc 重签（显式 4KB 页，避免 16KB 内核下 Invalid Page 闪退）
cp "$DYLIB" "$APP/CodaLyrics.dylib"
codesign -s - --force -P 4096 "$APP/CodaLyrics.dylib"

# 3) 注入 LC_LOAD_DYLIB
python3 "$HERE/inject_dylib.py" "$APP/$EXEC" "@executable_path/CodaLyrics.dylib"

# 4) 主二进制 minos=16.0 默认签 16KB，必须显式强制 4KB
codesign -s - --force -P 4096 "$APP/$EXEC"

# 5) 校验：整体签名 + 页大小
codesign --verify --deep --strict "$APP"
python3 "$PSCHECK" "$APP/$EXEC"
python3 "$PSCHECK" "$APP/CodaLyrics.dylib" arm64

# 6) 打包
OUT="$OUT_ROOT/Coda-0.1.6-LockLyrics-$LABEL.ipa"
( cd "$WORK" && zip -qry "$OUT" Payload )
echo "已打包: $OUT"
