#!/usr/bin/env python3
"""Turn the assembly sheet into shell variables.

    eval "$(python3 lib/resolve.py)"
    eval "$(python3 lib/resolve.py --machine main --owner someone)"

Each shelf contributes one item: drivers from catalog/drivers.toml, desktops
from catalog/desktops.toml. Your own files come from overlay/. The base image
is not resolved here, it is fixed in build.sh.

--check validates every machine without touching podman, so a typo in the
assembly sheet fails in seconds instead of forty minutes into a build.
"""

import argparse
import os
import re
import shlex
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load(rel):
    with open(ROOT / rel, "rb") as f:
        return tomllib.load(f)


def git_owner():
    """Owner from the origin remote, so a fork needs no edits."""
    try:
        url = subprocess.run(
            ["git", "-C", str(ROOT), "remote", "get-url", "origin"],
            capture_output=True, text=True, check=True,
        ).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None
    m = re.search(r"[:/]([^/:]+)/([^/]+?)(?:\.git)?$", url)
    return m.group(1) if m else None


def fail(msg):
    print(f"assembly error: {msg}", file=sys.stderr)
    raise SystemExit(2)


def check(system, drivers, desktops):
    """Check every machine: driver and desktop must exist on the shelves."""
    problems, lines = [], []
    for name, m in system.get("machines", {}).items():
        if not m.get("image"):
            problems.append(f"{name}: missing image")
        drv = drivers.get(m.get("driver"))
        desk = desktops.get(m.get("desktop"))
        if drv is None:
            problems.append(
                f"{name}: driver={m.get('driver')!r} is not in catalog/drivers.toml")
        if desk is None:
            problems.append(
                f"{name}: desktop={m.get('desktop')!r} is not in catalog/desktops.toml")
        if drv is not None and desk is not None:
            extra = " +cuda" if m.get("cuda") else ""
            lines.append(f"{name}: {m['image']} = {m['desktop']} "
                         f"{len(desk['groups'])} groups + {m['driver']}{extra}")
    if problems:
        fail("; ".join(problems))
    return lines


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--machine")
    ap.add_argument("--owner")
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()

    system = load("system.toml")
    drivers = load("catalog/drivers.toml")
    desktops = load("catalog/desktops.toml")

    if not system.get("machines"):
        fail("system.toml has no [machines.*] block")

    lines = check(system, drivers, desktops)

    if args.check:
        print(f"OK: {len(lines)} machine(s), {len(drivers)} driver(s), "
              f"{len(desktops)} desktop(s)")
        for line in lines:
            print("  " + line)
        return

    name = args.machine or system.get("default", {}).get("machine")
    if name not in system["machines"]:
        fail(f"machine {name!r} does not exist "
             f"(have: {', '.join(system['machines'])})")
    m = system["machines"][name]
    drv = drivers[m["driver"]]
    desk = desktops[m["desktop"]]
    owner = (args.owner or os.environ.get("GITHUB_REPOSITORY_OWNER")
             or git_owner() or "local").lower()

    kind = drv.get("kind", "none")
    if m.get("cuda") and kind != "nvidia":
        fail(f"{name}: cuda only applies to an nvidia driver")

    pkgs = list(drv.get("packages", []))
    if m.get("cuda") and drv.get("cuda_package"):
        pkgs.append(drv["cuda_package"])

    out = {
        "MACHINE": name,
        "OWNER": owner,
        "IMAGE": f"ghcr.io/{owner}/{m['image']}",
        "DESKTOP": m["desktop"],
        "DESKTOP_GROUPS": " ".join("@" + g for g in desk["groups"]),
        "DESKTOP_REMOVE": " ".join(desk.get("remove", [])),
        "DRIVER": m["driver"],
        "DRIVER_KIND": kind,
        "DRIVER_AKMOD": drv.get("akmod", ""),
        "DRIVER_PKGS": " ".join(pkgs),
        "DRIVER_FIRMWARE": drv.get("firmware", "keep"),
        "DRIVER_CLOSED": "1" if drv.get("require_closed") else "0",
    }
    for k, v in out.items():
        print(f"{k}={shlex.quote(v)}")


if __name__ == "__main__":
    main()
