# CLI Pulse Merge And Publish Rules

- **"Merge it"** (also "直接 merge 到 main"): push the task branch to `origin`,
  open a pull request, wait for a green `gate`, and squash-merge it on GitHub.
  Do not merge locally and push `main`: that skips CI. Branches and CI:
  `BRANCHING.md`, and "What CI runs" in `AGENTS.md`.
- **Merging publishes nothing to users.** A release, the website, the stores, the
  Homebrew tap and `latest.json` are steps of their own, each only when asked
  for: see the "Releasing …" sections and "The website" in `AGENTS.md`.
- **Everything here is public already.** Internal documents never go into this
  repository: "Repository Visibility Rule" in `AGENTS.md`.
