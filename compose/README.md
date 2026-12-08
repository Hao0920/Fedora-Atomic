# compose

First stage of the build: one bootc image per desktop, container-native.

- `quay.io/fedora/fedora-bootc:(release)` — FROM, the official base image
  - `compose/manifest.py` — expands the official manifest
    - `atomic-desktops/config @ f(release)` — cloned at build time, never vendored
    - `(variant).yaml` and its whole include chain
    - `compose/patch/(variant).local.yaml` — this repo's delta
  - `compose/desktop.Containerfile` — pre → packages → post → delta → target
    - `ghcr.io/(owner)/fedora-atomic-compose-(variant):(tag)`
      - `stages/custom`, `driver`, `rime`, `overlay` — the second stage

## Why this and not `rpm-ostree compose image`

`rpm-ostree compose image --bootc` is what Fedora builds the Atomic Desktop
bootable containers with today, in a Koji root task. It is also the path the
changes below replace:

- `Changes/BuildAtomicDesktopsWithKonflux` (target Fedora 46, proposed): "while
  we have been building bootable container image for the Atomic Desktops for a
  while using the `rpm-ostree compose` flow in a koji root task via pungi, those
  images never reached a feature complete state … start building those images in
  Konflux using a full container native build flow."
- `Changes/AtomicUnifiedPipeline` (target Fedora 45, proposed): every
  `fedora-derived` variant — Atomic Desktops included — is defined as building
  FROM `fedora-bootc`, with a YAML manifest as input.
- `Changes/konflux-atomic-change-proposal` (Fedora 44, accepted): Konflux is the
  bootc baseline builder, following `Changes/BuildFCOSUsingContainerfile`
  (Fedora 43, accepted).

So the base is `fedora-bootc`, the instructions are a Containerfile, and the
package set still comes from the official manifest rather than a list written
here. Nothing about the second stage changes: it still builds FROM whatever this
stage pushes.

Two practical wins over the old path, both from real failures on this repo:

- `rpm-ostree compose image` needed root, an ostree repository and several GB of
  ostree cache on the runner. `podman build` is rootless.
- Excluding a package in the manifest means dnf never installs it, so there is
  no "install, then remove" step. `dnf5 remove ibus*` with
  `clean_requirements_on_remove=true` took 20 packages with it, including
  `plasma-desktop`.

## compose/manifest.py

Reads the official manifest for one variant and writes flat files:

| output | contents |
| --- | --- |
| `packages.txt` | package set, exclusions removed |
| `exclude.txt` | every excluded name, official plus delta |
| `repos.txt` | `repos` from the manifest, handed to dnf as `--repo=` |
| `delta-packages.txt` | this repo's additions |
| `groups.txt` | `etc-group-members` |
| `default-target.txt` | `default_target` |
| `files/` | sources named by `add-files`, copied out of the config repository |
| `add-files.txt` | `name<TAB>destination`, replayed into the image before postprocess |
| `pre/NNN-<stem>.sh` | the snippets that have to run before dnf: kernel-install, composefs, sysroot-ro (`dnf5.yaml` is in this group but carries packages only) |
| `post/NNN-<stem>.sh` | remaining postprocess, in the reference's order |
| `meta.json` | what was read and what was produced |

What it deliberately does not do:

- **No rewriting.** Postprocess snippets are written out verbatim, comments and
  blank lines included. Only the order is decided here, and that order is the one
  the treefile reference defines, not one invented for this build.
- **Nothing sourced or enabled is resolved.** The snippets call `source
  /usr/lib/os-release` and `enable` on units, where `enable` is a function a
  snippet defines in its own file. Those names mean what they mean inside the
  image, and execution order is preserved, so a function defined by one snippet
  is still there when a later snippet uses it.
- **`releasever` from the manifest is ignored.** The release is decided by
  `compose/release.sh` from where the OGC kernel exists, and the base image is
  already built for that release; letting a manifest override it would tag one
  userspace version as another.
- **Not modelled:** `ref`, `automatic-version-prefix` (the OCI tag replaces it),
  `metadata`, `mutate-os-release` (the image version lives in the OCI tag, not
  in os-release), `check-passwd`, `check-groups`, `ignore-removed-users`,
  `selinux` (a container build applies no labeling and bootc labels at deploy
  time), `documentation: true` (the rpm default, nothing to switch off).
  `container-cmd` is not read either, but its value in the official lists,
  `/usr/bin/bash`, is set on the image so `podman run` lands where the official
  image does. `add-files` *is* modelled: sources are resolved relative to the
  manifest that names them, copied into `files/`, and laid into the image before
  postprocess runs - the order the lists rely on, since kinoite adds
  `/etc/xdg/PlasmaDiscoverUpdates` and then only chmods it in post, and
  `bootc/minimal/ca-trust.yaml` adds the service unit its own snippet enables. `repos` *is* modelled: the manifests name `fedora` and
  `updates`, those are written to `repos.txt` and passed to dnf as `--repo=`,
  because the base image also enables `updates-archive` and
  `fedora-cisco-openh264`. `arch-include` is expanded, one platform per build. The
  `ostree-classic.yaml` / `dnf5.yaml` split does not apply either: this build is
  only the container path, so the bootable-container side is the one expanded.

The merge semantics come from the treefile reference, not from a reading of the
code: `packages` and `exclude-packages` append, a scalar set in the including
file wins, and `postprocess` runs in the reverse of the include order — a
snippet in an included manifest first, and among several included manifests the
last listed one first. `conditional-include` accepts a single condition or a
list of them (all must hold), and compares numbers numerically for `<`, `<=`,
`>`, `>=`.

One deliberate difference: the reference calls a name that is both a manifest
package and an excluded one a fatal error. This repo excludes the framework plus
the eight ibus engines `packages/common.yaml` installs on four desktops, and
three Chinese engines on silverblue - all of which the official list installs
anyway - so failing there would make the build impossible. Instead the name is
dropped from the install list, which yields the package set the reference
describes, and `meta.json` records every dropped name under
`dropped_by_exclude`.

## compose/desktop.Containerfile

1. `pre` — the manifest's pre-install snippets, plus a kernel-install drop-in.
   `kernel-install.yaml` has to run here, not later: it writes
   `/usr/lib/kernel/install.conf` (`layout=ostree`) and `installonlypkgs=''`, and
   without them the kernel's own postinstall writes `/boot` and dnf keeps every
   kernel it sees. The treefile reference, field `boot-location`, recommends
   `install.conf.d/` over `install.conf` "to avoid being overwritten by
   systemd-udev updates", so the same step also writes
   `/usr/lib/kernel/install.conf.d/50-atomic-bootc.conf` with that value; the
   file belongs to no package, so the transaction cannot rewrite it.
2. packages — one `dnf5 install` carrying every `--exclude` and, when the
   manifest names repos, `--repo=$(paste -sd, /tmp/repos.txt)`. Weak
   dependencies stay on, because that is what the official list expects: the
   exclusion is what keeps `plasma-desktop`'s recommended ibus out.
3. `post` — the rest of the manifest's postprocess, in the order the reference
   defines (the reverse of include order). `bootupd` sits here on purpose: it
   ends with `semanage permissive --noreload --add bootupd_t`, and `semanage`
   is provided by policycoreutils-python-utils, a package from the official list,
   so the snippet only works once dnf has run.
   No `chmod` shim. Every chmod the lists issue has a target here: the two
   files they add (`/etc/xdg/PlasmaDiscoverUpdates` and
   `/usr/lib/systemd/system/atomic-update-ca-trust.service`) come from
   `add-files`, and the plasmalogin workaround chmods a file its own snippet
   writes two lines above. A chmod whose target is genuinely gone is a real
   gap, so it should fail the build instead of leaving a quietly incomplete
   image.
4. delta — this repo's packages, with `install_weak_deps=False` so the delta
   stays the three to ten names each patch lists.
5. `default.target` symlink and the `wheel` group.
6. `dnf5 clean all` plus cache and log removal, then the checks: `os-release`
   present and `ID=fedora`, `/sysroot` present, exactly one directory under
   `/usr/lib/modules`, `vmlinuz` inside it (`bootc-initramfs(7)`).

`PP_TOLERATE=0` fails the build on the first postprocess error. That is the
default on purpose: a snippet that silently did nothing is worse than a failed
job.

## compose/compose.sh

Host side, rootless. Needs `git`, `podman`, `python3` and PyYAML — no root,
no ostree, no rust.

1. clone `atomic-desktops/config` at the release's branch
2. run `manifest.py` into `compose/build/`
3. `podman build -f compose/desktop.Containerfile` with `BASE`
4. verify the result kept `containers.bootc=1` and reports the expected
   `VERSION_ID`
5. push

`BASE_IMAGE` defaults to `quay.io/fedora/fedora-bootc:<release>`; `release.sh`
also falls back to `:rawhide` when a release has no bootc tag yet, and step 4 is
what catches a mismatch.

## compose/release.sh

Chooses the release from the kernels, not from any desktop's `:latest`. A
machine must not pair a newer userspace with an older kernel.

Picks the highest `n` where ghcr `ublue-os/akmods` publishes both `ogc-<n>` and
`ogc-lts-<n>`, then the branch `f<n>` in the config repository, falling back to
`main` if that branch does not exist. Network failure after three attempts is a
hard failure, not a silent fallback to `main`: a wrong branch builds the wrong
desktop.

Prints `RELEASE`, `BRANCH`, `OGC`, `OGC_LTS`, `BASE_IMAGE`.

## Postprocess ordering

Two things decide where a snippet lands:

- `kernel-install`, `dnf5`, `composefs`, `sysroot-ro` run before dnf. The kernel
  layout and `installonlypkgs=''` have to exist before kernel packages are
  installed, otherwise the kernel's postinstall writes `/boot` and dnf stacks up
  kernels.
- everything else runs after dnf, in the reference's order: a manifest's own
  snippets last, and among several included manifests the last listed one first.
  That includes `bootupd`, whose `semanage` comes from
  policycoreutils-python-utils on the official package list, and `common.yaml`,
  whose `systemctl preset-all` needs `SYSTEMD_OFFLINE=1` (set in the
  Containerfile).

The playback order is visible in the log: the Containerfile echoes
`=== post <file> ===` before each snippet, and `meta.json` lists the files that
were read in the order they were read.
