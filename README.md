# fysis

Static analysis CLI that extracts decision-grade insight from a git repository.

The name is a Nordic transliteration of φύσις (*physis*) — nature as it grows.
A git history is a record of how a codebase actually grew; `fysis` reads the
growth rings: who owns what, where the hot growth plates are, and what that
means for risk.

## What it reports

- **Risk** — files that are hot, knowledge-siloed, and large at once
- **Hotspots** — recency-weighted change frequency (90-day half-life)
- **Ownership** — per-file owners, knowledge silos, repository bus factor
- **Coupling** — file pairs that habitually change together
- **AI readability** — 0-100 score: long-file ratio, dir depth, README/agent docs
- **Team** — directory leads, active authors, collaboration pairs

## Install

### Script (Linux / macOS)

    curl -fsSL https://raw.githubusercontent.com/seachimes/fysis/main/install.sh | sh

Downloads the latest release binary (checksum-verified) into `~/.local/bin`.
Override the destination with `FYSIS_INSTALL_DIR`, pin a version with
`FYSIS_VERSION=0.1.0`. While this repository is private the one-liner needs
authentication — use `gh release download` instead until it goes public.

### From source

    zig build -Doptimize=ReleaseSafe
    cp zig-out/bin/fysis ~/.local/bin/   # or anywhere on PATH

Requires Zig 0.16.0 to build. The `git` CLI is required at runtime.

## Usage

    fysis [repo_path] [--since 2025-01-01] [--top 10] [--json]
          [--exclude <glob>] [--no-default-excludes]

Lockfiles (Cargo.lock, package-lock.json, yarn.lock, go.sum, ...) are
excluded from all metrics by default — they are generated churn, not
knowledge. Disable with `--no-default-excludes`. Add your own exclusions
with repeatable `--exclude` globs: `*` is the only wildcard, and a pattern
without `/` matches file names at any depth (`--exclude 'CHANGELOG*'`,
`--exclude 'dist/*'`).

`repo_path` may be any directory inside a repository; analysis always runs
against the repository toplevel. During development, `zig build run -- <args>`
works too.

## Known limitations

- Author identity is the exact author email; one person committing under
  several addresses is counted as several authors (silos are under-reported).
- Paths with non-ASCII characters are shown as git's C-quoted form unless
  `core.quotepath=false` is set in git config.
- Rename tracking applies from the rename commit onward; history under the
  old path stays attributed to the old path.
- Binary files and files larger than 4 MB are excluded from the structure
  and risk metrics.

## Development

    zig build test
