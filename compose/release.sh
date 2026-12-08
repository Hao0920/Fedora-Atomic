#!/usr/bin/env bash
# Decide which Fedora release this run builds, and which manifest branch
# produces it.
#
# The release is not read from a quay tag. It is the highest release Open Gaming
# Collective has actually published an akmods image for, because that is the
# release the OGC kernel exists in - and a machine must never pair a newer
# userspace with an older kernel. Both shelves matter: the nvidia-legacy images
# need ogc-lts-<n>, so a release that only has ogc-<n> is not usable here.
#
# Probing manifests directly instead of reading the tag list: ghcr truncates
# tags/list at n entries, and a truncated list would silently report the wrong
# maximum. Probing walks down from 60 and stops at the first release that has
# both tags.
#
# The branch is f<release> when that branch exists in the official config
# repository, otherwise main. Upstream keeps f<N> for published releases and
# main for the release under development, so the two rules agree; compose.sh
# verifies the composed image really reports VERSION_ID=<release> and fails if
# main has moved past it.
#
# Prints shell assignments on stdout, e.g.
#   RELEASE=45
#   BRANCH=f45
#   OGC=ogc-45
#   OGC_LTS=ogc-lts-45
#   BASE_IMAGE=quay.io/fedora/fedora-bootc:45
set -euo pipefail

CONFIG_REPO="${CONFIG_REPO:-https://forge.fedoraproject.org/atomic-desktops/config}"
HIGH="${HIGH:-60}"
LOW="${LOW:-40}"
OGC_REPO="${OGC_REPO:-ublue-os/akmods}"

TOKEN="$(curl -fsS "https://ghcr.io/token?scope=repository:${OGC_REPO}:pull" |
  python3 -c 'import sys,json; print(json.load(sys.stdin)["token"])')"

tag_exists() {
  local tag="$1" code
  code="$(curl -s -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $TOKEN" \
    -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json' \
    "https://ghcr.io/v2/${OGC_REPO}/manifests/${tag}")"
  [ "$code" = "200" ]
}

base_exists() {
  local tag="$1" count
  # quay.io answers 200 with an empty tag list for a tag it does not have, so
  # the HTTP status alone cannot tell "exists" from "missing" - read the list.
  # Without this the fallback to rawhide below would never be reachable, and a
  # release with no bootc tag yet would be composed from a missing base.
  count="$(curl -fsS \
    "https://quay.io/api/v1/repository/fedora/fedora-bootc/tag/?specificTag=${tag}&onlyActiveTags=true&limit=1" \
    2>/dev/null |
    python3 -c 'import sys,json; print(len(json.load(sys.stdin).get("tags") or []))' 2>/dev/null || echo 0)"
  [ "$count" -gt 0 ]
}

for ((n = HIGH; n >= LOW; n--)); do
  if tag_exists "ogc-$n" && tag_exists "ogc-lts-$n"; then
    # "no branch" and "cannot reach the server" must not look alike: a network
    # failure that quietly fell back to main would compose the next release
    # while the kernel only exists for this one. Retry, then fail.
    heads=""
    for attempt in 1 2 3; do
      if heads="$(git ls-remote --heads "$CONFIG_REPO" "refs/heads/f$n" 2>/dev/null)"; then
        break
      fi
      heads=""
      if [ "$attempt" = 3 ]; then
        echo "cannot reach $CONFIG_REPO" >&2
        exit 1
      fi
      sleep 5
    done
    if [ -n "$heads" ]; then branch="f$n"; else branch="main"; fi
    # The base is the Fedora bootc image for the same release, which is what a
    # fedora-derived variant builds FROM. A release that has no bootc tag yet
    # can still be composed from rawhide; compose.sh verifies the result really
    # reports VERSION_ID=<release> and fails otherwise.
    if base_exists "$n"; then base_tag="$n"; else base_tag="rawhide"; fi
    printf 'RELEASE=%s\nBRANCH=%s\nOGC=ogc-%s\nOGC_LTS=ogc-lts-%s\nBASE_IMAGE=quay.io/fedora/fedora-bootc:%s\n' \
      "$n" "$branch" "$n" "$n" "$base_tag"
    exit 0
  fi
done

echo "no release in $LOW..$HIGH has both ogc-<n> and ogc-lts-<n> in $OGC_REPO" >&2
exit 1
