# CLI Pulse Bar Agent Note

This directory contains the active app codebase.

Before making changes here, read `AGENTS.md`, `README.md` and `BRANCHING.md` at
the root of the repository. The repository is public, despite its name: no
secrets and no internal documents, in code, commit messages or pull requests.

Validate shared code with this, from the root of the repository, and see "Remote
Control" in `AGENTS.md` for the second pass that `DEVID_BUILD` code needs:

```bash
swift test --package-path "CLI Pulse Bar/CLIPulseCore"
```
