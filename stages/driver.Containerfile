# stage 2/4: the driver block.
#
# This file knows nothing about "580" or "620". Every branch difference is in
# catalog/drivers.toml and arrives as AKMOD_PKG / DRIVER_PKGS / FIRMWARE /
# REQUIRE_CLOSED. Adding a driver branch means editing the shelf, not this file.

ARG BASE
FROM ${BASE}

ARG AKMOD_PKG
ARG DRIVER_PKGS
ARG FIRMWARE=keep
ARG REQUIRE_CLOSED=0

COPY stages/driver/files/ /

RUN install -d /usr/lib/modules-load.d && \
    printf '%s\n' nvidia_drm nvidia_uvm > /usr/lib/modules-load.d/nvidia.conf

# RPM Fusion publishes no *-release-rawhide rpm (only 45/46/47), but the 45
# package does ship RPM-GPG-KEY-rpmfusion-*-fedora-rawhide. So: install the 45
# package purely to get those keys, drop the repo files it brings, and write
# our own rawhide-only repos pointing at them.
#
# $releasever is not used: on a rawhide image it resolves to "rawhide" or to
# "46" depending on the compose, so writing it out keeps this file stable
# across Fedora version bumps.
RUN set -eux; \
    fedora_ver="$(rpm -E %fedora)" \
    dnf5 -y --setopt=install_weak_deps=False install \
      "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${fedora_ver}.noarch.rpm" \
      "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${fedora_ver}.noarch.rpm"
    rm -f /usr/share/dnf5/repos.d/rpmfusion-*.repo /etc/yum.repos.d/rpmfusion-*.repo; \
    test -s /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-rawhide; \
    test -s /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-rawhide; \
    printf '%s\n' \
      '[rpmfusion-free-rawhide]' \
      'name=RPM Fusion Free (rawhide)' \
      'metalink=https://mirrors.rpmfusion.org/metalink?repo=free-fedora-rawhide&arch=$basearch' \
      'enabled=1' 'gpgcheck=1' 'repo_gpgcheck=0' 'metadata_expire=6h' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-rawhide' \
      '' \
      '[rpmfusion-nonfree-rawhide]' \
      'name=RPM Fusion Nonfree (rawhide)' \
      'metalink=https://mirrors.rpmfusion.org/metalink?repo=nonfree-fedora-rawhide&arch=$basearch' \
      'enabled=1' 'gpgcheck=1' 'repo_gpgcheck=0' 'metadata_expire=6h' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-rawhide' \
      > /etc/yum.repos.d/rpmfusion-rawhide.repo; \
    dnf5 -y makecache

# Compile the module. A bootc image never changes kernel at runtime, so no
# akmods service is needed in the image: build the .ko, then remove the whole
# toolchain and keep only the module plus the userspace driver.
RUN set -eux; \
    trap 'rc=$?; [ "$rc" -eq 0 ] || { echo "== build failed rc=$rc =="; tail -n 200 /var/cache/akmods/*/*.log 2>/dev/null || true; }' EXIT; \
    kver="$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -V | tail -1)"; \
    echo "kernel: $kver"; \
    dnf5 -y --setopt=install_weak_deps=False install akmods kmodtool "kernel-devel-$kver"; \
    getent passwd akmods >/dev/null || systemd-sysusers /usr/lib/sysusers.d/akmods.conf; \
    # there is no GPU inside the build container, so akmods refuses to build;
    # this macro turns the hardware probe off
    install -d /usr/lib/rpm/macros.d; \
    echo '%_without_kmod_nvidia_detect 1' > /usr/lib/rpm/macros.d/macros.nvidia-closed; \
    test "$(rpm --eval '%{?_without_kmod_nvidia_detect}')" = 1; \
    install -d -o akmods -g akmods /run/akmods; \
    dnf5 -y --setopt=install_weak_deps=False install $AKMOD_PKG $DRIVER_PKGS; \
    akmods --force --kernels "$kver"; \
    test -n "$(find "/usr/lib/modules/$kver/extra" -type f -name 'nvidia*.ko*' -print -quit)"; \
    if [ "$REQUIRE_CLOSED" = 1 ] && grep -rq "Using nvidia-open" /var/cache/akmods; then \
        echo "this branch must be a closed module, akmods built the open one;" >&2; \
        echo "the card has no GSP, so an open build would not come up" >&2; \
        exit 1; \
    fi; \
    dnf5 -y remove --no-autoremove akmods kmodtool kernel-devel-matched "kernel-devel-$kver" gcc cpp make rpm-build; \
    rm -rf /run/akmods /var/cache/akmods /usr/lib/rpm/macros.d/macros.nvidia-closed; \
    dnf5 -y clean all

# Only Turing and newer read the GSP firmware. The 580 branch keeps it as dead
# weight, so drop it there; 620 needs it.
RUN if [ "$FIRMWARE" = drop ]; then \
      dnf5 -y remove nvidia-gpu-firmware 2>/dev/null || echo "base ships no nvidia-gpu-firmware, skipping"; \
      dnf5 -y clean all; \
    fi
