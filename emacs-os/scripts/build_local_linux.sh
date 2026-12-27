#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="${EMACS_OS_LINUX_BUILD:-/tmp/emacs-os-linux}"
rm -rf "$BUILD"
mkdir -p "$BUILD/build" "$BUILD/prefix" "$BUILD/shim"

if ! command -v makeinfo >/dev/null 2>&1; then
  cat > "$BUILD/shim/makeinfo" <<'EOF'
#!/bin/sh
echo "makeinfo (GNU texinfo) 7.1"
exit 0
EOF
  chmod +x "$BUILD/shim/makeinfo"
  export PATH="$BUILD/shim:$PATH"
fi

cd "$BUILD/build"
"$ROOT/configure" \
  --prefix="$BUILD/prefix" \
  --with-pgtk \
  --with-sqlite3 \
  --without-gnutls \
  --with-harfbuzz \
  --with-rsvg \
  --with-webp \
  --without-xml2 \
  --without-native-compilation \
  --without-dbus \
  --without-imagemagick \
  --without-tree-sitter

make -j"$(nproc)"
make install-arch-dep install-arch-indep
"$BUILD/prefix/bin/emacs" --print-version
"$BUILD/prefix/bin/emacs" --version | head -n 2
