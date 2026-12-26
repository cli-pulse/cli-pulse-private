# CLI Pulse Branching Guide

`cli-pulse-private` (`origin`) is **PUBLIC**, despite its name: every branch,
commit message and pull request in it can be read by anyone. Internal material
goes to `cli-pulse-internal`. See "Repository Visibility Rule" in `AGENTS.md`.

## The rules

- Never work on `main`, and never push to it. A change reaches it through a pull
  request with a green `gate`.
- One branch per task, started from the current `origin/main` and named after the
  task. Keep one topic per branch; when in doubt, start a new one.
- Stay on the branch you are on only to continue the same task. Say which branch
  you chose, and why.
- Several people and agents work here at once. Use a worktree of your own, and
  never switch the branch of a checkout that someone else is using.
- Website, privacy and terms pages are in another repository, `cli-pulse/cli-pulse`.
  Never push a branch of this one there.

```bash
git fetch origin
git worktree add -b <task-name> <folder> origin/main
```

## Getting CI for a branch

Open a **draft pull request**. Pushing a branch alone starts no Swift CI and no
Repo Hygiene. Mark it ready when it is meant to be merged: that starts the full
set of macOS jobs. What runs when is in "What CI runs" in `AGENTS.md`.

## Releases and hotfixes

- **A release** has a branch for the version numbers, the release notes and the
  store texts, merged into `main` like any other. No features in it. Steps and
  checklists do not go into `docs/release-notes/`.
- **A hotfix**, when `main` already holds work that is not ready to ship: make
  `release-X.Y.x` from the commit that shipped, and build from it.
  1. Fix it on `main` first, by pull request.
  2. Bring the squash commit to `release-X.Y.x` with a second pull request
     (`git cherry-pick`). It gets the same CI.
  3. Put the new version numbers and release notes on both, so that `main` never
     falls behind what shipped.
