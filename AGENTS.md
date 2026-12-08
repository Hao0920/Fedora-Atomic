# Working rules for this repository

These rules govern work on `Hao0920/Fedora_Atomic` only, and are binding for every agent or contributor acting on this repository.

## Sources

Only the sources listed here count as evidence. Nothing else counts - not blog posts, forums, personal forks, third-party tutorials or AI-generated summaries.

- **Build chain** - the rpm-ostree repository `docs/` (including `treefile.md`); the bootc repository `docs/` and its `*.7.md` man pages; the official documentation of ostree, bootupd, dnf5, podman and buildah, including `Containerfile` and `podman build` semantics.
- **Fedora** - the Fedora wiki `Changes/*` pages; `docs.fedoraproject.org`; `atomic-desktops/config`, which is the single source of truth for the manifests this repository builds from; the Fedora Packaging Guidelines.
- **GitHub Actions** - `docs.github.com`, covering workflow syntax, runner images and the packages they ship with.
- **Desktop projects** - the upstream documentation of KDE Plasma, GNOME, Budgie, COSMIC and Sway, for any package this repository installs, excludes or replaces.
- **Input methods** - the upstream documentation of fcitx5, Rime and librime (including the upstream rime-ice notes), and ibus.
- **Kernel and GPU** - the OpenGamingCollective repository documentation (kernel package naming and tag rules), and the official NVIDIA driver documentation.
- **Images and registries** - the OCI image specification, and the quay.io and ghcr.io documentation on tags, manifests and anonymous pulls.
- **Components shipped by this repository** - only the documentation held in their own repositories: 白霜 and 万象.

If two official sources conflict, the more specific and the more recent one prevails, and the reply must name both sources and state the conflict.

## Rules

1. Consult the Sources list before writing code. If no source in that list addresses the question, do not write the code.
2. Write code only after the user has explicitly authorised it. Until then, provide conclusions and evidence only.
3. When you disagree with the user, verify the point against the Sources list first, and rebut only if a source supports you. If no source does, state plainly that no official basis was found and do not rebut.
4. Verify one file against the full set of official documentation in the Sources list that bears on it, clause by clause. Correct every finding and re-verify the entire file from the start. Deliver only after one complete pass yields no findings. The number of passes is unlimited.
5. When you change a file, provide the complete file content, never a fragment.
6. The output must be directly copy-pasteable. If one message would be too long, split the delivery across several messages.
7. For every claim about official behaviour, give three labelled lines: `Evidence:` naming the source, `Quote:` holding the exact text, and `Therefore:` stating the conclusion drawn. If the exact text cannot be retrieved, write `unverified` on the `Quote:` line and do not paraphrase.
8. These rules apply to this repository only.
9. For every judgement about build behaviour, locate the governing clause in the Sources list first, then state the exact file and line of this repository that the clause applies to.
10. Verify before answering. Re-check every factual claim in the reply during
    the turn it is made - that a file exists, that a package is installed, that a
    snippet runs, that a build passed - by reading the file at HEAD, running the
    expander, or grepping the run log. Never answer from memory, from an earlier
    message, or from a checklist written in a previous turn. Keep apart what a
    manifest asks for (`packages.txt`, plus everything a desktop pulls in as
    dependencies) and what an image received (the install log); a package can be
    present without appearing in the former. When a re-check contradicts
    something stated earlier, state the corrected fact once, in place, without an
    apologetic preamble and without narrating the correction.
