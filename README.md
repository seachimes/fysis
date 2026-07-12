# repo-insight

Static analysis CLI that extracts decision-grade insight from a git repository.

## What it reports

- **Risk** — files that are hot, knowledge-siloed, and large at once
- **Hotspots** — recency-weighted change frequency (90-day half-life)
- **Ownership** — per-file owners, knowledge silos, repository bus factor
- **Coupling** — file pairs that habitually change together
- **AI readability** — 0-100 score: long-file ratio, dir depth, README/agent docs
- **Team** — directory leads, active authors, collaboration pairs

## Usage

    zig build run -- <repo_path> [--since 2025-01-01] [--top 10] [--json]

Requires Zig 0.16.0 and the `git` CLI.

## Development

    zig build test
