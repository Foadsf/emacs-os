#!/usr/bin/env bash
set -euo pipefail
export PATH="/ucrt64/bin:/usr/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

echo "=== [1/4] autogen.sh ==="
if [ ! -f configure ]; then
  ./autogen.sh
fi

echo "=== [2/4] configure (Win32 GUI + TUI) ==="
mkdir -p build-win
cd build-win
if [ ! -f Makefile ]; then
  ../configure \
    --build=x86_64-w64-mingw32 \
    --host=x86_64-w64-mingw32 \
    --prefix="$ROOT/dist/prefix" \
    --with-w32 \
    --with-sqlite3 \
    --with-gnutls \
    --with-harfbuzz \
    --with-rsvg \
    --with-webp \
    --with-xml2 \
    --without-native-compilation \
    --without-dbus \
    --without-imagemagick \
    --without-tree-sitter
fi

echo "=== [3/4] make -j$(nproc) ==="
make -j"$(nproc)"

echo "=== [4/4] make install ==="
make install
echo "=== BUILD COMPLETE ==="
"$ROOT/dist/prefix/bin/emacs.exe" --print-version
"$ROOT/dist/prefix/bin/emacs.exe" --version | head -n 2
