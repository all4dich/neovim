# Building Neovim v0.11.3 on CentOS 7

## Goal

Build Neovim from the `tags/v0.11.3` checkout and install it to `$HOME/.local`,
on a stock CentOS 7 host that has only the default system toolchain.

## Environment

| Item       | Value                                                     |
|------------|-----------------------------------------------------------|
| OS         | CentOS 7 (Linux 6.8.0)                                    |
| Repo       | `/root/workspace/neovim`, detached at `v0.11.3`           |
| System gcc | 4.8.5 (`gcc-4.8.5-44.el7`)                                |
| glibc      | 2.17                                                      |
| cmake      | `cmake3` 3.17.5 (no `cmake` binary; the Makefile autodetects) |
| Ninja      | `ninja-build` is installed                                |
| Network    | `vault.centos.org` reachable                              |
| Build user | root (sudo not required in our run)                       |

## Result

```
$ ~/.local/bin/nvim --version | head -3
NVIM v0.11.3
Build type: RelWithDebInfo
LuaJIT 2.1.1741730670
```

Installed under `$HOME/.local` (binary at `$HOME/.local/bin/nvim`).

## Obstacles and fixes

Building with `make CMAKE_BUILD_TYPE=RelWithDebInfo CMAKE_INSTALL_PREFIX=$HOME/.local`
fails on a stock CentOS 7 box in three places. Each fix is explained below.

### Obstacle 1 — gcc 4.8.5 is too old

First failure: `.deps/` build of tree-sitter:

```
cc1: error: -Werror=incompatible-pointer-types: no option -Wincompatible-pointer-types
```

Tree-sitter's CMake config enables `-Werror=incompatible-pointer-types`, which
was introduced in gcc 5. CentOS 7's default gcc is 4.8.5.

**Fix:** use Red Hat Software Collections **devtoolset-11** (gcc 11.2.1,
binutils 2.36) without `yum`/system install:

1. Download the minimal RPM set from CentOS Vault:
   - `devtoolset-11-runtime-11.1-2.el7.x86_64.rpm`
   - `devtoolset-11-gcc-11.2.1-9.1.el7.x86_64.rpm`
   - `devtoolset-11-gcc-c++-11.2.1-9.1.el7.x86_64.rpm`
   - `devtoolset-11-libstdc++-devel-11.2.1-9.1.el7.x86_64.rpm`
   - `devtoolset-11-binutils-2.36.1-1.el7.2.x86_64.rpm`
2. Extract them locally with `rpm2cpio … | cpio -idm` into `/tmp/dts11/root`.
3. The bundled `enable` script (`/opt/rh/devtoolset-11/enable`) hard-codes
   the path `/opt/rh/devtoolset-11`. Symlink the extracted tree to that path:
   `ln -sfn /tmp/dts11/root/opt/rh/devtoolset-11 /opt/rh/devtoolset-11`.
4. `source /opt/rh/devtoolset-11/enable` to put the new gcc, `as`, `ld` on
   `PATH` and to populate `LD_LIBRARY_PATH` so `as` can find
   `libopcodes-2.36.1-1.el7.2.so` and friends.

The symlink is the cleanest way to use the toolchain without installing it
into the system. The alternative is to set `PATH` + `LD_LIBRARY_PATH` manually
to the extracted lib paths, but reusing the vendor `enable` script is shorter
and gets `PCP_DIR`, `PKG_CONFIG_PATH`, etc., right.

### Obstacle 2 — glibc 2.17 hides `le16toh` / `be16toh` under `_DEFAULT_SOURCE`

After re-running with gcc 11, deps build cleanly and Neovim's own sources
compile. The build fails at the final link of `bin/nvim`:

```
.deps/usr/lib64/libtree-sitter.a(lexer.c.o): In function `ts_decode_utf16_le':
lexer.c:(.text+0x4d3): undefined reference to `le16toh'
.deps/usr/lib64/libtree-sitter.a(lexer.c.o): In function `ts_decode_utf16_be':
lexer.c:(.text+0x543): undefined reference to `be16toh'
collect2: error: ld returned 1 exit status
```

Tree-sitter's `lib/src/unicode.h` uses `le16toh(x)` and `be16toh(x)`.
`lib/src/portable/endian.h` just falls through to the system `<endian.h>`
on Linux.

On glibc 2.19+, `<endian.h>` defines these helpers under `_DEFAULT_SOURCE`
(which tree-sitter sets via `target_compile_definitions(...)`). **On glibc
2.17 — what CentOS 7 ships — the macros are gated on `_BSD_SOURCE`, not
`_DEFAULT_SOURCE`.** Because the helpers expand to macros (not functions),
when the feature-test macro is wrong the identifiers fall through to the
implicit-function-declaration path: gcc warns but the translation unit
compiles, and the symbols then go unresolved at link time.

**Fix:** add `_BSD_SOURCE` to tree-sitter's compile definitions:

```cmake
# .deps/build/src/treesitter/lib/CMakeLists.txt, line 84
- target_compile_definitions(tree-sitter PRIVATE _POSIX_C_SOURCE=200112L _DEFAULT_SOURCE)
+ target_compile_definitions(tree-sitter PRIVATE _POSIX_C_SOURCE=200112L _DEFAULT_SOURCE _BSD_SOURCE)
```

Then rebuild only tree-sitter (cheap) and re-link nvim:

```sh
cd .deps/build/src/treesitter-build
cmake3 .
ninja-build clean
ninja-build
ninja-build install/strip
```

> **Caveat:** this patch lives inside `.deps/build/src/treesitter/lib/`, which
> is downloaded by neovim's deps step. If you `rm -rf .deps`, the patch is
> gone and the link will fail again. Either keep the patch idempotent in a
> build script (see `build-neovim.sh`), or persist it as a real patch under
> `cmake.deps/`.

### Obstacle 3 — Link-time optimisation

LTO is on by default for `RelWithDebInfo`. The CentOS 7 link environment can
be flaky with LTO archives (older binutils + LTO plugin combo). Disable with
`-DENABLE_LTO=OFF` to keep things simple. It is *not* what fixes obstacle 2 —
we re-tested and the link failure persists with LTO off until tree-sitter is
patched — but turning it off is a one-line, no-cost safety measure.

## Final build commands

After the toolchain is in place and tree-sitter is patched:

```sh
source /opt/rh/devtoolset-11/enable

make \
  CMAKE_BUILD_TYPE=RelWithDebInfo \
  CMAKE_INSTALL_PREFIX=$HOME/.local \
  CMAKE_EXTRA_FLAGS="-DENABLE_LTO=OFF" \
  -j"$(nproc)"

make install
```

To use the binary:

```sh
export PATH="$HOME/.local/bin:$PATH"
nvim --version
```

## Re-running the build

The helper script `build-neovim.sh` (next to this report) bundles every step
above and is idempotent: re-downloads are skipped if the RPMs are already in
`/tmp/dts11/rpms`, the symlink is left alone if already present, and the
tree-sitter patch is only applied if `_BSD_SOURCE` isn't already in the
CMakeLists. Override `REPO_DIR`, `TAG`, `PREFIX`, `DTS_DIR`, or `JOBS` via
environment variables.

```sh
./build-neovim.sh                       # default: v0.11.3 to ~/.local
TAG=v0.11.3 PREFIX=/opt/nvim ./build-neovim.sh
```
