#!/usr/bin/env bash
# Build a Debian package from a finished Linux payload, following Foldover's
# direct dpkg-deb layout. Run in Debian 13 (or an equivalent container).
set -euo pipefail
package_script='package-deb.sh'
# shellcheck source=linux/packaging/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
if [[ $# -lt 2 || $# -gt 3 ]]; then usage; exit 2; fi
validate_inputs "$@"
set_arch
command -v dpkg-deb >/dev/null 2>&1 || die 'dpkg-deb not found; install dpkg-dev in Debian 13'
command -v dpkg-shlibdeps >/dev/null 2>&1 || die 'dpkg-shlibdeps not found; install dpkg-dev in Debian 13'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
pkg="$work/pkg"
mkdir -p "$pkg/DEBIAN"
stage_payload "$build_dir" "$pkg/usr" /usr
install -Dm 0644 "$repo_root/LICENSE" "$pkg/usr/share/doc/$package/copyright"
printf '\nThe 0BSD alternative is /usr/share/sweetbriar/LICENSE-0BSD.\nBundled component notices are in /usr/share/sweetbriar/THIRD_PARTY_NOTICES.md.\n' \
  >> "$pkg/usr/share/doc/$package/copyright"

mkdir -p "$work/debian"
printf 'Source: sweetbriar\n' > "$work/debian/control"
libs="$(cd "$work" && dpkg-shlibdeps -O pkg/usr/lib/sweetbriar/libsb_ffi.so | sed -n 's/^shlibs:Depends=//p')"
[[ -n $libs ]] || die 'could not determine libsb_ffi.so runtime dependencies'
cat > "$pkg/DEBIAN/control" <<EOF_CONTROL
Package: $package
Version: $version
Architecture: $deb_arch
Maintainer: Sweetbriar contributors <L-K-M@users.noreply.github.com>
Section: mail
Priority: optional
Homepage: https://github.com/L-K-M/Sweetbriar
Depends: $libs, python3, python3-gi, gir1.2-gtk-4.0, gir1.2-adw-1 (>= 1.6), libsecret-1-0, adwaita-icon-theme, librsvg2-common, ca-certificates
Recommends: gir1.2-webkit-6.0, gir1.2-gsound-1.0
Description: Local-first email client with offline reading and search
 Sweetbriar combines a GTK 4 and libadwaita desktop with a shared Rust core.
 It imports mail for offline reading and search and connects to supported
 accounts without loading remote content implicitly.
EOF_CONTROL

out="$out_dir/${package}_${version}_${deb_arch}.deb"
dpkg-deb --root-owner-group --build "$pkg" "$out"
echo "-- wrote $out"
