#!/bin/bash
# Rebuild the Apple Silicon static library and its matching C header.
set -euo pipefail
cd "$(dirname "$0")/.."
dest=Frameworks/CTinyASR.xcframework/macos-arm64
revision=$(sed -n 's/^    static let revision = "\([0-9a-f]*\)"$/\1/p' Sources/TinyASRModels.swift)
[[ ${#revision} == 40 ]] || { echo "Missing TinyASR revision" >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
source_dir=${TINYASR_SOURCE:-"$scratch/tinyasr"}
if [[ -z "${TINYASR_SOURCE:-}" ]]; then
    # Skip the large model archives. The app downloads selected packs on demand.
    git init -q "$source_dir"
    git -C "$source_dir" remote add origin https://github.com/dkaraush/tinyasr.git
    git -C "$source_dir" sparse-checkout init --cone
    git -C "$source_dir" sparse-checkout set src include
    git -C "$source_dir" fetch --filter=blob:none --depth=1 origin "$revision"
    git -C "$source_dir" checkout --detach FETCH_HEAD
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
cargo build --offline --manifest-path "$source_dir/Cargo.toml" --release --features c-api \
    --target aarch64-apple-darwin --target-dir "$scratch/target"
lib="$scratch/target/aarch64-apple-darwin/release/libtinyasr.a"
strip -S -x "$lib"
cp "$lib" "$dest/"
cp "$source_dir/include/tinyasr.h" "$dest/Headers/"
