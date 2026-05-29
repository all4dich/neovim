# A → Z: Neovim 0.11.3 + kickstart.nvim on a stock CentOS 7 box

A single linear walkthrough. Run the commands in order, top to bottom. Every
step has a short *why* and a verification check.

If anything fails partway, the two companion documents have detail on the
specific obstacles:
- `BUILD_REPORT.md` — building nvim itself
- `NVIM_SETUP_REPORT.md` — getting the editor environment working

## 0. Starting state and assumptions

- CentOS 7 (`gcc 4.8.5`, `glibc 2.17`, `git 1.8.3.1`, `cmake3 3.17.5`).
- Network reaches `vault.centos.org`, `github.com`,
  `mirrors.edge.kernel.org`, `archives.fedoraproject.org`.
- You can `sudo`, and `yum` works.
- The Neovim git checkout is at `/root/workspace/neovim`. Adjust paths in
  the snippets below if yours is elsewhere.

This guide assumes you run as `root`. If not, drop `sudo` in front of any
command that writes outside your home.

## A. Install the build-time RPM deps once

```sh
sudo yum -y install \
  cmake3 ninja-build gettext libtool autoconf automake \
  pkgconfig unzip make patch openssl-devel zlib-devel \
  libcurl-devel expat-devel perl
```

`libcurl-devel` and `expat-devel` are needed later by the git build. The
rest are for the nvim build and assorted compilers.

**Verify:** `cmake3 --version`, `ninja-build --version`, `pkg-config --version`.

## B. Stage Red Hat SCL `devtoolset-11` (gcc 11) without yum

CentOS 7's gcc 4.8.5 is too old (no `-Wincompatible-pointer-types`).
Pull RPMs from CentOS Vault and extract them into a private prefix.

```sh
mkdir -p /tmp/dts11/rpms /tmp/dts11/root
cd /tmp/dts11/rpms
BASE=https://vault.centos.org/centos/7/sclo/x86_64/rh/Packages/d
for pkg in \
  devtoolset-11-runtime-11.1-2.el7.x86_64.rpm \
  devtoolset-11-gcc-11.2.1-9.1.el7.x86_64.rpm \
  devtoolset-11-gcc-c++-11.2.1-9.1.el7.x86_64.rpm \
  devtoolset-11-libstdc++-devel-11.2.1-9.1.el7.x86_64.rpm \
  devtoolset-11-binutils-2.36.1-1.el7.2.x86_64.rpm ; do
  curl -fsS -O "$BASE/$pkg"
done

cd /tmp/dts11/root
for f in /tmp/dts11/rpms/*.rpm; do rpm2cpio "$f" | cpio -idm --quiet; done

# The bundled enable script hardcodes /opt/rh/devtoolset-11. Symlink it.
sudo mkdir -p /opt/rh
sudo ln -sfn /tmp/dts11/root/opt/rh/devtoolset-11 /opt/rh/devtoolset-11
```

Activate for the current shell:

```sh
source /opt/rh/devtoolset-11/enable
```

**Verify:** `gcc --version` → 11.2.1; `as --version` → 2.36.1.

## C. Stage Red Hat SCL `llvm-toolset-7.0` (LLVM 7 / clangd 7) — needed in step I

Same pattern. We do it here so all SCL staging is in one place.

```sh
mkdir -p /tmp/llvm7/rpms /tmp/llvm7/root
cd /tmp/llvm7/rpms
BASE=https://vault.centos.org/centos/7/sclo/x86_64/rh/Packages/l
for pkg in \
  llvm-toolset-7.0-runtime-7.0.1-2.el7.x86_64.rpm \
  llvm-toolset-7.0-clang-7.0.1-1.el7.x86_64.rpm \
  llvm-toolset-7.0-clang-libs-7.0.1-1.el7.x86_64.rpm \
  llvm-toolset-7.0-clang-tools-extra-7.0.1-1.el7.x86_64.rpm \
  llvm-toolset-7.0-llvm-libs-7.0.1-4.el7.x86_64.rpm ; do
  curl -fsS -O "$BASE/$pkg"
done

cd /tmp/llvm7/root
for f in /tmp/llvm7/rpms/*.rpm; do rpm2cpio "$f" | cpio -idm --quiet; done

sudo ln -sfn /tmp/llvm7/root/opt/rh/llvm-toolset-7.0 /opt/rh/llvm-toolset-7.0
```

**Verify:**
`LD_LIBRARY_PATH=/opt/rh/llvm-toolset-7.0/root/usr/lib64 \`
`/opt/rh/llvm-toolset-7.0/root/usr/bin/clangd --version` → `clangd version 7.0.1`.

## D. Check out the Neovim tag and build it

```sh
cd /root/workspace/neovim
git fetch --tags
git checkout tags/v0.11.3
```

Build deps first so the patch in step E has something to modify:

```sh
source /opt/rh/devtoolset-11/enable      # if not already active in this shell
make deps -j"$(nproc)"
```

## E. Patch tree-sitter for glibc 2.17

Without this, the final nvim link fails with
`undefined reference to le16toh / be16toh`. glibc 2.17's `<endian.h>`
gates those helpers on `_BSD_SOURCE`; tree-sitter only sets
`_DEFAULT_SOURCE` (which works on glibc 2.19+).

```sh
sed -i 's/_DEFAULT_SOURCE)/_DEFAULT_SOURCE _BSD_SOURCE)/' \
  /root/workspace/neovim/.deps/build/src/treesitter/lib/CMakeLists.txt

cd /root/workspace/neovim/.deps/build/src/treesitter-build
cmake3 . > /dev/null
ninja-build clean
ninja-build
ninja-build install/strip
```

**Verify:** `grep _BSD_SOURCE /root/workspace/neovim/.deps/build/src/treesitter/lib/CMakeLists.txt`
should now show the patched line.

## F. Build & install nvim

```sh
cd /root/workspace/neovim
make \
  CMAKE_BUILD_TYPE=RelWithDebInfo \
  CMAKE_INSTALL_PREFIX="$HOME/.local" \
  CMAKE_EXTRA_FLAGS="-DENABLE_LTO=OFF" \
  -j"$(nproc)"

make install
```

**Verify:** `~/.local/bin/nvim --version` → `NVIM v0.11.3`.

> Steps B → F are exactly what `build-neovim.sh` automates. You can skip
> them all by running `./build-neovim.sh` from the repo root.

## G. Build a modern git from source

`git 1.8.3.1` lacks `git clone --filter=blob:none`, which lazy.nvim uses
for every plugin. The SCL `rh-git227` needs `libpcre2` that CentOS 7
doesn't ship and EPEL 7 doesn't carry, so we build git from source.

```sh
source /opt/rh/devtoolset-11/enable      # git source uses C99 declarations
mkdir -p ~/.local/src && cd ~/.local/src
curl -fsSL -O https://mirrors.edge.kernel.org/pub/software/scm/git/git-2.43.5.tar.xz
tar xf git-2.43.5.tar.xz
cd git-2.43.5
make prefix="$HOME/.local" NO_GETTEXT=1 NO_TCLTK=1 -j"$(nproc)"
make prefix="$HOME/.local" NO_GETTEXT=1 NO_TCLTK=1 install
```

**Verify:** `~/.local/bin/git --version` → `git version 2.43.5`.

## H. Build & install Universal Ctags

Optional, but kickstart's grep/find features pair nicely with a tags file.

```sh
cd ~/.local/src
git clone https://github.com/universal-ctags/ctags.git --depth=1
cd ctags
./autogen.sh
./configure --prefix="$HOME/.local"
make -j"$(nproc)"
make install
```

**Verify:** `~/.local/bin/ctags --version`.

## I. Install kickstart.nvim and wire it up

```sh
cd ~/.local/src
git clone https://github.com/all4dich/kickstart.nvim.git
mkdir -p ~/.config
ln -s ~/.local/src/kickstart.nvim ~/.config/nvim
```

`~/.config/nvim` is now a symlink to the checkout, so config edits and
`git pull`s happen in `~/.local/src/kickstart.nvim/`.

## J. Wire `~/.local/bin` onto PATH and bootstrap lazy.nvim

```sh
echo 'export PATH=$HOME/.local/bin:$PATH' >> ~/.bashrc
export PATH=$HOME/.local/bin:$PATH       # for this shell, before sourcing
```

First nvim run will clone ~50+ plugins via lazy.nvim and then quit:

```sh
nvim --headless +qa
```

**Verify:** `ls ~/.local/share/nvim/lazy/ | wc -l` shows roughly 57.

## K. Replace Mason's broken clangd / clang-tidy with LLVM 7 wrappers

Mason's prebuilt clangd 22.1 requires glibc 2.18+ and refuses to start.
Wrap LLVM 7 (which we staged in step C) and repoint Mason's symlink.

```sh
mkdir -p ~/.local/bin

cat > ~/.local/bin/clangd <<'EOF'
#!/usr/bin/env bash
export LD_LIBRARY_PATH="/opt/rh/llvm-toolset-7.0/root/usr/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec /opt/rh/llvm-toolset-7.0/root/usr/bin/clangd "$@"
EOF

cat > ~/.local/bin/clang-tidy <<'EOF'
#!/usr/bin/env bash
export LD_LIBRARY_PATH="/opt/rh/llvm-toolset-7.0/root/usr/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec /opt/rh/llvm-toolset-7.0/root/usr/bin/clang-tidy "$@"
EOF

chmod +x ~/.local/bin/clangd ~/.local/bin/clang-tidy

# Mason adds its own bin dir to vim's PATH in front of yours, so repoint:
rm -f ~/.local/share/nvim/mason/bin/clangd
ln -sf ~/.local/bin/clangd ~/.local/share/nvim/mason/bin/clangd

# Clear any orphan swap from earlier failed sessions
rm -f ~/.local/state/nvim/swap/*.swp
```

**Verify:** `clangd --version` and `clang-tidy --version` both report
7.0.1.

## L. Open a C file and confirm clean startup

```sh
nvim --headless ~/workspace/neovim/test/functional/fixtures/shell-test.c +qa! 2>&1
```

Expected output: empty, or just `image.nvim: cannot query terminal size`
(that warning only fires under `--headless`).

You're done. Open `nvim somefile.c` in a real terminal and clangd should
attach without errors.

---

## Cheat-sheet: persistent vs ephemeral

| Lives under                            | Survives reboot? | Owned by                                  |
|----------------------------------------|------------------|-------------------------------------------|
| `~/.local/bin/{nvim,git,ctags,clangd,clang-tidy}` | yes      | you                                       |
| `~/.local/share/nvim/`                 | yes              | lazy.nvim / Mason                         |
| `~/.config/nvim` → kickstart checkout  | yes              | you (edit it!)                            |
| `/opt/rh/devtoolset-11`, `/opt/rh/llvm-toolset-7.0` | symlinks survive | you (`sudo`)                  |
| `/tmp/dts11/`, `/tmp/llvm7/`           | **NO**           | extracted from RPMs                       |

If `/tmp/dts11` or `/tmp/llvm7` disappears after a reboot, the symlinks
under `/opt/rh/` will dangle and any rebuild/relaunch will fail. To make
the staging persistent, move them:

```sh
sudo mv /tmp/dts11 /opt/dts11
sudo ln -sfn /opt/dts11/root/opt/rh/devtoolset-11 /opt/rh/devtoolset-11

sudo mv /tmp/llvm7 /opt/llvm7
sudo ln -sfn /opt/llvm7/root/opt/rh/llvm-toolset-7.0 /opt/rh/llvm-toolset-7.0
```

The wrapper scripts in `~/.local/bin/` already point at
`/opt/rh/llvm-toolset-7.0/...`, so they keep working.

## Cheat-sheet: rebuilding only what's needed

| If you …                                     | Re-run                          |
|----------------------------------------------|---------------------------------|
| reboot, lost `/tmp/dts11`                    | step B                          |
| reboot, lost `/tmp/llvm7`                    | step C                          |
| `rm -rf .deps/` in the nvim repo             | step D `make deps`, then E, F   |
| `:MasonUpdate` clangd / `clang-tidy` broke it| step K (just the `ln -sf` line) |
| Pulled a new kickstart.nvim and `:Lazy sync` | (nothing — PATH already has 2.43 git) |
| Bumped `TAG` to a newer nvim                 | step D (checkout), E, F         |

## One-shot replay

Want the whole thing in one go? `build-neovim.sh` (in the repo root)
covers steps B → F. Everything after that is short enough to paste into
a shell — copy the snippets from steps G, H, I, J, K above.
