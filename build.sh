#!/usr/bin/env bash
set -euo pipefail

# The single entry point: assemble base + driver + desktop + your own files
# into one image, then optionally split it into rpm-level layers and push it.
#
#   bash build.sh                        build the [default] machine, no push
#   bash build.sh --machine main --tag 20261206 --push
#   bash build.sh --dry-run              print the resolved assembly, touch nothing
#   bash build.sh --stop-after driver    build base + driver, then stop
#
# The base is rawhide on purpose. Swap it and this is no longer a rolling
# Fedora. To pin one specific compose for a reproducible build:
#   BASE=quay.io/fedora/fedora-bootc@sha256:... bash build.sh

cd "$(dirname "$0")"

usage() {
  cat <<'EOF'
Usage: bash build.sh [options]

  --machine NAME       machine block from system.toml (default: [default] machine)
  --tag TAG            image tag (default: UTC+8 date + short git sha)
  --owner NAME         registry owner (default: GITHUB_REPOSITORY_OWNER, then
                       git remote, then "local")
  --push               push TAG and move the :rawhide channel tag
  --dry-run            print the resolved assembly and exit
  --stop-after STAGE   base | driver | desktop  - stop after that stage
  --chunkah            split the final image into rpm-level layers
                       (needs podman 4.4+ and a spare ~20 GB)

Environment:
  BASE                 override the base image (default: the rawhide bootc image)
EOF
}

BASE="${BASE:-quay.io/fedora/fedora-bootc:rawhide}"

MACHINE=""
TAG=""
OWNER=""
PUSH=0
DRY=0
STOP_AFTER=""
CHUNKAH=0

while [ $# -gt 0 ]; do
  case "$1" in
    --machine)    MACHINE="${2:?--machine needs a value}"; shift 2 ;;
    --tag)        TAG="${2:?--tag needs a value}"; shift 2 ;;
    --owner)      OWNER="${2:?--owner needs a value}"; shift 2 ;;
    --stop-after) STOP_AFTER="${2:?--stop-after needs a value}"; shift 2 ;;
    --push)       PUSH=1; shift ;;
    --dry-run)    DRY=1; shift ;;
    --chunkah)    CHUNKAH=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

case "${STOP_AFTER:-all}" in
  all|base|driver|desktop) ;;
  *) echo "--stop-after accepts base, driver or desktop" >&2; exit 2 ;;
esac

eval "$(python3 lib/resolve.py ${MACHINE:+--machine "$MACHINE"} ${OWNER:+--owner "$OWNER"})"

[ -n "$TAG" ] || TAG="$(TZ=Asia/Shanghai date +%Y%m%d)-$(git rev-parse --short HEAD 2>/dev/null || echo dev)"

# GROUPS is a bash builtin (the caller's group IDs). Assigning to it is silently
# ignored and reading it back gives "1234", so the group list always travels as
# DESKTOP_GROUPS. This is the second guard, the one in resolve.py is the first.
case "$DESKTOP_GROUPS" in
  *"@"*) ;;
  *) echo "bad group list: $DESKTOP_GROUPS" >&2; exit 1 ;;
esac

# overlay/ counts as empty when it only holds documentation, so the layer is
# skipped entirely instead of failing on COPY of an empty directory.
OVERLAY_FILES="$(find overlay -mindepth 1 ! -name 'README.md' 2>/dev/null | head -1 || true)"

echo "machine     $MACHINE"
echo "image       $IMAGE:$TAG (channel :rawhide)"
echo "base        $BASE"
echo "driver      $DRIVER (kind=$DRIVER_KIND)"
echo "desktop     $DESKTOP"
echo "groups      $DESKTOP_GROUPS"
echo "remove      ${DESKTOP_REMOVE:-(none)}"
echo "own files   ${OVERLAY_FILES:-(none)}"
echo "chunkah     $CHUNKAH"

if [ "$DRY" = 1 ]; then exit 0; fi

command -v podman >/dev/null || { echo "podman not found" >&2; exit 1; }

retry() {
  local n="$1" i
  shift
  for i in $(seq 1 "$n"); do
    "$@" && return 0
    [ "$i" -lt "$n" ] && sleep $((i * 15))
  done
  return 1
}

stop_here() {
  if [ "${STOP_AFTER:-all}" = "$1" ]; then
    echo "stopped after $1: $CUR"
    exit 0
  fi
}

# ---- 1. base ---------------------------------------------------------------
# Always pull from upstream: the rawhide tag moves daily, the local copy is
# almost certainly stale.
retry 3 podman pull "$BASE" >/dev/null
CUR="$OWNER/base:$TAG"
podman build --build-arg "BASE=$BASE" -t "$CUR" -f stages/base.Containerfile .
stop_here base

# ---- 2. driver (skipped entirely when kind=none) ---------------------------
if [ "$DRIVER_KIND" = nvidia ]; then
  NEXT="$OWNER/driver-$DRIVER:$TAG"
  podman build \
    --build-arg "BASE=$CUR" \
    --build-arg "AKMOD_PKG=$DRIVER_AKMOD" \
    --build-arg "DRIVER_PKGS=$DRIVER_PKGS" \
    --build-arg "FIRMWARE=$DRIVER_FIRMWARE" \
    --build-arg "REQUIRE_CLOSED=$DRIVER_CLOSED" \
    -t "$NEXT" -f stages/driver.Containerfile .
  CUR="$NEXT"
fi
stop_here driver

# ---- 3. desktop ------------------------------------------------------------
NEXT="$IMAGE:raw-$TAG"
podman build \
  --build-arg "BASE=$CUR" \
  --build-arg "GROUPS=$DESKTOP_GROUPS" \
  --build-arg "REMOVE=$DESKTOP_REMOVE" \
  -t "$NEXT" -f stages/desktop.Containerfile .
CUR="$NEXT"
stop_here desktop

# ---- 4. your own files -----------------------------------------------------
if [ -n "$OVERLAY_FILES" ]; then
  NEXT="$OWNER/overlay:$TAG"
  podman build --build-arg "BASE=$CUR" -t "$NEXT" -f stages/overlay.Containerfile .
  CUR="$NEXT"
fi

# ---- 5. chunkah (opt-in) ---------------------------------------------------
# Split the final image into per-rpm layers so a daily update only downloads
# the packages that actually changed. Only the final image is split: the
# intermediate ones are plain podman images that nobody pulls.
FINAL="$CUR"
if [ "$CHUNKAH" = 1 ]; then
  CFG="$(mktemp)"
  OUT="$(mktemp -d "$PWD/.chunkah.XXXXXX")"
  podman inspect "$CUR" > "$CFG"

  podman run --rm \
    --mount=type=image,src="$CUR",target=/chunkah \
    -v "$CFG:/chunkah-config.json:ro" \
    -v "$OUT:/run/out" \
    quay.io/coreos/chunkah@sha256:71e593421c5de7dcc7c8c5c50e98d3bac572055a76f399f61a491d123c20a523 \
    build --verbose --compressed --compression-level 9 --max-layers 384 \
    --prune /sysroot/ \
    --label ostree.commit- --label ostree.final-diffid- --label ostree.bootable- \
    --label ostree.linux- --label rpmostree.inputhash- \
    --annotation "org.opencontainers.image.version=$TAG" \
    --config /chunkah-config.json \
    --output oci:/run/out/chunked

  podman rmi "$CUR" || true
  FINAL="$(podman pull "oci:$OUT/chunked")"
  rm -rf "$OUT" "$CFG"
fi

podman tag "$FINAL" "$IMAGE:$TAG" "$IMAGE:rawhide"

if [ "$PUSH" = 0 ]; then
  echo "built: $IMAGE:$TAG (not pushed)"
  exit 0
fi

retry 3 podman push "$IMAGE:$TAG"
retry 3 podman push "$IMAGE:rawhide"
