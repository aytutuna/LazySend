#!/bin/bash
# Builds the Rust link core from a LazyKit checkout for Windows: lazy_link_ffi.dll for each architecture, the C# bindings
# that go with it and LazyKit's third-party notices. Each architecture gets a folder under <out> that holds all three, and
# that folder is what -p:RustLinkDir names for dotnet build, test and publish. Needs cargo (with the rustup target of an
# architecture asked for) and uniffi-bindgen-cs, at the version in LazyKit's rust/Cargo.toml.
#   rust_link_build.sh <path to the LazyKit checkout> <out dir> [x64] [arm64]
set -euo pipefail

kit="$(cd "$1" && pwd)"
out="$2"
shift 2
archs=("$@")
[ ${#archs[@]} -eq 0 ] && archs=(x64)

mkdir -p "$out"
out="$(cd "$out" && pwd)"
target="${CARGO_TARGET_DIR:-$kit/rust/target}"
py="$(command -v python || command -v python3)"

for arch in "${archs[@]}"; do
  case "$arch" in
    x64) triple=x86_64-pc-windows-msvc ;;
    arm64) triple=aarch64-pc-windows-msvc ;;
    *) echo "unknown architecture $arch" >&2; exit 1 ;;
  esac
  # The C runtime is linked in: a Store package does not carry the Visual C++ redistributable, and a clean PC may not have it.
  (cd "$kit/rust" && CARGO_TARGET_DIR="$target" RUSTFLAGS="-C target-feature=+crt-static" cargo build --release -p lazy-link-ffi --target "$triple")
  rm -rf "${out:?}/$arch"
  mkdir -p "$out/$arch"
  cp "$target/$triple/release/lazy_link_ffi.dll" "$out/$arch/"
  "$py" -I "$(dirname "$0")/check_pe_imports.py" "$out/$arch/lazy_link_ffi.dll"
  # The bindings are the same whichever architecture they were read from.
  (cd "$kit/rust" && uniffi-bindgen-cs --library "$out/$arch/lazy_link_ffi.dll" --out-dir "$out/$arch")
  cp "$kit/THIRD-PARTY-NOTICES.txt" "$out/$arch/RUST-THIRD-PARTY-NOTICES.txt"
  echo "built $out/$arch"
done
