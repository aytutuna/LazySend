#!/bin/bash
# Builds the Rust link core and the scanner from a LazyKit checkout for iPhone, iPad and Mac as one XCFramework with their Swift
# bindings, into .scratch/rust-link-apple, where Package.swift reads them. Both are in LazyKit's lazy-apple-ffi, one static library,
# since two Rust static libraries in one app collide on the standard library's symbols. The iOS Simulator and macOS slices hold both
# architectures. On the arm64 iPhone and Simulator slices the scanner links the ONNX Runtime xcframework that LazySendScanModel
# brings (the crate's ort-linked route, which only has arm64 iOS targets); on the others it loads the ONNX Runtime library by path.
# Needs a Mac with Xcode and cargo (with the Apple targets in rustup).
#   rust_link_apple.sh <path to the LazyKit checkout>
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
kit="$(cd "${1:?usage: rust_link_apple.sh <LazyKit checkout>}" && pwd)"
out="$root/.scratch/rust-link-apple"

# A build is noted with the commit of the checkout, so one made from another commit, or from changes not committed, is made again.
state="$(git -C "$kit" rev-parse HEAD)"
if [ -n "$(git -C "$kit" status --porcelain -- rust)" ]; then state="$state-dirty-$(date +%s)"; fi
if [ "$(cat "$out/built-from" 2>/dev/null)" = "$state" ] && [ -d "$out/LazyLinkFfi.xcframework" ]; then
  echo "rust-link-apple is up to date ($state)"
  exit 0
fi

set -a
eval "$(bash "$kit/rust/scripts/build-env.sh")"
set +a

targets="aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios aarch64-apple-darwin x86_64-apple-darwin"
rustup target add $targets
rm -rf "$out"
mkdir -p "$out/lib/ios" "$out/lib/sim" "$out/lib/macos" "$out/headers" "$out/Swift" "$out/SwiftScan"
# The iOS slices of the scanner are built against the ONNX Runtime xcframework of the Microsoft.ML.OnnxRuntime package, which
# LazyKit's fetch script checks against its pinned digest; the app links the same runtime from Vendor/onnxruntime. It is kept
# beside the build folder, which is cleared at every build, so the download is made once.
ort="$root/.scratch/ort-ios"
bash "$kit/rust/lazy-scan-model/scripts/fetch.sh" "$ort" ios
cd "$kit/rust"
for target in $targets; do
  case "$target" in
    aarch64-apple-ios | aarch64-apple-ios-sim)
      ORT_IOS_XCFWK_LOCATION="$ort/ios/onnxruntime.xcframework" \
        cargo build --locked --release -p lazy-apple-ffi --no-default-features --features ort-linked --target "$target" ;;
    *)
      cargo build --locked --release -p lazy-apple-ffi --target "$target" ;;
  esac
done
release="${CARGO_TARGET_DIR:-$kit/rust/target}"
cp "$release/aarch64-apple-ios/release/liblazy_apple_ffi.a" "$out/lib/ios/"
lipo -create "$release/aarch64-apple-ios-sim/release/liblazy_apple_ffi.a" "$release/x86_64-apple-ios/release/liblazy_apple_ffi.a" -output "$out/lib/sim/liblazy_apple_ffi.a"
lipo -create "$release/aarch64-apple-darwin/release/liblazy_apple_ffi.a" "$release/x86_64-apple-darwin/release/liblazy_apple_ffi.a" -output "$out/lib/macos/liblazy_apple_ffi.a"

cargo run --locked -q -p uniffi-bindgen -- generate --library "$release/aarch64-apple-darwin/release/liblazy_apple_ffi.dylib" --language swift --out-dir "$out/gen"
# one module map for both of the library's modules
cp "$out/gen/lazy_link_ffiFFI.h" "$out/gen/lazy_scan_ffiFFI.h" "$out/headers/"
cat "$out/gen/lazy_link_ffiFFI.modulemap" > "$out/headers/module.modulemap"
echo >> "$out/headers/module.modulemap"
cat "$out/gen/lazy_scan_ffiFFI.modulemap" >> "$out/headers/module.modulemap"
cp "$out/gen/lazy_link_ffi.swift" "$out/Swift/"
cp "$out/gen/lazy_scan_ffi.swift" "$out/SwiftScan/"
xcodebuild -create-xcframework \
  -library "$out/lib/ios/liblazy_apple_ffi.a" -headers "$out/headers" \
  -library "$out/lib/sim/liblazy_apple_ffi.a" -headers "$out/headers" \
  -library "$out/lib/macos/liblazy_apple_ffi.a" -headers "$out/headers" \
  -output "$out/LazyLinkFfi.xcframework"
# The notices of the crates go into the apps as a resource of the bindings target.
cp "$kit/THIRD-PARTY-NOTICES.txt" "$out/Swift/RUST-THIRD-PARTY-NOTICES.txt"
for lib in ios sim macos; do ls -l "$out/lib/$lib/liblazy_apple_ffi.a" | awk '{print $9, $5}'; done
du -sk "$out/LazyLinkFfi.xcframework" | awk '{print "xcframework", $1 " KB"}'
echo "$state" > "$out/built-from"
