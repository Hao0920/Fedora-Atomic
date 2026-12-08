#!/usr/bin/env python3
"""Resolve machines.toml into the variables build.sh builds from.

machines.toml names fifteen machines: five desktops, each in three GPU shelves.
Every machine names the desktop variant it is built on. That variant is the
file name in the official manifest (kinoite, silverblue, sway-atomic,
budgie-atomic, cosmic-atomic), and it is also the suffix of the composed image
build.sh pulls, so the three names - variant, manifest, composed image - are
one string.

catalog/drivers.toml holds the GPU detail. This script validates both files and
prints NUL-separated key/value pairs, which build.sh reads back.

Nothing here decides package content. The packages come from the official
manifest plus compose/patch/<variant>.local.yaml; this script only says which
desktop, which kernel and which input method a machine gets.
"""

import argparse
import os
import re
import sys
import tomllib

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
DRIVERS_FILE = os.path.join(ROOT, "catalog", "drivers.toml")

# ogc     mainline kernel from Open Gaming Collective
# ogc-lts the 6.18 series, needed by the closed 580 NVIDIA branch
KERNEL_KINDS = ("ogc", "ogc-lts")

# Silverblue keeps ibus because gnome-shell depends on it; everything else
# drops ibus at compose time and uses fcitx5.
IME_BY_VARIANT = {"silverblue": "ibus-rime"}
DEFAULT_IME = "fcitx5"

# The desktop variants that exist in atomic-desktops/config. A misspelt variant
# would make compose look for a manifest that is not there, or make build.sh
# pull an image the compose job never made.
VARIANTS = ("kinoite", "silverblue", "sway-atomic", "budgie-atomic", "cosmic-atomic")


def fail(message):
    print(f"error: {message}", file=sys.stderr)
    sys.exit(1)


def load(path):
    try:
        with open(path, "rb") as handle:
            return tomllib.load(handle)
    except OSError as exc:
        fail(f"cannot read {path}: {exc}")
    except tomllib.TOMLDecodeError as exc:
        fail(f"{path}: {exc}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--machine", help="machine block to build")
    parser.add_argument(
        "--owner",
        default=os.environ.get("OWNER") or "local",
        help="registry owner; lowercased, because a repository name component "
             "is [a-z0-9] only (distribution/reference regexp.go)",
    )
    parser.add_argument("--file", default=os.path.join(ROOT, "machines.toml"))
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--format", choices=("nul", "text"), default="nul")
    args = parser.parse_args()

    # github.repository_owner keeps the case chosen at signup ("Hao0920"), while
    # a registry path component may only hold [a-z0-9]. Fold the case once, at
    # the entry point, so every consumer downstream (IMAGE, ghcr login, tags)
    # sees the same spelling. GitHub account names are case-insensitive, so the
    # fold cannot select a different account.
    given_owner = args.owner
    args.owner = args.owner.strip().lower()

    system = load(args.file)
    machines = system.get("machines") or {}
    if not machines:
        fail(f"{args.file} has no [machines.*] block")

    drivers = load(DRIVERS_FILE)

    # Validate the whole fleet, not just the machine being built: a broken entry
    # elsewhere should surface on every run, not on the one day it is selected.
    image_owner = {}
    for name, machine in machines.items():
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", name):
            fail(f"{name}: machine names must be lowercase letters, digits and dashes")

        variant = machine.get("variant")
        if variant not in VARIANTS:
            fail(f"{name}: variant must be one of {', '.join(VARIANTS)}, got {variant!r}")

        driver = machine.get("driver")
        if driver not in drivers:
            fail(f"{name}: driver {driver!r} is not defined in catalog/drivers.toml")

        kernel = machine.get("kernel")
        if kernel not in KERNEL_KINDS:
            fail(f"{name}: kernel must be one of {', '.join(KERNEL_KINDS)}, got {kernel!r}")

        image = f"fedora-atomic-{name}"
        previous = image_owner.get(image)
        if previous:
            fail(f"{name}: image name {image} already used by {previous}")
        image_owner[image] = name

    default = (system.get("default") or {}).get("machine")
    if default and default not in machines:
        fail(f"default machine {default!r} is not defined")

    name = args.machine or default
    if not name:
        fail("no --machine given and machines.toml has no default")
    if name not in machines:
        fail(f"unknown machine: {name}")

    machine = machines[name]
    driver_name = machine["driver"]
    driver = drivers[driver_name]
    variant = machine["variant"]

    if args.check:
        print(
            f"ok: {len(machines)} machines, {len(set(m.get('variant') for m in machines.values()))} variants, "
            f"{len(set(m.get('kernel') for m in machines.values()))} kernel kinds, "
            f"{len(set(m.get('driver') for m in machines.values()))} drivers, "
            f"default {default}",
            file=sys.stderr,
        )
        for item, entry in machines.items():
            print(
                f"  {item:24s} {entry['variant']:14s} "
                f"kernel={entry['kernel']:8s} driver={entry['driver']}",
                file=sys.stderr,
            )
        return

    # --check reads machines.toml and drivers.toml only; it must not fail on the
    # spelling of an owner it never uses. The owner is checked here, past that
    # return, on the folded value, so the message can show both spellings.
    if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", args.owner):
        fail(f"invalid owner: {given_owner!r} (folded to {args.owner!r})")

    pairs = {
        "MACHINE": name,
        "OWNER": args.owner,
        "IMAGE_NAME": f"fedora-atomic-{name}",
        "IMAGE": f"ghcr.io/{args.owner}/fedora-atomic-{name}",
        "VARIANT": variant,
        "KERNEL_KIND": machine["kernel"],
        "DRIVER": driver_name,
        "DRIVER_KIND": driver.get("kind", "none"),
        "DRIVER_AKMOD": driver.get("akmod", ""),
        "DRIVER_PKGS": " ".join(driver.get("packages", [])),
        "DRIVER_FIRMWARE": driver.get("firmware", "keep"),
        "DRIVER_CLOSED": "1" if driver.get("require_closed") else "0",
        "IME": IME_BY_VARIANT.get(variant, DEFAULT_IME),
        "CHANNEL": "latest",
    }

    if args.format == "text":
        for key, value in pairs.items():
            print(f"{key}={value}")
        return

    out = sys.stdout.buffer
    for key, value in pairs.items():
        out.write(key.encode() + b"\0" + str(value).encode() + b"\0")


if __name__ == "__main__":
    main()
