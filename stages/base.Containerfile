# stage 1/5: the plain rawhide base.
#
# Only adaptations that every image needs belong here. Desktop packages,
# drivers and cleanup do not: this stage has to be usable directly as
# driver=none, and equally as the parent of the driver stage.
#
# Deliberately no `dnf upgrade` here. The contents of the base are decided by
# the rawhide compose; to move forward, move BASE to a newer digest. Upgrading
# inside the image would make the same BASE produce different results on two
# days with no way to tell them apart.

ARG BASE=quay.io/fedora/fedora-bootc:rawhide
FROM ${BASE}

RUN set -eux; \
    # /opt -> /var/opt: / is read-only, writes under /opt would fail. Written
    # idempotently so an upstream symlink later would not break the build.
    if [ ! -L /opt ]; then rmdir /opt; fi; \
    ln -sfnT /var/opt /opt; \
    test -L /opt; \
    # a few %post scripts still write to /var/roothome
    mkdir -p /var/roothome
