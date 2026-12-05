# stage 3/4: the desktop.
#
# Three jobs only: install the comps groups, remove unwanted packages, then
# finish off (machine-id / caches / lint). Which desktop, which groups and
# which packages to drop all come from catalog/desktops.toml via build-args,
# so the name of a specific desktop must never appear in this file.

ARG BASE
FROM ${BASE}

ARG GROUPS
ARG REMOVE

# The group list must contain @. If it does not, something other than a comps
# list was passed in (bash's $GROUPS is a list of group IDs), and failing here
# beats a puzzling dnf error further down.
RUN set -eux; \
    case "$GROUPS" in *"@"*) ;; *) echo "GROUPS is not a comps group list: $GROUPS" >&2; exit 1 ;; esac

RUN set -eux; \
    dnf5 -y install $GROUPS; \
    dnf5 -y clean all

# Remove what is not wanted: not installed means skip, never fail.
# --no-autoremove keeps a removal from dragging unrelated packages out
# (removing akonadi should not take mariadb worth of things with it).
RUN set -eux; \
    for p in $REMOVE; do \
      if rpm -q "$p" >/dev/null 2>&1; then dnf5 -y remove --no-autoremove "$p"; fi; \
    done; \
    dnf5 -y clean all

# A baked-in machine-id would make every machine share one identity.
RUN truncate -s 0 /etc/machine-id || rm -f /etc/machine-id

# Build-time leftovers: dnf logs, metadata, temp files.
# /run is left alone: in the build container it is a mount point (rm gives
# EBUSY) and at boot bootc mounts a fresh tmpfs there anyway.
RUN set -eux; \
    dnf5 -y clean all; \
    rm -f /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log*; \
    rm -rf /var/lib/dnf /var/cache/* /tmp/* /var/tmp/*

# Strict lint: known upstream facts are waived with --skip, anything new fails
# the build instead of shipping silently.
#   sysusers          the akmods user is created by an RPM Fusion scriptlet,
#                     the package ships no sysusers.d entry
#   var-tmpfiles      dozens of packages create directories under /var on
#                     their own, writing tmpfiles.d for each is not realistic
#   nonempty-run-tmp  packages leave things in /run at build time, and bootc
#                     mounts a tmpfs there at boot
RUN bootc container lint --fatal-warnings --skip sysusers --skip var-tmpfiles --skip nonempty-run-tmp
