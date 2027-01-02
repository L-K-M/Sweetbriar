# shellcheck shell=bash
# Shared staging for the Linux packages. Source after setting package_script.
set -euo pipefail

packaging_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$packaging_dir/../.." && pwd)"
app_id=ch.lkmc.Sweetbriar
package=sweetbriar

# shellcheck disable=SC2154
usage() {
  echo "usage: bash linux/packaging/$package_script BUILD_DIR VERSION [OUT_DIR]" >&2
  echo 'BUILD_DIR contains main.py, the Python modules, sb_ffi.py and libsb_ffi.so.' >&2
}

die() { echo "$package_script: $*" >&2; exit 1; }

validate_inputs() {
  build_dir="${1:?missing build directory}"
  version="${2:?missing version}"
  out_dir="${3:-$repo_root/dist/linux}"
  [[ $# -le 3 ]] || { usage; exit 2; }
  [[ -d $build_dir ]] || die "build directory not found: $build_dir"
  local file
  for file in main.py sb_ffi.py libsb_ffi.so; do
    [[ -f $build_dir/$file ]] || die "missing $build_dir/$file"
  done
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'VERSION must be X.Y.Z'
  build_dir="$(cd "$build_dir" && pwd)"
  mkdir -p "$out_dir"
  out_dir="$(cd "$out_dir" && pwd)"
}

# shellcheck disable=SC2034
set_arch() {
  case "$(od -An -tx1 -N6 "$build_dir/libsb_ffi.so" | tr -d ' ')" in
    7f454c460201) ;;
    *) die 'Expected a little-endian ELF64 library' ;;
  esac
  case "$(od -An -tu2 -j18 -N2 "$build_dir/libsb_ffi.so" | tr -d ' ')" in
    62) deb_arch=amd64; rpm_arch=x86_64 ;;
    183) deb_arch=arm64; rpm_arch=aarch64 ;;
    *) die 'Unsupported CPU architecture' ;;
  esac
  flatpak_arch=$rpm_arch
  if [[ $package_script != package-flatpak.sh && $rpm_arch != "$(uname -m)" ]]; then
    die "Build native packages on $rpm_arch"
  fi
}

stage_payload() {
  local source="$1" prefix="$2" app_root="$3" appdir
  appdir="$prefix/lib/$package"
  install -d -m 0755 "$appdir" "$prefix/bin"
  local module
  for module in "$repo_root"/linux/*.py; do
    install -m 0644 "$source/${module##*/}" "$appdir/"
  done
  install -d -m 0755 "$appdir/sounds"
  install -m 0644 "$repo_root"/media-sources/send-off/{*.ogg,README.md} "$appdir/sounds/"
  install -m 0644 "$source/sb_ffi.py" "$appdir/"
  install -m 0755 "$source/libsb_ffi.so" "$appdir/"
  cat > "$prefix/bin/$package" <<EOF_LAUNCHER
#!/bin/sh
exec /usr/bin/python3 -Es $app_root/lib/$package/main.py "\$@"
EOF_LAUNCHER
  chmod 0755 "$prefix/bin/$package"
  install -Dm 0644 "$packaging_dir/$app_id.desktop" "$prefix/share/applications/$app_id.desktop"
  install -Dm 0644 "$packaging_dir/$app_id.metainfo.xml" "$prefix/share/metainfo/$app_id.metainfo.xml"
  install -Dm 0644 "$repo_root/apps/macos/Sweetbriar/Assets.xcassets/AppIcon.appiconset/icon-256.png" \
    "$prefix/share/icons/hicolor/256x256/apps/$app_id.png"
  install -Dm 0644 "$repo_root/LICENSE" "$prefix/share/$package/LICENSE"
  install -Dm 0644 "$repo_root/LICENSE-0BSD" "$prefix/share/$package/LICENSE-0BSD"
  install -Dm 0644 "$repo_root/THIRD_PARTY_NOTICES.md" "$prefix/share/$package/THIRD_PARTY_NOTICES.md"
  local rust_license="${RUST_LICENSES:-}"
  [[ -z ${RUST_LICENSES:-} || -f $rust_license ]] || die "RUST_LICENSES is not a file: $rust_license"
  [[ -f $rust_license ]] || rust_license="$source/Rust-Licenses.html"
  [[ -f $rust_license ]] || rust_license="$repo_root/Rust-Licenses.html"
  if [[ ! -f $rust_license ]] && command -v rustc >/dev/null 2>&1; then
    rust_license="$(cd "$repo_root" 2>/dev/null && rustc --print sysroot 2>/dev/null || true)/share/doc/rust/COPYRIGHT-library.html"
  fi
  [[ -f $rust_license ]] || die 'Rust standard library notices not found; put Rust-Licenses.html in BUILD_DIR or set RUST_LICENSES'
  install -Dm 0644 "$rust_license" "$prefix/share/$package/Rust-Licenses.html"
}
