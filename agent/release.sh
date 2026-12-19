#!/bin/bash
# 编译 → Developer ID 签名 → 公证 → 生成 SHA256SUMS。产物在 dist/
set -euo pipefail
cd "$(dirname "$0")"
ID="Developer ID Application: YOUR_NAME (YOUR_TEAM_ID)"
KEY=~/.appstoreconnect/private_keys/AuthKey_YOUR_ASC_KEY_ID.p8
bun run build
bun run build:linux
for a in arm64 x64; do
  codesign --force --sign "$ID" --options runtime --timestamp --entitlements entitlements.plist --identifier com.example.tether "dist/tether-darwin-$a"
  codesign --verify --strict "dist/tether-darwin-$a"
done
rm -f dist/notarize.zip
ditto -c -k --keepParent dist/tether-darwin-arm64 dist/notarize.zip
zip -j -q dist/notarize.zip dist/tether-darwin-x64
xcrun notarytool submit dist/notarize.zip --key "$KEY" --key-id YOUR_ASC_KEY_ID --issuer YOUR_ASC_ISSUER_ID --wait
rm -f dist/notarize.zip
(cd dist && shasum -a 256 tether-darwin-arm64 tether-darwin-x64 > SHA256SUMS && cat SHA256SUMS)
