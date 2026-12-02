#!/bin/sh
set -eu

usage() {
    cat <<'EOF'
Usage: ./install.sh [--prefix DIR]

Build and install kpm on macOS or Linux (arm64 or x86_64).
The default prefix is ~/.local. KPM_K can point to an existing K compiler.
EOF
}

fail() {
    printf 'install.sh: %s\n' "$*" >&2
    exit 1
}

require() {
    command -v "$1" >/dev/null 2>&1 || fail "'$1' is required"
}

select_k_release() {
    case "$(uname -s):$(uname -m)" in
        Darwin:arm64)
            platform=macos-arm64-core
            digest=579eb2c8ac3d0a633ad35a98fbcbe609e9d3b7a084c429e123a91bd7f8fdd0eb
            ;;
        Darwin:x86_64)
            platform=macos-x64
            digest=a0a6ddc6074ef9963966cd37dff9ffc320a683b12ec6b246c0fd023aab326ea4
            ;;
        Linux:aarch64|Linux:arm64)
            platform=linux-arm64-cloud
            digest=320a00bc9538391ffd5c172a93d6a0b31e44a53dc9fc7e62c165b9579205fd52
            ;;
        Linux:x86_64)
            platform=linux-x64
            digest=6874295230169da47a1fbc89c8732473632229b35b23630b8aecf7e2817461a4
            ;;
        *) fail "supported platforms are macOS and Linux on arm64 or x86_64" ;;
    esac
}

archive_matches_digest() {
    if command -v sha256sum >/dev/null 2>&1; then
        checksum=$(sha256sum < "$archive") || return 1
    else
        require shasum
        checksum=$(shasum -a 256 < "$archive") || return 1
    fi
    [ "${checksum%% *}" = "$digest" ]
}

fetch_archive() {
    # Run a new transfer for each attempt. curl's built-in retries can rewind
    # the output, whereas --continue-at uses the bytes on disk at invocation.
    for attempt in 1 2 3; do
        resuming=false
        if [ -s "$archive" ]; then resuming=true; fi
        if http_status=$(curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 20 \
            --max-time 600 --retry 0 --continue-at - --write-out '%{http_code}' \
            -o "$archive" "$1"); then
            if archive_matches_digest; then return 0; fi
            if ! "$resuming" || [ "$attempt" -eq 3 ]; then fail "K release SHA-256 verification failed"; fi
            rm -f "$archive"
            printf 'Restarting K download after a SHA-256 mismatch on resume.\n' >&2
        else
            curl_status=$?
            case "$curl_status:$http_status" in
                33:*|*:416)
                    if ! "$resuming"; then fail "K server rejected the download (HTTP $http_status)"; fi
                    if archive_matches_digest; then return 0; fi
                    rm -f "$archive"
                    ;;
                5:*|6:*|7:*|18:*|28:*|35:*|52:*|55:*|56:*|92:*|95:*|22:408|22:429|22:5??)
                    :
                    ;;
                *) fail "K download failed (curl $curl_status, HTTP $http_status)" ;;
            esac
            if [ "$attempt" -eq 3 ]; then
                fail "K download failed after $attempt attempts (curl $curl_status, HTTP $http_status)"
            fi
            printf 'Retrying K download (attempt %s of 3).\n' "$((attempt + 1))" >&2
        fi
        sleep "$attempt"
    done
}

download_k() {
    require curl
    require tar
    version=v0.2.2
    release="klang-$version-$platform"
    download_dir=$(mktemp -d "${TMPDIR:-/tmp}/kpm-compiler.XXXXXXXX")
    archive="$download_dir/$release.tar.gz"
    printf 'Downloading K %s for %s\n' "$version" "$platform"
    fetch_archive "https://github.com/kense-labs/klang/releases/download/$version/$release.tar.gz"
    tar -xzf "$archive" -C "$download_dir"
    compiler_dir="$download_dir/$release"
    [ -x "$compiler_dir/k" ] || fail "K release did not contain the compiler"
}

cleanup() {
    if [ -n "$link_dir" ]; then rm -rf "$link_dir"; fi
    if [ -n "$build_dir" ]; then
        active=$(readlink "$bin_dir/kpm" 2>/dev/null || true)
        if [ -z "$link_target" ] || [ "$active" != "$link_target" ]; then
            rm -rf "$build_dir"
        fi
    fi
    if [ -n "$download_dir" ]; then rm -rf "$download_dir"; fi
}

prefix=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix)
            [ "$#" -ge 2 ] && [ -n "$2" ] || fail "--prefix requires a directory"
            prefix=$2
            shift 2
            ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown option '$1' (see --help)" ;;
    esac
done

prefix=${prefix:-"${HOME:?HOME is required unless --prefix is set}/.local"}
case "$prefix" in
    /*) ;;
    *) prefix="$PWD/$prefix" ;;
esac
source_dir=$(CDPATH= cd "$(dirname "$0")" && pwd -P)
[ -f "$source_dir/kpm.k" ] || fail "run install.sh from a complete kpm checkout"
select_k_release
require cc

download_dir=
build_dir=
link_dir=
link_target=
bin_dir="$prefix/bin"
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM

[ ! -d "$bin_dir/kpm" ] || fail "'$bin_dir/kpm' is a directory"
mkdir -p "$bin_dir" "$prefix/libexec/kpm"
build_dir=$(mktemp -d "$prefix/libexec/kpm/build.XXXXXXXX")
chmod 755 "$build_dir"
link_target="../libexec/kpm/${build_dir##*/}/kpm"

if [ -n "${KPM_K:-}" ]; then
    require "$KPM_K"
    "$KPM_K" build --offline -O1 -o "$build_dir/kpm" "$source_dir/kpm.k"
else
    download_k
    K_HOME="$download_dir/k-home" K_STDLIB="$compiler_dir/stdlib" \
        "$compiler_dir/k" build --offline -O1 -o "$build_dir/kpm" "$source_dir/kpm.k"
fi
cc -O2 -o "$build_dir/kpm-runas" "$source_dir/src/infrastructure/posix/runas.c"
cc -O2 -o "$build_dir/kpm-detach" "$source_dir/src/infrastructure/posix/detach.c"
"$build_dir/kpm" --version

# Publish a single symlink after the executable and both helpers are ready.
link_dir=$(mktemp -d "$bin_dir/.kpm.XXXXXXXX")
ln -s "$link_target" "$link_dir/kpm"
mv -f "$link_dir/kpm" "$bin_dir/kpm"
build_dir=
printf 'Installed %s\n' "$bin_dir/kpm"
case ":${PATH:-}:" in
    *":$bin_dir:"*) ;;
    *) printf 'Add %s to PATH to run kpm by name.\n' "$bin_dir" ;;
esac
