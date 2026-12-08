# stage: official configuration, part 2 (after packages, before custom overlay).
#
# Same source as part 1 (Fedora's ci-test manifests), but only the steps that
# need the final kernel and the final package set:
#
#   bootupd.yaml   bootupctl generate-update-metadata, static GRUB migration,
#                  semanage permissive bootupd_t
#   common.yaml    preset-all, appstream cache refresh, mandb update
#
# Ends with the same strict lint the desktop stage uses, so nothing that
# enters the image after this point can escape it unflagged.

ARG BASE
FROM ${BASE}

COPY stages/official/files/ /tmp/official/

RUN bash /tmp/official/late.sh && rm -rf /tmp/official
