#!/bin/bash
# Refresh the decoder-only libzstd copy in Sources/CZstd from an official release.
# Usage: bash Scripts/vendor-zstd.sh /path/to/zstd-<version>.tar.gz
# The tarball must match the pinned SHA-256 below; update both together.
set -euo pipefail
AW_ZSTD_VERSION="1.6.0"
AW_ZSTD_SHA256="2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8"
archive="${1:?usage: vendor-zstd.sh zstd-$AW_ZSTD_VERSION.tar.gz}"
root="$(cd "$(dirname "$0")/.." && pwd)"
actual="$(shasum -a 256 "$archive" | cut -d' ' -f1)"
[[ "$actual" == "$AW_ZSTD_SHA256" ]] || { echo "checksum mismatch: $actual" >&2; exit 1; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
tar -xzf "$archive" -C "$work"
source_dir="$work/zstd-$AW_ZSTD_VERSION"
target="$root/Sources/CZstd"
rm -rf "$target/lib"
mkdir -p "$target/lib/common" "$target/lib/decompress" "$target/include"
cp "$source_dir/lib/zstd.h" "$source_dir/lib/zstd_errors.h" "$target/lib/"
cp "$source_dir"/lib/common/*.[ch] "$target/lib/common/"
# Decoder only. The x86-64 assembly path is disabled by ZSTD_DISABLE_ASM.
cp "$source_dir"/lib/decompress/*.[ch] "$target/lib/decompress/"
cp "$source_dir/LICENSE" "$target/LICENSE"
printf '%s\n' "$AW_ZSTD_VERSION" > "$target/VERSION"
printf 'Vendored zstd %s into %s\n' "$AW_ZSTD_VERSION" "$target"
