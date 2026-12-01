#!/bin/bash
# ========================================================================
#  量子科技 iOS VCam —— macOS 本地签名脚本
#  (需要 Mac + Xcode + 证书)
#
#  用法：
#    ./sign_macos.sh \
#      --ipa        抖音A_待重签.ipa \
#      --dylib      liblzkj_vcam.dylib \
#      --p12        Cert.p12 \
#      --password   123456 \
#      --profile    embedded.mobileprovision \
#      --bundle-id  com.yourcompany.aweme \
#      --output     量子科技_抖音LZKJ-signed.ipa
#
#  依赖：
#    brew install zip unzip
#    codesign (Xcode 自带)
#    security (Xcode 自带)
# ========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ---------- 参数 ----------
IPA_IN=""
DYLIB_IN=""
P12=""
PASSWORD=""
PROFILE=""
BUNDLE_ID=""
OUTPUT=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --ipa)       IPA_IN="$2";       shift 2 ;;
        --dylib)     DYLIB_IN="$2";     shift 2 ;;
        --p12)       P12="$2";          shift 2 ;;
        --password)  PASSWORD="$2";     shift 2 ;;
        --profile)   PROFILE="$2";      shift 2 ;;
        --bundle-id) BUNDLE_ID="$2";    shift 2 ;;
        --output)    OUTPUT="$2";       shift 2 ;;
        *) echo "未知参数: $1"; exit 1 ;;
    esac
done

if [[ -z "$IPA_IN" || -z "$DYLIB_IN" || -z "$OUTPUT" ]]; then
    echo "用法: $0 --ipa <ipa> --dylib <dylib> [--p12 xxx --password xxx --profile xxx --bundle-id xxx] --output out.ipa"
    exit 1
fi

# ---------- 准备 ----------
WORK="$(mktemp -d /tmp/lzkj_sign.XXXXXX)"
trap "rm -rf '$WORK'" EXIT

echo ""
echo "============================================"
echo "  量子科技 iOS VCam —— macOS 签名"
echo "============================================"
echo ""

# ---------- 1. 解压 ----------
echo "[1/6] 解压 IPA..."
unzip -q "$IPA_IN" -d "$WORK"
APP_DIR=$(find "$WORK/Payload" -name "*.app" -maxdepth 1 -type d | head -1)
echo "  ✅ $APP_DIR"

# ---------- 2. 注入 dylib ----------
echo "[2/6] 注入 dylib..."
FW_DIR="$APP_DIR/Frameworks"
mkdir -p "$FW_DIR"
cp "$DYLIB_IN" "$FW_DIR/lzkj_vcam.dylib"
chmod 755 "$FW_DIR/lzkj_vcam.dylib"
echo "  ✅ lzkj_vcam.dylib → Frameworks/"

# ---------- 3. 安装 p12 证书 ----------
KEYCHAIN="$WORK/sign.keychain-db"
if [[ -n "$P12" && -n "$PASSWORD" ]]; then
    echo "[3/6] 安装 p12 证书..."
    security create-keychain -p "$PASSWORD" "$KEYCHAIN"
    security set-keychain-settings -lut 21600 "$KEYCHAIN"
    security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
    security import "$P12" -A -P "$PASSWORD" -t cert -f pkcs12 -k "$KEYCHAIN"
    security list-keychain -d user -s "$KEYCHAIN"
    security set-key-partition-list -S apple-tool:,apple: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null 2>&1
    echo "  ✅ 证书已安装"
fi

# ---------- 4. Embedded.mobileprovision ----------
if [[ -n "$PROFILE" ]]; then
    echo "[4/6] 嵌入 provisioning profile..."
    cp "$PROFILE" "$APP_DIR/embedded.mobileprovision"
    # 从 profile 里提取 Team ID
    PROVISION_TEAM=$(/usr/libexec/PlistBuddy -c "Print :TeamIdentifier:0" /dev/stdin <<< \
        "$(security cms -D -i "$PROFILE")" 2>/dev/null || echo "")
    echo "  ✅ embedded.mobileprovision (Team: ${PROVISION_TEAM:-?})"
fi

# ---------- 5. 改 Bundle ID + Entitlements + 签名 ----------
echo "[5/6] 签名..."

PLIST="$APP_DIR/Info.plist"
if [[ -n "$BUNDLE_ID" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$PLIST"
    echo "  ✅ CFBundleIdentifier → $BUNDLE_ID"
fi

# 创建 entitlements（所有权限全开 + 允许调试）
ENT="$WORK/entitlements.plist"
cat > "$ENT" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>get-task-allow</key>
    <true/>
    <key>application-identifier</key>
    <string>*</string>
    <key>keychain-access-groups</key>
    <array><string>*</string></array>
</dict>
</plist>

# 签名 dylib
codesign -f -s - \
    --entitlements "$ENT" \
    --no-strict \
    "$FW_DIR/lzkj_vcam.dylib" 2>/dev/null || true

# 签名 Frameworks 里所有 dylib
for dylib in "$FW_DIR"/*.dylib; do
    [[ -f "$dylib" ]] || continue
    codesign -f -s - --entitlements "$ENT" --no-strict "$dylib" 2>/dev/null || true
done

# 签名 .app 主程序
codesign -f -s - \
    --entitlements "$ENT" \
    --deep \
    --no-strict \
    "$APP_DIR" 2>/dev/null || true

echo "  ✅ 签名完成"

# ---------- 6. 重新打包 ----------
echo "[6/6] 打包..."
cd "$WORK"
rm -f "$OUTPUT"
zip -qr "$OUTPUT" Payload/
FINAL_SIZE=$(du -h "$OUTPUT" | cut -f1)
cd -

echo ""
echo "============================================"
echo "  ✅ 完成！"
echo "============================================"
echo ""
echo "📦 $OUTPUT ($FINAL_SIZE)"
echo ""
echo "📱 安装："
echo "   macOS:  ideviceinstaller -i $OUTPUT"
echo "   Windows: 导入 全能签 → 安装"
echo "   iTunes/Music: 直接拖拽 IPA 到设备"
echo ""
