# fysis

Static analysis CLI that extracts decision-grade insight from a git repository.

The name is a Nordic transliteration of φύσις (*physis*) — nature as it grows.
A git history is a record of how a codebase actually grew; `fysis` reads the
growth rings: who owns what, where the hot growth plates are, and what that
means for risk.

## What it reports

- **Relative risk priority** — current files ranked by hotness, ownership concentration, and size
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
`FYSIS_VERSION=0.6.0`.

### From source

    zig build -Doptimize=ReleaseSafe
    cp zig-out/bin/fysis ~/.local/bin/   # or anywhere on PATH

Requires Zig 0.16.0 to build. The `git` CLI is required at runtime.

### Update

    fysis update

Self-update is available for copies installed by the script above. It downloads
the matching binary from the latest stable GitHub Release, verifies its
published SHA-256 digest and version, then replaces the current executable
atomically. Package-manager and source installations must be updated by their
original installation method.

## Usage

    fysis [repo_path] [-f text|markdown|json] [-o <path>]
          [--top 10 | --all] [--since 2025-01-01]
          [-x <glob>] [--ownership-weight lines|changes]
          [--include-deleted] [--no-default-excludes] [--quiet]

Lockfiles (Cargo.lock, package-lock.json, yarn.lock, go.sum, ...) are
excluded from all metrics by default — they are generated churn, not
knowledge. Disable with `--no-default-excludes`. Add your own exclusions
with repeatable `-x/--exclude` globs: `*` is the only wildcard, and a pattern
without `/` matches a file or directory name at any depth (`-x .claude`,
`-x 'CHANGELOG*'`, `-x 'dist/*'`).

`repo_path` may be any directory inside a repository; analysis always runs
against the repository toplevel. During development, `zig build run -- <args>`
works too.

`update` is a command name. To analyze a repository directory with that name,
pass an explicit path such as `fysis ./update`.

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
    fysis . --profile -q
    fysis . --scan-workers 1
    fysis . --ownership-weight changes

`--profile` writes per-phase timings and analyzed input counts to stderr. Use it
to distinguish Git history, current-file scanning, and metric computation costs
without changing the report written to stdout or `--output`. File scanning uses
two concurrent workers by default to limit host load; set `--scan-workers` from
1 to 8 to tune for the underlying storage. Non-regular file targets are skipped.

Ownership uses `--ownership-weight lines` by default. It weights contributions
with added and deleted line counts, preserving the magnitude of substantive
changes. `--ownership-weight changes` instead gives each commit touching a file
equal weight. That style avoids Git's full-history line diffs and can be much
faster on large histories, but repeated small commits can outweigh one large
change. Reports record the selected style; results from the two styles are not
directly comparable. The former `churn` value remains an alias for `lines`.

## Metric details

- **Relative risk priority** is a continuous, repository-local 0-1 ranking, not
  a failure probability or a cross-repository benchmark. It multiplies a
  logarithmically normalized hotspot score by weighted ownership concentration
  and current file size, which limits distortion from a single extreme hotspot.
- **Ownership** uses logarithmic line churn by default, weighting each change as
  `1 + log2(1 + added lines + deleted lines)`. This credits maintenance and
  deletions while preventing a single bulk edit from dominating indefinitely.
  The optional `changes` style weights each commit-file touch as one instead.
  A knowledge silo has at least 75% owner share and at least three changes.
- **Bus factor** uses the Degree of Authorship model to identify significant
  human authors for each file, then removes the widest-coverage authors until
  fewer than half of human-maintained files retain an author. Bot-only files do
  not increase the factor. Reports include the authors whose removal produces
  the estimate and their significant file counts.
- **Coupling** requires at least three co-changes and 60% mutual confidence.
  Mutual confidence is `co_changes / max(changes_a, changes_b)`, so both files
  must usually change together. Commits originally touching more than 30 files
  are treated as bulk changes and ignored, even if path filters later shrink
  them.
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
- Paths containing tabs or newlines may be shown in Git's C-quoted form.
- Rename tracking applies from the rename commit onward; history under the
  old path stays attributed to the old path.
- Binary files and files larger than 4 MB are excluded from the structure
  and risk metrics. Structure reports both included tracked files and the text
  files successfully analyzed.

The Bus factor methodology follows Avelino et al.,
[A Novel Approach for Estimating Truck Factors](https://arxiv.org/abs/1604.06766).
The Coupling metric follows the change-history view of logical dependencies
described by Gall et al.,
[CVS Release History Data for Detecting Logical Couplings](https://www.ifi.uzh.ch/dam/jcr%3A00000000-2f41-7b40-ffff-fffff06866e1/gall03.pdf).

## Development

    zig build test

## License

MIT. See [LICENSE](LICENSE).
