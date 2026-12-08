# stage 3/6: replace the base kernel with an OGC kernel.
#
# Every machine runs this stage; system.toml sets kernel = "ogc" or "ogc-lts".
# Two reasons not to keep the base image's kernel:
#
#   ogc      the fleet follows Open Gaming Collective, whose mainline carries
#            scheduler / input-latency / controller patches that have not landed
#            upstream yet.
#   ogc-lts  the closed NVIDIA 580 driver is the last branch supporting Maxwell
#            / Pascal / Volta and does not build against the newer DRM API, so
#            those five images pin its 6.18 LTS series instead.
#
# The kernel rpms are taken from an ublue akmods image: kernel, kernel-core,
# kernel-modules, kernel-devel and kernel-devel-matched for one exact NEVR, so
# an akmod always finds a devel that matches the running kernel.
# catalog/kernels.toml names the image; its tag rolls with OGC, so the kernel
# moves without a commit in this repo. The NEVR that actually landed is printed
# by build.sh at the end of this stage.

ARG BASE
ARG KERNEL_IMAGE

FROM ${KERNEL_IMAGE} AS kernel-cache
FROM ${BASE}

COPY --from=kernel-cache /kernel-rpms /tmp/kernel-rpms

RUN set -eux; \
    kernel_install_d=/usr/lib/kernel/install.d; \
    # The base kernel's dracut and (on ostree images) rpmostree hooks must not
    # run while we swap kernels: the initramfs is generated below, once, for the
    # pinned kernel only.
    for hook in 05-rpmostree.install 50-dracut.install; do \
        if [ -e "$kernel_install_d/$hook" ]; then \
            mv -f "$kernel_install_d/$hook" "$kernel_install_d/$hook.bak"; \
            printf '%s\n' '#!/bin/sh' 'exit 0' > "$kernel_install_d/$hook"; \
            chmod +x "$kernel_install_d/$hook"; \
        fi; \
    done; \
    old_kver="$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -1 || true)"; \
    echo "base kernel: ${old_kver:-none}"; \
    for pkg in kernel kernel-core kernel-modules kernel-modules-core \
               kernel-modules-extra kernel-devel kernel-devel-matched \
               kernel-tools kernel-tools-libs; do \
        if rpm -q "$pkg" >/dev/null 2>&1; then \
            rpm -e --nodeps "$pkg"; \
        fi; \
    done; \
    rm -rf /usr/lib/modules; \
    rm -rf /boot/*; \
    test -d /tmp/kernel-rpms; \
    ls -l /tmp/kernel-rpms; \
    dnf5 -y --setopt=install_weak_deps=False install \
        /tmp/kernel-rpms/kernel-[0-9]*.rpm \
        /tmp/kernel-rpms/kernel-core-*.rpm \
        /tmp/kernel-rpms/kernel-modules-*.rpm \
        /tmp/kernel-rpms/kernel-devel-*.rpm \
        /tmp/kernel-rpms/kernel-devel-matched-*.rpm; \
    for hook in 05-rpmostree.install 50-dracut.install; do \
        if [ -e "$kernel_install_d/$hook.bak" ]; then \
            mv -f "$kernel_install_d/$hook.bak" "$kernel_install_d/$hook"; \
        fi; \
    done; \
    kver="$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n')"; \
    echo "pinned kernel: $kver"; \
    test -d "/usr/lib/modules/$kver"; \
    test "$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 1; \
    test -d "/usr/lib/modules/$kver/build" || test -d "/usr/src/kernels/$kver"; \
    command -v dracut >/dev/null 2>&1; \
    initramfs="/usr/lib/modules/$kver/initramfs.img"; \
    env DRACUT_NO_XATTR=1 dracut --force --verbose "$initramfs" "$kver"; \
    test -s "$initramfs"; \
    rm -rf /tmp/kernel-rpms; \
    dnf5 -y clean all
