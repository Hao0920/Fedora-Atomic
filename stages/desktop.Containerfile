# stage 4/5: desktop + shared components.
#
# The desktop itself comes from catalog/desktops.toml (comps groups plus
# desktop-specific packages); the parts every desktop shares come from
# catalog/components.toml. Both go in one transaction: install correctness
# first, size tuning later.

ARG BASE
FROM ${BASE}

ARG GROUPS
ARG PACKAGES
ARG COMPONENT_PACKAGES
ARG REMOVE

# ---- 1. Desktop + components ---------------------------------------------
# Weak deps stay on: GNOME and KDE pull part of their session through them, and
# the component packages are ordinary leaf packages whose weak deps resolve to
# things the session wants anyway.
#
# @input-methods is installed as Fedora ships it, engines included. The Rime
# work (replacing those engines, and choosing ibus vs fcitx5 per desktop) comes
# in a later step; keeping this step free of it means a failed build here is a
# desktop problem, not an input-method problem.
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
