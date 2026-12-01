#!/bin/bash
# Builds the Rust link core and the scanner from a LazyKit checkout for iPhone, iPad and Mac as XCFrameworks with their Swift
# bindings, into .scratch/rust-link-apple, where Package.swift reads them. The link core's iOS Simulator and macOS slices hold both
# architectures. The scanner has an iPhone slice and an arm64 Simulator slice, which link the ONNX Runtime xcframework that
# LazySendScanModel brings (the crate's ort-linked route, which only has arm64 iOS targets), and an arm64 macOS slice, which
# loads the ONNX Runtime library by path (the crate's default route).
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
mkdir -p "$out/lib/ios" "$out/lib/sim" "$out/lib/macos" "$out/headers" "$out/Swift"
cd "$kit/rust"
for target in $targets; do
  cargo build --locked --release -p lazy-link-ffi --target "$target"
done
release="${CARGO_TARGET_DIR:-$kit/rust/target}"
cp "$release/aarch64-apple-ios/release/liblazy_link_ffi.a" "$out/lib/ios/"
lipo -create "$release/aarch64-apple-ios-sim/release/liblazy_link_ffi.a" "$release/x86_64-apple-ios/release/liblazy_link_ffi.a" -output "$out/lib/sim/liblazy_link_ffi.a"
lipo -create "$release/aarch64-apple-darwin/release/liblazy_link_ffi.a" "$release/x86_64-apple-darwin/release/liblazy_link_ffi.a" -output "$out/lib/macos/liblazy_link_ffi.a"

cargo run --locked -q -p uniffi-bindgen -- generate --library "$release/aarch64-apple-darwin/release/liblazy_link_ffi.dylib" --language swift --out-dir "$out/gen"
cp "$out/gen/lazy_link_ffiFFI.h" "$out/headers/"
cp "$out/gen/lazy_link_ffiFFI.modulemap" "$out/headers/module.modulemap"
cp "$out/gen/lazy_link_ffi.swift" "$out/Swift/"
xcodebuild -create-xcframework \
  -library "$out/lib/ios/liblazy_link_ffi.a" -headers "$out/headers" \
  -library "$out/lib/sim/liblazy_link_ffi.a" -headers "$out/headers" \
  -library "$out/lib/macos/liblazy_link_ffi.a" -headers "$out/headers" \
  -output "$out/LazyLinkFfi.xcframework"

# The scanner. The iOS slices are built against the ONNX Runtime xcframework of the Microsoft.ML.OnnxRuntime package, which
# LazyKit's fetch script checks against its pinned digest; the app links the same runtime from Vendor/onnxruntime.
mkdir -p "$out/scan/ios" "$out/scan/sim" "$out/scan/macos" "$out/scan/headers" "$out/SwiftScan"
bash "$kit/rust/lazy-scan-model/scripts/fetch.sh" "$out/ort" ios
export ORT_IOS_XCFWK_LOCATION="$out/ort/ios/onnxruntime.xcframework"
for target in aarch64-apple-ios aarch64-apple-ios-sim; do
  cargo build --locked --release -p lazy-scan-ffi --no-default-features --features ort-linked --target "$target"
done
cargo build --locked --release -p lazy-scan-ffi --target aarch64-apple-darwin
cp "$release/aarch64-apple-ios/release/liblazy_scan_ffi.a" "$out/scan/ios/"
cp "$release/aarch64-apple-ios-sim/release/liblazy_scan_ffi.a" "$out/scan/sim/"
cp "$release/aarch64-apple-darwin/release/liblazy_scan_ffi.a" "$out/scan/macos/"
cargo run --locked -q -p uniffi-bindgen -- generate --library "$release/aarch64-apple-darwin/release/liblazy_scan_ffi.dylib" --language swift --out-dir "$out/gen-scan"
cp "$out/gen-scan/lazy_scan_ffiFFI.h" "$out/scan/headers/"
cp "$out/gen-scan/lazy_scan_ffiFFI.modulemap" "$out/scan/headers/module.modulemap"
cp "$out/gen-scan/lazy_scan_ffi.swift" "$out/SwiftScan/"
xcodebuild -create-xcframework   -library "$out/scan/ios/liblazy_scan_ffi.a" -headers "$out/scan/headers"   -library "$out/scan/sim/liblazy_scan_ffi.a" -headers "$out/scan/headers"   -library "$out/scan/macos/liblazy_scan_ffi.a" -headers "$out/scan/headers"   -output "$out/LazyScanFfi.xcframework"
for lib in ios sim macos; do ls -l "$out/scan/$lib/liblazy_scan_ffi.a" | awk '{print $9, $5}'; done
du -sk "$out/LazyScanFfi.xcframework" | awk '{print "scan xcframework", $1 " KB"}'

# The notices of the crates go into the apps as a resource of the bindings target.
cp "$kit/THIRD-PARTY-NOTICES.txt" "$out/Swift/RUST-THIRD-PARTY-NOTICES.txt"
for lib in ios sim macos; do ls -l "$out/lib/$lib/liblazy_link_ffi.a" | awk '{print $9, $5}'; done
du -sk "$out/LazyLinkFfi.xcframework" | awk '{print "xcframework", $1 " KB"}'
echo "$state" > "$out/built-from"
