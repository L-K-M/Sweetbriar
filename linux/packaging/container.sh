#!/usr/bin/env bash
# Run one native packaging script in a disposable Debian 13 or Fedora container.
# Only packaging tools come from the distribution; the app payload is the local
# BUILD_DIR mounted read-only at /payload.
set -euo pipefail
if [[ $# -lt 3 || $# -gt 4 ]]; then
  echo 'usage: bash linux/packaging/container.sh deb|rpm BUILD_DIR VERSION [OUT_DIR]' >&2
  exit 2
fi
format="$1"
build="$(cd "$2" && pwd)"
version="$3"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
out="$(mkdir -p "${4:-$repo/dist/linux}" && cd "${4:-$repo/dist/linux}" && pwd)"
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'VERSION must be X.Y.Z' >&2; exit 2; }

case "$format" in
  deb)
    image="${DEBIAN_IMAGE:-debian:13}"
    setup='command -v dpkg-shlibdeps >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y --no-install-recommends dpkg-dev; }'
    ;;
  rpm)
    image="${FEDORA_IMAGE:-quay.io/fedora/fedora:45}"
    setup='command -v rpmbuild >/dev/null 2>&1 || dnf install -y --setopt=install_weak_deps=False rpm-build'
    ;;
  *) echo 'FORMAT must be deb or rpm' >&2; exit 2 ;;
esac

engine="${CONTAINER_ENGINE:-}"
if [[ -z $engine ]]; then
  if command -v podman >/dev/null 2>&1; then engine=podman
  elif command -v docker >/dev/null 2>&1; then engine=docker
  else echo 'podman or docker not found' >&2; exit 1; fi
fi

rust_args=()
if command -v rustc >/dev/null 2>&1; then
  rust_license="$(cd "$repo" 2>/dev/null && rustc --print sysroot 2>/dev/null || true)/share/doc/rust/COPYRIGHT-library.html"
  if [[ -f $rust_license ]]; then
    rust_args=(-e RUST_LICENSES=/rust-licenses.html -v "$rust_license:/rust-licenses.html:ro")
  fi
fi

"$engine" run --rm \
  -e "SB_VERSION=$version" \
  "${rust_args[@]}" \
  -v "$repo:/src:ro" \
  -v "$build:/payload:ro" \
  -v "$out:/out" \
  "$image" bash -lc "$setup && bash /src/linux/packaging/package-$format.sh /payload \"\$SB_VERSION\" /out"
