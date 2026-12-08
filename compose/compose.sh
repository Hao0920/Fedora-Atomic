#!/usr/bin/env bash
# Compose one desktop, container-native: clone the official manifest, expand it,
# then `podman build` a bootc image FROM fedora-bootc.
#
# This runs on the host (rootless podman is enough) and needs python3 + PyYAML
# alongside podman and git. It is the container-native replacement for
# `rpm-ostree compose image --bootc`, which needed root, an ostree repository and
# a ~10 GB scratch area.
#
# What it does NOT do: read the published desktop image. The desktop is built
# from the manifest, so ibus is excluded while the transaction is solved and
# never has to be removed afterwards. Removing it afterwards is what made dnf5
# cascade into plasma-desktop through clean_requirements_on_remove.
#
# Usage:
#   RELEASE=45 BRANCH=f45 DEST=ghcr.io/<owner>/...:tag bash compose/compose.sh kinoite
#
# Reference: Changes/BuildAtomicDesktopsWithKonflux (F46, container native
# build flow), Changes/AtomicUnifiedPipeline (F45, fedora-derived variants build
# FROM fedora-bootc), bootc-compatible-images(7).
set -euo pipefail

VARIANT="${1:?usage: compose.sh <variant>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"

CONFIG_REPO="${CONFIG_REPO:-https://forge.fedoraproject.org/atomic-desktops/config}"
BRANCH="${BRANCH:-main}"
RELEASE="${RELEASE:?RELEASE is required, e.g. 45}"
BASE_IMAGE="${BASE_IMAGE:-quay.io/fedora/fedora-bootc:${RELEASE}}"
DEST="${DEST:-}"
PP_TOLERATE="${PP_TOLERATE:-0}"
WORK="${WORK:-/tmp/compose-src}"
OUT="$ROOT/compose/build"
PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
LOCAL_TAG="local/compose-$VARIANT:${RELEASE}"

for tool in git podman python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing $tool" >&2; exit 1; }
done
python3 -c 'import yaml' 2>/dev/null || {
  echo "python3 has no yaml module; install python3-yaml (apt) or pyyaml (pip)" >&2
  exit 1
}

test -s "$HERE/patch/${VARIANT}.local.yaml" || {
  echo "no delta for variant $VARIANT" >&2
  exit 1
}

rm -rf "$WORK"
git clone --depth 1 --branch "$BRANCH" "$CONFIG_REPO" "$WORK"
git -C "$WORK" log -1 --format='config commit %H %s'

# The manifest is expanded here, on the host, into flat files the Containerfile
# copies in. Keeping it out of the image means no python3 inside the build.
rm -rf "$OUT"
python3 "$HERE/manifest.py" \
  --config "$WORK" \
  --variant "$VARIANT" \
  --release "$RELEASE" \
  --patch "$HERE/patch/${VARIANT}.local.yaml" \
  --out "$OUT"

VERSION="${RELEASE}.$(date +%Y%m%d)"
echo "building $VARIANT from $BASE_IMAGE as $VERSION"

podman build \
  --platform "$PLATFORM" \
  --build-arg "BASE=$BASE_IMAGE" \
  --build-arg "VARIANT=$VARIANT" \
  --build-arg "PP_TOLERATE=$PP_TOLERATE" \
  --label "org.opencontainers.image.title=Fedora Atomic $VARIANT" \
  --label "org.opencontainers.image.version=$VERSION" \
  --label "org.opencontainers.image.vendor=local" \
  -t "$LOCAL_TAG" \
  -f "$HERE/desktop.Containerfile" \
  "$ROOT"

# Verify before anyone builds on top of it. A missing containers.bootc=1 means
# the second stage's FROM would inherit a plain container and bootc lint would
# fail much later with a less useful message.
BOOTC_LABEL="$(podman inspect "$LOCAL_TAG" --format '{{ index .Labels "containers.bootc" }}')"
[ "$BOOTC_LABEL" = "1" ] || { echo "composed image lost containers.bootc=1" >&2; exit 1; }

RESULT_RELEASE="$(podman run --rm --platform "$PLATFORM" --entrypoint /bin/cat "$LOCAL_TAG" /usr/lib/os-release |
  sed -n 's/^VERSION_ID=//p' | tr -d '"' | cut -d. -f1)"
[ "$RESULT_RELEASE" = "$RELEASE" ] || {
  echo "composed image reports VERSION_ID=$RESULT_RELEASE, expected $RELEASE" >&2
  exit 1
}

echo "composed $VARIANT $VERSION (release $RESULT_RELEASE)"

if [ -n "$DEST" ]; then
  podman tag "$LOCAL_TAG" "$DEST"
  podman push "$DEST"
  echo "pushed $DEST"
fi
