# stage 2/5: the custom layer, on top of a composed desktop.
#
# The base is the image the compose job produced from the official manifest plus
# compose/patch/<variant>.local.yaml. Everything a manifest can express is
# already in it:
#
#   - the official package set, and every postprocess step the manifest asks for
#   - ibus excluded at install time (four desktops) or its Chinese engines
#     replaced by ibus-rime (silverblue), with fcitx5 / fcitx5-rime /
#     librime-octagram installed in the same transaction
#   - fedora-release-<variant> kept, so dnf5 still finds $releasever
#   - the bootupd payload and the composefs prepare-root.conf
#
# So this stage does only what a manifest cannot:
#
#   1  export the fcitx5 im-module variables through systemd's environment.d
#   2  wire sway's autostart to dex-autostart, which replays the XDG entries
#   3  swap the official kernel for an OGC kernel and rebuild the initramfs
#
# Kernel swap stays out of the manifest on purpose: exclude-packages matches
# exact names, so excluding "kernel" would exclude the OGC kernel as well, and
# the OGC kernel is older than the official one (7.3.6 vs 7.3.8 in Fedora 45),
# so dnf would always prefer the repository copy. Installing the kernel from
# local rpm files on top of the composed image is the one place where the
# version comparison is bypassed.
#
# Reference: bootc-initramfs(7) - a derived image may replace the kernel and
# regenerate the initramfs, but it must hold exactly one kernel and dracut must
# be told the kernel version. bootc-compatible-images(7) - no content under
# /boot. bootc-bootloaders(7) - bootupd is recognised through its payload.
# bootc-filesystem(7) - /etc is merged on upgrade, /usr is what the image owns.

ARG BASE
ARG KERNEL_IMAGE
ARG DESKTOP_VARIANT
ARG IME=fcitx5

FROM ${KERNEL_IMAGE} AS kernel-cache
FROM ${BASE}

# Re-declare the stage-local arguments. An ARG written before the first FROM
# lives outside every stage and is invisible to RUN (dockerfile(1), "Understand
# how ARG and FROM interact"); the --build-arg values still arrive, they just
# have no name to bind to. BASE and KERNEL_IMAGE stay out: they are only read by
# FROM, where the global form is the correct one.
ARG DESKTOP_VARIANT
ARG IME=fcitx5

COPY --from=kernel-cache /kernel-rpms /tmp/kernel-rpms

# First-login input method setup: the same script serves both branches, with
# __IME__ replaced below.
COPY stages/custom/files/im-default.sh /usr/libexec/im-default.sh
COPY stages/custom/files/fcitx5-profile /usr/libexec/fcitx5-profile
COPY stages/custom/files/00-im-default.desktop /etc/xdg/autostart/00-im-default.desktop

RUN set -eux; \
    # 1 - the im-module variables fcitx5 needs. They go to
    # /usr/lib/environment.d, which systemd --user reads for every session, so
    # they travel with the image and survive an upgrade without touching /etc
    # (bootc-filesystem(7): /etc belongs to the deploy and is three-way merged;
    # /usr is what the image owns). Only the fcitx5 branch writes them: ibus
    # sets its own GTK_IM_MODULE default, and writing fcitx variables on
    # silverblue would point GTK apps at a module that is not installed.
    if [ "$IME" = "fcitx5" ]; then \
        install -d -m 0755 /usr/lib/environment.d; \
        printf '%s\n' \
            'GTK_IM_MODULE=fcitx' \
            'QT_IM_MODULE=fcitx' \
            'XMODIFIERS=@im=fcitx' \
            'SDL_IM_MODULE=fcitx' \
            > /usr/lib/environment.d/90-fcitx5.conf; \
        cat /usr/lib/environment.d/90-fcitx5.conf; \
        # fcitx5 must actually be in the image, or the variables above are
        # dead weight: they are set by the compose patch, and a patch that
        # forgot to install it would otherwise only fail at login.
        rpm -q fcitx5 fcitx5-rime; \
    else \
        # Silverblue keeps ibus; make sure the rime engine the patch installs
        # really made it in, since the first-login script selects it by name.
        rpm -q ibus-rime ibus; \
    fi

RUN set -eux; \
    sed -i "s/__IME__/${IME}/" /usr/libexec/im-default.sh; \
    chmod 755 /usr/libexec/im-default.sh; \
    install -dm0755 /etc/xdg/autostart

RUN set -eux; \
    # 2 - sway does not read XDG autostart, so fcitx5-autostart's desktop file
    # never runs there. dex-autostart replays the entries. sway-config-fedora
    # ships its snippets in /usr/share/sway/config.d and the main /etc/sway/config
    # loads them automatically; /etc/sway/config.d is the same-named override
    # layer. Write into /usr/share (packaged layout, travels with the image) and
    # fall back to /etc only if that directory is absent. Never mkdir blind.
    if [ "$DESKTOP_VARIANT" = "sway-atomic" ]; then \
        rpm -q dex-autostart; \
        if command -v dex-autostart >/dev/null 2>&1; then \
            dex_bin=dex-autostart; \
        else \
            dex_bin="$(rpm -ql dex-autostart | sed -n 's|^/usr/bin/||p' | head -1)"; \
        fi; \
        test -n "$dex_bin"; \
        echo "sway: autostart replay binary is $dex_bin"; \
        snip=; \
        if [ -d /usr/share/sway/config.d ]; then \
            snip=/usr/share/sway/config.d/70-input-method.conf; \
        elif [ -d /etc/sway/config.d ]; then \
            snip=/etc/sway/config.d/70-input-method.conf; \
        fi; \
        if [ -n "$snip" ]; then \
            printf 'exec %s --autostart --environment sway\n' "$dex_bin" > "$snip"; \
            echo "sway: dex wired through $snip"; \
        else \
            echo "sway: no config.d directory, autostart left to the user" >&2; \
        fi; \
    fi

RUN set -eux; \
    # 3 - kernel swap. The composed desktop's own dracut and rpmostree hooks
    # must not run while the swap happens; the initramfs is generated once below,
    # for the pinned kernel only.
    kernel_install_d=/usr/lib/kernel/install.d; \
    for hook in 05-rpmostree.install 50-dracut.install; do \
        if [ -e "$kernel_install_d/$hook" ]; then \
            mv -f "$kernel_install_d/$hook" "$kernel_install_d/$hook.bak"; \
            printf '%s\n' '#!/bin/sh' 'exit 0' > "$kernel_install_d/$hook"; \
            chmod +x "$kernel_install_d/$hook"; \
        fi; \
    done; \
    old_kver="$(rpm -q kernel --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort -V | tail -1 || true)"; \
    echo "composed kernel: ${old_kver:-none}"; \
    for pkg in kernel kernel-core kernel-modules kernel-modules-core \
               kernel-modules-extra kernel-devel kernel-devel-matched \
               kernel-tools kernel-tools-libs; do \
        if rpm -q "$pkg" >/dev/null 2>&1; then \
            rpm -e --nodeps "$pkg"; \
        fi; \
    done; \
    rm -rf /usr/lib/modules; \
    # bootc-compatible-images(7): the image carries no /boot content, bootc
    # copies the kernel and initramfs there itself at install time.
    rm -rf /boot/*; \
    test -d /tmp/kernel-rpms; \
    ls -l /tmp/kernel-rpms; \
    matched="$(ls /tmp/kernel-rpms/kernel-devel-matched-*.rpm 2>/dev/null | head -1 || true)"; \
    if [ -z "$matched" ]; then \
        echo "akmods image has no kernel-devel-matched rpm; driver stage would have no devel to build against" >&2; \
        exit 1; \
    fi; \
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
    # bootc-initramfs(7): exactly one kernel directory, and the version must be
    # passed to dracut explicitly - its default target is the running kernel.
    test "$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 1; \
    test -s "/usr/lib/modules/$kver/vmlinuz"; \
    command -v dracut >/dev/null 2>&1; \
    initramfs="/usr/lib/modules/$kver/initramfs.img"; \
    env DRACUT_NO_XATTR=1 dracut --force --verbose "$initramfs" "$kver"; \
    test -s "$initramfs"; \
    # bootc-bootloaders(7): bootc recognises bootupd only when the image carries
    # the metadata bootupctl wrote to /usr/lib/bootupd/updates. Without it bootc
    # falls back to systemd-boot and --bootloader grub cannot install GRUB. The
    # composed desktop ships it through bootupd.yaml; fail loudly if a change
    # upstream ever drops it instead of producing a machine that cannot boot.
    test -s /usr/lib/bootupd/updates/EFI.json; \
    grep -q 'grub2' /usr/lib/bootupd/updates/EFI.json; \
    rm -rf /tmp/kernel-rpms; \
    dnf5 -y clean all
