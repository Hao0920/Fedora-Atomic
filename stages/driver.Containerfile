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

# Configure the official RPM Fusion Rawhide repositories.
# Do not install release RPMs: their system-release dependency is tied to
# a Fedora version and their download URLs may not exist during Rawhide transitions.
RUN set -eux; \
    command -v curl >/dev/null 2>&1 || dnf5 -y install curl-minimal; \
    install -d -m 0755 /etc/yum.repos.d /usr/share/pki/rpm-gpg; \
    rm -f /usr/share/dnf5/repos.d/rpmfusion-*.repo \
          /etc/yum.repos.d/rpmfusion-*.repo; \
    curl -fL --retry 3 --retry-all-errors \
      https://download1.rpmfusion.org/free/fedora/RPM-GPG-KEY-rpmfusion-free-fedora-2020 \
      -o /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    curl -fL --retry 3 --retry-all-errors \
      https://download1.rpmfusion.org/nonfree/fedora/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020 \
      -o /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    grep -q 'BEGIN PGP PUBLIC KEY BLOCK' /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    grep -q 'BEGIN PGP PUBLIC KEY BLOCK' /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    ln -sf RPM-GPG-KEY-rpmfusion-free-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-latest; \
    ln -sf RPM-GPG-KEY-rpmfusion-free-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-rawhide; \
    ln -sf RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-latest; \
    ln -sf RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-rawhide; \
    rpm --import /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    rpm --import /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    printf '%s\n' \
      '[rpmfusion-free-rawhide]' \
      'name=RPM Fusion for Fedora Rawhide - Free' \
      'metalink=https://mirrors.rpmfusion.org/metalink?repo=free-fedora-rawhide&arch=$basearch' \
      'enabled=1' \
      'enabled_metadata=1' \
      'type=rpm-md' \
      'gpgcheck=1' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-latest file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-rawhide' \
      '' \
      '[rpmfusion-nonfree-rawhide]' \
      'name=RPM Fusion for Fedora Rawhide - Nonfree' \
      'metalink=https://mirrors.rpmfusion.org/metalink?repo=nonfree-fedora-rawhide&arch=$basearch' \
      'enabled=1' \
      'enabled_metadata=1' \
      'type=rpm-md' \
      'gpgcheck=1' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-latest file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-rawhide' \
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
