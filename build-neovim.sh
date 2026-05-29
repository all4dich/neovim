#!/usr/bin/env bash
# Build Neovim v0.11.3 on CentOS 7 and install to ~/.local
#
# CentOS 7 ships gcc 4.8.5 and glibc 2.17, neither of which is recent enough
# for Neovim 0.11.x out of the box. This script handles the three obstacles
# you hit on a stock CentOS 7 box:
#
#   1. gcc 4.8.5 doesn't know -Wincompatible-pointer-types (a flag tree-sitter
#      passes via -Werror=). Fix: install Red Hat SCL devtoolset-11 (gcc 11.2)
#      by extracting RPMs from CentOS Vault. No yum, no system-wide install.
#
#   2. glibc 2.17's <endian.h> only exposes le16toh / be16toh under
#      _BSD_SOURCE. Tree-sitter defines only _DEFAULT_SOURCE (works on
#      glibc 2.19+) so the lexer.c TU compiles with an "implicit-function-
#      declaration" warning and the final nvim link fails with undefined
#      references to le16toh / be16toh. Fix: patch tree-sitter's CMakeLists
#      to also define _BSD_SOURCE, then rebuild libtree-sitter.a.
#
#   3. ENABLE_LTO=OFF — disabled defensively, since the older link tooling
#      occasionally trips on LTO archives. Not strictly required for the
#      endian fix above, but kept off for safety.
#
# Environment overrides:
#   REPO_DIR  path to the neovim checkout         (default: this script's dir)
#   TAG       git tag to build                    (default: v0.11.3)
#   PREFIX    install prefix                      (default: $HOME/.local)
#   DTS_DIR   where to stage the devtoolset       (default: /tmp/dts11)
#   JOBS      parallelism                         (default: nproc)

set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
TAG="${TAG:-v0.11.3}"
PREFIX="${PREFIX:-$HOME/.local}"
DTS_DIR="${DTS_DIR:-/tmp/dts11}"
JOBS="${JOBS:-$(nproc)}"

VAULT="https://vault.centos.org/centos/7/sclo/x86_64/rh/Packages/d"
RPMS=(
  devtoolset-11-runtime-11.1-2.el7.x86_64.rpm
  devtoolset-11-gcc-11.2.1-9.1.el7.x86_64.rpm
  devtoolset-11-gcc-c++-11.2.1-9.1.el7.x86_64.rpm
  devtoolset-11-libstdc++-devel-11.2.1-9.1.el7.x86_64.rpm
  devtoolset-11-binutils-2.36.1-1.el7.2.x86_64.rpm
)

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

log() { printf '\n>>> %s\n' "$*" >&2; }

#------------------------------------------------------------------------------
# 1. Check out the target tag
#------------------------------------------------------------------------------
log "Checking out $TAG in $REPO_DIR"
cd "$REPO_DIR"
if [ "$(git describe --tags --exact-match 2>/dev/null || true)" != "$TAG" ]; then
  git fetch --tags --quiet
  git checkout --quiet "tags/$TAG"
fi
git describe --tags

#------------------------------------------------------------------------------
# 2. Stage devtoolset-11 from CentOS Vault (no yum, no system packages)
#------------------------------------------------------------------------------
TC_ROOT="$DTS_DIR/root/opt/rh/devtoolset-11/root"
if [ ! -x "$TC_ROOT/usr/bin/gcc" ]; then
  log "Downloading devtoolset-11 RPMs into $DTS_DIR/rpms"
  mkdir -p "$DTS_DIR/rpms" "$DTS_DIR/root"
  (
    cd "$DTS_DIR/rpms"
    for pkg in "${RPMS[@]}"; do
      [ -f "$pkg" ] || curl -fsS -O "$VAULT/$pkg"
    done
  )
  log "Extracting RPMs into $DTS_DIR/root"
  (
    cd "$DTS_DIR/root"
    for f in "$DTS_DIR/rpms"/*.rpm; do
      rpm2cpio "$f" | cpio -idm --quiet
    done
  )
fi

# The bundled `enable` script hardcodes /opt/rh/devtoolset-11/... so symlink
# the extracted tree to that path. This is the only step that may need sudo.
if [ ! -e /opt/rh/devtoolset-11 ]; then
  log "Linking /opt/rh/devtoolset-11 -> $DTS_DIR/root/opt/rh/devtoolset-11"
  $SUDO mkdir -p /opt/rh
  $SUDO ln -sfn "$DTS_DIR/root/opt/rh/devtoolset-11" /opt/rh/devtoolset-11
fi

#------------------------------------------------------------------------------
# 3. Activate the new toolchain for this shell
#------------------------------------------------------------------------------
set +u  # the SCL enable script touches a few unset vars
# shellcheck disable=SC1091
source /opt/rh/devtoolset-11/enable
set -u
log "Compiler: $(gcc --version | head -1)"

#------------------------------------------------------------------------------
# 4. Build bundled dependencies (downloads tree-sitter, libuv, luv, ...)
#------------------------------------------------------------------------------
log "Building bundled dependencies (.deps/)"
cd "$REPO_DIR"
make deps -j"$JOBS"

#------------------------------------------------------------------------------
# 5. Patch tree-sitter for glibc 2.17 and rebuild libtree-sitter.a
#------------------------------------------------------------------------------
TS_CMAKE="$REPO_DIR/.deps/build/src/treesitter/lib/CMakeLists.txt"
if [ -f "$TS_CMAKE" ] && ! grep -q '_BSD_SOURCE' "$TS_CMAKE"; then
  log "Patching tree-sitter to define _BSD_SOURCE (glibc 2.17 <endian.h>)"
  sed -i 's/_DEFAULT_SOURCE)/_DEFAULT_SOURCE _BSD_SOURCE)/' "$TS_CMAKE"
  log "Rebuilding tree-sitter with the patch"
  (
    cd "$REPO_DIR/.deps/build/src/treesitter-build"
    cmake3 . > /dev/null
    ninja-build clean
    ninja-build
    ninja-build install/strip
  )
fi

#------------------------------------------------------------------------------
# 6. Build & install nvim
#------------------------------------------------------------------------------
log "Building nvim (LTO disabled)"
cd "$REPO_DIR"
make \
  CMAKE_BUILD_TYPE=RelWithDebInfo \
  CMAKE_INSTALL_PREFIX="$PREFIX" \
  CMAKE_EXTRA_FLAGS="-DENABLE_LTO=OFF" \
  -j"$JOBS"

log "Installing to $PREFIX"
make install

log "Done. Add $PREFIX/bin to PATH if needed."
"$PREFIX/bin/nvim" --version | head -3
