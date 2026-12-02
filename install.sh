#!/bin/sh
# Parse the complete script before installing when read from a pipe.
{
set -eu

usage() {
    cat <<'EOF'
Usage: ./install.sh [--prefix DIR]
       sh -s -- [--prefix DIR] < install.sh

Install kpm on macOS or Linux (arm64 or x86_64).
Use a published binary when running the standalone installer, if available.
From a checkout, build its sources. KPM_K selects an existing K compiler.
The default prefix is ~/.local.
EOF
}

fail() {
    printf 'install.sh: %s\n' "$*" >&2
    exit 1
}

require() {
    command -v "$1" >/dev/null 2>&1 || fail "'$1' is required"
}

select_platform() {
    bundle_digest=
    case "$(uname -s):$(uname -m)" in
        Darwin:arm64)
            release_platform=macos-arm64
            bundle_digest=3645bd44493bf11c45a919f5397958890e7db83f539dfeb7d432a129c63b3241
            k_platform=macos-arm64-core
            k_digest=579eb2c8ac3d0a633ad35a98fbcbe609e9d3b7a084c429e123a91bd7f8fdd0eb
            ;;
        Darwin:x86_64)
            k_platform=macos-x64
            k_digest=a0a6ddc6074ef9963966cd37dff9ffc320a683b12ec6b246c0fd023aab326ea4
            ;;
        Linux:aarch64|Linux:arm64)
            release_platform=linux-arm64
            bundle_digest=694fc90b2725c1c580472b9b1979000b19bb82be1a42f6daa616c4bb7cc79818
            k_platform=linux-arm64-cloud
            k_digest=320a00bc9538391ffd5c172a93d6a0b31e44a53dc9fc7e62c165b9579205fd52
            ;;
        Linux:x86_64)
            release_platform=linux-x64
            bundle_digest=03b29379601d264822f6daf849c41d80628970bd88ac9e19a00ac1a1a24733d1
            k_platform=linux-x64
            k_digest=6874295230169da47a1fbc89c8732473632229b35b23630b8aecf7e2817461a4
            ;;
        *) fail "supported platforms are macOS and Linux on arm64 or x86_64" ;;
    esac
}

archive_matches_digest() {
    if command -v sha256sum >/dev/null 2>&1; then
        checksum=$(sha256sum < "$1") || return 1
    else
        require shasum
        checksum=$(shasum -a 256 < "$1") || return 1
    fi
    [ "${checksum%% *}" = "$2" ]
}

fetch_archive() (
    url=$1 archive=$2 digest=$3 label=$4
    require curl
    require tar
    # Run a new transfer for each attempt. curl's built-in retries can rewind
    # the output, whereas --continue-at uses the bytes on disk at invocation.
    for attempt in 1 2 3; do
        resuming=false
        if [ -s "$archive" ]; then resuming=true; fi
        if http_status=$(curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 20 \
            --max-time 600 --retry 0 --continue-at - --write-out '%{http_code}' \
            -o "$archive" "$url"); then
            if archive_matches_digest "$archive" "$digest"; then return 0; fi
            if ! "$resuming" || [ "$attempt" -eq 3 ]; then fail "$label release SHA-256 verification failed"; fi
            rm -f "$archive"
            printf 'Restarting %s download after a SHA-256 mismatch on resume.\n' "$label" >&2
        else
            curl_status=$?
            case "$curl_status:$http_status" in
                33:*|*:416)
                    if ! "$resuming"; then fail "$label server rejected the download (HTTP $http_status)"; fi
                    if archive_matches_digest "$archive" "$digest"; then return 0; fi
                    rm -f "$archive"
                    ;;
                5:*|6:*|7:*|18:*|28:*|35:*|52:*|55:*|56:*|92:*|95:*|22:408|22:429|22:5??)
                    :
                    ;;
                *) fail "$label download failed (curl $curl_status, HTTP $http_status)" ;;
            esac
            if [ "$attempt" -eq 3 ]; then
                fail "$label download failed after $attempt attempts (curl $curl_status, HTTP $http_status)"
            fi
            printf 'Retrying %s download (attempt %s of 3).\n' "$label" "$((attempt + 1))" >&2
        fi
        sleep "$attempt"
    done
)

prepare_download_dir() {
    if [ -z "$download_dir" ]; then
        download_dir=$(mktemp -d "${TMPDIR:-/tmp}/kpm-install.XXXXXXXX")
    fi
}

download_bundle() {
    prepare_download_dir
    bundle="kpm-$kpm_version-$release_platform"
    bundle_archive="$download_dir/$bundle.tar.gz"
    printf 'Downloading kpm %s for %s\n' "$kpm_version" "$release_platform"
    fetch_archive "https://github.com/kense-labs/kpm/releases/download/$kpm_version/$bundle.tar.gz" \
        "$bundle_archive" "$bundle_digest" kpm
    tar -xzf "$bundle_archive" -C "$download_dir"
    bundle_dir="$download_dir/$bundle"
    cp -p "$bundle_dir/kpm" "$bundle_dir/kpm-runas" "$bundle_dir/kpm-detach" \
        "$bundle_dir/LICENSE" "$bundle_dir/LICENSE-CORDIS" "$build_dir/"
    for notice in LICENSE-KLANG LICENSE-KLANG-APACHE NOTICE-KLANG; do
        if [ -f "$bundle_dir/$notice" ]; then cp -p "$bundle_dir/$notice" "$build_dir/"; fi
    done
}

download_source() {
    require git
    prepare_download_dir
    source_dir="$download_dir/source"
    printf 'Fetching kpm %s source\n' "$kpm_version"
    git init --quiet "$source_dir"
    git -C "$source_dir" fetch --quiet --depth 1 https://github.com/kense-labs/kpm.git \
        "refs/tags/$kpm_version"
    [ "$(git -C "$source_dir" rev-parse --verify 'FETCH_HEAD^{commit}')" = "$kpm_commit" ] ||
        fail "kpm $kpm_version source did not match the pinned commit"
    git -C "$source_dir" checkout --quiet --detach "$kpm_commit"
}

download_k() {
    prepare_download_dir
    k_version=v0.2.2
    k_release="klang-$k_version-$k_platform"
    k_archive="$download_dir/$k_release.tar.gz"
    printf 'Downloading K %s for %s\n' "$k_version" "$k_platform"
    fetch_archive "https://github.com/kense-labs/klang/releases/download/$k_version/$k_release.tar.gz" \
        "$k_archive" "$k_digest" K
    tar -xzf "$k_archive" -C "$download_dir"
    compiler_dir="$download_dir/$k_release"
    [ -x "$compiler_dir/k" ] || fail "K release did not contain the compiler"
}

build_from_source() {
    if [ -n "${KPM_K:-}" ]; then
        require "$KPM_K"
    fi
    if [ -z "$source_dir" ]; then download_source; fi
    if [ -n "${KPM_K:-}" ]; then
        "$KPM_K" build --offline -O1 -o "$build_dir/kpm" "$source_dir/kpm.k"
    else
        download_k
        K_HOME="$download_dir/k-home" K_STDLIB="$compiler_dir/stdlib" \
            "$compiler_dir/k" build --offline -O1 -o "$build_dir/kpm" "$source_dir/kpm.k"
    fi
    cc -O2 -o "$build_dir/kpm-runas" "$source_dir/src/infrastructure/posix/runas.c"
    cc -O2 -o "$build_dir/kpm-detach" "$source_dir/src/infrastructure/posix/detach.c"
    cp "$source_dir/LICENSE" "$build_dir/LICENSE"
    cp "$source_dir/vendor/cordis/LICENSE" "$build_dir/LICENSE-CORDIS"
    if [ -d "$source_dir/vendor/klang" ]; then
        cp "$source_dir/vendor/klang/LICENSE" "$build_dir/LICENSE-KLANG"
        cp "$source_dir/vendor/klang/LICENSE-APACHE" "$build_dir/LICENSE-KLANG-APACHE"
        cp "$source_dir/vendor/klang/NOTICE" "$build_dir/NOTICE-KLANG"
    fi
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
kpm_version=v0.2.1
kpm_commit=0d4c29eb88be14fed76f1b72f97345320773ede3
select_platform
source_dir=
if [ -f "$0" ]; then
    script_dir=$(CDPATH= cd "$(dirname "$0")" && pwd -P)
    if [ -f "$script_dir/kpm.k" ] && [ -f "$script_dir/src/infrastructure/posix/runas.c" ] &&
        [ -f "$script_dir/src/infrastructure/posix/detach.c" ]; then
        source_dir=$script_dir
    fi
fi
install_bundle=false
if [ -z "$source_dir" ] && [ -z "${KPM_K:-}" ] && [ -n "$bundle_digest" ]; then
    install_bundle=true
else
    require cc
fi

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

if "$install_bundle"; then
    download_bundle
else
    build_from_source
fi
for program in kpm kpm-runas kpm-detach; do
    [ -x "$build_dir/$program" ] || fail "installation is missing executable $program"
done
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
}
