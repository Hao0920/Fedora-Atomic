# stage: the custom layer, on top of an official desktop image.
#
# The base here is an official Fedora desktop image (kinoite / silverblue /
# sway-atomic / budgie-atomic / cosmic-atomic). The official package set and all
# fifteen ci-test postprocess steps are already inside it, so this stage is the
# whole of step two and nothing else:
#
#   1  drop the desktop identity package (fedora-release-<variant>);
#      on these images /usr/lib/os-release is owned by that package, so the file
#      is rebuilt from a copy taken before the removal, with VARIANT,
#      VARIANT_ID, VERSION and PRETTY_NAME reading "Fedora Atomic" instead of
#      the desktop's own name. fedora-release-common itself stays installed
#   2  input method, two branches:
#        fcitx5    (kinoite / sway-atomic / budgie-atomic / cosmic-atomic)
#                  remove ibus*, install fcitx5 + the rime bridge
#        ibus-rime (silverblue)
#                  keep ibus (gnome-shell depends on it), remove only the
#                  Chinese engines it ships, install ibus-rime
#   3  replace the official kernel with an OGC kernel from ublue akmods
#   4  rebuild the initramfs for the kernel that actually landed
#
# Both rime bridges read /usr/share/rime-data, where stages/rime.Containerfile
# puts 白霜 and 万象, so one copy of the dictionaries serves both.
#
# Reference: bootc-initramfs(7) - a derived image may replace the kernel and
# regenerate the initramfs, but the image must hold exactly one kernel and
# dracut must be told the kernel version explicitly. bootc-compatible-images(7)
# - no content under /boot. bootc-package-managers(7) - dnf at build time.

ARG BASE
ARG KERNEL_IMAGE
ARG DESKTOP_RELEASE
ARG DESKTOP_VARIANT
ARG IME=fcitx5

FROM ${KERNEL_IMAGE} AS kernel-cache
FROM ${BASE}

# Re-declare the stage-local arguments. An ARG written before the first FROM
# lives outside every stage and is invisible to RUN (dockerfile(1), "Understand
# how ARG and FROM interact"); the --build-arg values still arrive, they just
# have no name to bind to. BASE and KERNEL_IMAGE stay out: they are only read by
# FROM, where the global form is the correct one.
ARG DESKTOP_RELEASE
ARG DESKTOP_VARIANT
ARG IME=fcitx5

COPY --from=kernel-cache /kernel-rpms /tmp/kernel-rpms

# First-login input method setup: the same script serves both branches, with
# __IME__ replaced below.
COPY stages/custom/files/im-default.sh /usr/libexec/im-default.sh
COPY stages/custom/files/fcitx5-profile /usr/libexec/fcitx5-profile
COPY stages/custom/files/00-im-default.desktop /etc/xdg/autostart/00-im-default.desktop

RUN set -eux; \
    # 1 - identity package only. --nodeps because it is a leaf: removing it
    # must not take fedora-release-common with it. ci-test installs
    # fedora-release-<variant> but no fedora-release-identity-<variant>, so the
    # second name is here only in case a compose starts shipping it.
    #
    # On the official desktop image /usr/lib/os-release is owned by the
    # identity package: rpm -e takes the file with it, dnf5 is then left without
    # a VERSION_ID, and bootc api reads the same file. Copy the content out
    # first, and after the removal rebuild it from that copy, keeping every
    # field the base shipped except the desktop identity.
    if [ -e /usr/lib/os-release ]; then cp -L /usr/lib/os-release /tmp/os-release.base; fi; \
    for p in "fedora-release-${DESKTOP_RELEASE}" \
             "fedora-release-identity-${DESKTOP_RELEASE}"; do \
        if rpm -q "$p" >/dev/null 2>&1; then \
            rpm -e --nodeps "$p"; \
            echo "removed $p"; \
        else \
            echo "not present: $p"; \
        fi; \
    done; \
    if [ ! -s /usr/lib/os-release ]; then \
        test -s /tmp/os-release.base; \
        ver="$(awk -F= '/^VERSION_ID=/{gsub(/"/, "", $2); print $2}' /tmp/os-release.base | head -1)"; \
        test -n "$ver"; \
        awk -v ver="$ver" ' \
            /^VERSION=/     { sub(/\(.*\)/, "(Atomic)"); print; next } \
            /^VARIANT=/     { print "VARIANT=\"Fedora Atomic\""; next } \
            /^VARIANT_ID=/  { print "VARIANT_ID=\"atomic\""; next } \
            /^PRETTY_NAME=/ { print "PRETTY_NAME=\"Fedora Linux " ver " (Atomic)\""; next } \
                            { print } \
        ' /tmp/os-release.base > /usr/lib/os-release; \
        grep -q '^VARIANT=' /usr/lib/os-release || printf 'VARIANT="Fedora Atomic"\n' >> /usr/lib/os-release; \
        grep -q '^VARIANT_ID=' /usr/lib/os-release || printf 'VARIANT_ID="atomic"\n' >> /usr/lib/os-release; \
        install -d /etc; \
        ln -sfn ../usr/lib/os-release /etc/os-release; \
        rm -f /tmp/os-release.base; \
        echo "os-release rebuilt: $(grep '^PRETTY_NAME' /usr/lib/os-release)"; \
    fi; \
    test -s /usr/lib/os-release; \
    grep -q '^ID=fedora' /usr/lib/os-release; \
    # bootc-bootloaders(7): bootc recognises bootupd only when the image carries
    # the metadata bootupctl writes to /usr/lib/bootupd/updates. An image with
    # bootupd but without this payload makes bootc fall back to systemd-boot,
    # where --bootloader grub cannot install GRUB. The official desktop image
    # ships it; fail loudly if that ever changes instead of producing a
    # machine that cannot install a bootloader.
    test -s /usr/lib/bootupd/updates/EFI.json; \
    grep -q 'grub2' /usr/lib/bootupd/updates/EFI.json

RUN set -eux; \
    # 2 - input method. silverblue keeps ibus itself; only the Chinese engines
    # it ships are replaced by rime.
    case "$IME" in \
      ibus-rime) \
        for p in ibus-libpinyin ibus-chewing ibus-libzhuyin ibus-table-chinese; do \
            if rpm -q "$p" >/dev/null 2>&1; then \
                rpm -e --nodeps "$p"; \
            fi; \
        done; \
        dnf5 -y --setopt=install_weak_deps=False install \
            ibus-rime librime-lua librime-octagram ;; \
      fcitx5) \
        # Not every desktop ships ibus (budgie and cosmic may carry none), and
        # dnf5 treats an empty glob as an error; only call remove when rpm
        # actually lists a match, so a missing ibus is a no-op, not a failure.
        if rpm -qa 'ibus*' | grep -q .; then \
            dnf5 -y remove 'ibus*' || { echo "ibus removal blocked by a dependency" >&2; exit 1; }; \
        else \
            echo "no ibus packages in this image"; \
        fi; \
        pkgs='fcitx5 fcitx5-autostart fcitx5-chinese-addons fcitx5-configtool \
              fcitx5-gtk fcitx5-qt fcitx5-rime librime-lua librime-octagram'; \
        if [ "$DESKTOP_VARIANT" = "kinoite" ]; then \
            pkgs="$pkgs kcm-fcitx5"; \
        fi; \
        dnf5 -y --setopt=install_weak_deps=False install $pkgs ;; \
      *) echo "IME must be fcitx5 or ibus-rime" >&2; exit 1 ;; \
    esac; \
    dnf5 -y clean all

RUN set -eux; \
    # 3 - make the chosen method the default at first login, and export the
    # im-module variables fcitx5 needs. These go to /etc/environment (read by
    # pam_env for every login), because a per-user file cannot exist at build
    # time. ibus sets its own GTK_IM_MODULE default, so only the fcitx5 branch
    # touches the environment - writing fcitx variables on silverblue would
    # send GTK apps to a module that is not installed.
    sed -i "s/__IME__/${IME}/" /usr/libexec/im-default.sh; \
    chmod 755 /usr/libexec/im-default.sh; \
    install -dm0755 /etc/xdg/autostart; \
    if [ "$IME" = "fcitx5" ]; then \
        for kv in GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx SDL_IM_MODULE=fcitx; do \
            key="${kv%%=*}"; \
            if grep -q "^${key}=" /etc/environment 2>/dev/null; then \
                sed -i "s/^${key}=.*/${kv}/" /etc/environment; \
            else \
                printf '%s\n' "$kv" >> /etc/environment; \
            fi; \
        done; \
    fi

RUN set -eux; \
    # 3b - sway does not read XDG autostart, so fcitx5-autostart never runs
    # there. dex replays the autostart entries. sway-config-fedora ships its
    # snippets in /usr/share/sway/config.d and the main /etc/sway/config loads
    # them automatically; /etc/sway/config.d is the same-named override layer.
    # Write into /usr/share (packaged layout, travels with the image) and fall
    # back to /etc only if that directory is absent. Never mkdir blind.
    if [ "$DESKTOP_VARIANT" = "sway-atomic" ]; then \
        dnf5 -y --setopt=install_weak_deps=False install dex; \
        snip=; \
        if [ -d /usr/share/sway/config.d ]; then \
            snip=/usr/share/sway/config.d/70-input-method.conf; \
        elif [ -d /etc/sway/config.d ]; then \
            snip=/etc/sway/config.d/70-input-method.conf; \
        fi; \
        if [ -n "$snip" ]; then \
            printf '%s\n' 'exec dex --autostart --environment sway' > "$snip"; \
            echo "sway: dex wired through $snip"; \
        else \
            echo "sway: no config.d directory, autostart left to the user" >&2; \
        fi; \
    fi

RUN set -eux; \
    # 4 - kernel swap. The base kernel's dracut and rpmostree hooks must not run
    # while the swap happens; the initramfs is generated once below, for the
    # pinned kernel only.
    kernel_install_d=/usr/lib/kernel/install.d; \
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
    rm -rf /tmp/kernel-rpms; \
    dnf5 -y clean all
