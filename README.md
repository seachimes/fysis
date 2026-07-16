# fysis

Static analysis CLI that extracts decision-grade insight from a git repository.

The name is a Nordic transliteration of φύσις (*physis*) — nature as it grows.
A git history is a record of how a codebase actually grew; `fysis` reads the
growth rings: who owns what, where the hot growth plates are, and what that
means for risk.

## What it reports

- **Risk** — current files ranked by hotspot score, ownership concentration, and size
- **Hotspots** — recency-weighted change frequency (90-day half-life)
- **Ownership** — primary owners, knowledge silos, repository bus factor
- **Coupling** — file pairs that habitually change together
- **AI readability** — 0-100 score: long-file ratio, dir depth, README/agent docs
- **Team** — directory leads, active authors, collaboration pairs

## Install

### Script (Linux / macOS)

    curl -fsSL https://raw.githubusercontent.com/seachimes/fysis/main/install.sh | sh

Downloads the latest release binary (checksum-verified) into `~/.local/bin`.
Override the destination with `FYSIS_INSTALL_DIR`, pin a version with
`FYSIS_VERSION=0.1.0`.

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

`--top` limits rows in each text section. JSON output always contains the
complete result so downstream tools do not lose data implicitly.

## Metric details

- **Risk** is a continuous 0-1 score. It multiplies normalized hotspot score
  by weighted ownership concentration and current file size; it is not a
  threshold requiring a file to be a silo or exceed a fixed size.
- **Ownership** weights each change by added lines plus one. A knowledge silo
  has at least 75% owner share and at least three changes.
- **Coupling** requires at least three co-changes and 60% confidence. Commits
  touching more than 30 files are treated as bulk changes and ignored.
- **Hotspots**, **Ownership**, **Coupling**, and **Team** analyze matching git
  history and may include deleted files. **AI readability** and **Risk** use
  files in the current working tree.
- Excluded paths are removed before metrics are computed. A commit with no
  remaining paths does not contribute to author or activity counts.
- GitHub-style authors ending in `[bot]` are ignored when human contributors
  exist at the same scope. Bot-only files, directories, and repositories keep
  their bot ownership instead of becoming unowned.
- Text output summarizes primary owners and silos. JSON includes complete
  per-file ownership data and all unrounded metric values.

## Known limitations

- Author identity is keyed by exact author email, but reports display the git
  author name. One person using several addresses is counted several times;
  different people with the same name may look identical in output.
- Paths with non-ASCII characters are shown as git's C-quoted form unless
  `core.quotepath=false` is set in git config.
- Rename tracking applies from the rename commit onward; history under the
  old path stays attributed to the old path.
- Binary files and files larger than 4 MB are excluded from the structure
  and risk metrics.

## Development

    zig build test

## License

MIT. See [LICENSE](LICENSE).
