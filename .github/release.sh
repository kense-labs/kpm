#!/usr/bin/env bash
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Preserve the process-event backend of the previous release.
patch=klang-v0.2.2-proc-events-source
curl -fsSL --retry 3 "https://github.com/kense-labs/kpm/releases/download/v0.2.2/$patch.tar.gz" -o "$work/patch.tar.gz"
echo "5543279aebb3d1b6f246c7b3a92fcc1e1ce18f08ad7441db7a1b61e5bed55473  $work/patch.tar.gz" | shasum -a 256 -c -
tar xzf "$work/patch.tar.gz" -C "$work"
git clone --depth 1 --branch v0.2.2 https://github.com/kense-labs/klang.git "$work/src"
test "$(git -C "$work/src" rev-parse HEAD)" = b0e49d05b0fae5413ca2f50b17c1ddf668e0de55
git -C "$work/src" apply "$work/$patch/klang-v0.2.2-proc-events.patch"
cmake -S "$work/src" -B "$work/build" -DCMAKE_BUILD_TYPE=Release -DK_VERSION=v0.2.2-proc-events -DK_BUILD_LSP_TESTS=ON
cmake --build "$work/build" --target k k_runtime_unit_test --parallel 2
K_REQUIRE_PROC_EVENT_TEST=1 "$work/build/k_runtime_unit_test"
export KPM_K="$work/build/k" K_STDLIB="$work/src/stdlib"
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
