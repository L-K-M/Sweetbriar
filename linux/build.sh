#!/bin/sh
# Build on Linux, from the repository root. Bindings must match the library.
set -eu
cd "$(dirname "$0")/.."
out=$PWD/dist/gnome
mkdir -p "$out"
target=${CARGO_TARGET_DIR:-target}
cargo build --locked --release -p sb-ffi
cp "$target/release/libsb_ffi.so" "$out/"
cargo run --locked -p sb-bindgen -- generate --language python --out-dir "$out" "$out/libsb_ffi.so"
cp linux/*.py "$out/"
cp "$(rustc --print sysroot)/share/doc/rust/COPYRIGHT-library.html" "$out/Rust-Licenses.html"
