#!/bin/bash
# Fedora ci-test postprocess, all 15 items, in upstream order, verbatim.
#
# Sources (gitlab.com/fedora/ostree/ci-test):
#   common.yaml                        journald persistent, glibc shim, loader rm,
#                                      preset-all, cups smb, appstream, mandb
#   bootupd.yaml                       generate-update-metadata, static GRUB,
#                                      semanage permissive bootupd_t
#   initramfs.yaml (5 items)           dracut drop-ins
#   sysroot-ro.yaml / composefs.yaml   prepare-root.conf
#   kernel-install.yaml                install.conf, installonlypkgs
#   dynamic-ugid-ownership-fixes.yaml  tmpfiles ownership
#   fedora.yaml                        google-chrome removal
#   kinoite-shared.yaml                PlasmaDiscoverUpdates
#   silverblue-common.yaml (2 items)   vendor.conf, ownership fixes
#
# Nothing below is edited: each block is byte-for-byte the YAML scalar.

set -euo pipefail


# Work around https://bugzilla.redhat.com/show_bug.cgi?id=1265295
# From https://github.com/coreos/fedora-coreos-config/blob/testing-devel/overlay.d/05core/usr/lib/systemd/journald.conf.d/10-coreos-persistent.conf
install -dm0755 /usr/lib/systemd/journald.conf.d/
echo -e "[Journal]\nStorage=persistent" > /usr/lib/systemd/journald.conf.d/10-persistent.conf

# See: https://src.fedoraproject.org/rpms/glibc/pull-request/4
# Basically that program handles deleting old shared library directories
# mid-transaction, which never applies to rpm-ostree. This is structured as a
# loop/glob to avoid hardcoding (or trying to match) the architecture.
for x in /usr/sbin/glibc_post_upgrade.*; do
    if test -f ${x}; then
        ln -srf /usr/bin/true ${x}
    fi
done

# Remove loader directory causing issues in Anaconda in unified core mode
# Will be obsolete once we start using bootupd
rm -rf /usr/lib/ostree-boot/loader

# Undo RPM scripts enabling units; we want the presets to be canonical
# https://github.com/projectatomic/rpm-ostree/issues/1803
rm -rf /etc/systemd/system/*
systemctl preset-all
rm -rf /etc/systemd/user/*
systemctl --user --global preset-all

# Fix triggerin for samba-client in cups package (not supported by rpm-ostree yet)
# https://github.com/fedora-silverblue/issue-tracker/issues/532
ln -snf /usr/libexec/samba/cups_backend_smb /usr/lib/cups/backend/smb

# Workaround broken appstream cache update
# See: https://gitlab.com/fedora/ostree/sig/-/work_items/103
cat > /usr/lib/systemd/system/fedora-atomic-desktop-appstream-cache-refresh.service << 'EOF'
[Unit]
Description=Workaround for Atomic Desktops to refresh the appstream cache
Documentation=https://gitlab.com/fedora/ostree/sig/-/work_items/103
ConditionPathIsReadWrite=/var
ConditionPathIsMountPoint=/sysroot
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=appstreamcli refresh --force
Nice=19
IOWeight=10

[Install]
WantedBy=multi-user.target
EOF

cat >> /usr/lib/systemd/system-preset/81-atomic-desktop.preset << 'EOF'

# See: https://gitlab.com/fedora/ostree/sig/-/work_items/103
enable fedora-atomic-desktop-appstream-cache-refresh.service
EOF

systemctl preset fedora-atomic-desktop-appstream-cache-refresh.service

# Workaround broken mandb cache update
# See: https://gitlab.com/fedora/ostree/sig/-/work_items/62
cat > /usr/lib/systemd/system/fedora-atomic-desktop-mandb-update.service << 'EOF'
[Unit]
Description=Workaround for Atomic Desktops to update mandb cache
Documentation=https://gitlab.com/fedora/ostree/sig/-/work_items/62
ConditionPathIsReadWrite=/var
ConditionPathIsMountPoint=/sysroot
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=MAN_NO_LOCALE_WARNING=1
ExecStart=mandb -q
Nice=19
IOWeight=10

[Install]
WantedBy=multi-user.target
EOF

cat >> /usr/lib/systemd/system-preset/81-atomic-desktop.preset << 'EOF'

# See: https://gitlab.com/fedora/ostree/sig/-/work_items/62
enable fedora-atomic-desktop-mandb-update.service
EOF

systemctl preset fedora-atomic-desktop-mandb-update.service

#!/bin/bash
set -xeuo pipefail

# Transforms /usr/lib/ostree-boot into a bootupd-compatible update payload
/usr/bin/bootupctl backend generate-update-metadata

# Enable migration to a static GRUB config
install -dm0755 /usr/lib/systemd/system/bootloader-update.service.d
cat > /usr/lib/systemd/system/bootloader-update.service.d/migrate-static-grub-config.conf << 'EOF'
[Service]
ExecStart=/usr/bin/bootupctl migrate-static-grub-config
EOF

# Turn permissive mode on for bootupd until all SELinux issues are fixed
semanage permissive --noreload --add bootupd_t

#!/usr/bin/env bash
set -xeuo pipefail

install -dm 0755 -o 0 -g 0 /usr/lib/dracut/dracut.conf.d

#!/usr/bin/env bash
set -xeuo pipefail

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-nohostonly.conf << 'EOF'
# Default model is server-side generated initramfs
hostonly=no
EOF

#!/usr/bin/env bash
set -xeuo pipefail

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-nostrip.conf << 'EOF'
# We don't ship `strip` or `eu-strip` today, and even if we did, it doesn't
# save much space. So let's disable it to avoid the error-looking message.
do_strip=no
EOF

#!/usr/bin/env bash
set -xeuo pipefail

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-tpm-luks.conf << 'EOF'
# Add support for systemd-cryptsetup and tpm2-tss LUKS locking
add_dracutmodules+=" tpm2-tss "
EOF

#!/usr/bin/env bash
set -xeuo pipefail

cat > /usr/lib/dracut/dracut.conf.d/20-atomic-bootc-ostree.conf << 'EOF'
# So the system is actually bootable when derived container builds regenerate the initramfs
add_dracutmodules+=" ostree bootc "
EOF

#!/usr/bin/env bash
set -xeuo pipefail

install -dm 0755 -o 0 -g 0 /usr/lib/ostree
cat >> /usr/lib/ostree/prepare-root.conf << 'EOF'
[sysroot]
readonly = true
EOF

#!/usr/bin/env bash
set -xeuo pipefail
source /usr/lib/os-release
# Check if the ID is Fedora and VERSION_ID is 42 or higher
if [[ "$ID" == "fedora" && "$VERSION_ID" -ge 42 ]]; then
    echo -e "# kernel-install will not try to run dracut and allow rpm-ostree to\n\
# take over. Rpm-ostree will use this to know that it is responsible\n\
# to run dracut and ensure that there is only one kernel in the image\n\
layout=ostree" | tee /usr/lib/kernel/install.conf > /dev/null
fi
# By default dnf keeps multiple versions of the kernel, with this
# configuration we tell dnf to treat the kernel as everything else.
# https://dnf.readthedocs.io/en/latest/conf_ref.html#main-options
# Let's add the config to a distribution configuration file if dnf5
# is used, we append to /etc/dnf/dnf.conf if not.
if [ -d "/usr/share/dnf5/libdnf.conf.d/" ]; then
  echo -e "[main]\ninstallonlypkgs=''" >> /usr/share/dnf5/libdnf.conf.d/20-ostree-installonlypkgs.conf
else
  echo "installonlypkgs=''" >> /etc/dnf/dnf.conf
fi

#!/usr/bin/env bash
set -xeuo pipefail

cat >> /usr/lib/ostree/prepare-root.conf << 'EOF'
[composefs]
enabled = yes
EOF

#!/bin/bash
set -xeuo pipefail

cat > /usr/lib/tmpfiles.d/90-atomic-desktops-ownership-fixes.conf << 'EOF'
Z /var/lib/passim - passim passim
Z /var/log/passim - passim passim
Z /etc/colord/    - colord colord
EOF

#!/bin/bash
set -xeuo pipefail

sed -i -e '/google-chrome/,+2d' /usr/lib/fedora-third-party/conf.d/fedora-workstation.conf

#!/bin/bash
set -xeuo pipefail

# Enable weekly auto updates in Discover. In the future, Flatpaks will be
# updated daily. See: https://bugs.kde.org/show_bug.cgi?id=454422
cat > /etc/xdg/PlasmaDiscoverUpdates <<EOF
[Global]
UseUnattendedUpdates=true
RequiredNotificationInterval=604800
EOF

#!/bin/bash
set -xeuo pipefail

cat > /usr/share/gnome-initial-setup/vendor.conf << 'EOF'
[pages]
# Do not show the Third Party Software page
skip=software
EOF

#!/bin/bash
set -xeuo pipefail

cat > /usr/lib/tmpfiles.d/90-silverblue-ownership-fixes.conf << 'EOF'
Z /var/lib/gnome-remote-desktop/ - gnome-remote-desktop gnome-remote-desktop
Z /etc/gnome-remote-desktop/     - gnome-remote-desktop gnome-remote-desktop
EOF
