#!/usr/bin/env bash
#
# Official Fedora Atomic Desktops configuration, part 2: everything that must
# run *after* the kernel and the desktop packages are in place.
#
# Mirrors these upstream ci-test manifests:
#   bootupd.yaml   bootupctl generate-update-metadata, static GRUB migration,
#                  semanage permissive for bootupd_t
#   common.yaml    preset-all, appstream cache refresh service, mandb service
#
# Order matters: bootupd metadata describes the kernel we just installed, and
# preset-all must see every package unit installed by the desktop stage.
#
set -xeuo pipefail

# ---- bootupd.yaml: update payload for the kernel we installed -------------
if command -v bootupctl > /dev/null 2>&1 && [ -d /usr/lib/ostree-boot ]; then
    /usr/bin/bootupctl backend generate-update-metadata
else
    echo "note: no bootupd metadata generated (bootupctl or /usr/lib/ostree-boot missing)"
fi

install -dm 0755 /usr/lib/systemd/system/bootloader-update.service.d
cat > /usr/lib/systemd/system/bootloader-update.service.d/migrate-static-grub-config.conf << 'EOF'
[Service]
ExecStart=/usr/bin/bootupctl migrate-static-grub-config
EOF

# Turn permissive mode on for bootupd until all SELinux issues are fixed.
# semanage lives in policycoreutils-python-utils, which upstream runs from its
# compose host rather than shipping it in the image; borrow it, then drop it so
# the final package set stays identical to upstream.
if command -v semanage > /dev/null 2>&1; then
    :
else
    dnf5 -y install policycoreutils-python-utils
    BORROWED_SEMANAGE=1
fi

if ! semanage permissive -l 2> /dev/null | grep -qw 'bootupd_t'; then
    semanage permissive --noreload --add bootupd_t
fi

if [ "${BORROWED_SEMANAGE:-0}" = 1 ]; then
    dnf5 -y remove --no-autoremove policycoreutils-python-utils
fi

# ---- common.yaml: presets are canonical, not RPM scripts ------------------
# https://github.com/projectatomic/rpm-ostree/issues/1803
rm -rf /etc/systemd/system/*
SYSTEMD_OFFLINE=1 systemctl preset-all
rm -rf /etc/systemd/user/*
# --user needs a bus that a build container does not have; the preset links
# are cosmetic and upstream regenerates them on first boot anyway.
SYSTEMD_OFFLINE=1 systemctl --user --global preset-all \
  || echo "note: --user --global preset-all skipped (no user bus)"


# ---- common.yaml: appstream cache refresh ---------------------------------
# https://gitlab.com/fedora/ostree/sig/-/work_items/103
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

install -dm 0755 /usr/lib/systemd/system-preset
touch /usr/lib/systemd/system-preset/81-atomic-desktop.preset
if ! grep -q 'appstream-cache-refresh' /usr/lib/systemd/system-preset/81-atomic-desktop.preset; then
    cat >> /usr/lib/systemd/system-preset/81-atomic-desktop.preset << 'EOF'

# See: https://gitlab.com/fedora/ostree/sig/-/work_items/103
enable fedora-atomic-desktop-appstream-cache-refresh.service
EOF
fi
SYSTEMD_OFFLINE=1 systemctl preset fedora-atomic-desktop-appstream-cache-refresh.service

# ---- common.yaml: mandb cache update --------------------------------------
# https://gitlab.com/fedora/ostree/sig/-/work_items/62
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

if ! grep -q 'mandb-update' /usr/lib/systemd/system-preset/81-atomic-desktop.preset; then
    cat >> /usr/lib/systemd/system-preset/81-atomic-desktop.preset << 'EOF'

# See: https://gitlab.com/fedora/ostree/sig/-/work_items/62
enable fedora-atomic-desktop-mandb-update.service
EOF
fi
SYSTEMD_OFFLINE=1 systemctl preset fedora-atomic-desktop-mandb-update.service

# ---- housekeeping ---------------------------------------------------------
dnf5 -y clean all
rm -f /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log*

# ---- strict lint ----------------------------------------------------------
# Same skip set as the desktop stage: sysusers is not used yet, /var holds the
# stock empty dirs, and /boot is intentionally empty in an image build.
bootc container lint --fatal-warnings \
  --skip sysusers --skip var-tmpfiles \
  --skip nonempty-run-tmp --skip nonempty-boot
