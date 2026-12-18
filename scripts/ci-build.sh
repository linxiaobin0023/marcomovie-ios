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

echo "== Simulator smoke test (report-only) =="
# 用云端 Mac 自带的 iOS 模拟器做自动冒烟：装 App、启动、查存活、跑单元测试。
# 结果以 SIMTEST 标记输出到日志；不阻塞 IPA 产出。
set +e
SIM_UDID=$(xcrun simctl list devices available | grep -E "iPhone" | head -n 1 | grep -oE "[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}")
echo "SIMTEST simulator: $SIM_UDID"
if [ -n "$SIM_UDID" ]; then
  xcodebuild -project MarcoMovie.xcodeproj -scheme MarcoMovie \
    -configuration Debug -sdk iphonesimulator -destination "id=$SIM_UDID" \
    -derivedDataPath build/SimDerivedData \
    CODE_SIGNING_ALLOWED=NO build > sim-build.log 2>&1
  SIM_BUILD=$?
  echo "SIMTEST simulator build exit: $SIM_BUILD"
  if [ "$SIM_BUILD" -ne 0 ]; then grep -E "error:" sim-build.log | head -n 30; fi
  SIM_APP=$(find build/SimDerivedData/Build/Products/Debug-iphonesimulator -maxdepth 1 -name "*.app" | head -n 1)
  echo "SIMTEST sim app: $SIM_APP"
  xcrun simctl boot "$SIM_UDID" 2>/dev/null
  xcrun simctl bootstatus "$SIM_UDID" -b
  xcrun simctl install "$SIM_UDID" "$SIM_APP"
  echo "SIMTEST install exit: $?"
  xcrun simctl launch "$SIM_UDID" app.marcomovie.ios
  echo "SIMTEST launch exit: $?"
  sleep 5
  xcrun simctl spawn "$SIM_UDID" launchctl list 2>/dev/null | grep -i marcomovie
  echo "SIMTEST process check done"
  xcrun simctl io "$SIM_UDID" screenshot sim-screenshot.png && ls -lh sim-screenshot.png
  ls ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i marco || echo "SIMTEST no crash reports"
  echo "== Unit tests =="
  xcodebuild test -project MarcoMovie.xcodeproj -scheme MarcoMovie \
    -destination "id=$SIM_UDID" -derivedDataPath build/SimDerivedData \
    CODE_SIGNING_ALLOWED=NO > sim-test.log 2>&1
  echo "SIMTEST unit test exit: $?"
  grep -E "Test Suite|tests? (passed|failed)|error:" sim-test.log | tail -n 30
  xcrun simctl shutdown "$SIM_UDID" 2>/dev/null
else
  echo "SIMTEST no simulator available"
fi
set -e
echo "== Done =="
