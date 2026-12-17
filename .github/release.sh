#!/usr/bin/env bash
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Use the same verified stock compiler as source installs.
case "$PLATFORM" in
  macos-arm64) target=macos-arm64-core; digest=006050e44d5a1a729a3da52ae12bd4560f5e88c4573c25bb13040137d58b088e ;;
  linux-x64) target=linux-x64; digest=e14d868ac432f4f6ad74ab97cee197c2bb3ca20fbca2fe8409323cc31e270bec ;;
  linux-arm64) target=linux-arm64-cloud; digest=38e0f7b5dd0f8082669fb24554feb8126c6d2d0b2c710ee6ce81057417db9c0c ;;
  *) exit 1 ;;
esac
compiler=klang-v0.8.3-$target
curl -fsSL --retry 3 "https://github.com/kense-labs/klang/releases/download/v0.8.3/$compiler.tar.gz" -o "$work/k.tar.gz"
echo "$digest  $work/k.tar.gz" | shasum -a 256 -c -
tar xzf "$work/k.tar.gz" -C "$work"
export KPM_K="$work/$compiler/k" K_STDLIB="$work/$compiler/stdlib"
"$KPM_K" version
./install.sh --prefix "$work/install"
export KPM_BIN="$work/install/bin/kpm"
python3 tests/architecture.py
cc -pthread tests/log_queue.c -o "$work/test-log"
"$work/test-log"
"$KPM_K" run ./check.k
version=$("$KPM_BIN" version)
bundle="kpm-v${version#kpm }-$PLATFORM"
mkdir -p dist "$work/$bundle"
cp -R "$work"/install/libexec/kpm/build.*/. "$work/$bundle/"
cp README*.md "$work/$bundle/"
"$work/$bundle/kpm" version
tar czf "dist/$bundle.tar.gz" -C "$work" "$bundle"
