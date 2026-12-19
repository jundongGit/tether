#!/bin/bash
# Release 编译 → Developer ID 签名（xcodebuild 按 project.yml 签）→ 公证 → staple → dist/TetherScreen.zip
set -euo pipefail
cd "$(dirname "$0")"
KEY=~/.appstoreconnect/private_keys/AuthKey_YOUR_ASC_KEY_ID.p8
xcodegen generate >/dev/null
rm -rf build/rel dist && mkdir -p dist
xcodebuild -project TetherScreenMac.xcodeproj -scheme TetherScreen -configuration Release \
  -clonedSourcePackagesDirPath build/spm -derivedDataPath build/rel \
  OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build | grep -E "error:|BUILD" 
APP="build/rel/Build/Products/Release/Tether Screen.app"
codesign --verify --deep --strict "$APP"
codesign -dv "$APP" 2>&1 | grep -E "Authority=Developer|flags"
ditto -c -k --keepParent "$APP" dist/notarize.zip
xcrun notarytool submit dist/notarize.zip --key "$KEY" --key-id YOUR_ASC_KEY_ID --issuer YOUR_ASC_ISSUER_ID --wait
xcrun stapler staple "$APP"
spctl -a -vv "$APP"
rm dist/notarize.zip
ditto -c -k --keepParent "$APP" dist/TetherScreen.zip
(cd dist && shasum -a 256 TetherScreen.zip)
