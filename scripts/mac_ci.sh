#!/bin/bash
# The Apple jobs, run on the MacBook by SharedKit's mac/run.sh (see mac/remote.sh for the environment).
#   mac_ci.sh <macos|mac|ios|test|testflight|macappstore>
# test runs macos, mac and ios in turn. testflight and macappstore sign with the team's API key and upload.
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
mkdir -p .scratch
job=${1:?usage: mac_ci.sh <job>}
. "$SHAREDKIT/mac/xcode.sh" 27.2

kit_build() {
  local sha
  sha=$(bash scripts/link_testdata.sh commit)
  [ -d kit/.git ] || git clone -q https://github.com/aytutuna/LazyKit.git kit
  git -C kit fetch -q origin "$sha"
  git -C kit checkout -q -f --detach "$sha"
  git -C kit clean -fdq
  [ -z "${MAC_BUILD_NUMBER:-}" ] || git -C kit clean -ffdqx
  bash scripts/link_testdata.sh kit kit
  bash scripts/rust_link_apple.sh kit
}

xcodegen_project() { xcodegen generate --spec "$1"; }

macos() {
  bash scripts/fetch_docaligner.sh
  kit_build
  # The logs are checked for their suites, so a filter that finds nothing fails instead of passing with no tests.
  swift test --filter LazySendKitTests 2>&1 | tee .scratch/kit.log
  grep -q "Test Suite 'GuestLinkTests' passed" .scratch/kit.log
  swift test --filter LazySendServerTests 2>&1 | tee .scratch/server.log
  for suite in GuestServiceTests LinkServiceTests StateMigrationTests; do
    grep -q "Test Suite '$suite' passed" .scratch/server.log
  done
  bash kit/rust/lazy-scan-model/scripts/fetch.sh "$root/.scratch/ort-mac"
  LAZYKIT_ROOT=$root/kit LAZYSEND_REQUIRE_SCANNER_DATA=1 swift test --filter LazySendScanTests
  LAZYSEND_REQUIRE_CORNER_MODEL=1 LAZYSEND_ORT_LIBRARY=$root/.scratch/ort-mac/libonnxruntime.dylib \
    swift test --filter LazySendScanModelTests
  mkdir -p .scratch/mac-shots
  LAZYSEND_SHOTS=$root/.scratch/mac-shots swift test --filter LazySendMacTests
}

mac() {
  kit_build
  xcodebuild test -scheme LazySend-Package -only-testing:LazySendMacTests -destination "platform=macOS" CODE_SIGNING_ALLOWED=NO
  xcodegen_project mac/project.yml
  local out=$root/.scratch/mac-store
  xcodebuild build \
    -project mac/LazySendMacApp.xcodeproj \
    -scheme LazySendMacApp \
    -configuration Release \
    -destination generic/platform=macOS \
    -derivedDataPath "$out" \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
  local app="$out/Build/Products/Release/Lazy Send.app"
  plutil -lint "$app/Contents/Info.plist"
  plutil -lint "$app/Contents/Resources/PrivacyInfo.xcprivacy"
  codesign -d --entitlements :- "$app" > .scratch/entitlements.plist
  cat .scratch/entitlements.plist
  for key in app-sandbox network.client network.server files.user-selected.read-write files.downloads.read-write files.bookmarks.app-scope; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :com.apple.security.$key" .scratch/entitlements.plist)" = true ] \
      || { echo "Missing entitlement: $key"; exit 1; }
  done
  if /usr/libexec/PlistBuddy -c "Print :com.apple.security.get-task-allow" .scratch/entitlements.plist >/dev/null 2>&1; then
    echo "get-task-allow is set"
    exit 1
  fi
  codesign -dv "$app" > .scratch/codesign.txt 2>&1
  grep -q runtime .scratch/codesign.txt
  /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Contents/Info.plist" | grep -qx com.lazysend.lazysend
  /usr/libexec/PlistBuddy -c "Print :CFBundleName" "$app/Contents/Info.plist" | grep -qx "Lazy Send"
}

ios() {
  udid=$(bash "$SHAREDKIT/mac/sim.sh" "Lazy Send CI" "iPhone 17 Pro Max" 26.5)
  trap 'xcrun simctl shutdown "$udid" || true' EXIT
  xcrun simctl bootstatus "$udid" -b
  kit_build
  bash scripts/fetch_docaligner.sh
  TEST_RUNNER_LAZYSEND_REQUIRE_CORNER_MODEL=1 xcodebuild test \
    -scheme LazySend-Package \
    -only-testing:LazySendIOSTests \
    -only-testing:LazySendServerTests \
    -only-testing:LazySendScanModelTests \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$root/.scratch/package-build" \
    CODE_SIGNING_ALLOWED=NO
  xcodegen_project ios/project.yml
  local build=$root/.scratch/app-build
  xcodebuild build-for-testing \
    -project ios/LazySendiOS.xcodeproj \
    -scheme LazySendiOS \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$build" \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES
  # The upload deletes ONNX Runtime's framework copy from the archive, which is only safe when the executable does not
  # load it; and the model must be in the app once, not twice.
  local app="$build/Build/Products/Debug-iphonesimulator/LazySend.app"
  otool -L "$app/LazySend" > .scratch/otool.txt
  if grep -q onnxruntime .scratch/otool.txt; then
    echo "The executable loads onnxruntime.framework"
    exit 1
  fi
  [ "$(find "$app" -name '*.onnx' -not -path '*.xctest/*' | wc -l | tr -d ' ')" = 1 ] \
    || { echo "The app must hold the model exactly once" >&2; exit 1; }
  rm -rf "$root/.scratch/ios-app-tests.xcresult"
  xcodebuild test-without-building \
    -project ios/LazySendiOS.xcodeproj \
    -scheme LazySendiOS \
    -destination "platform=iOS Simulator,id=$udid" \
    -derivedDataPath "$build" \
    -resultBundlePath "$root/.scratch/ios-app-tests.xcresult" \
    CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES
}

testflight() {
  local work=$root/.scratch/upload-ios
  rm -rf "$work"
  mkdir -p "$work"
  kit_build
  bash scripts/fetch_docaligner.sh
  xcodegen_project ios/project.yml
  # The archive is left unsigned and signed on export instead: an automatically signed archive wants a development
  # profile, which needs a registered device.
  bash "$SHAREDKIT/release/asc_archive.sh" --platform ios --project ios/LazySendiOS.xcodeproj --scheme LazySendiOS \
    --archive "$work/LazySend.xcarchive" --build-number "$MAC_BUILD_NUMBER" --team "$APPLE_TEAM_ID" --derived-data "$work/dd"
  # ONNX Runtime's package wraps a static library as a framework. It is already linked into the app, but Xcode still
  # copies the wrapper into Frameworks/, and App Store Connect rejects it as unsigned code.
  local app="$work/LazySend.xcarchive/Products/Applications/LazySend.app"
  rm -rf "$app/Frameworks/onnxruntime.framework"
  rmdir "$app/Frameworks" 2>/dev/null || true
  otool -L "$app/LazySend" > .scratch/otool.txt
  if grep -q onnxruntime .scratch/otool.txt; then
    echo "The executable loads onnxruntime.framework"
    exit 1
  fi
  [ "$(find "$app" -name '*.onnx' | wc -l | tr -d ' ')" = 1 ] || { echo "The app must hold the model exactly once" >&2; exit 1; }
  # An unsigned build drops the entitlements, so the share extension and the app are signed ad hoc with theirs before
  # the export, which then signs them for real and keeps the app group. codesign does not expand $(AppIdentifierPrefix).
  for name in LazySendShare/LazySendShare LazySendiOS/LazySend; do
    sed "s/\$(AppIdentifierPrefix)/$APPLE_TEAM_ID./" "ios/$name.entitlements" > "$work/$(basename "$name").entitlements"
  done
  codesign --force --sign - --entitlements "$work/LazySendShare.entitlements" "$app/PlugIns/LazySendShare.appex"
  codesign --force --sign - --entitlements "$work/LazySend.entitlements" "$app"
  bash "$SHAREDKIT/mac/upload.sh" --archive "$work/LazySend.xcarchive" --team "$APPLE_TEAM_ID" --export-dir "$work/export"
  echo "UPLOADED TestFlight build $MAC_BUILD_NUMBER"
}

macappstore() {
  local work=$root/.scratch/upload-mac
  rm -rf "$work"
  mkdir -p "$work"
  kit_build
  xcodegen_project mac/project.yml
  # Signed ad hoc, which keeps the sandbox entitlements in the binary, and for real on export, which also makes the
  # signed installer package.
  bash "$SHAREDKIT/release/asc_archive.sh" --platform macos --project mac/LazySendMacApp.xcodeproj --scheme LazySendMacApp \
    --archive "$work/LazySend.xcarchive" --build-number "$MAC_BUILD_NUMBER" --team "$APPLE_TEAM_ID" --derived-data "$work/dd"
  bash "$SHAREDKIT/mac/upload.sh" --archive "$work/LazySend.xcarchive" --team "$APPLE_TEAM_ID" --export-dir "$work/export"
  echo "UPLOADED Mac App Store build $MAC_BUILD_NUMBER"
}

case $job in
  macos|mac|ios|testflight|macappstore) "$job" ;;
  test) ios; macos; mac ;;
  *) echo "unknown job: $job" >&2; exit 2 ;;
esac
