#!/bin/bash
# Regenerates Tools/nsz/zstd/ (zstddeclib.c, zstd.h, zstd_errors.h, LICENSE): the official single-file zstd decompressor, made
# from a pinned zstd release whose SHA-256 is checked. Texel uses it to turn .nsz/.xcz Switch games back into
# .nsp/.xci at import (nsz_convert.c). The generated files are checked in, so the app builds without this script;
# run it only to move to another zstd release (update ZSTD and the two hashes below).
#
#   Tools/nsz/fetch_zstd_decoder.sh [path/to/zstd-1.5.7.tar.gz]
set -euo pipefail

ZSTD=1.5.7
TARBALL_SHA256=eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3
# Hash of the zstddeclib.c that release produces, so a changed generator is noticed.
DECODER_SHA256=5eb38abe0a7eea13674b312a006df72002d4192f0f0b4d09e6f03fb927a1f3d0

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/zstd"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

TARBALL="${1:-}"
if [ -z "$TARBALL" ]; then
  TARBALL="$WORK/zstd-$ZSTD.tar.gz"
  curl -fL --retry 3 -o "$TARBALL" "https://github.com/facebook/zstd/releases/download/v$ZSTD/zstd-$ZSTD.tar.gz"
fi
echo "$TARBALL_SHA256  $TARBALL" | shasum -a 256 --check --strict -

mkdir -p "$WORK/src"
tar xzf "$TARBALL" -C "$WORK/src"
SRC="$WORK/src/zstd-$ZSTD"
(cd "$SRC/build/single_file_libs" && python3 -I combine.py -r ../../lib -x legacy/zstd_legacy.h -o zstddeclib.c zstddeclib-in.c)
echo "$DECODER_SHA256  $SRC/build/single_file_libs/zstddeclib.c" | shasum -a 256 --check --strict -

mkdir -p "$OUT"
cp "$SRC/build/single_file_libs/zstddeclib.c" "$OUT/zstddeclib.c"
cp "$SRC/lib/zstd.h" "$SRC/lib/zstd_errors.h" "$OUT/"
cp "$SRC/LICENSE" "$OUT/LICENSE"
echo "zstd $ZSTD decoder written to $OUT"
