#!/usr/bin/env bash
#
# Official Fedora Atomic Desktops configuration, part 1: everything that must
# be in place *before* the kernel stage regenerates the initramfs.
#
# Mirrors these upstream ci-test manifests, item by item:
#   common.yaml                        journald / glibc / loader / cups
#   initramfs.yaml                     dracut.conf.d/20-atomic-*.conf
#   sysroot-ro.yaml                    prepare-root.conf [sysroot] readonly
#   composefs.yaml                     prepare-root.conf [composefs] enabled
#   kernel-install.yaml                /usr/lib/kernel/install.conf + installonlypkgs
#   bootupd.yaml                       bootupd package
#   fedora.yaml                        drop google-chrome from third-party list
#   dynamic-ugid-ownership-fixes.yaml  tmpfiles Z for passim / colord
#   kinoite-shared.yaml                PlasmaDiscoverUpdates
#   silverblue-common.yaml             gnome-initial-setup vendor.conf + ownership
#
# Every step is written to be idempotent: the base image (quay.io/fedora/fedora-bootc)
# is itself produced from the tier-0 manifests, so some of these already exist
# there. Re-applying must not corrupt a file or duplicate an INI section.
#
set -xeuo pipefail

# ---- common.yaml: persistent journal -------------------------------------
install -dm 0755 /usr/lib/systemd/journald.conf.d
printf '%s\n' '[Journal]' 'Storage=persistent' \
  > /usr/lib/systemd/journald.conf.d/10-persistent.conf

# ---- common.yaml: glibc_post_upgrade is meaningless under an image model --
# https://src.fedoraproject.org/rpms/glibc/pull-request/4
for x in /usr/sbin/glibc_post_upgrade.*; do
    if [ -f "$x" ]; then
        ln -sfr /usr/bin/true "$x"
    fi
done

# ---- common.yaml: loader dir breaks Anaconda in unified core mode --------
rm -rf /usr/lib/ostree-boot/loader

# ---- common.yaml: samba backend triggerin workaround ---------------------
# https://github.com/fedora-silverblue/issue-tracker/issues/532
if [ -d /usr/lib/cups/backend ]; then
    ln -snf /usr/libexec/samba/cups_backend_smb /usr/lib/cups/backend/smb
fi

# ---- initramfs.yaml: dracut configuration -----------------------------------
install -dm 0755 -o 0 -g 0 /usr/lib/dracut/dracut.conf.d

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-nohostonly.conf << 'EOF'
# Default model is server-side generated initramfs
hostonly=no
EOF

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-nostrip.conf << 'EOF'
# We don't ship `strip` or `eu-strip` today, and even if we did, it doesn't
# save much space. So let's disable it to avoid the error-looking message.
do_strip=no
EOF

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-tpm-luks.conf << 'EOF'
# Add support for systemd-cryptsetup and tpm2-tss LUKS locking
add_dracutmodules+=" tpm2-tss "
EOF

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-bootc-ostree.conf << 'EOF'
# So the system is actually bootable when derived container builds regenerate the initramfs
add_dracutmodules+=" ostree bootc "
EOF

# ---- sysroot-ro.yaml + composefs.yaml: prepare-root.conf --------------------
install -dm 0755 /usr/lib/ostree
prepare_root=/usr/lib/ostree/prepare-root.conf
touch "$prepare_root"

# [sysroot] readonly = true
if ! grep -q '^\[sysroot\]' "$prepare_root"; then
    printf '\n[sysroot]\n' >> "$prepare_root"
fi
if grep -q '^readonly' "$prepare_root"; then
    sed -i 's/^readonly[[:space:]]*=.*/readonly = true/' "$prepare_root"
else
    sed -i '/^\[sysroot\]/a readonly = true' "$prepare_root"
fi

# [composefs] enabled = yes
if ! grep -q '^\[composefs\]' "$prepare_root"; then
    printf '\n[composefs]\n' >> "$prepare_root"
fi
if grep -q '^enabled' "$prepare_root"; then
    sed -i 's/^enabled[[:space:]]*=.*/enabled = yes/' "$prepare_root"
else
    sed -i '/^\[composefs\]/a enabled = yes' "$prepare_root"
fi

# ---- kernel-install.yaml: layout=ostree + no installonly kernels -----------
# shellcheck disable=SC1091
source /usr/lib/os-release
if [ "$ID" = "fedora" ] && [ "${VERSION_ID:-0}" -ge 42 ]; then
    cat > /usr/lib/kernel/install.conf << 'EOF'
# kernel-install will not try to run dracut and allow rpm-ostree to
# take over. Rpm-ostree will use this to know that it is responsible
# to run dracut and ensure that there is only one kernel in the image
layout=ostree
EOF
fi

if [ -d /usr/share/dnf5/libdnf.conf.d ]; then
    printf '%s\n' '[main]' "installonlypkgs=''" \
      > /usr/share/dnf5/libdnf.conf.d/20-ostree-installonlypkgs.conf
else
    printf '%s\n' "installonlypkgs=''" >> /etc/dnf/dnf.conf
fi

# ---- bootupd.yaml: the package (metadata is generated in the late stage) ---
rpm -q bootupd > /dev/null 2>&1 || dnf5 -y install bootupd

# ---- fedora.yaml: drop the Google Chrome repo -----------------------------
# Workaround for https://github.com/coreos/rpm-ostree/issues/5494
third_party=/usr/lib/fedora-third-party/conf.d/fedora-workstation.conf
if [ -f "$third_party" ] && grep -q 'google-chrome' "$third_party"; then
    sed -i -e '/google-chrome/,+2d' "$third_party"
fi

# ---- dynamic-ugid-ownership-fixes.yaml ------------------------------------
cat > /usr/lib/tmpfiles.d/90-atomic-desktops-ownership-fixes.conf << 'EOF'
Z /var/lib/passim - passim passim
Z /var/log/passim - passim passim
Z /etc/colord/    - colord colord
EOF

# ---- kinoite-shared.yaml: weekly unattended updates in Discover ------------
# Only meaningful where Plasma Discover is installed (KDE, Budgie).
if rpm -q plasma-discover > /dev/null 2>&1; then
    cat > /etc/xdg/PlasmaDiscoverUpdates << 'EOF'
[Global]
UseUnattendedUpdates=true
RequiredNotificationInterval=604800
EOF
fi

# ---- silverblue-common.yaml ----------------------------------------------
if rpm -q gnome-initial-setup > /dev/null 2>&1; then
    install -dm 0755 /usr/share/gnome-initial-setup
    cat > /usr/share/gnome-initial-setup/vendor.conf << 'EOF'
[pages]
# Do not show the Third Party Software page
skip=software
EOF
fi

if rpm -q gnome-remote-desktop > /dev/null 2>&1; then
    cat > /usr/lib/tmpfiles.d/90-silverblue-ownership-fixes.conf << 'EOF'
Z /var/lib/gnome-remote-desktop/ - gnome-remote-desktop gnome-remote-desktop
Z /etc/gnome-remote-desktop/     - gnome-remote-desktop gnome-remote-desktop
EOF
fi

# ---- keep the build context clean ----------------------------------------
dnf5 -y clean all
rm -f /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log*
