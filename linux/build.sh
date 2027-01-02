#!/bin/sh
# Build on Linux, from the repository root. Bindings must match the library.
set -eu
cd "$(dirname "$0")/.."
out=$PWD/dist/gnome
target=${CARGO_TARGET_DIR:-target}
cargo build --locked --release -p sb-ffi
mkdir -p dist
stage=$(mktemp -d "$PWD/dist/.gnome.XXXXXXXX")
cleanup() {
    if [ -e "$stage/old" ] && [ ! -e "$out" ]; then
        mv -T "$stage/old" "$out" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir "$stage/new"
cp "$target/release/libsb_ffi.so" "$stage/new/"
cargo run --locked -p sb-bindgen -- generate --language python --out-dir "$stage/new" "$stage/new/libsb_ffi.so"
cp linux/*.py "$stage/new/"
cp -R media-sources/send-off "$stage/new/sounds"
cp "$(rustc --print sysroot)/share/doc/rust/COPYRIGHT-library.html" "$stage/new/Rust-Licenses.html"
if [ -e "$out" ]; then mv -T "$out" "$stage/old"; fi
mv -T "$stage/new" "$out"
