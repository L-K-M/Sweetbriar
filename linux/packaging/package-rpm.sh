#!/usr/bin/env bash
# Build an RPM from a finished Linux payload. Run on Fedora (or in a Fedora
# container); rpmbuild's dependency scanner sees libsb_ffi.so's linked libraries.
set -euo pipefail
package_script='package-rpm.sh'
# shellcheck source=linux/packaging/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
if [[ $# -lt 2 || $# -gt 3 ]]; then usage; exit 2; fi
validate_inputs "$@"
set_arch
command -v rpmbuild >/dev/null 2>&1 || die 'rpmbuild not found; install rpm-build on Fedora'

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
top="$work/rpmbuild"
stage="$work/stage"
mkdir -p "$top"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS,tmp}
stage_payload "$build_dir" "$stage/usr" /usr
install -Dm 0644 "$repo_root/LICENSE" "$stage/usr/share/licenses/$package/LICENSE"
install -Dm 0644 "$repo_root/LICENSE-0BSD" "$stage/usr/share/licenses/$package/LICENSE-0BSD"

cat > "$top/SPECS/$package.spec" <<'EOF_SPEC'
Name:           sweetbriar
Version:        %{pkg_version}
Release:        1%{?dist}
Summary:        Local-first email client with offline reading and search
License:        Unlicense OR 0BSD
URL:            https://github.com/L-K-M/Sweetbriar
BuildArch:      %{pkg_arch}

# Dynamic and introspected libraries are invisible to the ELF scanner.
Requires:       python3
Requires:       python3-gobject
Requires:       gobject-introspection
Requires:       gtk4
Requires:       libadwaita >= 1.6
Requires:       libsecret
Requires:       adwaita-icon-theme
Requires:       librsvg2
Requires:       ca-certificates
Recommends:     webkitgtk6.0
Recommends:     gsound

%description
Sweetbriar combines a GTK 4 and libadwaita desktop with a shared Rust core.
It imports mail for offline reading and search and connects to supported
accounts without loading remote content implicitly.

%install
mkdir -p '%{buildroot}'
cp -a '%{sweetbriar_stage}/usr' '%{buildroot}/usr'

%files
/usr/bin/sweetbriar
/usr/lib/sweetbriar/
/usr/share/sweetbriar/
%license /usr/share/licenses/sweetbriar/LICENSE
%license /usr/share/licenses/sweetbriar/LICENSE-0BSD
/usr/share/applications/ch.lkmc.Sweetbriar.desktop
/usr/share/icons/hicolor/256x256/apps/ch.lkmc.Sweetbriar.png
/usr/share/metainfo/ch.lkmc.Sweetbriar.metainfo.xml
EOF_SPEC

rpmbuild -bb \
  --define "_topdir $top" \
  --define "_tmppath $top/tmp" \
  --define "pkg_version $version" \
  --define "pkg_arch $rpm_arch" \
  --define "sweetbriar_stage $stage" \
  --define '__brp_strip %{nil}' \
  --define 'debug_package %{nil}' \
  "$top/SPECS/$package.spec"

built=( "$top/RPMS/$rpm_arch/$package-$version-"*.rpm )
if [[ ${#built[@]} != 1 || ! -f ${built[0]} ]]; then
  die 'rpmbuild did not produce exactly one rpm'
fi
out="$out_dir/$package-$version-1$(rpm --eval '%{?dist}').$rpm_arch.rpm"
mv "${built[0]}" "$out"
echo "-- wrote $out"
