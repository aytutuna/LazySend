#!/bin/bash
# Checks on a running emulator that the unit tests cannot make: the link over a path that is not loopback, and the minified release build.
#   android_emulator_checks.sh <cross example binary>
# Both network checks always run, so a failure shows which of the two paths it is.
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cross="$(realpath "$1")"
status=0

cd "$root/android"
./gradlew :app:installDebug :app:installDebugAndroidTest --console=plain || exit 1
cd "$root"
echo "== plain TCP through 10.0.2.2"
node scripts/android_windows_host.mjs tcp || status=1
echo "== the link through 10.0.2.2"
node scripts/android_windows_host.mjs "$cross" nat || status=1

echo "== the minified release build"
cd "$root/android"
./gradlew :app:assembleRelease --console=plain || exit 1
apk="$root/.scratch/release-check.apk"
cp app/build/outputs/apk/release/app-release-unsigned.apk "$apk"
store="$root/.scratch/release-check.jks"
[ -f "$store" ] || keytool -genkeypair -keystore "$store" -storepass android -keypass android -alias check -keyalg RSA -keysize 2048 -validity 30 -dname "CN=check"
signer="$(ls -d "$ANDROID_HOME"/build-tools/* | tail -1)/apksigner"
[ -f "$signer" ] || signer="$signer.bat"
"$signer" sign --ks "$store" --ks-pass pass:android --key-pass pass:android "$apk" || exit 1
adb uninstall com.lazysend.lazysend > /dev/null 2>&1
adb install "$apk" || exit 1
adb logcat -c
adb shell am start -n com.lazysend.lazysend/.MainActivity --ez checkScanner true
sleep 20
if [ -z "$(adb shell pidof com.lazysend.lazysend)" ] || adb logcat -d | grep -q "FATAL EXCEPTION"; then
  echo "the release build did not stay up"
  adb logcat -d | grep -A12 "FATAL EXCEPTION" | head -40
  status=1
fi
if ! adb logcat -d -s LazySend:I | grep -q "link core open"; then
  echo "the release build never opened the link core"
  status=1
fi
if ! adb logcat -d -s LazySend:I | grep -q "scanner ready"; then
  echo "the release build never loaded the corner model and ONNX Runtime"
  adb logcat -d -s LazySend:E | tail -5
  status=1
fi
adb uninstall com.lazysend.lazysend > /dev/null 2>&1
exit $status
