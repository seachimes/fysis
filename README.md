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
- **Structure** — file size distribution, path depth, README and agent docs
- **Team** — directory leads, active authors, collaboration pairs

## Install

### Script (Linux / macOS)

    curl -fsSL https://raw.githubusercontent.com/seachimes/fysis/main/install.sh | sh

Downloads the latest release binary (checksum-verified) into `~/.local/bin`.
Override the destination with `FYSIS_INSTALL_DIR`, pin a version with
`FYSIS_VERSION=0.3.2`.

### From source

    zig build -Doptimize=ReleaseSafe
    cp zig-out/bin/fysis ~/.local/bin/   # or anywhere on PATH

Requires Zig 0.16.0 to build. The `git` CLI is required at runtime.

## Usage

    fysis [repo_path] [-f text|markdown|json] [-o <path>]
          [--top 10 | --all] [--since 2025-01-01]
          [-x <glob>] [--include-deleted] [--no-default-excludes] [--quiet]

Lockfiles (Cargo.lock, package-lock.json, yarn.lock, go.sum, ...) are
excluded from all metrics by default — they are generated churn, not
knowledge. Disable with `--no-default-excludes`. Add your own exclusions
with repeatable `-x/--exclude` globs: `*` is the only wildcard, and a pattern
without `/` matches a file or directory name at any depth (`-x .claude`,
`-x 'CHANGELOG*'`, `-x 'dist/*'`).

`repo_path` may be any directory inside a repository; analysis always runs
against the repository toplevel. During development, `zig build run -- <args>`
works too.

Interactive terminals show elapsed analysis time on stderr. The status is
automatically hidden for pipes and CI, and can be disabled with `-q/--quiet`.

Structure and Risk scan files currently tracked by Git. Untracked and ignored
files are not included. A file that remains tracked is still analyzed even if a
matching rule is later added to `.gitignore`.

Text is written to stdout by default. Select Markdown or JSON with
`-f/--format`; `--json` remains an alias for `--format json`. Use `-o/--output`
to write to a file. When the output path is an existing directory, fysis uses
`<repo>-fysis-report.txt`, `.md`, or `.json` as the file name. `-o -` explicitly
selects stdout.

Every format shows up to 10 rows per variable-length section by default. Change
the limit with `--top`, or use `-a/--all` for the complete result. JSON includes
`meta.row_limit`, `meta.complete`, and full collection counts in `meta.totals`,
so consumers can detect truncation without guessing.

    fysis . -f markdown -o .
    fysis . -f json --all -o report.json
    fysis . -x .claude -x .agents
    fysis . --include-deleted

## Metric details

- **Risk** is a continuous 0-1 score. It multiplies normalized hotspot score
  by weighted ownership concentration and current file size; it is not a
  threshold requiring a file to be a silo or exceed a fixed size.
- **Ownership** weights each change by added lines plus one. A knowledge silo
  has at least 75% owner share and at least three changes.
- **Coupling** requires at least three co-changes and 60% confidence. Commits
  touching more than 30 files are treated as bulk changes and ignored.
- All metrics analyze files currently tracked by Git by default. Use
  `--include-deleted` to include deleted and renamed paths in **Hotspots**,
  **Ownership**, **Coupling**, and **Team**. **Structure** and **Risk** always use
  current files. Use `-x/--exclude` to remove matching paths from every metric.
- Excluded paths are removed before metrics are computed. A commit with no
  remaining paths does not contribute to author or activity counts.
- GitHub-style authors ending in `[bot]` are ignored when human contributors
  exist at the same scope. Bot-only files, directories, and repositories keep
  their bot ownership instead of becoming unowned.
- Text and Markdown summarize primary owners and silos. JSON includes per-file
  ownership data and unrounded metric values, subject to the same row limit as
  other formats.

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
