#!/bin/bash
# MarcoMovie iOS CI 构建脚本：由 .github/workflows/build-ipa.yml 调用。
# 构建逻辑全部放这里，Muse 可直接修改；workflow 文件保持极简外壳不再变动。
set -euo pipefail

echo "== Xcode =="
xcodebuild -version
ls /Applications | grep -i xcode || true

echo "== Install XcodeGen =="
brew install xcodegen

echo "== Generate Xcode project =="
xcodegen generate

echo "== SwiftLint (optional) =="
if command -v swiftlint >/dev/null 2>&1; then
  swiftlint lint --quiet || true
else
  echo "SwiftLint not installed; skipping."
fi

echo "== Build (unsigned) =="
set +e
xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie \
  -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build 2>&1 | tee build.log
BUILD_STATUS=${PIPESTATUS[0]}
set -e
if [ "$BUILD_STATUS" -ne 0 ]; then
  echo "BUILD FAILED (exit $BUILD_STATUS). Last errors:"
  grep -E "error:" build.log | head -n 50 || true
  exit "$BUILD_STATUS"
fi

echo "== Package IPA =="
APP_PATH=$(find build/DerivedData/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -n 1)
echo "App: $APP_PATH"
test -n "$APP_PATH"
rm -rf build/Payload MarcoMovie.ipa
mkdir -p build/Payload
cp -R "$APP_PATH" build/Payload/
(cd build && zip -qry ../MarcoMovie.ipa Payload)
ls -lh MarcoMovie.ipa
