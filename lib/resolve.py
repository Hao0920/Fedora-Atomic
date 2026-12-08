
#!/usr/bin/env python3
"""Resolve system.toml into validated build variables."""

import argparse
import fnmatch
import os
import re
import shlex
import subprocess
import sys
import tomllib
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

DEFAULT_BASE = "quay.io/fedora/fedora-bootc:rawhide"
DEFAULT_CHANNEL = "rawhide"

# The five Atomic Desktops manifests, read live from Fedora's own recipe repo.
# A desktop that sets `variant` gets its package list from here on every build,
# so this repo never carries a stale copy of upstream's package table.
OFFICIAL_RAW = "https://gitlab.com/fedora/ostree/ci-test/-/raw/main"

MANIFEST_CACHE = {}


def fail(msg):
    print(f"assembly error: {msg}", file=sys.stderr)
    raise SystemExit(2)


def load(rel):
    try:
        with open(ROOT / rel, "rb") as f:
            return tomllib.load(f)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        fail(f"cannot load {rel}: {exc}")


def fetch_manifest(name):
    """Fetch one manifest from the official Atomic Desktops recipe repo."""
    if name in MANIFEST_CACHE:
        return MANIFEST_CACHE[name]

    url = f"{OFFICIAL_RAW}/{name}"

    try:
        with urllib.request.urlopen(url, timeout=90) as response:
            text = response.read().decode()
    except Exception as exc:  # noqa: BLE001 - any failure means no build
        fail(f"cannot fetch official manifest {name}: {exc}")

    MANIFEST_CACHE[name] = text
    return text


def manifest_entries(name, key):
    """Entries of a top-level `key:` list, comments skipped."""
    entries = []
    inside = False

    for raw in fetch_manifest(name).splitlines():
        if not raw.strip():
            continue

        stripped = raw.strip()

        if not raw[0].isspace() and re.match(rf"{re.escape(key)}\s*:", raw):
            inside = True
            continue

        if not inside:
            continue

        if stripped.startswith("#"):
            continue

        match = re.match(r"^\s*-\s+(\S+)\s*$", raw)

        if match:
            entries.append(match.group(1))
        elif not raw[0].isspace():
            inside = False

    return entries


def conditional_packages(name, variant):
    """Packages a manifest adds only for one variant."""
    entries = []

    for match in re.finditer(
        r'if:\s*variant\s*==\s*"([^"]+)"\s*\n'
        r"\s*include:\s*\n"
        r"\s*packages:\s*\n"
        r"((?:\s+-\s+\S+\s*\n|\s*#[^\n]*\n)+)",
        fetch_manifest(name),
    ):
        if match.group(1) != variant:
            continue

        for line in match.group(2).splitlines():
            line = line.strip()

            if line.startswith("- "):
                entries.append(line[2:].strip())

    return entries


def official_packages(variant, extra_manifests):
    """The package set Fedora ships for one variant, plus its excludes.

    Built the same way Fedora builds it: the comps-synced tables
    packages/<variant>.yaml and packages/common.yaml, the shared and per
    variant manifests on top, the Fedora branding manifest, dnf5 for bootc,
    then every `exclude-packages` entry removed.
    """
    manifests = [
        "common.yaml",
        "fedora.yaml",
        "dnf5.yaml",
        "packages/common.yaml",
        f"packages/{variant}.yaml",
    ] + list(extra_manifests)

    packages = set()

    for manifest in manifests:
        packages.update(manifest_entries(manifest, "packages"))

    packages.update(conditional_packages("fedora.yaml", variant))

    excluded = set()

    for manifest in ["common.yaml"] + list(extra_manifests):
        excluded.update(manifest_entries(manifest, "exclude-packages"))

    return packages - excluded, excluded


def git_owner():
    try:
        url = subprocess.run(
            ["git", "-C", str(ROOT), "remote", "get-url", "origin"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None

    match = re.search(r"[:/]([^/:]+)/([^/]+?)(?:\.git)?$", url)
    return match.group(1) if match else None


def valid_image_reference(value):
    return (
        isinstance(value, str)
        and bool(value.strip())
        and not any(char.isspace() for char in value)
    )


def valid_string_list(value):
    return (
        isinstance(value, list)
        and all(isinstance(item, str) and item for item in value)
    )


def check(system, architectures, drivers, desktops, components, kernels):
    """Validate every configured machine."""

    problems = []
    lines = []
    image_names = {}

    machines = system.get("machines", {})

    if not isinstance(machines, dict) or not machines:
        fail("system.toml has no [machines.*] block")

    default = system.get("default", {})
    if not isinstance(default, dict):
        default = {}

    default_machine = default.get("machine")

    if (
        not isinstance(default_machine, str)
        or default_machine not in machines
    ):
        problems.append(
            f"default machine {default_machine!r} does not exist"
        )

    for name, machine in machines.items():
        if not isinstance(machine, dict):
            problems.append(
                f"{name}: machine configuration must be a table"
            )
            continue

        image = machine.get("image", "")

        if not isinstance(image, str) or not re.fullmatch(
            r"[a-z0-9][a-z0-9._-]*", image
        ):
            problems.append(
                f"{name}: image must be a lowercase container image name"
            )
        else:
            previous = image_names.get(image)
            if previous is not None:
                problems.append(
                    f"{name}: image {image!r} is already used "
                    f"by machine {previous!r}"
                )
            else:
                image_names[image] = name

        base = machine.get("base", DEFAULT_BASE)
        channel = machine.get("channel", DEFAULT_CHANNEL)

        if not valid_image_reference(base):
            problems.append(
                f"{name}: base must be a non-empty image reference"
            )

        if not isinstance(channel, str) or not re.fullmatch(
            r"[a-z0-9][a-z0-9._-]*", channel
        ):
            problems.append(
                f"{name}: channel must contain lowercase letters, "
                "numbers, dots, underscores or hyphens"
            )

        cuda = machine.get("cuda", False)

        if not isinstance(cuda, bool):
            problems.append(f"{name}: cuda must be a boolean")

        arch_name = machine.get("architecture")
        arch = (
            architectures.get(arch_name)
            if isinstance(arch_name, str)
            else None
        )

        if not isinstance(arch, dict):
            problems.append(
                f"{name}: architecture={arch_name!r} is not in "
                "catalog/architectures.toml"
            )
        else:
            platform = arch.get("container_platform")

            if not isinstance(platform, str) or not re.fullmatch(
                r"linux/[a-z0-9_]+", platform
            ):
                problems.append(
                    f"{name}: invalid container_platform for {arch_name}"
                )

        driver_name = machine.get("driver")
        driver = (
            drivers.get(driver_name)
            if isinstance(driver_name, str)
            else None
        )

        if not isinstance(driver, dict):
            problems.append(
                f"{name}: driver={driver_name!r} is not in "
                "catalog/drivers.toml"
            )
        else:
            driver_kind = driver.get("kind", "none")

            if not isinstance(driver_kind, str) or driver_kind not in (
                "none",
                "nvidia",
            ):
                problems.append(
                    f"{name}: unsupported driver kind {driver_kind!r}"
                )

            driver_packages = driver.get("packages", [])

            if not valid_string_list(driver_packages):
                problems.append(
                    f"{name}: driver packages must be a list "
                    "of non-empty strings"
                )

            firmware = driver.get("firmware", "keep")
            if firmware not in ("keep", "drop"):
                problems.append(
                    f"{name}: driver firmware must be 'keep' or 'drop'"
                )

            require_closed = driver.get("require_closed", False)
            if not isinstance(require_closed, bool):
                problems.append(
                    f"{name}: driver require_closed must be a boolean"
                )

            if driver_kind == "nvidia":
                akmod = driver.get("akmod")

                if not isinstance(akmod, str) or not akmod:
                    problems.append(
                        f"{name}: NVIDIA driver requires a valid akmod package"
                    )

            if cuda is True:
                if driver_kind != "nvidia":
                    problems.append(
                        f"{name}: cuda only applies to an nvidia driver"
                    )

                cuda_package = driver.get("cuda_package")

                if (
                    not isinstance(cuda_package, str)
                    or not cuda_package
                ):
                    problems.append(
                        f"{name}: cuda requires a valid driver cuda_package"
                    )

        kernel_name = machine.get("kernel", "stock")
        kernel = (
            kernels.get(kernel_name)
            if isinstance(kernel_name, str)
            else None
        )

        if not isinstance(kernel, dict):
            problems.append(
                f"{name}: kernel={kernel_name!r} is not in "
                "catalog/kernels.toml"
            )
        else:
            kernel_kind = kernel.get("kind", "stock")

            if kernel_kind not in ("stock", "ogc"):
                problems.append(
                    f"{name}: unsupported kernel kind {kernel_kind!r}"
                )

            if kernel_kind == "ogc" and not valid_image_reference(
                kernel.get("image")
            ):
                problems.append(
                    f"{name}: kernel {kernel_name!r} needs a valid image"
                )

        desktop_name = machine.get("desktop")
        desktop = (
            desktops.get(desktop_name)
            if isinstance(desktop_name, str)
            else None
        )

        if not isinstance(desktop, dict):
            problems.append(
                f"{name}: desktop={desktop_name!r} is not in "
                "catalog/desktops.toml"
            )
        else:
            groups = desktop.get("groups", [])
            packages = desktop.get("packages", [])
            remove = desktop.get("remove", [])
            variant = desktop.get("variant")
            extra_manifests = desktop.get("extra_manifests", [])
            add = desktop.get("add", [])
            drop = desktop.get("drop", [])

            if variant is not None and not (
                isinstance(variant, str) and variant
            ):
                problems.append(
                    f"{name}: desktop variant must be a non-empty string"
                )

            if not valid_string_list(extra_manifests):
                problems.append(
                    f"{name}: desktop extra_manifests must be a list "
                    "of non-empty strings"
                )

            if not valid_string_list(add):
                problems.append(
                    f"{name}: desktop add must be a list "
                    "of non-empty strings"
                )

            if not valid_string_list(drop):
                problems.append(
                    f"{name}: desktop drop must be a list "
                    "of non-empty strings"
                )

            if not valid_string_list(groups):
                problems.append(
                    f"{name}: desktop groups must be a list "
                    "of non-empty strings"
                )

            if not valid_string_list(packages):
                problems.append(
                    f"{name}: desktop packages must be a list "
                    "of non-empty strings"
                )

            if not valid_string_list(remove):
                problems.append(
                    f"{name}: desktop remove must be a list "
                    "of non-empty strings"
                )

            selected = desktop.get("components", [])

            if not valid_string_list(selected):
                problems.append(
                    f"{name}: desktop components must be a list "
                    "of non-empty strings"
                )
            else:
                for component_name in selected:
                    component = components.get(component_name)

                    if not isinstance(component, dict):
                        problems.append(
                            f"{name}: component {component_name!r} "
                            "is not in catalog/components.toml"
                        )
                        continue

                    component_packages = component.get("packages", [])

                    if (
                        not valid_string_list(component_packages)
                        or not component_packages
                    ):
                        problems.append(
                            f"{name}: component {component_name!r} "
                            "must list at least one package"
                        )

            if (
                valid_string_list(groups)
                and valid_string_list(packages)
                and not groups
                and not packages
                and not isinstance(variant, str)
            ):
                problems.append(
                    f"{name}: desktop {desktop_name!r} "
                    "needs variant, groups or packages"
                )

        if (
            isinstance(driver, dict)
            and isinstance(desktop, dict)
            and isinstance(arch, dict)
        ):
            groups = desktop.get("groups", [])
            packages = desktop.get("packages", [])
            selected = desktop.get("components", [])

            extra = " +cuda" if cuda is True else ""

            if (
                valid_string_list(groups)
                and valid_string_list(packages)
                and valid_string_list(selected)
            ):
                lines.append(
                    f"{name}: {arch_name} "
                    f"{arch['container_platform']} | "
                    f"{image} = {desktop_name} "
                    f"{len(groups)} groups + "
                    f"{len(packages)} packages + "
                    f"{len(selected)} components + "
                    f"{driver_name}{extra} | "
                    f"{channel} | {base}"
                )

    if problems:
        fail("; ".join(problems))

    return lines


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--machine")
    parser.add_argument("--owner")
    parser.add_argument("--check", action="store_true")
    parser.add_argument(
        "--verify",
        action="store_true",
        help="print the two-step package math for one desktop and exit",
    )
    parser.add_argument(
        "--format",
        choices=("shell", "nul"),
        default="shell",
    )

    args = parser.parse_args()

    system = load("system.toml")
    architectures = load("catalog/architectures.toml")
    drivers = load("catalog/drivers.toml")
    desktops = load("catalog/desktops.toml")
    components = load("catalog/components.toml")
    kernels = load("catalog/kernels.toml")

    lines = check(
        system,
        architectures,
        drivers,
        desktops,
        components,
        kernels,
    )

    if args.check:
        print(
            f"OK: {len(lines)} machine(s), "
            f"{len(architectures)} architecture(s), "
            f"{len(drivers)} driver(s), "
            f"{len(desktops)} desktop(s), "
            f"{len(components)} component(s), "
            f"{len(kernels)} kernel(s)"
        )

        for line in lines:
            print("  " + line)

        return

    default = system.get("default", {})
    if not isinstance(default, dict):
        default = {}

    machine_name = args.machine or default.get("machine")

    if (
        not isinstance(machine_name, str)
        or machine_name not in system["machines"]
    ):
        fail(
            f"machine {machine_name!r} does not exist "
            f"(have: {', '.join(system['machines'])})"
        )

    machine = system["machines"][machine_name]

    architecture = architectures[machine["architecture"]]
    driver = drivers[machine["driver"]]
    desktop = desktops[machine["desktop"]]
    kernel = kernels[machine.get("kernel", "stock")]

    owner = (
        args.owner
        or os.environ.get("GITHUB_REPOSITORY_OWNER")
        or git_owner()
        or "local"
    ).lower()

    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", owner):
        fail(f"invalid registry owner: {owner!r}")

    kind = driver.get("kind", "none")
    cuda = machine.get("cuda", False)

    if cuda and kind != "nvidia":
        fail(f"{machine_name}: cuda only applies to an nvidia driver")

    driver_packages = list(driver.get("packages", []))

    if cuda:
        driver_packages.append(driver["cuda_package"])

    # Shared components are flattened here, not in the Containerfile: one
    # place decides what the image contains, and the stage only installs.
    component_packages = []
    seen_packages = set()

    for component_name in desktop.get("components", []):
        component = components.get(component_name)

        if not isinstance(component, dict):
            fail(
                f"component {component_name!r} is not in "
                "catalog/components.toml"
            )

        for package in component.get("packages", []):
            if package not in seen_packages:
                seen_packages.add(package)
                component_packages.append(package)

    # Package list for this desktop: read from upstream's manifests on every
    # build, then this repo's own `drop` / `add` applied on top. Nothing is
    # cached in the repo, so upstream releases land without a commit here.
    variant = desktop.get("variant")
    desktop_exclude = []

    if isinstance(variant, str):
        official, official_exclude = official_packages(
            variant, desktop.get("extra_manifests", [])
        )

        selected = set(official)

        for pattern in desktop.get("drop", []):
            for candidate in list(selected):
                if fnmatch.fnmatchcase(candidate, pattern):
                    selected.discard(candidate)

        for package in desktop.get("add", []):
            selected.add(package)

        desktop_packages = sorted(selected)
        desktop_exclude = sorted(
            official_exclude | set(desktop.get("drop", []))
        )

        print(
            f"official: {len(official)} packages for {variant}, "
            f"{len(desktop_packages)} after add/drop",
            file=sys.stderr,
        )

        # Two-step audit: step 1 is upstream verbatim, step 2 is this repo's
        # add/drop applied to it. Printed only on request, never during a build.
        if args.verify:
            print(f"desktop          {machine['desktop']}  (variant {variant})")
            print(f"manifests        {', '.join(['packages/' + variant + '.yaml'] + list(desktop.get('extra_manifests', [])))}")
            print(f"step 1 baseline  {len(official)} packages  (upstream, untouched)")
            print(f"                 upstream exclude lists {len(official_exclude)} entries")
            for pattern in desktop.get("drop", []):
                hits = sorted(
                    candidate
                    for candidate in official
                    if fnmatch.fnmatchcase(candidate, pattern)
                )
                label = f"drop {pattern}"
                print(f"step 2           - {label:<32} {len(hits):>3}")
                if hits:
                    print(f"                   {' '.join(hits)}")
            for package in desktop.get("add", []):
                print(f"step 2           + add {package}")
            print(f"step 2 result    {len(desktop_packages)} packages")
            return
    else:
        desktop_packages = list(desktop.get("packages", []))
        desktop_exclude = []

    values = {
        "MACHINE": machine_name,
        "OWNER": owner,
        "IMAGE": f"ghcr.io/{owner}/{machine['image']}",
        "BASE": machine.get("base", DEFAULT_BASE),
        "CHANNEL": machine.get("channel", DEFAULT_CHANNEL),
        "ARCHITECTURE": machine["architecture"],
        "CONTAINER_PLATFORM": architecture["container_platform"],
        "FEDORA_ARCH": architecture.get("fedora_arch", ""),
        "DESKTOP": machine["desktop"],
        "DESKTOP_GROUPS": " ".join(
            "@" + group for group in desktop.get("groups", [])
        ),
        "DESKTOP_PACKAGES": " ".join(desktop_packages),
        "DESKTOP_EXCLUDE": " ".join(desktop_exclude),
        "COMPONENT_PACKAGES": " ".join(component_packages),
        "DESKTOP_REMOVE": " ".join(
            desktop.get("remove", [])
        ),
        "KERNEL": machine.get("kernel", "stock"),
        "KERNEL_KIND": kernel.get("kind", "stock"),
        "KERNEL_IMAGE": kernel.get("image", ""),
        "DRIVER": machine["driver"],
        "DRIVER_KIND": kind,
        "DRIVER_AKMOD": driver.get("akmod", ""),
        "DRIVER_PKGS": " ".join(driver_packages),
        "DRIVER_FIRMWARE": driver.get("firmware", "keep"),
        "DRIVER_CLOSED": (
            "1" if driver.get("require_closed") else "0"
        ),
    }

    if args.format == "nul":
        for key, value in values.items():
            sys.stdout.buffer.write(
                key.encode() + b"\0"
                + str(value).encode() + b"\0"
            )
    else:
        for key, value in values.items():
            print(f"{key}={shlex.quote(str(value))}")


if __name__ == "__main__":
    main()
