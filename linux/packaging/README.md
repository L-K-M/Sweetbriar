# Linux packaging

These scripts package an already built Linux Sweetbriar payload. They do not
compile the app, download application code or resolve Python dependencies.

The payload directory must contain `main.py`, the other Python modules,
`sb_ffi.py` and `libsb_ffi.so` side by side. The generated UniFFI binding
loads `libsb_ffi.so` from its own directory. Build the payload for the same
CPU architecture as the package host: `amd64`/`x86_64` or `arm64`/`aarch64`.
For Flatpak, build it against a glibc no newer than the GNOME runtime's.

All three packages install the private payload under `lib/sweetbriar` and a
`/usr/bin/sweetbriar` or `/app/bin/sweetbriar` launcher. The launcher runs:

```sh
python3 -Es /usr/lib/sweetbriar/main.py
```

`-Es` ignores `PYTHONPATH` and user site-packages while keeping the system's
PyGObject packages and the script's own directory importable. The packages
also install the app icon, desktop entry, AppStream metadata, both project
licenses, `THIRD_PARTY_NOTICES.md` and the Rust standard library notices. The notices come from `Rust-Licenses.html` in the payload, `$RUST_LICENSES`, or the local pinned Rust toolchain; the container helper mounts that file read-only when it is available.

## Build inside containers

From the repository root:

```sh
bash linux/packaging/container.sh deb     /path/to/payload 0.1.1 dist/linux
bash linux/packaging/container.sh rpm     /path/to/payload 0.1.1 dist/linux
```

The DEB uses `debian:13` and the RPM uses Fedora 45. Run the Flatpak build on a Linux host or VM that permits sandboxed icon validation. Set
`DEBIAN_IMAGE` or `FEDORA_IMAGE` to use a pre-provisioned image, and
`CONTAINER_ENGINE` to choose between `podman` and `docker`. A missing
packaging tool is installed inside the disposable container, which needs
distribution network access. No app artifact is downloaded. Docker may leave
root-owned output files on Linux; remove or change their ownership as needed. If no Rust toolchain is available, copy the pinned toolchain's `share/doc/rust/COPYRIGHT-library.html` into the payload as `Rust-Licenses.html`.

## Build on a packaging host

The native scripts have the same arguments:
`BUILD_DIR VERSION [OUT_DIR]`, with `OUT_DIR` defaulting to `dist/linux`.

```sh
bash linux/packaging/package-deb.sh     /path/to/payload 0.1.1
bash linux/packaging/package-rpm.sh     /path/to/payload 0.1.1
bash linux/packaging/package-flatpak.sh /path/to/payload 0.1.1
```

Use Debian 13 with `dpkg-dev` for the DEB. Use Fedora with `rpm-build` for
the RPM. Use Debian 13 (preferred, as in Foldover) or Fedora with `flatpak`
and `appstream-compose` for the Flatpak. Debian package names and Fedora
package names differ, but both need PyGObject, GTK 4, libadwaita 1.6 or
later, libsecret, the Adwaita icon theme, rsvg support and CA certificates. WebKitGTK 6 is a weak dependency for Proton human verification; local archives work without it.

## Install results

```sh
sudo apt install ./dist/linux/sweetbriar_0.1.1_$(dpkg --print-architecture).deb
sudo dnf install ./dist/linux/sweetbriar-0.1.1-1.fc45.$(uname -m).rpm
flatpak install --user ./dist/linux/Sweetbriar-0.1.1-$(uname -m).flatpak
```

The Flatpak declares `org.gnome.Platform//50` and its bundle points at the
public Flathub runtime repository. It has network access for mail and access
to `org.freedesktop.secrets` so libsecret can use the user's
Secret Service. File access is left to the desktop portals; the package does
not grant home-directory or host-command access.

## Updates and signatures

Standalone builds add no package source. For Fedora, sign the RPM with
a trusted key before installation. The app never replaces itself.
Following Foldover, distributors can stage signed repositories with
an existing OpenPGP signing identity. Use one directory per format and
distribution, and a new version per release. For example, run

```sh
bash linux/packaging/repository.sh stage/debian "$HTTPS_BASE/debian" "$FINGERPRINT" dist/linux/sweetbriar_0.1.1_arm64.deb
bash linux/packaging/repository.sh stage/fedora "$HTTPS_BASE/fedora" "$FINGERPRINT" dist/linux/sweetbriar-0.1.1-1.fc45.aarch64.rpm
bash linux/packaging/repository.sh stage/flatpak "$HTTPS_BASE/flatpak" "$FINGERPRINT" dist/linux/Sweetbriar-0.1.1-aarch64.flatpak
```

The scripts require GnuPG and the corresponding repository tools
(apt-utils, rpm-sign and createrepo_c, or Flatpak and ostree). No files are uploaded.
Verify the contents, publish over HTTPS and test upgrades from the
previous version in isolation before advertising a channel. Retain the
previous repository for rollback. Clients must verify the key fingerprint
independently before enabling updates.

On Debian put sweetbriar.asc under /usr/share/keyrings and the generated
.sources file under /etc/apt/sources.list.d. On Fedora use /etc/pki/rpm-gpg
and /etc/yum.repos.d for the key and .repo respectively. Flatpak clients
open the .flatpakref to add the remote. The software manager checks for
updates according to local policy. No hosted repositories are configured
by this checkout.
