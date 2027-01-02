#!/usr/bin/env bash
# Export a standalone Flatpak bundle from a finished Linux payload. Debian 13
# is the reference build host, matching Foldover; Fedora with the same tools
# also works. The payload is local; no application source is downloaded.
set -euo pipefail
package_script='package-flatpak.sh'
# shellcheck source=linux/packaging/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
if [[ $# -lt 2 || $# -gt 3 ]]; then usage; exit 2; fi
validate_inputs "$@"
set_arch
command -v flatpak >/dev/null 2>&1 || die 'flatpak not found'
command -v appstreamcli >/dev/null 2>&1 || die 'appstreamcli not found; install appstream-compose'

runtime=https://dl.flathub.org/repo/flathub.flatpakrepo
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
build="$work/build"
repo="$work/repo"
stage_payload "$build_dir" "$build/files" /app
appstreamcli compose --no-net --prefix=/ --origin="$app_id" --components="$app_id" \
  --data-dir="$build/files/share/app-info/xmls" \
  --icons-dir="$build/files/share/app-info/icons/flatpak" \
  "$build/files"
cat > "$build/metadata" <<EOF_META
[Application]
name=$app_id
runtime=org.gnome.Platform/$flatpak_arch/50
sdk=org.gnome.Sdk/$flatpak_arch/50
EOF_META

# Network is required for mail. File access goes through the desktop portals;
# org.freedesktop.secrets lets libsecret reach the user's Secret
# Service without broad home or host-command access.
flatpak build-finish --command="$package" \
  --socket=wayland --socket=fallback-x11 --share=ipc --device=dri \
  --share=network --talk-name=org.freedesktop.secrets \
  "$build"
flatpak build-export --arch="$flatpak_arch" "$repo" "$build" stable
flatpak build-update-repo "$repo"
out="$out_dir/Sweetbriar-$version-$flatpak_arch.flatpak"
flatpak build-bundle --arch="$flatpak_arch" --runtime-repo="$runtime" "$repo" "$out" "$app_id" stable
echo "-- wrote $out"
