# stage 4/4: your own files.
#
# Whatever sits in overlay/ is added to the image, path for path. This stage is
# last, so it can overwrite a file from any earlier stage. Everything personal
# belongs here: configuration, fonts, scripts, systemd units, the list of
# Flatpaks to preinstall.
#
# bootc rules: mutable state outside /usr is not the image's business.
#   /usr/lib/...   rolls with the image, replaced on every upgrade
#   /etc/...       three-way merged on the first upgrade, edited files get an
#                  .rpmnew next to them
# So prefer /usr/lib over /etc whenever both would work.

ARG BASE
FROM ${BASE}

COPY overlay/ /
