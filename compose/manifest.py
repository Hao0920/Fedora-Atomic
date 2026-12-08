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

Semantics mirrored from rpm-ostree's treefile reference
(docs/treefile.md), section `postprocess`:
  - `postprocess` scripts in a manifest run after those in any manifest it
    includes
  - when several manifests are included, the ones listed later run first
so the executed order is the reverse of the include order. `packages` and
`exclude-packages` are sets and simply append; scalar fields stay with the
deeper (including) file. `conditional-include` and `arch-include` are expanded
in place, and an `if` may carry a list of conditions, all of which must hold.

`add-files` is mirrored: each entry is [source, destination], the source resolved
relative to the manifest that names it (docs/treefile.md, "the source file must
be in the same directory as the treefile"), and the file is laid into the image
before postprocess runs, which is the order the official lists rely on - kinoite
adds /etc/xdg/PlasmaDiscoverUpdates this way and then only chmods it in post.

Not mirrored, because they are compose-only bookkeeping and have no meaning in
a container build: `check-passwd`/`check-groups` (rpm-ostree prunes the passwd
and group files and lets systemd-sysusers recreate users at boot; a container
build keeps whatever rpm wrote), `ignore-removed-users/groups`, `ref`,
`automatic-version-prefix`, `mutate-os-release`, `container-cmd`. `etc-group-members`
and `default_target` are applied, because both are observable at runtime.

Usage:
  manifest.py --config <dir> --variant kinoite --release 45 --out compose/build
"""

import argparse
import json
import os
import re
import shutil
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    print("error: PyYAML is required (python3-pyyaml / pip install pyyaml)", file=sys.stderr)
    sys.exit(1)

# Configurations that must be in place before dnf runs: dnf itself, the kernel
# install layout (so kernel packages land in /usr/lib/modules/<kver> and not in
# /boot, which bootc images must not carry), and the composefs/sysroot
# declarations. Everything else runs after the transaction, in the order the
# reference defines. bootupd belongs to that second group: its snippet ends in
# `semanage permissive --noreload --add bootupd_t`, and `semanage` comes from
# policycoreutils-python-utils, which the official package list installs and the
# base image does not carry.
PRE_SOURCES = {"kernel-install", "dnf5", "composefs", "sysroot-ro"}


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
    """Evaluate the expression language used by conditional-include.

    The reference allows `==`, `!=`, `<`, `<=`, `>`, `>=` against a string, a
    number or a boolean, joined by `and`/`or`, and it allows a list of conditions
    of which all must hold. Anything outside that subset fails loudly instead of
    silently including or dropping a manifest.
    """
    # A condition may also be a list, in which case every entry has to hold;
    # that is the documented form for several variables in one entry.
    if isinstance(expr, list):
        return all(eval_condition(item, variables) for item in expr)

    text = str(expr).strip()

    def number(value):
        try:
            return float(value)
        except (TypeError, ValueError):
            return None

    def atom(word):
        word = word.strip()
        if word in ("true", "True"):
            return True
        if word in ("false", "False"):
            return False
        m = re.fullmatch(r'([A-Za-z_][\w-]*)\s*(==|!=|<=|>=|<|>)\s*("([^"]*)"|[\w.:+-]+)', word)
        if not m:
            fail(f"cannot evaluate condition: {expr!r}")
        name, op = m.group(1), m.group(2)
        rhs = m.group(4) if m.group(4) is not None else m.group(3)
        if name not in variables:
            fail(f"condition references unknown variable {name!r} in {expr!r}")
        lhs = variables[name]
        if op in ("<", "<=", ">", ">="):
            left, right = number(lhs), number(rhs)
            if left is None or right is None:
                fail(f"cannot compare {name}={lhs!r} with {rhs!r}: not numeric")
            return {"<": left < right, "<=": left <= right,
                    ">": left > right, ">=": left >= right}[op]
        equal = bare(lhs) == rhs
        return equal if op == "==" else not equal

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
    """Package and file accumulators; postprocess order is returned separately."""

    def __init__(self, root=""):
        self.root = root
        self.packages = []
        self.exclude = []
        self.repos = []
        self.groups = []
        self.default_target = None
        self.files = []         # every manifest file visited, for the log
        self.add_files = []     # (absolute source path, destination) pairs


def expand(path, variables, stack, node):
    """Merge one manifest and everything it includes.

    Returns this manifest's own postprocess block, already ordered the way the
    reference defines it: scripts of included manifests first, and among several
    included manifests the one listed last runs first. The caller prepends the
    blocks of the manifests it includes, so the resulting list is in execution
    order.
    """
    if path in stack:
        fail(f"include loop: {' -> '.join(stack + [path])}")
    if not os.path.exists(path):
        fail(f"include not found: {path}")
    data = load(path)
    node.files.append(os.path.relpath(path, node.root) if node.root else os.path.basename(path))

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
    base = os.path.dirname(path)

    def block_of(item, label):
        """Resolve one include entry to a postprocess block."""
        if isinstance(item, str):
            return expand(os.path.join(base, item), own_vars, stack + [path], node)
        if isinstance(item, dict):
            # An inline treefile: its own postprocess comes after whatever it
            # includes, exactly like a manifest of its own.
            inner = []
            for sub in as_list(item.get("include")):
                inner.append(block_of(sub, label))
            out = []
            for child in reversed(inner):
                out += child
            attach(item)
            for text in as_list(item.get("postprocess")):
                if text:
                    out.append((label, str(text)))
            return out
        fail(f"{path}: unsupported include entry {item!r}")

    def attach(block, here=None):
        node.packages += as_list(block.get("packages"))
        node.packages += as_list(block.get(f"packages-{arch}"))
        node.exclude += as_list(block.get("exclude-packages"))
        node.repos += as_list(block.get("repos"))
        for group in as_list(block.get("etc-group-members")):
            if group and group not in node.groups:
                node.groups.append(group)
        if block.get("default_target"):
            node.default_target = block["default_target"]
        if here:
            # add-files sources are relative to this manifest's own directory
            # (docs/treefile.md), not to the include chain root.
            for entry in as_list(block.get("add-files")):
                if not isinstance(entry, list) or len(entry) != 2:
                    fail(f"{path}: malformed add-files entry {entry!r}")
                src, dest = str(entry[0]), str(entry[1])
                node.add_files.append((os.path.normpath(os.path.join(here, src)), dest))

    subs = []
    for item in as_list(data.get("include")):
        subs.append(block_of(item, stem))
    for item in as_list((data.get("arch-include") or {}).get(arch)):
        subs.append(block_of(item, stem))
    for entry in as_list(data.get("conditional-include")):
        if not isinstance(entry, dict) or "if" not in entry:
            fail(f"{path}: malformed conditional-include entry")
        if eval_condition(entry["if"], own_vars):
            for item in as_list(entry.get("include")):
                subs.append(block_of(item, stem))

    # This file's own keys, after everything it included.
    attach(data, base)

    out = []
    for child in reversed(subs):
        out += child
    for text in as_list(data.get("postprocess")):
        if text:
            out.append((stem, str(text)))
    return out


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

    node = Node(os.path.abspath(args.config))
    postprocess = expand(root, variables, [], node)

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
    repos = unique(node.repos)
    delta = unique(delta_packages)

    overlap = sorted(set(delta) & set(exclude))
    if overlap:
        fail(
            "these packages are both installed and excluded: "
            + ", ".join(overlap)
            + " (rpm-ostree treats that as a fatal error; a dnf build would "
              "silently drop them)"
        )

    # The reference calls a name that is both a manifest package and an excluded
    # one a fatal error. The official lists install the eight ibus engines this
    # repo excludes and do not name `ibus` itself, so the overlap is those eight;
    # failing here would make the build impossible. Instead the overlapping names
    # are dropped from the install list, which yields exactly the package set the
    # reference describes, and meta.json records them under dropped_by_exclude.
    # dnf5 also refuses an explicit install argument that its own --exclude
    # covers, so the list has to be cleaned anyway.
    grabbed = sorted(set(packages) & set(exclude))
    packages = [name for name in packages if name not in set(exclude)]

    os.makedirs(args.out, exist_ok=True)
    for sub in ("pre", "post", "files"):
        directory = os.path.join(args.out, sub)
        os.makedirs(directory, exist_ok=True)
        for name in os.listdir(directory):
            os.unlink(os.path.join(directory, name))

    # add-files: the manifest points at files that live beside it in the config
    # repository; copy each one into the build context and record the map, which
    # the Containerfile replays into the image before postprocess runs.
    add_files = []
    source_by_name = {}
    for src, dest in node.add_files:
        if not os.path.isfile(src):
            fail(f"add-files source is not a file: {src}")
        name = os.path.basename(src)
        if name in source_by_name and source_by_name[name] != src:
            fail(f"add-files name collision on {name}: {source_by_name[name]} and {src}")
        source_by_name[name] = src
        shutil.copyfile(src, os.path.join(args.out, "files", name))
        add_files.append((name, dest))
    if not add_files:
        # One placeholder so the COPY in the Containerfile always has a source.
        open(os.path.join(args.out, "files", ".keep"), "w").close()

    def write(name, lines):
        with open(os.path.join(args.out, name), "w", encoding="utf-8") as handle:
            for line in lines:
                handle.write(f"{line}\n")

    write("packages.txt", packages)
    write("delta-packages.txt", delta)
    write("exclude.txt", exclude)
    write("repos.txt", repos)
    write("groups.txt", node.groups)
    write("add-files.txt", [f"{name}\t{dest}" for name, dest in add_files])

    default_target = node.default_target or "graphical.target"
    write("default-target.txt", [default_target])

    counted = {"pre": 0, "post": 0}
    for source, text in postprocess:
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
                "repos": repos,
                "add_files": [{"source": n, "destination": d} for n, d in add_files],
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
        f"repos={','.join(repos) or '(all enabled)'}, "
        f"postprocess pre={counted['pre']} post={counted['post']}, "
        f"add-files={len(add_files)}, "
        f"target={default_target}, files={len(node.files)}",
        file=sys.stderr,
    )


if __name__ == "__main__":
    main()
