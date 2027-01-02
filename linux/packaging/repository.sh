#!/usr/bin/env bash
# Prepare a private staging directory for one native package channel.
# No uploads, system key imports or changes to the package manager.
set -euo pipefail
if [[ $# != 4 || ! $2 =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?(/[a-zA-Z0-9._/-]*)?$ || ! $3 =~ ^[[:xdigit:]]{40}$ ]]; then
  echo 'usage: bash linux/packaging/repository.sh STAGING_DIR HTTPS_URL SIGNING_FINGERPRINT FILE.deb|FILE.rpm|FILE.flatpak' >&2
  exit 2
fi
url="${2%/}"
key="$3"
file="$(realpath "$4")"
mkdir -p "$1"
cd "$1"
mkdir -p packages
gpg --batch --armor --export "$key" >sweetbriar.asc
test -s sweetbriar.asc
sign() {
  gpg --batch --yes --local-user "$key" --armor "$@"
}

case "$file" in
  *.rpm)
    test "$(rpm -qp --queryformat '%{NAME}' "$file")" = sweetbriar
    rpm="packages/$(rpm -qp --queryformat '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}.rpm' "$file")"
    test ! -e "$rpm"
    cp "$file" "$rpm"
    rpmsign --define "_openpgp_sign_id $key" --addsign "$rpm"
    createrepo_c --update --retain-old-md 2 .
    sign --detach-sign repodata/repomd.xml
    cat >sweetbriar.repo <<REPO
[sweetbriar]
name=Sweetbriar
baseurl=$url
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/sweetbriar.asc
REPO
    ;;
  *.deb)
    test "$(dpkg-deb -f "$file" Package)" = sweetbriar
    deb="packages/sweetbriar_$(dpkg-deb -f "$file" Version)_$(dpkg-deb -f "$file" Architecture).deb"
    test ! -e "$deb"
    cp "$file" "$deb"
    apt-ftparchive packages packages >Packages
    gzip -nkf Packages
    # Use a temporary name so the prior release is never indexed.
    apt-ftparchive -o APT::FTPArchive::Release::Origin=Sweetbriar release . >Release.new
    mv Release.new Release
    sign --output InRelease --clearsign Release
    cat >sweetbriar.sources <<REPO
Types: deb
URIs: $url/
Suites: ./
Signed-By: /usr/share/keyrings/sweetbriar.asc
REPO
    ;;
  *.flatpak)
    id=ch.lkmc.Sweetbriar
    test -f repo/config || ostree --repo=repo init --mode=archive
    flatpak build-import-bundle --gpg-sign="$key" repo "$file"
    flatpak build-update-repo --gpg-sign="$key" repo
    cat >"$id.flatpakref" <<REF
[Flatpak Ref]
Name=$id
Branch=stable
Title=Sweetbriar
Url=$url/repo/
RuntimeRepo=https://dl.flathub.org/repo/flathub.flatpakrepo
GPGKey=$(gpg --batch --export "$key" | base64 -w0)
REF
    ;;
  *) echo 'Expected a Sweetbriar RPM, Flatpak or Debian package.' >&2; exit 2 ;;
esac
