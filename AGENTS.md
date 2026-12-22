# AGENTS.md — published store

This repository ships the app packages only. The maintainer workspace that contains this checkout holds the audit runbook, pin inventory, lessons and security ledger under `docs/`, `reports/` and `tools/`. Paths to those in comments or in `SECURITY.md` point there, not here.

Rules for a change in this repository:

- One logical change per commit, `type: message`; the log must read like a changelog.
- Images stay digest-pinned: no `latest`, no `privileged`, no Docker socket, no host network.
- Only declared ports are published. Secrets stay out of tracked files.
- Bump the image tag in the build workflow and `version` in the manifest in the same change, with user-facing `releaseNotes`.
- Read `SECURITY.md` before reporting or fixing anything that touches security.
