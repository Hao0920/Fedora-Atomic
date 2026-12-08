# stage: the custom layer, on top of an official desktop image.
#
# The base here is an official Fedora desktop image (kinoite / silverblue /
# sway-atomic / budgie-atomic / cosmic-atomic), so the official package set and
# all fifteen upstream postprocess steps are already baked in. Everything below
# is the second step: what this repo deliberately changes.
#
#   1  drop the desktop identity packages (fedora-release-<variant> and
#      fedora-release-identity-<variant>); fedora-release-common stays
#   2  input method, two branches:
#        fcitx5    (kinoite / sway-atomic / budgie-atomic / cosmic-atomic)
#                  remove ibus*, install fcitx5 + the rime bridge
#        ibus-rime (silverblue)
#                  keep ibus itself, remove only the Chinese engines that
#                  ship with it, install ibus-rime + the rime bridge
#   3  replace the official kernel with an OGC kernel from ublue akmods
#   4  rebuild the initramfs for the kernel that actually landed
#
# Both rime bridges read /usr/share/rime-data, which is where
# stages/rime.Containerfile puts 白霜 and 万象, so the same dictionaries serve
# fcitx5-rime and ibus-rime.
#
# The kernel step keeps the guards the previous kernel stage used: kernel-install
# hooks that would run dracut twice are neutralised first, the old kernel is
# removed with --nodeps, and one module directory must remain.

ARG BASE
ARG KERNEL_IMAGE
ARG DESKTOP_RELEASE
ARG DESKTOP_VARIANT
ARG IME=fcitx5

FROM ${KERNEL_IMAGE} AS kernel-cache
FROM ${BASE}

COPY --from=kernel-cache /kernel-rpms /tmp/kernel-rpms

# First-login input method setup. The template is parameterised with __IME__ and
# resolved below, because the same script serves both branches.
COPY stages/custom/files/im-default.sh /usr/libexec/im-default.sh
COPY stages/custom/files/fcitx5-profile /usr/libexec/fcitx5-profile
COPY stages/custom/files/00-im-default.desktop /etc/xdg/autostart/00-im-default.desktop

RUN set -eux; \
    # 1 - identity packages only. rpm -e --nodeps because these are leaf
    # packages: dropping them must not take fedora-release-common with them.
    for p in "fedora-release-${DESKTOP_RELEASE}" \
             "fedora-release-identity-${DESKTOP_RELEASE}"; do \
        if rpm -q "$p" >/dev/null 2>&1; then \
            rpm -e --nodeps "$p"; \
        else \
            echo "identity package $p not present"; \
        fi; \
    done; \
    test -s /usr/lib/os-release || test -s /etc/os-release

RUN set -eux; \
    # 2 - input method. silverblue keeps ibus because gnome-shell depends on it;
    # only the Chinese engines it ships are replaced by rime.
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
        dnf5 -y remove 'ibus*' || { echo "ibus removal blocked by a dependency"; exit 1; }; \
        pkgs='fcitx5 fcitx5-autostart fcitx5-chinese-addons fcitx5-configtool \
              fcitx5-gtk fcitx5-qt fcitx5-rime librime-lua librime-octagram'; \
        if [ "${DESKTOP_VARIANT}" = "kinoite" ]; then \
            pkgs="$pkgs kcm-fcitx5"; \
        fi; \
        dnf5 -y --setopt=install_weak_deps=False install $pkgs ;; \
      *) echo "IME must be fcitx5 or ibus-rime" >&2; exit 1 ;; \
    esac

RUN set -eux; \
    # 3 - make the chosen method the default at first login, and export the
    # im-module variables fcitx5 needs. These go to /etc/environment (read by
    # pam_env for every login) instead of a per-user file, which cannot exist
    # at build time. ibus reads its own GTK_IM_MODULE default, so only the
    # fcitx5 branch touches the environment.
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
    command -v dracut >/dev/null 2>&1; \
    initramfs="/usr/lib/modules/$kver/initramfs.img"; \
    env DRACUT_NO_XATTR=1 dracut --force --verbose "$initramfs" "$kver"; \
    test -s "$initramfs"; \
    test -s /usr/lib/os-release; \
    rm -rf /tmp/kernel-rpms; \
    dnf5 -y clean all
