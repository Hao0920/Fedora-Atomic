# stage: official configuration, part 1 (before the kernel swap).
#
# Reproduces Fedora's own ci-test manifests verbatim, item by item. The
# scripts live in stages/official/files/ so each block can be diffed against
# the upstream YAML it came from:
#
#   common.yaml                        journald persistent, glibc, loader, cups
#   initramfs.yaml                     dracut.conf.d/20-atomic-*.conf
#   sysroot-ro.yaml / composefs.yaml   prepare-root.conf
#   kernel-install.yaml                install.conf, installonlypkgs
#   bootupd.yaml                       bootupd package
#   fedora.yaml                        google-chrome removal
#   dynamic-ugid-ownership-fixes.yaml  tmpfiles ownership
#   kinoite-shared.yaml                PlasmaDiscoverUpdates
#   silverblue-common.yaml             gnome-initial-setup vendor.conf
#
# It runs before the kernel stage on purpose: the dracut drop-ins must exist
# before dracut regenerates the initramfs, otherwise the image boots the
# builder's hardware profile instead of a generic ostree+bootc initramfs.

ARG BASE
FROM ${BASE}

COPY stages/official/files/ /tmp/official/

RUN bash /tmp/official/early.sh && rm -rf /tmp/official
