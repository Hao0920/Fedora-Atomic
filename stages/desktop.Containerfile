
# Fedora Rawhide Bootc Atomic desktop stage.
# Desktop components are selected by catalog/desktops.toml.
# Supports comps groups and individual RPM packages.

ARG BASE
FROM ${BASE}

ARG GROUPS
ARG PACKAGES
ARG REMOVE

# Install desktop groups and packages.
RUN set -eux; \
    if [ -n "$GROUPS" ] || [ -n "$PACKAGES" ]; then \
      dnf5 -y install $GROUPS $PACKAGES; \
    else \
      echo "No desktop groups or packages specified" >&2; \
      exit 1; \
    fi; \
    dnf5 -y clean all

# Remove unwanted packages without autoremove.
RUN set -eux; \
    for p in $REMOVE; do \
      if rpm -q "$p" >/dev/null 2>&1; then \
        dnf5 -y remove --no-autoremove "$p"; \
      fi; \
    done; \
    dnf5 -y clean all

# Avoid sharing a baked-in machine identity.
RUN truncate -s 0 /etc/machine-id || rm -f /etc/machine-id

# Clean build-time leftovers.
RUN set -eux; \
    dnf5 -y clean all; \
    rm -f /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log* /var/log/akmods/akmods.log*; \
    rm -rf /var/lib/dnf /var/cache/* /tmp/* /var/tmp/*

# Strict Bootc lint.
RUN bootc container lint --fatal-warnings --skip sysusers --skip var-tmpfiles --skip nonempty-run-tmp
