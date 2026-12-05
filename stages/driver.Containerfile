
# stage 2/4: NVIDIA driver block.

ARG BASE
FROM ${BASE}

ARG RPMFUSION_RELEASE=rawhide
ARG AKMOD_PKG
ARG DRIVER_PKGS
ARG FIRMWARE=keep
ARG REQUIRE_CLOSED=0

COPY stages/driver/files/ /

RUN install -d /usr/lib/modules-load.d && \
    printf '%s\n' nvidia_drm nvidia_uvm > /usr/lib/modules-load.d/nvidia.conf

# Configure RPM Fusion repositories matching the Fedora base.
RUN set -eux; \
    case "$RPMFUSION_RELEASE" in \
      rawhide) \
        REPO_SUFFIX="rawhide" ;; \
      [0-9]*) \
        REPO_SUFFIX="$RPMFUSION_RELEASE" ;; \
      *) \
        echo "unsupported RPM Fusion release: $RPMFUSION_RELEASE" >&2; \
        exit 1 ;; \
    esac; \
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
    ln -sf RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-latest; \
    rpm --import /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    rpm --import /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    printf '%s\n' \
      "[rpmfusion-free-$REPO_SUFFIX]" \
      "name=RPM Fusion for Fedora $REPO_SUFFIX - Free" \
      "metalink=https://mirrors.rpmfusion.org/metalink?repo=free-fedora-$REPO_SUFFIX&arch=\$basearch" \
      'enabled=1' \
      'enabled_metadata=1' \
      'type=rpm-md' \
      'gpgcheck=1' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-latest' \
      '' \
      "[rpmfusion-nonfree-$REPO_SUFFIX]" \
      "name=RPM Fusion for Fedora $REPO_SUFFIX - Nonfree" \
      "metalink=https://mirrors.rpmfusion.org/metalink?repo=nonfree-fedora-$REPO_SUFFIX&arch=\$basearch" \
      'enabled=1' \
      'enabled_metadata=1' \
      'type=rpm-md' \
      'gpgcheck=1' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-latest' \
      > /etc/yum.repos.d/rpmfusion-fedora.repo; \
    dnf5 -y makecache

# Compile the NVIDIA kernel module for the kernel included in the base image.
RUN set -eux; \
    trap 'rc=$?; [ "$rc" -eq 0 ] || { echo "== build failed rc=$rc =="; tail -n 200 /var/cache/akmods/*/*.log 2>/dev/null || true; }' EXIT; \
    kver="$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -V | tail -1)"; \
    echo "kernel: $kver"; \
    echo "RPM Fusion release: $RPMFUSION_RELEASE"; \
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

# Only Turing and newer read the GSP firmware.
RUN if [ "$FIRMWARE" = drop ]; then \
      dnf5 -y remove nvidia-gpu-firmware 2>/dev/null || echo "base ships no nvidia-gpu-firmware, skipping"; \
      dnf5 -y clean all; \
    fi
