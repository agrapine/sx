#!/bin/sh
set -eu

DEFAULT_RELEASE_URL="https://github.com/sx-org/sx/releases"

TMP_DIR=""
STAGE_DIR=""
BACKUP_DIR=""
INSTALL_DIR=""

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat >&2 <<'EOF'
Usage: install.sh [options]

Options:
  --version <ver>       Install a specific release tag (default: latest)
  --install-dir <dir>   Installation directory (default: ~/.local/sx)
  --bin-dir <dir>       Symlink directory for sx (default: ~/.local/bin)
  --release-url <url>   Release base URL (default: https://github.com/sx-org/sx/releases)
  -h, --help            Print this help message

Environment variables:
  SX_VERSION            Same as --version
  SX_INSTALL_DIR        Same as --install-dir
  SX_BIN_DIR            Same as --bin-dir
  SX_RELEASE_URL        Same as --release-url
EOF
    exit 0
}

cleanup() {
    if [ -n "$BACKUP_DIR" ] && { [ -e "$BACKUP_DIR" ] || [ -L "$BACKUP_DIR" ]; } && [ -n "$INSTALL_DIR" ] && [ ! -e "$INSTALL_DIR" ]; then
        mv "$BACKUP_DIR" "$INSTALL_DIR" 2>/dev/null || true
    fi
    [ -n "$STAGE_DIR" ] && rm -rf "$STAGE_DIR" 2>/dev/null || true
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR" 2>/dev/null || true
}

detect_platform() {
    os="$(uname -s)"
    arch="$(uname -m)"

    case "$os" in
        Darwin) os="darwin" ;;
        Linux)  os="linux" ;;
        *) die "unsupported operating system: $os" ;;
    esac

    case "$arch" in
        arm64|aarch64) arch="arm64" ;;
        x86_64|amd64)  arch="x86_64" ;;
        *) die "unsupported architecture: $arch" ;;
    esac

    printf '%s-%s\n' "$os" "$arch"
}

download() {
    url="$1"
    dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url" -o "$dest"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$dest" "$url"
    else
        die "cannot find curl or wget"
    fi
}

compute_sha256() {
    file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print tolower($1)}'
    else
        die "cannot find sha256sum or shasum"
    fi
}

lookup_checksum_entry() {
    sums_file="$1"
    platform="$2"
    pinned_ver="$3"

    awk -v platform="$platform" -v pinned="$pinned_ver" '
        { sub(/\r$/, "") }
        /^[[:space:]]*$/ || /^[[:space:]]*#/ { next }
        {
            hash = tolower($1)
            name = $2
            sub(/^\*/, "", name)
            sub(/^\.\//, "", name)
            if (pinned != "") {
                want = "sx-" pinned "-" platform ".tar.gz"
                matched = (name == want)
            } else {
                matched = (name ~ ("^sx-[^/]+-" platform "\\.tar\\.gz$"))
            }
            if (matched) {
                count++
                found_hash = hash
                found_name = name
            }
        }
        END {
            if (count == 1) {
                print found_hash " " found_name
            } else if (count > 1) {
                exit 2
            } else {
                exit 1
            }
        }
    ' "$sums_file"
}

main() {
    version="${SX_VERSION:-latest}"
    install_dir="${SX_INSTALL_DIR:-}"
    bin_dir="${SX_BIN_DIR:-}"
    release_url="${SX_RELEASE_URL:-$DEFAULT_RELEASE_URL}"

    while [ $# -gt 0 ]; do
        case "$1" in
            --version)
                [ $# -ge 2 ] || die "--version requires a value"
                version="$2"; shift 2 ;;
            --install-dir)
                [ $# -ge 2 ] || die "--install-dir requires a value"
                install_dir="$2"; shift 2 ;;
            --bin-dir)
                [ $# -ge 2 ] || die "--bin-dir requires a value"
                bin_dir="$2"; shift 2 ;;
            --release-url)
                [ $# -ge 2 ] || die "--release-url requires a value"
                release_url="$2"; shift 2 ;;
            -h|--help)
                usage ;;
            *)
                die "unknown argument: $1" ;;
        esac
    done

    if [ -z "$install_dir" ] || [ -z "$bin_dir" ]; then
        [ -n "${HOME:-}" ] || die "HOME is not set"
        [ -n "$install_dir" ] || install_dir="${HOME}/.local/sx"
        [ -n "$bin_dir" ] || bin_dir="${HOME}/.local/bin"
    fi

    [ "$install_dir" != "/" ] || die "install directory cannot be /"
    [ "$bin_dir" != "/" ] || die "bin directory cannot be /"
    install_dir="${install_dir%/}"
    bin_dir="${bin_dir%/}"
    release_url="${release_url%/}"
    INSTALL_DIR="$install_dir"

    command -v tar >/dev/null 2>&1 || die "cannot find tar"
    if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
        die "cannot find sha256sum or shasum"
    fi

    platform="$(detect_platform)"

    trap cleanup EXIT
    trap 'cleanup; exit 130' INT
    trap 'cleanup; exit 143' TERM

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sx-install.XXXXXX")"
    sums_file="${TMP_DIR}/SHA256SUMS"

    pinned_ver=""
    if [ -z "$version" ] || [ "$version" = "latest" ]; then
        download_base="${release_url}/latest/download"
        download "${download_base}/SHA256SUMS" "$sums_file" \
            || die "failed to download ${download_base}/SHA256SUMS"
    else
        pinned_ver="${version#v}"
        download_base="${release_url}/download/${version}"
        if ! download "${download_base}/SHA256SUMS" "$sums_file" 2>/dev/null; then
            if [ "$version" = "$pinned_ver" ]; then
                download_base="${release_url}/download/v${version}"
                download "${download_base}/SHA256SUMS" "$sums_file" \
                    || die "failed to download SHA256SUMS for version ${version}"
            else
                die "failed to download ${download_base}/SHA256SUMS"
            fi
        fi
    fi

    entry=""
    rc=0
    entry="$(lookup_checksum_entry "$sums_file" "$platform" "$pinned_ver")" || rc=$?
    if [ "$rc" -eq 2 ]; then
        die "multiple release archives match ${platform} in SHA256SUMS"
    elif [ "$rc" -ne 0 ] || [ -z "$entry" ]; then
        die "no release archive for ${platform} in SHA256SUMS"
    fi

    expected_sha="${entry%% *}"
    archive_name="${entry#* }"

    case "$expected_sha" in
        *[!0-9a-f]*|"")
            die "invalid SHA256 digest in SHA256SUMS for ${archive_name}" ;;
    esac
    if [ "${#expected_sha}" -ne 64 ]; then
        die "invalid SHA256 digest length in SHA256SUMS for ${archive_name}"
    fi
    case "$archive_name" in
        */*|*..*)
            die "invalid archive name in SHA256SUMS: ${archive_name}" ;;
    esac

    archive_path="${TMP_DIR}/${archive_name}"
    printf 'Downloading %s...\n' "$archive_name"
    download "${download_base}/${archive_name}" "$archive_path" \
        || die "failed to download ${download_base}/${archive_name}"

    actual_sha="$(compute_sha256 "$archive_path")"
    if [ "$actual_sha" != "$expected_sha" ]; then
        printf 'error: SHA256 checksum mismatch for %s\n' "$archive_name" >&2
        printf '  expected: %s\n' "$expected_sha" >&2
        printf '  actual:   %s\n' "$actual_sha" >&2
        exit 1
    fi

    install_parent="$(dirname "$install_dir")"
    mkdir -p "$install_parent"

    STAGE_DIR="$(mktemp -d "${install_parent}/.sx-install.XXXXXX")"
    tar -xzf "$archive_path" --strip-components=1 -C "$STAGE_DIR"

    [ -x "${STAGE_DIR}/bin/sx" ] || die "archive does not contain bin/sx"
    [ -f "${STAGE_DIR}/library/modules/std.sx" ] || die "archive does not contain library/modules/std.sx"

    "${STAGE_DIR}/bin/sx" --version >/dev/null \
        || die "staged sx binary failed to run"

    mkdir -p "$bin_dir"

    if [ -e "$install_dir" ] || [ -L "$install_dir" ]; then
        BACKUP_DIR="${install_parent}/.sx-backup.$$"
        rm -rf "$BACKUP_DIR"
        mv "$install_dir" "$BACKUP_DIR"
    fi

    mv "$STAGE_DIR" "$install_dir"
    STAGE_DIR=""

    if [ -n "$BACKUP_DIR" ] && { [ -e "$BACKUP_DIR" ] || [ -L "$BACKUP_DIR" ]; }; then
        rm -rf "$BACKUP_DIR"
        BACKUP_DIR=""
    fi

    abs_install_dir="$(cd "$install_dir" && pwd)"
    abs_bin_dir="$(cd "$bin_dir" && pwd)"
    ln -sf "${abs_install_dir}/bin/sx" "${abs_bin_dir}/sx"

    "${abs_bin_dir}/sx" --version

    printf 'Installed sx to %s (linked at %s/sx)\n' "$abs_install_dir" "$abs_bin_dir"
    case ":${PATH:-}:" in
        *":${abs_bin_dir}:"*) ;;
        *)
            printf 'Add %s to your PATH:\n  export PATH="%s:$PATH"\n' "$abs_bin_dir" "$abs_bin_dir"
            ;;
    esac
}

main "$@"
