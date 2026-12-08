#!/usr/bin/env python3
"""Expand an official Atomic Desktops manifest into dnf instructions.

This is the piece that lets the desktop be built with a container-native flow
(FROM fedora-bootc + dnf + postprocess) instead of `rpm-ostree compose image`.
Fedora's own plan for F46 is to build the Atomic Desktops bootable containers
exactly that way - "Build Atomic Desktops bootable container images with
Konflux", Targeted release Fedora 46: "While we have been building bootable
container image for the Atomic Desktops for a while using the `rpm-ostree
compose` flow ... those images never reached a feature complete state. We now
want to ... start building those images in Konflux using a full container
native build flow."

That flow needs the manifest read at build time: the package list, the
exclusions and the postprocess snippets are not hand-copied here, they are
taken from the official repository for the branch being built. Nothing in this
script rewrites official content; it only resolves what the manifest says.

Semantics mirrored from rpm-ostree's treefile merge
(rust/src/treefile.rs):
  - `include` is resolved depth first, children before the including file
  - vector fields (`packages`, `exclude-packages`, `postprocess`) append
  - scalar fields stay with the deeper (including) file
  - `conditional-include` and `arch-include` are expanded in place

Not mirrored, because they are compose-only bookkeeping and have no meaning in
a container build: `check-passwd`/`check-groups` (rpm-ostree prunes the passwd
and group files and lets systemd-sysusers recreate users at boot; a container
build keeps whatever rpm wrote), `ignore-removed-users/groups`, `ref`,
`automatic-version-prefix`, `container-cmd`. `etc-group-members` and
`default_target` are applied, because both are observable at runtime.

Usage:
  manifest.py --config <dir> --variant kinoite --release 45 --out compose/build
"""

import argparse
import os
import re
import sys
import json

try:
    import yaml
except ImportError:  # pragma: no cover
    print("error: PyYAML is required (python3-pyyaml / pip install pyyaml)", file=sys.stderr)
    sys.exit(1)

# Configurations that must be in place before dnf runs: dnf itself, the kernel
# install layout (so kernel packages land in /usr/lib/modules/<kver> and not in
# /boot, which bootc images must not carry), and the composefs/sysroot
# declarations.
PRE_SOURCES = {"kernel-install", "dnf5", "composefs", "sysroot-ro", "bootupd"}


def fail(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def load(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = yaml.safe_load(handle)
    except OSError as exc:
        fail(f"cannot read {path}: {exc}")
    except yaml.YAMLError as exc:
        fail(f"{path}: {exc}")
    if data is None:
        return {}
    if not isinstance(data, dict):
        fail(f"{path}: expected a mapping at the top level")
    return data


def as_list(value):
    if value is None:
        return []
    if isinstance(value, list):
        return value
    return [value]


def bare(value):
    """Render a manifest value as a comparable string."""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def eval_condition(expr, variables):
    """Evaluate the small expression language used by conditional-include.

    Upstream only writes forms like `distro == "fedora"`,
    `bootable_container == true` and the negation, joined by `and`/`or`. A
    parser for that subset is enough, and anything else fails loudly instead of
    silently including or dropping a manifest.
    """
    text = str(expr).strip()

    def atom(word):
        word = word.strip()
        if word in ("true", "True"):
            return True
        if word in ("false", "False"):
            return False
        m = re.fullmatch(r'([A-Za-z_][\w-]*)\s*(==|!=)\s*"([^"]*)"', word)
        if not m:
            m = re.fullmatch(r"([A-Za-z_][\w-]*)\s*(==|!=)\s*([\w.:+-]+)", word)
        if not m:
            fail(f"cannot evaluate condition: {expr!r}")
        name, op, rhs = m.group(1), m.group(2), m.group(3)
        if name not in variables:
            fail(f"condition references unknown variable {name!r} in {expr!r}")
        lhs = bare(variables[name])
        return lhs == rhs if op == "==" else lhs != rhs

    # Split on and/or without touching quoted strings.
    # A whitespace boundary is required: without it the "or" inside a value
    # such as "fedora" would split the expression.
    tokens = re.split(r'\s+(and|or)\s+', text)
    values = [atom(tokens[i]) for i in range(0, len(tokens), 2)]
    ops = [tokens[i] for i in range(1, len(tokens), 2)]
    result = values[0]
    for op, value in zip(ops, values[1:]):
        result = (result and value) if op == "and" else (result or value)
    return result


class Node:
    """Accumulated manifest content, in merge order."""

    def __init__(self):
        self.packages = []
        self.exclude = []
        self.postprocess = []   # (source stem, text)
        self.groups = []
        self.default_target = None
        self.files = []         # every manifest file visited, for the log

    def merge(self, other):
        self.packages += other.packages
        self.exclude += other.exclude
        self.postprocess += other.postprocess
        for group in other.groups:
            if group not in self.groups:
                self.groups.append(group)
        if other.default_target:
            self.default_target = other.default_target
        self.files += other.files


def expand(path, variables, stack, node):
    if path in stack:
        fail(f"include loop: {' -> '.join(stack + [path])}")
    if not os.path.exists(path):
        fail(f"include not found: {path}")
    data = load(path)
    node.files.append(os.path.basename(path))

    own_vars = dict(variables)
    for key, value in (data.get("variables") or {}).items():
        # releasever is the one variable the build decides, not the manifest:
        # building the f45 branch with a manifest that still says 46 must not
        # pull 46 packages into a 45 base.
        if key == "releasever":
            continue
        own_vars[key] = value

    arch = bare(own_vars.get("basearch", ""))
    stem = os.path.splitext(os.path.basename(path))[0]

    def walk(items):
        for item in items:
            if isinstance(item, str):
                child = os.path.join(os.path.dirname(path), item)
                expand(child, own_vars, stack + [path], node)
            elif isinstance(item, dict):
                # An inline include may itself carry include:, as fedora.yaml's
                # conditional blocks do not, but other manifests might.
                if "include" in item:
                    walk(as_list(item["include"]))
                absorb(item, stem)
            else:
                fail(f"{path}: unsupported include entry {item!r}")

    def absorb(block, source):
        node.packages += as_list(block.get("packages"))
        node.packages += as_list(block.get(f"packages-{arch}"))
        node.exclude += as_list(block.get("exclude-packages"))
        for text in as_list(block.get("postprocess")):
            if text:
                node.postprocess.append((source, str(text)))
        for group in as_list(block.get("etc-group-members")):
            if group and group not in node.groups:
                node.groups.append(group)
        if block.get("default_target"):
            node.default_target = block["default_target"]

    # 1 - include, depth first, in the order the file lists them
    walk(as_list(data.get("include")))

    # 2 - arch-include
    walk(as_list((data.get("arch-include") or {}).get(arch)))

    # 3 - conditional-include
    for entry in as_list(data.get("conditional-include")):
        if not isinstance(entry, dict) or "if" not in entry:
            fail(f"{path}: malformed conditional-include entry")
        if eval_condition(entry["if"], own_vars):
            walk(as_list(entry.get("include")))

    # 4 - this file's own keys, after everything it included
    absorb(data, stem)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True, help="cloned official config repository")
    parser.add_argument("--variant", required=True, help="kinoite, silverblue, sway-atomic, ...")
    parser.add_argument("--release", required=True, help="Fedora release number, e.g. 45")
    parser.add_argument("--out", required=True, help="output directory")
    parser.add_argument("--patch", default="", help="our delta manifest (packages + exclude-packages)")
    args = parser.parse_args()

    basearch = os.uname().machine
    if basearch == "amd64":
        basearch = "x86_64"

    variables = {
        "distro": "fedora",
        "bootable_container": True,
        "releasever": str(args.release),
        "releasever_ref": str(args.release),
        "basearch": basearch,
        "arch": basearch,
        "variant": args.variant,
    }

    root = os.path.join(args.config, f"{args.variant}.yaml")
    if not os.path.exists(root):
        fail(f"{root} is not in this branch of the config repository")

    node = Node()
    expand(root, variables, [], node)

    # Our delta: what this repository adds or keeps out. The file is a plain
    # list, read the same way the official exclusion list is.
    delta_packages = []
    if args.patch:
        patch = load(args.patch)
        delta_packages = [str(p) for p in as_list(patch.get("packages"))]
        node.exclude += [str(p) for p in as_list(patch.get("exclude-packages"))]

    # Deduplicate, keep order.
    def unique(items):
        seen = set()
        out = []
        for item in items:
            if item not in seen:
                seen.add(item)
                out.append(item)
        return out

    packages = unique(node.packages)
    exclude = unique(node.exclude)
    delta = unique(delta_packages)

    overlap = sorted(set(delta) & set(exclude))
    if overlap:
        fail(
            "these packages are both installed and excluded: "
            + ", ".join(overlap)
            + " (rpm-ostree treats that as a fatal error; a dnf build would "
              "silently drop them)"
        )

    # A package named in both `packages` and `exclude-packages` is excluded in
    # rpm-ostree: the exclusion wins, silently. dnf5 does not treat that same
    # combination the same way from the command line, so the overlap is taken
    # out of the install list here. Same resulting package set, one less thing
    # that can make the transaction fail.
    grabbed = sorted(set(packages) & set(exclude))
    packages = [name for name in packages if name not in set(exclude)]

    os.makedirs(args.out, exist_ok=True)
    for sub in ("pre", "post"):
        directory = os.path.join(args.out, sub)
        os.makedirs(directory, exist_ok=True)
        for name in os.listdir(directory):
            os.unlink(os.path.join(directory, name))

    def write(name, lines):
        with open(os.path.join(args.out, name), "w", encoding="utf-8") as handle:
            for line in lines:
                handle.write(f"{line}\n")

    write("packages.txt", packages)
    write("delta-packages.txt", delta)
    write("exclude.txt", exclude)
    write("groups.txt", node.groups)

    default_target = node.default_target or "graphical.target"
    write("default-target.txt", [default_target])

    counted = {"pre": 0, "post": 0}
    for source, text in node.postprocess:
        stage = "pre" if source in PRE_SOURCES else "post"
        counted[stage] += 1
        name = f"{counted[stage]:03d}-{source}.sh"
        with open(os.path.join(args.out, stage, name), "w", encoding="utf-8") as handle:
            handle.write(text if text.endswith("\n") else text + "\n")

    with open(os.path.join(args.out, "meta.json"), "w", encoding="utf-8") as handle:
        json.dump(
            {
                "variant": args.variant,
                "release": str(args.release),
                "basearch": basearch,
                "default_target": default_target,
                "groups": node.groups,
                "packages": len(packages),
                "excluded": len(exclude),
                "delta": len(delta),
                "postprocess": counted,
                "manifest_files": node.files,
                "dropped_by_exclude": grabbed,
            },
            handle,
            indent=2,
            sort_keys=True,
        )

    print(
        f"{args.variant}: {len(packages)} packages, {len(exclude)} excluded "
        f"({len(grabbed)} of them named in packages), {len(delta)} delta, "
        f"postprocess pre={counted['pre']} post={counted['post']}, "
        f"target={default_target}, files={len(node.files)}",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()

