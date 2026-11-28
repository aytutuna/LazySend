#!/bin/bash
# Builds the Rust link core from a LazyKit checkout (see rust_link_build.sh) and runs windows/LazySend.RustLink.Tests on it:
# the bindings, and the adapters the Windows app runs on the Rust core against the C# ones.
# Needs cargo, uniffi-bindgen-cs (version in LazyKit's rust/Cargo.toml) and dotnet.
#   rust_link_cs.sh <path to the LazyKit checkout>
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/.scratch/rust-link-cs"
rm -rf "$out"

bash "$root/scripts/rust_link_build.sh" "$1" "$out" x64

cd "$root/windows"
dotnet test LazySend.RustLink.Tests -p:RustLinkDir="$(cygpath -m "$out/x64")"
