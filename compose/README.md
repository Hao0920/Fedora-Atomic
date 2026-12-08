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
| `delta-packages.txt` | this repo's additions |
| `groups.txt` | `etc-group-members` |
| `default-target.txt` | `default_target` |
| `pre/NNN-<stem>.sh` | postprocess of kernel-install, dnf5, composefs, sysroot-ro, bootupd |
| `post/NNN-<stem>.sh` | remaining postprocess, deepest include first |
| `meta.json` | what was read and what was produced |

What it deliberately does not do:

- **No rewriting.** Postprocess snippets are written out verbatim, comments and
  blank lines included. Only ordering is added, and only because the
  Containerfile needs it.
- **Nothing sourced or enabled is resolved.** The snippets call `source
  /usr/lib/os-release` (pre/003-kernel-install.sh) and `enable
  fedora-kinoite-plasmalogin-workaround.service` (post/002), where `enable` is a
  function the snippet defines in its own file. Those names mean what they mean
  inside the image, and the order is preserved so a function defined by one
  snippet is still there for the next.
- **`releasever` from the manifest is ignored.** The release is decided by
  `compose/release.sh` from where the OGC kernel exists, and the base image is
  already built for that release; letting a manifest override it would tag one
  userspace version as another.
- **Not modelled:** `ref`, `automatic-version-prefix` (the OCI tag replaces it),
  `check-passwd`, `check-groups`, `ignore-removed-users`, `arch-include`
  (the build is one platform at a time).

The merge semantics it reproduces are rpm-ostree's, from
`rust/src/treefile.rs`: `packages` and `exclude-packages` append, and a scalar
set in the including file wins over the included one.

One deliberate difference: a name in both `packages` and `exclude-packages` is
dropped from the install list instead of being passed to both. rpm-ostree lets
the exclusion win silently, and dnf5 from the command line does not behave the
same way, so the list is cleaned first. The resulting package set is identical —
`meta.json` records how many names were dropped.

## compose/desktop.Containerfile

1. `pre` — the manifest's pre-install snippets. `kernel-install.yaml` has to run
   here, not later: it writes `/usr/lib/kernel/install.conf` (`layout=ostree`)
   and `installonlypkgs=''`, and without them the kernel's own postinstall tries
   to write `/boot` and dnf keeps every kernel it sees.
2. packages — one `dnf5 install` carrying every `--exclude`. Weak dependencies
   stay on, because that is what the official list expects: the exclusion is
   what keeps `plasma-desktop`'s recommended ibus out.
3. `post` — the manifest's postprocess, in merge order.
4. delta — this repo's packages, with `install_weak_deps=False` so nine names
   stay nine names.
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

## Not modelled from the official manifest

Stated here so nobody assumes they are covered:

- `ref` / `automatic-version-prefix` — OCI tags instead.
- `check-passwd` / `check-groups` / `ignore-removed-users` — build-time checks
  with no runtime meaning in a bootc image; `bootc container lint` covers the
  parts that matter (`/etc/passwd` and `/etc/group` exist and `root` is there).
- `arch-include` — one platform per build.
- The `ostree-classic.yaml` / `dnf5.yaml` split — this build is only the
  container path, so the bootable-container side is the one expanded.

## Known risk on a new release

The official postprocess runs `systemctl preset-all` (needs
`SYSTEMD_OFFLINE=1`, set in the Containerfile) and, in some branches,
`semanage permissive --noreload` (needs `policycoreutils-python-utils` in the
base). Neither is installed by this repo; if a future manifest starts using
`semanage`, `PP_TOLERATE=0` will fail loudly with the snippet's name in the log,
which is the intended behaviour.
