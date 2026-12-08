# stage 1/5: third-party repositories.
#
# RPM Fusion lives here and not in the driver stage: a machine with
# driver="none" still wants the codecs and Flatpak-era multimedia packages
# that only RPM Fusion ships, and the desktop stage installs them.
#
# Everything else (Terra, COPRs) is intentionally absent: neither publishes a
# Rawhide target that can be relied on, and a broken repo takes the whole
# build down.

ARG BASE
FROM ${BASE}

ARG RPMFUSION_RELEASE=rawhide

RUN set -eux; \
    case "$RPMFUSION_RELEASE" in \
      rawhide) \
        REPO_SUFFIX="rawhide" ;; \
      [0-9]*) \
        REPO_SUFFIX="$RPMFUSION_RELEASE" ;; \
      *) \
        echo "unsupported RPM Fusion release: $RPMFUSION_RELEASE" >&2; \
        exit 1 ;; \
    esac; \
    command -v curl >/dev/null 2>&1 || dnf5 -y install curl-minimal; \
    install -d -m 0755 /etc/yum.repos.d /usr/share/pki/rpm-gpg; \
    rm -f /usr/share/dnf5/repos.d/rpmfusion-*.repo \
          /etc/yum.repos.d/rpmfusion-*.repo; \
    curl -fL --retry 3 --retry-all-errors \
      https://download1.rpmfusion.org/free/fedora/RPM-GPG-KEY-rpmfusion-free-fedora-2020 \
      -o /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    curl -fL --retry 3 --retry-all-errors \
      https://download1.rpmfusion.org/nonfree/fedora/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020 \
      -o /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    grep -q 'BEGIN PGP PUBLIC KEY BLOCK' /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    grep -q 'BEGIN PGP PUBLIC KEY BLOCK' /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    ln -sf RPM-GPG-KEY-rpmfusion-free-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-latest; \
    ln -sf RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020 \
      /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-latest; \
    rpm --import /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-2020; \
    rpm --import /usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-2020; \
    printf '%s\n' \
      "[rpmfusion-free-$REPO_SUFFIX]" \
      "name=RPM Fusion for Fedora $REPO_SUFFIX - Free" \
      "metalink=https://mirrors.rpmfusion.org/metalink?repo=free-fedora-$REPO_SUFFIX&arch=\$basearch" \
      'enabled=1' \
      'enabled_metadata=1' \
      'type=rpm-md' \
      'gpgcheck=1' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-free-fedora-latest' \
      '' \
      "[rpmfusion-nonfree-$REPO_SUFFIX]" \
      "name=RPM Fusion for Fedora $REPO_SUFFIX - Nonfree" \
      "metalink=https://mirrors.rpmfusion.org/metalink?repo=nonfree-fedora-$REPO_SUFFIX&arch=\$basearch" \
      'enabled=1' \
      'enabled_metadata=1' \
      'type=rpm-md' \
      'gpgcheck=1' \
      'gpgkey=file:///usr/share/pki/rpm-gpg/RPM-GPG-KEY-rpmfusion-nonfree-fedora-latest' \
      > /etc/yum.repos.d/rpmfusion-fedora.repo; \
    dnf5 -y makecache; \
    # bootc-building-images(7): the install-then-clean pattern applies here too;
    # an image should not carry the cache and logs of its own build.
    dnf5 -y clean all
