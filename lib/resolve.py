
#!/usr/bin/env python3
"""Resolve system.toml into validated build variables."""

import argparse
import os
import re
import shlex
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

DEFAULT_BASE = "quay.io/fedora/fedora-bootc:rawhide"
DEFAULT_CHANNEL = "rawhide"


def fail(msg):
    print(f"assembly error: {msg}", file=sys.stderr)
    raise SystemExit(2)


def load(rel):
    try:
        with open(ROOT / rel, "rb") as f:
            return tomllib.load(f)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        fail(f"cannot load {rel}: {exc}")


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


def check(system, architectures, drivers, desktops):
    """Validate every configured machine."""

    problems = []
    lines = []

    machines = system.get("machines", {})

    if not isinstance(machines, dict) or not machines:
        fail("system.toml has no [machines.*] block")

    default = system.get("default", {})
    if not isinstance(default, dict):
        default = {}

    default_machine = default.get("machine")

    if default_machine not in machines:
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
        elif not re.fullmatch(
            r"linux/[a-z0-9_]+",
            arch.get("container_platform", ""),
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

            if not isinstance(groups, list):
                problems.append(
                    f"{name}: desktop groups must be a list"
                )
            elif not all(
                isinstance(item, str) and item for item in groups
            ):
                problems.append(
                    f"{name}: desktop groups contain invalid entries"
                )

            if not isinstance(packages, list):
                problems.append(
                    f"{name}: desktop packages must be a list"
                )
            elif not all(
                isinstance(item, str) and item for item in packages
            ):
                problems.append(
                    f"{name}: desktop packages contain invalid entries"
                )

            if not isinstance(remove, list):
                problems.append(
                    f"{name}: desktop remove must be a list"
                )
            elif not all(
                isinstance(item, str) and item for item in remove
            ):
                problems.append(
                    f"{name}: desktop remove contains invalid entries"
                )

            if (
                isinstance(groups, list)
                and isinstance(packages, list)
                and not groups
                and not packages
            ):
                problems.append(
                    f"{name}: desktop {desktop_name!r} "
                    "needs groups or packages"
                )

        if (
            isinstance(driver, dict)
            and isinstance(desktop, dict)
            and isinstance(arch, dict)
        ):
            groups = desktop.get("groups", [])
            packages = desktop.get("packages", [])
            extra = " +cuda" if machine.get("cuda") else ""

            if isinstance(groups, list) and isinstance(packages, list):
                lines.append(
                    f"{name}: {arch_name} "
                    f"{arch['container_platform']} | "
                    f"{image} = {desktop_name} "
                    f"{len(groups)} groups + "
                    f"{len(packages)} packages + "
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
        "--format",
        choices=("shell", "nul"),
        default="shell",
    )

    args = parser.parse_args()

    system = load("system.toml")
    architectures = load("catalog/architectures.toml")
    drivers = load("catalog/drivers.toml")
    desktops = load("catalog/desktops.toml")

    lines = check(
        system,
        architectures,
        drivers,
        desktops,
    )

    if args.check:
        print(
            f"OK: {len(lines)} machine(s), "
            f"{len(architectures)} architecture(s), "
            f"{len(drivers)} driver(s), "
            f"{len(desktops)} desktop(s)"
        )

        for line in lines:
            print("  " + line)

        return

    default = system.get("default", {})
    if not isinstance(default, dict):
        default = {}

    machine_name = (
        args.machine
        or default.get("machine")
    )

    if machine_name not in system["machines"]:
        fail(
            f"machine {machine_name!r} does not exist "
            f"(have: {', '.join(system['machines'])})"
        )

    machine = system["machines"][machine_name]

    architecture = architectures[machine["architecture"]]
    driver = drivers[machine["driver"]]
    desktop = desktops[machine["desktop"]]

    owner = (
        args.owner
        or os.environ.get("GITHUB_REPOSITORY_OWNER")
        or git_owner()
        or "local"
    ).lower()

    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", owner):
        fail(f"invalid registry owner: {owner!r}")

    kind = driver.get("kind", "none")

    if machine.get("cuda") and kind != "nvidia":
        fail(f"{machine_name}: cuda only applies to an nvidia driver")

    driver_packages = list(driver.get("packages", []))

    if machine.get("cuda") and driver.get("cuda_package"):
        driver_packages.append(driver["cuda_package"])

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
        "DESKTOP_PACKAGES": " ".join(
            desktop.get("packages", [])
        ),
        "DESKTOP_REMOVE": " ".join(
            desktop.get("remove", [])
        ),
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
