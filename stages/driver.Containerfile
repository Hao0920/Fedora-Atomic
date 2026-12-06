# stage 2/4: NVIDIA driver block.

ARG BASE
FROM ${BASE}

ARG RPMFUSION_RELEASE=rawhide
ARG AKMOD_PKG
ARG DRIVER_PKGS
ARG FIRMWARE=keep
ARG REQUIRE_CLOSED=0

COPY stages/driver/files/ /

RUN set -eux; \
    install -d /usr/lib/modules-load.d; \
    printf '%s\n' nvidia_drm nvidia_uvm > /usr/lib/modules-load.d/nvidia.conf; \
    case "$REQUIRE_CLOSED" in \
      0|1) ;; \
      *) echo "REQUIRE_CLOSED must be 0 or 1" >&2; exit 1 ;; \
    esac; \
    case "$FIRMWARE" in \
      keep|drop) ;; \
      *) echo "unsupported FIRMWARE value: $FIRMWARE" >&2; exit 1 ;; \
    esac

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
    test -n "$kver"; \
    echo "kernel: $kver"; \
    echo "RPM Fusion release: $RPMFUSION_RELEASE"; \
    test -d "/usr/lib/modules/$kver"; \
    module_dir_count="$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | wc -l)"; \
    test "$module_dir_count" -eq 1; \
    initramfs="/usr/lib/modules/$kver/initramfs.img"; \
    test -f "$initramfs"; \
    command -v dracut >/dev/null 2>&1; \
    command -v lsinitrd >/dev/null 2>&1; \
    dnf5 -y --setopt=install_weak_deps=False install akmods kmodtool "kernel-devel-$kver"; \
    getent passwd akmods >/dev/null || systemd-sysusers /usr/lib/sysusers.d/akmods.conf; \
    install -d /usr/lib/rpm/macros.d; \
    rm -f /usr/lib/rpm/macros.d/macros.nvidia-closed; \
    if [ "$REQUIRE_CLOSED" = 1 ]; then \
        echo '%_without_kmod_nvidia_detect 1' > /usr/lib/rpm/macros.d/macros.nvidia-closed; \
        test "$(rpm --eval '%{?_without_kmod_nvidia_detect}')" = 1; \
        echo "NVIDIA module selection: forced closed"; \
    else \
        test -z "$(rpm --eval '%{?_without_kmod_nvidia_detect}')"; \
        echo "NVIDIA module selection: RPM Fusion automatic detection"; \
    fi; \
    install -d -o akmods -g akmods /run/akmods; \
    dnf5 -y --setopt=install_weak_deps=False install $AKMOD_PKG $DRIVER_PKGS; \
    akmods --force --kernels "$kver"; \
    nvidia_module="$(find "/usr/lib/modules/$kver/extra" -type f -name 'nvidia.ko*' -print -quit)"; \
    test -n "$nvidia_module"; \
    module_license="$(modinfo -F license "$nvidia_module")"; \
    echo "NVIDIA core module: $nvidia_module"; \
    echo "NVIDIA module license: $module_license"; \
    case "$module_license" in \
      NVIDIA) \
        if [ "$REQUIRE_CLOSED" != 0 ] && [ "$REQUIRE_CLOSED" != 1 ]; then \
            echo "invalid REQUIRE_CLOSED value" >&2; \
            exit 1; \
        fi; \
        ;; \
      "Dual MIT/GPL") \
        if [ "$REQUIRE_CLOSED" = 1 ]; then \
            echo "this driver branch requires a closed NVIDIA module, but an open module was built" >&2; \
            exit 1; \
        fi; \
        ;; \
      *) \
        echo "unrecognized NVIDIA module license: $module_license" >&2; \
        exit 1; \
        ;; \
    esac; \
    if [ "$REQUIRE_CLOSED" = 1 ]; then \
        test "$module_license" = NVIDIA; \
    fi; \
    depmod -a "$kver"; \
    install -d /usr/lib/dracut/dracut.conf.d; \
    printf '%s\n' \
      'add_drivers+=" nvidia nvidia_modeset nvidia_drm nvidia_uvm "' \
      > /usr/lib/dracut/dracut.conf.d/90-nvidia.conf; \
    if [ "$FIRMWARE" = drop ]; then \
        dnf5 -y remove nvidia-gpu-firmware 2>/dev/null || echo "base ships no nvidia-gpu-firmware, skipping"; \
    fi; \
    echo "Rebuilding initramfs for kernel $kver"; \
    env DRACUT_NO_XATTR=1 dracut --force --verbose "$initramfs" "$kver"; \
    test -s "$initramfs"; \
    for module in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do \
        if ! lsinitrd "$initramfs" | grep -Eq "/${module}\.ko(\.(xz|zst|gz))?$"; then \
            echo "initramfs is missing NVIDIA module: $module" >&2; \
            exit 1; \
        fi; \
    done; \
    echo "NVIDIA modules verified in initramfs"; \
    dnf5 -y remove --no-autoremove akmods kmodtool kernel-devel-matched "kernel-devel-$kver" gcc cpp make rpm-build; \
    rm -rf /run/akmods /var/cache/akmods /usr/lib/rpm/macros.d/macros.nvidia-closed; \
    dnf5 -y clean all

