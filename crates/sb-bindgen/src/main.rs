//! `sb-bindgen` — tool. The Swift bindings generator pinned to the
//! workspace's `uniffi` version (spec/01), so bindings and runtime
//! can't drift. Delegates to UniFFI's own Swift CLI entry point;
//! `cargo xtask ffi` and `check-ffi` drive it.

fn main() {
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new("generate")) {
        uniffi::uniffi_bindgen_main()
    } else {
        uniffi::uniffi_bindgen_swift()
    }
}
