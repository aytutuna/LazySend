#!/bin/bash
# Builds the Rust link core and the scanner from a LazyKit checkout for Android (arm64-v8a and x86_64) and generates their Kotlin
# bindings into .scratch/rust-link-android, where the Gradle build reads them, with the scanner's shared test data. Needs cargo-ndk and the NDK (ANDROID_NDK_HOME, or under ANDROID_HOME).
#   rust_link_android.sh build <path to the LazyKit checkout>
#   rust_link_android.sh test <path to the LazyKit checkout>    build, then run the instrumented tests on the connected device
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
mode="${1:?usage: rust_link_android.sh build|test <LazyKit checkout>}"
kit="$(cd "${2:?usage: rust_link_android.sh build|test <LazyKit checkout>}" && pwd)"
out="$root/.scratch/rust-link-android"

# What was built is noted with the commit of the checkout, so a library built from another commit, or from changes not committed, is built again.
state="$(git -C "$kit" rev-parse HEAD)"
if [ -n "$(git -C "$kit" status --porcelain -- rust)" ]; then state="$state-dirty-$(date +%s)"; fi

if [ "$mode" != "test" ] || [ ! -d "$out/jniLibs" ] || [ "$(cat "$out/built-from" 2>/dev/null)" != "$state" ]; then
  rm -rf "$out"
  mkdir -p "$out"
  cd "$kit/rust"
  cargo ndk -t arm64-v8a -t x86_64 -P 26 -o "$out/jniLibs" build --locked --release -p lazy-link-ffi -p lazy-scan-ffi
  for lib in lazy_link_ffi lazy_scan_ffi; do
    cargo run --locked -q -p uniffi-bindgen -- generate --library "$out/jniLibs/arm64-v8a/lib$lib.so" --language kotlin --out-dir "$out/kotlin" --no-format
  done
  mkdir -p "$out/test-assets"
  cp -r "$kit/testdata/scan" "$out/test-assets/scan"
  mkdir -p "$out/assets/licenses"
  cp "$kit/THIRD-PARTY-NOTICES.txt" "$out/assets/licenses/RUST-THIRD-PARTY-NOTICES.txt"
  echo "$state" > "$out/built-from"
fi

if [ "$mode" = "test" ]; then
  cd "$root/android"
  ./gradlew :rustlink:connectedDebugAndroidTest :app:connectedDebugAndroidTest --console=plain
fi
