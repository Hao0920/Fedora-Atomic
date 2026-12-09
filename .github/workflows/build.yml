#!/usr/bin/env bash
# Assemble one machine on top of a composed desktop.
#
# Step one is not this script. It runs in .github/workflows/build.yml: the
# official atomic-desktops/config manifest is cloned, this repo's delta is
# expanded into it, and `podman build` produces the desktop FROM
# quay.io/fedora/fedora-bootc. That product already contains the official
# package set and the official postprocess steps, has ibus excluded while the
# transaction is solved with fcitx5 in its place, and leaves the rime
# dictionaries to the rime stage below.
#
# Step two is this script: pull the composed desktop, then repos -> custom ->
# driver -> rime -> overlay -> lint. Only what a manifest cannot express lives
# in that chain, chiefly the OGC kernel swap.
#
# Reference: bootc-initramfs(7) "Managing the initramfs after installation",
# bootc-compatible-images(7), bootc-bootloaders(7), bootc-package-managers(7).
set -euo pipefail

cd "$(dirname "$0")"

usage() {
  cat <<'EOF'
Usage: bash build.sh [options]

  --machine NAME       machine block from machines.toml
  --tag TAG            image tag (default: UTC+8 date + short git sha)
  --owner NAME         registry owner
  --compose-tag TAG    tag of the composed desktop to build on (default: --tag)
  --stop-after STAGE   repos | custom | driver | rime | overlay
  --push               push TAG and move the channel tag
  --dry-run            print the resolved assembly and exit
  --chunkah            split the final image into rpm-level layers

Environment:
  BASE                 override the machine's base image (skips pulling the
                       composed desktop)
  COMPOSE_REGISTRY     registry holding the composed desktops (default ghcr.io/<owner>)
  CHUNKAH_IMAGE        image that provides the chunkah binary
EOF
}

BASE_OVERRIDE="${BASE:-}"
COMPOSE_REGISTRY="${COMPOSE_REGISTRY:-}"
CHUNKAH_IMAGE="${CHUNKAH_IMAGE:-quay.io/fedora/fedora-bootc:latest}"

MACHINE=""
TAG=""
OWNER=""
COMPOSE_TAG=""
PUSH=0
DRY=0
STOP_AFTER=""
CHUNKAH=0

while [ $# -gt 0 ]; do
  case "$1" in
    --machine)      MACHINE="${2:?--machine needs a value}"; shift 2 ;;
    --tag)          TAG="${2:?--tag needs a value}"; shift 2 ;;
    --owner)        OWNER="${2:?--owner needs a value}"; shift 2 ;;
    --compose-tag)  COMPOSE_TAG="${2:?--compose-tag needs a value}"; shift 2 ;;
    --stop-after)   STOP_AFTER="${2:?--stop-after needs a value}"; shift 2 ;;
    --push)         PUSH=1; shift ;;
    --dry-run)      DRY=1; shift ;;
    --chunkah)      CHUNKAH=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

case "${STOP_AFTER:-all}" in
  all|repos|custom|driver|rime|overlay) ;;
  *) echo "--stop-after accepts repos, custom, driver, rime or overlay" >&2; exit 2 ;;
esac

# ---- Resolve the machine ---------------------------------------------------

RESOLVE_ARGS=()
[ -n "$MACHINE" ] && RESOLVE_ARGS+=(--machine "$MACHINE")
[ -n "$OWNER" ] && RESOLVE_ARGS+=(--owner "$OWNER")

RESOLVED_FILE="$(mktemp)"
trap 'rm -f "$RESOLVED_FILE"' EXIT

if ! python3 lib/machines.py "${RESOLVE_ARGS[@]}" --format nul > "$RESOLVED_FILE"; then
  exit 1
fi

while IFS= read -r -d '' key && IFS= read -r -d '' value; do
  case "$key" in
    MACHINE|OWNER|IMAGE|IMAGE_NAME|VARIANT|KERNEL_KIND|DRIVER|DRIVER_KIND|DRIVER_AKMOD|DRIVER_PKGS|DRIVER_FIRMWARE|DRIVER_CLOSED|IME|CHANNEL) ;;
    *) echo "unexpected resolver key: $key" >&2; exit 1 ;;
  esac
  printf -v "$key" '%s' "$value"
done < "$RESOLVED_FILE"

rm -f "$RESOLVED_FILE"
trap - EXIT

: "${IMAGE:?resolver did not provide IMAGE}"
: "${CHANNEL:?resolver did not provide CHANNEL}"
: "${KERNEL_KIND:?resolver did not provide KERNEL_KIND}"
: "${VARIANT:?resolver did not provide VARIANT}"

CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
REGISTRY="ghcr.io/$OWNER"
[ -n "$COMPOSE_REGISTRY" ] || COMPOSE_REGISTRY="$REGISTRY"

[ -n "$TAG" ] || TAG="$(TZ=Asia/Shanghai date +%Y%m%d)-$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
[ -n "$COMPOSE_TAG" ] || COMPOSE_TAG="$TAG"

# The composed desktop for this variant. The variant string is exactly the name
# of the manifest file, so compose/patch/<variant>.local.yaml and this reference
# cannot drift apart.
COMPOSE_IMAGE="$COMPOSE_REGISTRY/fedora-atomic-compose-$VARIANT:$COMPOSE_TAG"
if [ -n "$BASE_OVERRIDE" ]; then
  COMPOSE_IMAGE="$BASE_OVERRIDE"
fi

# ---- Kernel tag ------------------------------------------------------------
# OGC publishes ogc-<RELEASEVER> and ogc-lts-<RELEASEVER>, where RELEASEVER is
# the Fedora release the akmods image was built for. There is no version-free
# tag, so the release comes from the composed desktop itself.
#
# Holding back a release is the compose job's decision, not this script's: it
# picks the release before cloning the manifest. By the time an image reaches
# here the kernel for its release either exists or the build has to stop,
# because a newer userspace on an older kernel is the one combination that must
# never be published.
#
# So exactly one tag is probed: <kind>-<RELEASEVER>. Falling back to the two
# releases below used to look defensive, but a composed desktop still reports
# its own (newer) release, so every such candidate ended in the same refusal -
# the fallback could never change the outcome, only spend two more registry
# round trips per machine and delay the message.

ogc_repo="ghcr.io/ublue-os/akmods"

echo "machine          $MACHINE"
echo "image            $IMAGE:$TAG"
echo "channel          $IMAGE:$CHANNEL"
echo "base             $COMPOSE_IMAGE"
echo "variant          $VARIANT"
echo "kernel           $KERNEL_KIND"
echo "driver           $DRIVER (kind=$DRIVER_KIND)"
echo "input method     $IME"
echo "chunkah          $CHUNKAH"
echo "push             $PUSH"

if [ "$DRY" = 1 ]; then
  echo "kernel tag       $KERNEL_KIND-<RELEASEVER> (resolved at build time)"
  exit 0
fi

command -v podman >/dev/null || {
  echo "podman not found" >&2
  exit 1
}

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

platform_args=(--platform "$CONTAINER_PLATFORM")

# ---- 0. Composed desktop and kernel version --------------------------------

retry 3 podman pull "${platform_args[@]}" "$COMPOSE_IMAGE" >/dev/null
BASE="$COMPOSE_IMAGE"

release_version() {
  podman run --rm "${platform_args[@]}" --entrypoint /bin/cat "$BASE" /usr/lib/os-release 2>/dev/null |
    sed -n 's/^VERSION_ID=//p' | tr -d '"' | cut -d. -f1
}

RELEASEVER="$(release_version || true)"
if ! [[ "$RELEASEVER" =~ ^[0-9]{2}$ ]]; then
  echo "cannot read VERSION_ID from $BASE" >&2
  echo "dnf5 reads \$releasever from the package that provides system-release," >&2
  echo "so the composed desktop must keep one fedora-release-<variant>" >&2
  exit 1
fi

KERNEL_TAG="$KERNEL_KIND-$RELEASEVER"
KERNEL_IMAGE="$ogc_repo:$KERNEL_TAG"

# The probe is also the release guard: the tag names this release, so an image
# that says Fedora 45 can only be paired with ogc-45. A missing tag means the
# release moved between the compose job and this one, and the build stops
# instead of pairing a newer userspace with an older kernel.
if ! podman manifest inspect "$KERNEL_IMAGE" >/dev/null 2>&1; then
  echo "no $KERNEL_TAG in $ogc_repo" >&2
  echo "compose/release.sh only picks releases that publish both kernels;" >&2
  echo "a missing tag here means the composed desktop and the kernel releases disagree" >&2
  exit 1
fi

echo "kernel tag       $KERNEL_TAG"
echo "kernel image     $KERNEL_IMAGE"

# ---- 1. Repos ---------------------------------------------------------------
# RPM Fusion does not ship in the official desktops (free vs nonfree), and the
# driver stage needs it. Every machine installs it, driver or not.

RPMFUSION_RELEASE="$RELEASEVER"

NEXT="$REGISTRY/repos:$TAG"
podman build "${platform_args[@]}" \
  --build-arg "BASE=$BASE" \
  --build-arg "RPMFUSION_RELEASE=$RPMFUSION_RELEASE" \
  -t "$NEXT" \
  -f stages/repos.Containerfile .
CUR="$NEXT"
stop_here repos

# ---- 2. Custom --------------------------------------------------------------
# OGC kernel, input method wiring, sway autostart. The input method packages and
# the ibus exclusion are already in the composed desktop, so nothing here
# installs or removes an engine: this stage only writes the configuration a
# manifest cannot express.

NEXT="$REGISTRY/custom:$TAG"
podman build "${platform_args[@]}" \
  --build-arg "BASE=$CUR" \
  --build-arg "KERNEL_IMAGE=$KERNEL_IMAGE" \
  --build-arg "DESKTOP_VARIANT=$VARIANT" \
  --build-arg "IME=$IME" \
  -t "$NEXT" \
  -f stages/custom.Containerfile .
CUR="$NEXT"
stop_here custom

# ---- 3. Driver --------------------------------------------------------------

if [ "$DRIVER_KIND" = "nvidia" ]; then
  NEXT="$REGISTRY/driver-$DRIVER:$TAG"
  podman build "${platform_args[@]}" \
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

# ---- 4. Rime ----------------------------------------------------------------
# One shared layer: 白霜 + 万象 under /usr/share/rime-data, used by both
# fcitx5-rime and ibus-rime.

NEXT="$REGISTRY/rime:$TAG"
podman build "${platform_args[@]}" \
  --build-arg "BASE=$CUR" \
  -t "$NEXT" \
  -f stages/rime.Containerfile .
CUR="$NEXT"
stop_here rime

# ---- 5. Overlay -------------------------------------------------------------

OVERLAY_FILES="$(find overlay -mindepth 1 ! -name 'README.md' 2>/dev/null | head -1 || true)"

if [ -n "$OVERLAY_FILES" ]; then
  NEXT="$REGISTRY/overlay:$TAG"
  podman build "${platform_args[@]}" \
    --build-arg "BASE=$CUR" \
    -t "$NEXT" \
    -f stages/overlay.Containerfile .
  CUR="$NEXT"
fi
stop_here overlay

# ---- 6. Lint ----------------------------------------------------------------
# bootc-compatible-images(7): /sysroot, the bootc label, one kernel directory,
# /usr/lib/os-release. Run on the final image, after every stage has written.

podman run --rm "${platform_args[@]}" --entrypoint bootc "$CUR" \
  container lint \
  --fatal-warnings \
  --skip sysusers \
  --skip var-tmpfiles \
  --skip nonempty-run-tmp \
  --skip nonempty-boot

# ---- 7. Chunkah (optional) --------------------------------------------------

FINAL="$CUR"

if [ "$CHUNKAH" = 1 ]; then
  CFG="$(mktemp)"
  OUT="$(mktemp -d "$PWD/.chunkah.XXXXXX")"

  cleanup_chunkah() { rm -rf "$OUT"; rm -f "$CFG"; }
  trap cleanup_chunkah EXIT

  retry 3 podman pull "${platform_args[@]}" "$CHUNKAH_IMAGE" >/dev/null

  # The composed desktop does not carry chunkah; the bootc base image does, so
  # the tool is taken from there rather than from the image being split.
  echo "rechunk          chunkah $(podman run --rm "${platform_args[@]}" \
    --entrypoint /usr/bin/rpm \
    "$CHUNKAH_IMAGE" -q --qf '%{VERSION}-%{RELEASE}' chunkah)"

  podman inspect "$CUR" > "$CFG"

  podman run --rm \
    "${platform_args[@]}" \
    --mount=type=image,src="$CUR",target=/chunkah \
    -v "$CFG:/chunkah-config.json:ro" \
    -v "$OUT:/run/out" \
    --entrypoint /usr/bin/chunkah \
    "$CHUNKAH_IMAGE" \
    build --rootfs /chunkah --verbose --compressed --compression-level 9 --max-layers 384 \
    --prune /sysroot/ \
    --label ostree.commit- --label ostree.final-diffid- --label ostree.bootable- \
    --label ostree.linux- --label rpmostree.inputhash- \
    --annotation "org.opencontainers.image.version=$TAG" \
    --config /chunkah-config.json \
    --output oci:/run/out/chunked

  FINAL="$(podman pull --quiet "oci:$OUT/chunked")"

  BOOTC_LABEL="$(podman image inspect "$FINAL" --format '{{ index .Labels "containers.bootc" }}')"
  if [ "$BOOTC_LABEL" != "1" ]; then
    echo "Chunkah output is missing required containers.bootc=1 label" >&2
    exit 1
  fi

  podman run --rm "${platform_args[@]}" --entrypoint bootc "$FINAL" \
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

# ---- 8. Final tags ----------------------------------------------------------

podman tag "$FINAL" "$IMAGE:$TAG"
podman tag "$FINAL" "$IMAGE:$CHANNEL"

if [ "$PUSH" = 0 ]; then
  echo "built: $IMAGE:$TAG (not pushed)"
  echo "channel tag: $IMAGE:$CHANNEL (not pushed)"
  exit 0
fi

# ---- 9. Push ---------------------------------------------------------------

retry 3 podman push "$IMAGE:$TAG"
retry 3 podman push "$IMAGE:$CHANNEL"

echo "pushed: $IMAGE:$TAG"
echo "pushed: $IMAGE:$CHANNEL"
