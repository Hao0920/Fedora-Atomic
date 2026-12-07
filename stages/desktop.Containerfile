# stage 4/5: desktop only.
#
# The desktop comes from catalog/desktops.toml, whose group list is copied
# verbatim from the desktop's own comps environment - the same definition
# Fedora composes the Spin and the atomic image from. Nothing is added on top:
# no hand-picked packages, no component shelf, nothing removed.
#
# catalog/components.toml (codecs, CLI, virtualisation, extras) stays empty
# until the plain desktops are proven on hardware.

ARG BASE
FROM ${BASE}

ARG GROUPS
ARG PACKAGES
ARG COMPONENT_PACKAGES
ARG REMOVE

# ---- 1. Desktop ------------------------------------------------------------
# One transaction, weak deps left at dnf's default (on): part of a GNOME or KDE
# session arrives exactly that way, and turning them off is a size decision
# this stage deliberately does not make yet.
#
# Input method comes from the image's own package list, not from a comps
# group: @input-methods carries ibus and no fcitx5, and this image runs fcitx5.
RUN set -eux; \
    if [ -z "$GROUPS" ] && [ -z "$PACKAGES" ]; then \
      echo "No desktop groups or packages specified" >&2; \
      exit 1; \
    fi; \
    dnf5 -y install $GROUPS $PACKAGES $COMPONENT_PACKAGES; \
    dnf5 -y clean all

# ---- 2. Remove ------------------------------------------------------------
RUN set -eux; \
    for p in $REMOVE; do \
      if rpm -q "$p" >/dev/null 2>&1; then \
        dnf5 -y remove --no-autoremove "$p"; \
      fi; \
    done; \
    dnf5 -y clean all

# ---- 3. Identity + cleanup ------------------------------------------------
# Avoid sharing a baked-in machine identity.
RUN truncate -s 0 /etc/machine-id || rm -f /etc/machine-id

RUN set -eux; \
    dnf5 -y clean all; \
    rm -f /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log* /var/log/akmods/akmods.log*; \
    rm -rf /var/lib/dnf /var/cache/* /tmp/* /var/tmp/*

# ---- 4. Strict Bootc lint -------------------------------------------------
RUN bootc container lint --fatal-warnings --skip sysusers --skip var-tmpfiles \
      --skip nonempty-run-tmp --skip nonempty-boot
