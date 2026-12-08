# stage: Fedora ci-test postprocess, one pass, upstream order.
#
# This stage is the "first step": base + official desktop package set + the
# 15 postprocess blocks exactly as Fedora ships them. Nothing here is rewritten,
# reordered, or split. Build with `--stop-after official` and the resulting image
# is the official desktop, comparable to Fedora's own ci-test output.
#
# The 15 blocks are concatenated in the order they appear in ci-test:
#   common.yaml, bootupd.yaml, initramfs.yaml (5), sysroot-ro.yaml,
#   kernel-install.yaml, composefs.yaml, dynamic-ugid-ownership-fixes.yaml,
#   fedora.yaml, kinoite-shared.yaml, silverblue-common.yaml (2)
#
# Why this must run after the package stages and not before:
#   - bootupd.yaml needs the bootloader packages installed, otherwise
#     `bootupctl backend generate-update-metadata` has nothing to index.
#     bootc only recognises bootupd when /usr/lib/bootupd/updates exists.
#   - common.yaml ends with `rm -rf /etc/systemd/system/*` + `preset-all`,
#     which is only meaningful when every package that ships units is present.
#
# Everything custom (OGC kernel, package drop/add, rime, overlay) belongs to the
# `custom` stage that follows this one, never here.

ARG BASE
FROM ${BASE}

COPY stages/official/files/postprocess.sh /tmp/official/postprocess.sh

RUN bash /tmp/official/postprocess.sh && rm -rf /tmp/official
