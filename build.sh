
#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

usage() {
  cat <<'EOF'
Usage: bash build.sh [options]

  --machine NAME       machine block from system.toml
  --tag TAG            image tag (default: UTC+8 date + short git sha)
  --owner NAME         registry owner
  --push               push TAG and move the configured channel tag
  --dry-run            print the resolved assembly and exit
  --stop-after STAGE   base | repos | official-early | kernel | driver |
                       desktop | rime | official-late
  --chunkah            split the final image into rpm-level layers

Environment:
  BASE                 override the configured base image
EOF
}

BASE_OVERRIDE="${BASE:-}"

MACHINE=""
TAG=""
OWNER=""
PUSH=0
DRY=0
STOP_AFTER=""
CHUNKAH=0

while [ $# -gt 0 ]; do
  case "$1" in
    --machine)
      MACHINE="${2:?--machine needs a value}"
      shift 2
      ;;
    --tag)
      TAG="${2:?--tag needs a value}"
      shift 2
      ;;
    --owner)
      OWNER="${2:?--owner needs a value}"
      shift 2
      ;;
    --stop-after)
      STOP_AFTER="${2:?--stop-after needs a value}"
      shift 2
      ;;
    --push)
      PUSH=1
      shift
      ;;
    --dry-run)
      DRY=1
      shift
      ;;
    --chunkah)
      CHUNKAH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 2
      ;;
  esac
done

case "${STOP_AFTER:-all}" in
  all|base|repos|official-early|kernel|driver|desktop|rime|official-late) ;;
  *)
    echo "--stop-after accepts base, repos, official-early, kernel, driver," \
         "desktop, rime or official-late" >&2
    exit 2
    ;;
esac

# ---- Resolve configuration -------------------------------------------------

RESOLVE_ARGS=()

[ -n "$MACHINE" ] && RESOLVE_ARGS+=(--machine "$MACHINE")
[ -n "$OWNER" ] && RESOLVE_ARGS+=(--owner "$OWNER")

RESOLVED_FILE="$(mktemp)"
trap 'rm -f "$RESOLVED_FILE"' EXIT

if ! python3 lib/resolve.py \
  "${RESOLVE_ARGS[@]}" \
  --format nul > "$RESOLVED_FILE"; then
  exit 1
fi

while IFS= read -r -d '' key &&
      IFS= read -r -d '' value; do
  case "$key" in
    MACHINE|OWNER|IMAGE|BASE|CHANNEL|ARCHITECTURE|CONTAINER_PLATFORM|FEDORA_ARCH|DESKTOP|DESKTOP_GROUPS|DESKTOP_PACKAGES|COMPONENT_PACKAGES|DESKTOP_REMOVE|DESKTOP_EXCLUDE|KERNEL|KERNEL_KIND|KERNEL_IMAGE|DRIVER|DRIVER_KIND|DRIVER_AKMOD|DRIVER_PKGS|DRIVER_FIRMWARE|DRIVER_CLOSED)
      ;;
    *)
      echo "unexpected resolver key: $key" >&2
      exit 1
      ;;
  esac

  printf -v "$key" '%s' "$value"
done < "$RESOLVED_FILE"

rm -f "$RESOLVED_FILE"
trap - EXIT

if [ -n "$BASE_OVERRIDE" ]; then
  BASE="$BASE_OVERRIDE"
fi

: "${BASE:?resolver did not provide BASE}"
: "${CHANNEL:?resolver did not provide CHANNEL}"

# Match the RPM Fusion repository to the selected Fedora base.
if [[ "$BASE" == *rawhide* ]]; then
  RPMFUSION_RELEASE="rawhide"
elif [[ "$BASE" =~ fedora-bootc-([0-9]+)- ]]; then
  RPMFUSION_RELEASE="${BASH_REMATCH[1]}"
else
  echo "cannot determine RPM Fusion release from base: $BASE" >&2
  echo "use a Fedora Rawhide base or a fedora-bootc-NN base" >&2
  exit 1
fi

REGISTRY="ghcr.io/$OWNER"

[ -n "$TAG" ] || TAG="$(
  TZ=Asia/Shanghai date +%Y%m%d
)-$(
  git rev-parse --short HEAD 2>/dev/null || echo dev
)"

if [ -z "$DESKTOP_GROUPS" ] && [ -z "$DESKTOP_PACKAGES" ]; then
  echo "desktop has neither groups nor packages" >&2
  exit 1
fi

OVERLAY_FILES="$(
  find overlay -mindepth 1 ! -name 'README.md' 2>/dev/null |
    head -1 || true
)"

echo "machine          $MACHINE"
echo "architecture     $ARCHITECTURE"
echo "platform         $CONTAINER_PLATFORM"
echo "image            $IMAGE:$TAG"
echo "channel          $IMAGE:$CHANNEL"
echo "base             $BASE"
echo "RPM Fusion       Fedora $RPMFUSION_RELEASE"
echo "kernel           $KERNEL (kind=$KERNEL_KIND)"
echo "kernel image     ${KERNEL_IMAGE:-(base image)}"
echo "driver           $DRIVER (kind=$DRIVER_KIND)"
echo "desktop          $DESKTOP"
echo "groups           ${DESKTOP_GROUPS:-(none)}"
echo "packages         ${DESKTOP_PACKAGES:-(none)}"
echo "components       ${COMPONENT_PACKAGES:-(none)}"
echo "remove           ${DESKTOP_REMOVE:-(none)}"
echo "own files        ${OVERLAY_FILES:-(none)}"
echo "chunkah          $CHUNKAH"
echo "push             $PUSH"

if [ "$DRY" = 1 ]; then
  exit 0
fi

command -v podman >/dev/null || {
  echo "podman not found" >&2
  exit 1
}

retry() {
  local n="$1"
  local i

  shift

  for i in $(seq 1 "$n"); do
    "$@" && return 0

    if [ "$i" -lt "$n" ]; then
      sleep $((i * 15))
    fi
  done

  return 1
}

stop_here() {
  if [ "${STOP_AFTER:-all}" = "$1" ]; then
    echo "stopped after $1: $CUR"
    exit 0
  fi
}

# ---- 1. Base ----------------------------------------------------------------

retry 3 podman pull \
  --platform "$CONTAINER_PLATFORM" \
  "$BASE" >/dev/null

CUR="$REGISTRY/base:$TAG"

podman build \
  --platform "$CONTAINER_PLATFORM" \
  --build-arg "BASE=$BASE" \
  -t "$CUR" \
  -f stages/base.Containerfile .

stop_here base

# ---- 2. Repos ---------------------------------------------------------------

NEXT="$REGISTRY/repos:$TAG"

podman build \
  --platform "$CONTAINER_PLATFORM" \
  --build-arg "BASE=$CUR" \
  --build-arg "RPMFUSION_RELEASE=$RPMFUSION_RELEASE" \
  -t "$NEXT" \
  -f stages/repos.Containerfile .

CUR="$NEXT"

stop_here repos

# ---- 3. Official configuration, part 1 -------------------------------------
# Fedora's own ci-test postprocess, the half that must land before dracut
# regenerates the initramfs: dracut drop-ins, prepare-root.conf, install.conf,
# the bootupd package, third-party repo cleanup.

NEXT="$REGISTRY/official-early:$TAG"

podman build \
  --platform "$CONTAINER_PLATFORM" \
  --build-arg "BASE=$CUR" \
  -t "$NEXT" \
  -f stages/official-early.Containerfile .

CUR="$NEXT"

stop_here official-early

# ---- 4. Kernel --------------------------------------------------------------

if [ "$KERNEL_KIND" = "ogc" ]; then
  NEXT="$REGISTRY/kernel-$KERNEL:$TAG"

  podman build \
    --platform "$CONTAINER_PLATFORM" \
    --build-arg "BASE=$CUR" \
    --build-arg "KERNEL_IMAGE=$KERNEL_IMAGE" \
    -t "$NEXT" \
    -f stages/kernel.Containerfile .

  CUR="$NEXT"

  # The kernel image tag rolls with OGC, so the tag alone does not say which
  # kernel this build got. Ask the image itself and put it in the log.
  KVER="$(podman run --rm --entrypoint /usr/bin/rpm "$NEXT" \
    -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}' 2>/dev/null || true)"
  echo "kernel in image   ${KVER:-unavailable}"
fi

stop_here kernel

# ---- 5. Driver --------------------------------------------------------------

if [ "$DRIVER_KIND" = "nvidia" ]; then
  NEXT="$REGISTRY/driver-$DRIVER:$TAG"

  podman build \
    --platform "$CONTAINER_PLATFORM" \
    --build-arg "BASE=$CUR" \
    --build-arg "AKMOD_PKG=$DRIVER_AKMOD" \
    --build-arg "DRIVER_PKGS=$DRIVER_PKGS" \
    --build-arg "FIRMWARE=$DRIVER_FIRMWARE" \
    --build-arg "REQUIRE_CLOSED=$DRIVER_CLOSED" \
    -t "$NEXT" \
    -f stages/driver.Containerfile .

  CUR="$NEXT"
fi

stop_here driver

# ---- 6. Desktop -------------------------------------------------------------

NEXT="$IMAGE:raw-$TAG"

podman build \
  --platform "$CONTAINER_PLATFORM" \
  --build-arg "BASE=$CUR" \
  --build-arg "GROUPS=$DESKTOP_GROUPS" \
  --build-arg "PACKAGES=$DESKTOP_PACKAGES" \
  --build-arg "COMPONENT_PACKAGES=$COMPONENT_PACKAGES" \
  --build-arg "REMOVE=$DESKTOP_REMOVE" \
  --build-arg "EXCLUDE=$DESKTOP_EXCLUDE" \
  -t "$NEXT" \
  -f stages/desktop.Containerfile .

CUR="$NEXT"

stop_here desktop

# ---- 7. Rime ----------------------------------------------------------------

NEXT="$REGISTRY/rime:$TAG"

podman build \
  --platform "$CONTAINER_PLATFORM" \
  --build-arg "BASE=$CUR" \
  -t "$NEXT" \
  -f stages/rime.Containerfile .

CUR="$NEXT"

stop_here rime

# ---- 8. Official configuration, part 2 -------------------------------------
# The rest of the ci-test postprocess: bootupd metadata for the kernel we just
# installed, preset-all, appstream/mandb workaround services, strict lint.

NEXT="$REGISTRY/official-late:$TAG"

podman build \
  --platform "$CONTAINER_PLATFORM" \
  --build-arg "BASE=$CUR" \
  -t "$NEXT" \
  -f stages/official-late.Containerfile .

CUR="$NEXT"

stop_here official-late

# ---- 9. Overlay -------------------------------------------------------------

if [ -n "$OVERLAY_FILES" ]; then
  NEXT="$REGISTRY/overlay:$TAG"

  podman build \
    --platform "$CONTAINER_PLATFORM" \
    --build-arg "BASE=$CUR" \
    -t "$NEXT" \
    -f stages/overlay.Containerfile .

  CUR="$NEXT"
fi

# ---- 10. Chunkah (optional) --------------------------------------------------

FINAL="$CUR"

if [ "$CHUNKAH" = 1 ]; then
  CFG="$(mktemp)"
  OUT="$(mktemp -d "$PWD/.chunkah.XXXXXX")"

  cleanup_chunkah() {
    rm -rf "$OUT"
    rm -f "$CFG"
  }

  trap cleanup_chunkah EXIT

  podman inspect "$CUR" > "$CFG"

  # Fedora's standard bootc base image ships the chunkah package on purpose
  # (fedora/bootc/base-images: standard.yaml), so derived images can be rechunked
  # without pulling a third-party container. Run that binary, not quay.io/coreos/chunkah.
  echo "rechunk          chunkah $(podman run --rm \
    --platform "$CONTAINER_PLATFORM" \
    --entrypoint /usr/bin/rpm \
    "$BASE" -q --qf '%{VERSION}-%{RELEASE}' chunkah)"

  podman run --rm \
    --platform "$CONTAINER_PLATFORM" \
    --mount=type=image,src="$CUR",target=/chunkah \
    -v "$CFG:/chunkah-config.json:ro" \
    -v "$OUT:/run/out" \
    --entrypoint /usr/bin/chunkah \
    "$BASE" \
    build --rootfs /chunkah --verbose --compressed --compression-level 9 --max-layers 384 \
    --prune /sysroot/ \
    --label ostree.commit- --label ostree.final-diffid- --label ostree.bootable- \
    --label ostree.linux- --label rpmostree.inputhash- \
    --annotation "org.opencontainers.image.version=$TAG" \
    --config /chunkah-config.json \
    --output oci:/run/out/chunked

  FINAL="$(podman pull --quiet "oci:$OUT/chunked")"

  BOOTC_LABEL="$(podman image inspect "$FINAL" \
    --format '{{ index .Labels "containers.bootc" }}')"

  if [ "$BOOTC_LABEL" != "1" ]; then
    echo "Chunkah output is missing required containers.bootc=1 label" >&2
    exit 1
  fi

  podman run --rm --entrypoint bootc "$FINAL" \
    container lint \
    --fatal-warnings \
    --skip sysusers \
    --skip var-tmpfiles \
    --skip nonempty-run-tmp \
    --skip nonempty-boot

  podman rmi "$CUR" || true

  cleanup_chunkah
  trap - EXIT

fi

# ---- 11. Final tags ----------------------------------------------------------

podman tag "$FINAL" "$IMAGE:$TAG"
podman tag "$FINAL" "$IMAGE:$CHANNEL"

if [ "$PUSH" = 0 ]; then
  echo "built: $IMAGE:$TAG (not pushed)"
  echo "channel tag: $IMAGE:$CHANNEL (not pushed)"
  exit 0
fi

# ---- 12. Push ---------------------------------------------------------------

retry 3 podman push "$IMAGE:$TAG"
retry 3 podman push "$IMAGE:$CHANNEL"

echo "pushed: $IMAGE:$TAG"
echo "pushed: $IMAGE:$CHANNEL"
