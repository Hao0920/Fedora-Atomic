# syntax=docker/dockerfile:1
# First stage: build one desktop from the official manifest, container-native.
#
# This is the shape Fedora is moving to. `rpm-ostree compose` in a Koji root
# task produced the Atomic Desktops bootable containers so far; the F46 change
# "Build Atomic Desktops bootable container images with Konflux" replaces that
# with a full container native build flow, and the F45 "AtomicUnifiedPipeline"
# change describes every `fedora-derived` variant as building FROM fedora-bootc.
# So: FROM the Fedora bootc base, install the manifest's package set, run the
# manifest's postprocess snippets, add this repo's delta.
#
# Everything the manifest says is read at build time by compose/manifest.py and
# handed over as flat files. Nothing official is rewritten or copied into this
# repository, and there is no hand-maintained package list to drift from the
# release.
#
# Reference: bootc-compatible-images(7), bootc-filesystem(7),
# bootc-package-managers(7) "install then clean", bootc-bootloaders(7).

ARG BASE
FROM ${BASE}

ARG VARIANT
# 0 fails the build on the first postprocess error; 1 records it and continues,
# which is what a first run against a new release needs.
ARG PP_TOLERATE=0

COPY compose/build/pre/ /tmp/pp/pre/
COPY compose/build/post/ /tmp/pp/post/
COPY compose/build/packages.txt /tmp/packages.txt
COPY compose/build/delta-packages.txt /tmp/delta-packages.txt
COPY compose/build/exclude.txt /tmp/exclude.txt
COPY compose/build/repos.txt /tmp/repos.txt
COPY compose/build/groups.txt /tmp/groups.txt
COPY compose/build/default-target.txt /tmp/default-target.txt

# systemd's own offline switch. postprocess runs `systemctl preset-all`, which
# otherwise tries to talk to a PID 1 that does not exist inside a container.
ENV SYSTEMD_OFFLINE=1

# 1 - the manifest's pre-install configuration.
#
# kernel-install.yaml is here and not later because it writes
# /usr/lib/kernel/install.conf (layout=ostree) and installonlypkgs=''; without
# it the kernel package's postinstall would run kernel-install with the default
# layout and write /boot, which a bootc image must not carry, and dnf would
# keep every kernel it ever saw. Both have to be in place before dnf touches
# anything, so neither can wait for the post pass.
#
# The treefile reference, field `boot-location`, says the layout should also go
# into /usr/lib/kernel/install.conf.d/ rather than only install.conf, "to avoid
# being overwritten by systemd-udev updates". The drop-in below carries the same
# value and belongs to no package, so whatever dnf rewrites in install.conf
# during the transaction, the kernel still lands in /usr/lib/modules.
RUN set -eux; \
    for s in /tmp/pp/pre/*.sh; do \
        echo "=== pre $s ==="; \
        bash "$s" || { echo "FAILED pre $s" >&2; [ "$PP_TOLERATE" = 1 ] || exit 1; }; \
    done; \
    install -dm0755 /usr/lib/kernel/install.conf.d; \
    printf 'layout=ostree\n' > /usr/lib/kernel/install.conf.d/50-atomic-bootc.conf

# 2 - the manifest's package set.
#
# dnf runs with its defaults, weak dependencies included: the official list
# relies on exclude-packages to keep recommends out of the image (that is how
# plasma-desktop's "recommends: ibus" stays out), so turning weak deps off here
# would quietly change the whole package set rather than just the exclusions.
#
# The treefile reference calls a name that is both a manifest package and an
# excluded one a fatal error. The official lists already name the eight ibus
# engines this repo excludes; `ibus` itself is excluded too, though the official
# list does not name it. Either way manifest.py takes the overlapping names out
# of packages.txt and records them in meta.json instead of failing - the
# resulting package set is the one the reference describes, and the build stays
# possible.
#
# The `repos` field is applied too. The reference says: "Names of yum
# repositories to use ... If missing, all yum repos enabled by default are used."
# The manifests name fedora and updates; the base image also ships
# updates-archive and fedora-cisco-openh264 enabled, so without this restriction
# dnf could resolve a dependency against a package that upstream already
# replaced. dnf5(8) `--repo` means "Enable just specified repositories", which is
# exactly the same set.
RUN set -eux; \
    repo_args=; \
    if [ -s /tmp/repos.txt ]; then \
        repo_args="--repo=$(paste -sd, /tmp/repos.txt)"; \
    fi; \
    exclude_args=; \
    while IFS= read -r pkg; do \
        [ -n "$pkg" ] || continue; \
        exclude_args="$exclude_args --exclude=$pkg"; \
    done < /tmp/exclude.txt; \
    set -- $(cat /tmp/packages.txt); \
    test "$#" -gt 0; \
    echo "installing $# packages from ${repo_args:-all enabled repos}, ${exclude_args:-no exclusions}"; \
    dnf5 install -y $repo_args $exclude_args "$@"; \
    dnf5 -y clean all

# 2a - the manifest's add-files entries, laid down before postprocess runs.
# The official lists depend on this order: kinoite adds
# /etc/xdg/PlasmaDiscoverUpdates as a file and then only runs `chmod 0644` on it
# in post (docs/treefile.md, `add-files`: source relative to the manifest that
# names it, destination in /usr or /etc). Without this step the post snippet
# chmods a path that no package provides and the build dies. manifest.py copies
# the sources into compose/build/files and writes the map as `name<TAB>dest`.
COPY compose/build/add-files.txt /tmp/add-files.txt
COPY compose/build/files/ /tmp/add-files/
RUN set -eux; \
    while IFS="$(printf '\t')" read -r name dest; do \
        [ -n "$name" ] || continue; \
        install -D -m 0644 "/tmp/add-files/$name" "$dest"; \
        echo "add-files: $name -> $dest"; \
    done < /tmp/add-files.txt

# 3 - the manifest's postprocess snippets, in the order the treefile reference
# defines for `postprocess`: a snippet in an included manifest runs before one
# in the manifest that includes it, and when one manifest includes several, the
# later listed one runs first - so execution order is the reverse of include
# order. compose/manifest.py already writes them in that order, which means this
# loop only has to run them by filename.
#
# bootupd is in this pass rather than the pre pass: its last line is
# `semanage permissive --noreload --add bootupd_t`, and semanage comes from
# policycoreutils-python-utils, a package on the official list. Run it before
# the transaction and the build stops on "semanage: command not found".
#
# One state difference has to be neutralised first. These snippets were written
# against a tree assembled from an empty root; this build starts from
# fedora-bootc, whose services are already enabled, so a snippet doing
# `ln -s ../foo.service .../sysinit.target.wants/` hits an existing link and
# dies with "ln: failed to create symbolic link: File exists" (GNU coreutils
# ln(1): `-s` never overwrites; only `-f` does).
# The snippet's intent is "make sure this link exists", so removing a
# pre-existing link and letting the official snippet recreate it is the same
# end state. Only bare `ln -s` is touched - `-f` forms already overwrite, and
# arguments containing `$` are left alone because they cannot be resolved
# statically.
# No chmod shim here any more. Every chmod the official lists issue has a target
# in this build: /etc/xdg/PlasmaDiscoverUpdates and
# /usr/lib/systemd/system/atomic-update-ca-trust.service come from `add-files`
# (step 2a), and the plasmalogin workaround snippet chmods a file it writes two
# lines above. A chmod whose target is genuinely gone is a real gap, not a
# release difference to paper over, so it should fail the build loudly instead of
# producing an image that is quietly missing a file.

RUN set -eux; \
    awk '$1=="ln" && $2 ~ /^-s/ && $2 !~ /f/ && $0 !~ /\$/ {print $NF}' \
        /tmp/pp/post/*.sh > /tmp/pp/links.txt; \
    while IFS= read -r link; do \
        [ -n "$link" ] || continue; \
        if [ -L "$link" ] || [ -f "$link" ]; then \
            echo "pre-existing link, removing so the official ln -s recreates it: $link"; \
            rm -f -- "$link"; \
        fi; \
    done < /tmp/pp/links.txt; \
    for s in /tmp/pp/post/*.sh; do \
        echo "=== post $s ==="; \
        bash "$s" || { echo "FAILED post $s" >&2; [ "$PP_TOLERATE" = 1 ] || exit 1; }; \
    done

# 4 - this repo's delta: fcitx5 and its rime bridge on four desktops,
# ibus-rime on silverblue. Weak deps are off here so the delta stays the nine
# or ten packages it names instead of pulling a second input method stack back
# in through recommends.
RUN set -eux; \
    if [ -s /tmp/delta-packages.txt ]; then \
        set -- $(cat /tmp/delta-packages.txt); \
        echo "delta: $# packages"; \
        dnf5 install -y --setopt=install_weak_deps=False "$@"; \
    fi; \
    dnf5 -y clean all

# 5 - default target and group membership the manifest asks for
RUN set -eux; \
    target="$(head -1 /tmp/default-target.txt)"; \
    test -n "$target"; \
    test -f "/usr/lib/systemd/system/$target"; \
    ln -sfn "/usr/lib/systemd/system/$target" /etc/systemd/system/default.target; \
    if grep -qx wheel /tmp/groups.txt 2>/dev/null; then \
        getent group wheel >/dev/null || groupadd -r wheel; \
    fi

# 6 - verify what the manifest is expected to have produced, then clean.
#
# bootc's lint carries a var-log check - "Check for non-empty regular files in
# /var/log. It is often undesired" (crates/lib/src/lints.rs) - so an image
# should not ship the logs of its own build; the package cache goes for the same
# reason. bootc-initramfs(7)
# asks for exactly one kernel directory, which is what installonlypkgs='' from
# the pre pass guarantees; the checks below fail loudly if that stopped holding.
RUN set -eux; \
    rm -rf /tmp/pp /tmp/packages.txt /tmp/delta-packages.txt /tmp/exclude.txt \
           /tmp/repos.txt /tmp/groups.txt /tmp/default-target.txt /tmp/meta.json; \
    dnf5 -y clean all; \
    rm -rf /var/cache/dnf /var/cache/libdnf5 /var/lib/dnf \
           /var/log/dnf5.log* /var/log/dnf.log* /var/log/hawkey.log*; \
    test -s /usr/lib/os-release; \
    grep -q '^ID=fedora' /usr/lib/os-release; \
    test -d /sysroot; \
    test -d /usr/lib/modules; \
    test "$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 1; \
    test -s "/usr/lib/modules/$(ls /usr/lib/modules | head -1)/vmlinuz"

# The manifests carry `container-cmd: [/usr/bin/bash]` (docs/treefile.md: "This
# maps to the CMD Dockerfile instruction"). fedora-bootc inherits CMD
# ["/sbin/init"]; setting the manifest's value keeps `podman run <image>`
# landing in a shell, the same as the official Atomic Desktops images.
CMD ["/usr/bin/bash"]
