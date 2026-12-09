# stage 3/5: NVIDIA driver block.

ARG BASE
FROM ${BASE}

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

# RPM Fusion is configured by stages/repos.Containerfile, which every machine
# runs (a driver="none" image still wants the codecs). Verify it is here
# instead of silently installing an NVIDIA driver without a repo behind it.
RUN set -eux; \
    test -f /etc/yum.repos.d/rpmfusion-fedora.repo; \
    grep -q '^\[rpmfusion-free-' /etc/yum.repos.d/rpmfusion-fedora.repo; \
    grep -q '^\[rpmfusion-nonfree-' /etc/yum.repos.d/rpmfusion-fedora.repo

# Compile the NVIDIA kernel module for the kernel included in the base image.
RUN set -eux; \
    trap 'rc=$?; [ "$rc" -eq 0 ] || { echo "== build failed rc=$rc =="; tail -n 200 /var/cache/akmods/*/*.log 2>/dev/null || true; }' EXIT; \
    kver="$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort -V | tail -1)"; \
    test -n "$kver"; \
    echo "kernel: $kver"; \
    test -d "/usr/lib/modules/$kver"; \
    module_dir_count="$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | wc -l)"; \
    test "$module_dir_count" -eq 1; \
    initramfs="/usr/lib/modules/$kver/initramfs.img"; \
    test -f "$initramfs"; \
    command -v dracut >/dev/null 2>&1; \
    command -v lsinitrd >/dev/null 2>&1; \
    dnf5 -y --setopt=install_weak_deps=False install akmods kmodtool; \
    if rpm -q "kernel-devel-$kver" >/dev/null 2>&1; then \
        echo "kernel-devel-$kver already installed (pinned kernel)"; \
    else \
        dnf5 -y --setopt=install_weak_deps=False install "kernel-devel-$kver"; \
    fi; \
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
    # firmware=drop: the closed 580 branch does not use nouveau's open firmware,
    # so nvidia-gpu-firmware is removed - this is the one deliberate deviation
    # from the official package list on legacy machines. rpm -e is used instead
    # of dnf5 remove because dnf5 also takes away anything it considers unused
    # (see the note in rime.Containerfile).
    if [ "$FIRMWARE" = drop ]; then \
        if rpm -q nvidia-gpu-firmware >/dev/null 2>&1; then \
            rpm -e --nodeps nvidia-gpu-firmware; \
        else \
            echo "base ships no nvidia-gpu-firmware, skipping"; \
        fi; \
    fi; \
    echo "Rebuilding initramfs for kernel $kver"; \
    env DRACUT_NO_XATTR=1 dracut --force --verbose "$initramfs" "$kver"; \
    test -s "$initramfs"; \
    # NVIDIA ships the satellites as nvidia-modeset.ko / nvidia-drm.ko /
    # nvidia-uvm.ko, i.e. with a dash, while dracut and modprobe spell the
    # driver name with an underscore. Accept either spelling here, otherwise
    # the check rejects an initramfs that actually contains the module.
    for module in nvidia nvidia_modeset nvidia_drm nvidia_uvm; do \
        alt="$(printf '%s' "$module" | tr '_' '-')"; \
        if ! lsinitrd "$initramfs" | grep -Eq "/(${module}|${alt})\.ko(\.(xz|zst|gz))?$"; then \
            echo "initramfs is missing NVIDIA module: $module (tried $alt.ko too)" >&2; \
            exit 1; \
        fi; \
    done; \
    echo "NVIDIA modules verified in initramfs"; \
    # Build-only tooling is dropped one package at a time with rpm -e. A dnf5
    # remove here also cleaned out packages the manifest asks for (ark, zip and
    # the srpm macro packages went with gcc/rpm-build in the build log), because
    # dnf5 cannot tell a deliberately installed package from an auto-installed
    # one inside a container build.
    for pkg in akmods kmodtool kernel-devel-matched "kernel-devel-$kver" \
               gcc cpp make rpm-build; do \
        if rpm -q "$pkg" >/dev/null 2>&1; then \
            rpm -e --nodeps "$pkg"; \
        fi; \
    done; \
    rm -rf /run/akmods /var/cache/akmods /usr/lib/rpm/macros.d/macros.nvidia-closed; \
    dnf5 -y clean all
