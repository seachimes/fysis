#!/bin/sh
# fysis installer — https://github.com/seachimes/fysis
#
#   curl -fsSL https://raw.githubusercontent.com/seachimes/fysis/main/install.sh | sh
#
# Environment overrides:
#   FYSIS_VERSION      install a specific version (e.g. "0.1.0"); default: latest
#   FYSIS_INSTALL_DIR  install destination; default: ~/.local/bin
#   FYSIS_BASE_URL     alternate release mirror; default: GitHub releases
set -eu

REPO="seachimes/fysis"
BIN="fysis"
INSTALL_DIR="${FYSIS_INSTALL_DIR:-$HOME/.local/bin}"
BASE_URL="${FYSIS_BASE_URL:-https://github.com/$REPO/releases}"

say() { printf 'fysis: %s\n' "$*"; }
err() {
    printf 'fysis: error: %s\n' "$*" >&2
    exit 1
}

download() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$1" -o "$2"
    elif command -v wget >/dev/null 2>&1; then
        wget -q "$1" -O "$2"
    else
        err "need curl or wget to download"
    fi
}

sha256_verify() {
    # $1 = checksums file filtered to one line, run in the asset's directory
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c - >/dev/null
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -c - >/dev/null
    else
        err "need sha256sum or shasum to verify the download"
    fi
}

main() {
    bin_tmp=""
    receipt_tmp=""
    os=$(uname -s)
    arch=$(uname -m)
    case "$os" in
        Linux) os=linux ;;
        Darwin) os=macos ;;
        *) err "unsupported OS: $os (build from source: zig build -Doptimize=ReleaseSafe)" ;;
    esac
    case "$arch" in
        x86_64 | amd64) arch=x86_64 ;;
        aarch64 | arm64) arch=aarch64 ;;
        *) err "unsupported architecture: $arch (build from source: zig build -Doptimize=ReleaseSafe)" ;;
    esac

    asset="$BIN-$arch-$os.tar.gz"
    if [ -n "${FYSIS_VERSION:-}" ]; then
        release_url="$BASE_URL/download/v${FYSIS_VERSION#v}"
    else
        release_url="$BASE_URL/latest/download"
    fi

    tmp=$(mktemp -d)
    cleanup() {
        rm -rf "$tmp"
        [ -z "$bin_tmp" ] || rm -f "$bin_tmp"
        [ -z "$receipt_tmp" ] || rm -f "$receipt_tmp"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    say "downloading $asset ..."
    download "$release_url/$asset" "$tmp/$asset"
    download "$release_url/checksums.txt" "$tmp/checksums.txt"

    say "verifying checksum ..."
    # tolerate "hash  name" and "hash  ./name" checksum line formats
    (cd "$tmp" && sed 's| \./| |' checksums.txt | grep " $asset\$" | sha256_verify) ||
        err "checksum verification failed for $asset"

    tar -xzf "$tmp/$asset" -C "$tmp"
    [ -f "$tmp/$BIN" ] || err "archive did not contain the $BIN binary"

    mkdir -p "$INSTALL_DIR"
    bin_tmp=$(mktemp "$INSTALL_DIR/.$BIN.tmp.XXXXXX") || err "cannot create install file"
    receipt_tmp=$(mktemp "$INSTALL_DIR/.$BIN-receipt.tmp.XXXXXX") || err "cannot create receipt file"
    cp "$tmp/$BIN" "$bin_tmp"
    chmod 755 "$bin_tmp"
    "$bin_tmp" --version >/dev/null 2>&1 || err "downloaded binary did not run"
    mv "$bin_tmp" "$INSTALL_DIR/$BIN"
    bin_tmp=""

    printf '%s\n' "fysis-standalone-v1" >"$receipt_tmp"
    chmod 644 "$receipt_tmp"
    mv "$receipt_tmp" "$INSTALL_DIR/.fysis-install-receipt"
    receipt_tmp=""

    say "installed $("$INSTALL_DIR/$BIN" --version) to $INSTALL_DIR/$BIN"
    case ":$PATH:" in
        *":$INSTALL_DIR:"*) ;;
        *)
            say "note: $INSTALL_DIR is not on your PATH; add this to your shell profile:"
            say "  export PATH=\"$INSTALL_DIR:\$PATH\""
            ;;
    esac
}

main "$@"
