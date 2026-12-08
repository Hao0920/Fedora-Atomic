# stage 5/6: desktop only.
#
# What goes into the image is decided in catalog/desktops.toml, and it comes
# from two places that are kept apart there: the comps environment of the
# desktop itself, and the packages Fedora names on top of comps for its five
# Atomic Desktops. catalog/components.toml adds one shared shelf,
# fedora-atomic-base: the part of Fedora's base-atomic manifest that a
# fedora-bootc base does not already ship.

ARG BASE
FROM ${BASE}

ARG GROUPS
ARG PACKAGES
ARG COMPONENT_PACKAGES
ARG REMOVE
ARG EXCLUDE

# ---- 1. Desktop ------------------------------------------------------------
# One transaction, weak deps left at dnf's default (on): part of a GNOME or KDE
# session arrives exactly that way, and turning them off is a size decision
# this stage deliberately does not make yet.
#
# Kernel packages are excluded on purpose. No comps group carries them today
# (checked against the rawhide comps: core, standard, kde-desktop,
# workstation-product and gnome-desktop all come back without a single kernel
# entry), but a weak dependency somewhere down the tree could still pull a
# newer kernel in, and this image pins its kernel earlier in the chain - on
# nvidia-legacy machines that is an OGC 6.18 kernel with an akmod built
# against it. One stray kernel is enough to break that pairing, so the names
# are excluded rather than trusted.
#
# Input method comes from the image's own package list, not from a comps
# group: @input-methods carries ibus and no fcitx5, and this image runs fcitx5.
RUN set -eux; \
    if [ -z "$GROUPS" ] && [ -z "$PACKAGES" ]; then \
      echo "No desktop groups or packages specified" >&2; \
      exit 1; \
    fi; \
    EXCLUDE_ALL="kernel,kernel-core,kernel-modules,kernel-modules-core,kernel-modules-extra,kernel-devel,kernel-devel-matched,kernel-tools,kernel-tools-libs"; \
    if [ -n "$EXCLUDE" ]; then \
      EXCLUDE_ALL="${EXCLUDE_ALL},$(echo "$EXCLUDE" | tr ' ' ',')"; \
    fi; \
    dnf5 -y --exclude="$EXCLUDE_ALL" \
      install $GROUPS $PACKAGES $COMPONENT_PACKAGES; \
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
