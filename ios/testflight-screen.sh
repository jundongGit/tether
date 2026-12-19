#!/bin/bash
# Tether Screen → TestFlight 一键归档上传
# 用法：./testflight.sh <版本号>     例：./testflight.sh 1.0.1（必须高于 TestFlight 上已有的最高版本）
# 首次准备：python3 setup-signing-screen.py（App ID + App Store 描述文件）
set -euo pipefail
cd "$(dirname "$0")"

KEY_ID="YOUR_ASC_KEY_ID"                                   # App Store Connect API key（App Manager 角色）
ISSUER_ID="YOUR_ASC_ISSUER_ID"
TEAM_ID="YOUR_TEAM_ID"
BUNDLE_ID="com.example.TetherScreen"
PROFILE_NAME="TetherScreen App Store"
KEY_PATH="$HOME/.appstoreconnect/private_keys/AuthKey_${KEY_ID}.p8"

# 版本号必须显式传：低于 TestFlight 已有版本的新构建会上传成功但静默沉底，测试员看到的仍是旧版
if [ -z "${1:-}" ]; then
    echo "用法：./testflight.sh <版本号>，需高于 TestFlight 当前最新版本" >&2
    exit 1
fi
MARKETING_VERSION="$1"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"
BUILD_DIR="build/tf-screen"
ARCHIVE="$BUILD_DIR/TetherScreen.xcarchive"

echo "==> 版本 $MARKETING_VERSION ($BUILD_NUMBER)"
command -v xcodegen >/dev/null && xcodegen generate >/dev/null
rm -rf "$BUILD_DIR" && mkdir -p "$BUILD_DIR"

xcodebuild -project Tether.xcodeproj -scheme TetherScreen \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  MARKETING_VERSION="$MARKETING_VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" -authenticationKeyID "$KEY_ID" -authenticationKeyIssuerID "$ISSUER_ID" \
  archive | grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)" || true
[ -d "$ARCHIVE" ] || { echo "归档失败" >&2; exit 1; }

cat > "$BUILD_DIR/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>teamID</key><string>$TEAM_ID</string>
    <key>uploadSymbols</key><true/>
    <key>destination</key><string>export</string>
    <key>signingStyle</key><string>manual</string>
    <!-- 本机有两张 Apple Distribution，C331… 那张私钥不可用（errSecInternalComponent），按指纹指定可用的一张 -->
    <key>signingCertificate</key><string>F03405F2AE56BD8CB45C41A40E11FAC547204FA4</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>$BUNDLE_ID</key><string>$PROFILE_NAME</string>
    </dict>
</dict>
</plist>
PLIST

xcodebuild -exportArchive -archivePath "$ARCHIVE" \
  -exportOptionsPlist "$BUILD_DIR/ExportOptions.plist" -exportPath "$BUILD_DIR/ipa" | grep -E "error:|EXPORT (SUCCEEDED|FAILED)" || true
IPA="$(ls "$BUILD_DIR"/ipa/*.ipa 2>/dev/null | head -1)"
[ -n "$IPA" ] || { echo "导出失败" >&2; exit 1; }

if [ "${SKIP_UPLOAD:-0}" = "1" ]; then
    echo "==> 已导出，未上传：$IPA"; exit 0
fi

echo "==> 上传 TestFlight：$IPA"
xcrun altool --upload-app -f "$IPA" -t ios --apiKey "$KEY_ID" --apiIssuer "$ISSUER_ID"

# 等处理完成 → 关掉测试员邮件通知 → 分配到测试组（.asc-app-id-screen 存 App Store Connect 里的 App ID）
if [ "${SKIP_DISTRIBUTE:-0}" != "1" ] && [ -f .asc-app-id-screen ]; then
    python3 ./tf-distribute.py "$(cat .asc-app-id-screen)" "$BUILD_NUMBER" "${TF_GROUP:-内部测试}" "$KEY_ID" "$ISSUER_ID"
fi
echo "==> 完成：$MARKETING_VERSION ($BUILD_NUMBER)"
