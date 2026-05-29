# Post-install: getting kickstart.nvim usable on CentOS 7

This continues from `BUILD_REPORT.md` (which covered just building the `nvim`
binary). Here we set up a real editor environment around it: a code-indexer
(ctags), a config (kickstart.nvim), a usable git, and working clangd /
clang-tidy.

Three CentOS 7 limitations bit us along the way:

1. System `git` is 1.8.3.1. Lazy.nvim uses `git clone --filter=blob:none`,
   which was added in git 2.19.
2. Mason downloads modern prebuilt binaries (clangd, pylsp, …) that link
   against glibc ≥ 2.18. CentOS 7 ships glibc 2.17, so they refuse to start.
3. None of EPEL 7, CentOS Vault, or the standard CentOS 7 extras have a
   working `pcre2`, which the SCL `rh-git227` git would need. So we built
   git from source instead.

## What was done

### 1. Universal Ctags

Standard autoconf build into `~/.local`:

```sh
mkdir -p ~/.local/src && cd ~/.local/src
git clone https://github.com/universal-ctags/ctags.git --depth=1
cd ctags
./autogen.sh
./configure --prefix="$HOME/.local"
make -j"$(nproc)"
make install
```

System gcc 4.8.5 is fine for ctags; no devtoolset needed.

Verify: `~/.local/bin/ctags --version` → `Universal Ctags 6.2.0(...)`.

### 2. kickstart.nvim as the nvim config

```sh
cd ~/.local/src
git clone https://github.com/all4dich/kickstart.nvim.git
mkdir -p ~/.config
ln -s ~/.local/src/kickstart.nvim ~/.config/nvim
```

This makes `~/.config/nvim` a symlink to the kickstart checkout, so you can
edit / pull config changes there directly.

### 3. Fix #1 — install a modern git

**Symptom:** opening nvim immediately errored:

```
Error cloning lazy.nvim:
error: unknown option `filter=blob:none'
```

Lazy.nvim's bootstrap (`init.lua:291`) calls
`git clone --filter=blob:none --branch=stable …`. That flag needs git ≥ 2.19;
CentOS 7 ships 1.8.3.1. Lazy.nvim also uses partial clones for *every* plugin
it manages, so patching the bootstrap alone wouldn't be enough.

We tried the SCL git (`rh-git227`) first — extracted the RPMs fine, but the
binary depends on `libpcre2-8.so.0` which doesn't exist in CentOS 7 base /
extras and isn't in the EPEL 7 archive either. So we built git from source.

```sh
# git build deps that aren't pre-installed:
sudo yum -y install libcurl-devel expat-devel
# openssl-devel, zlib-devel, perl are already on a stock CentOS 7

# devtoolset-11 (gcc 11) — already staged for the nvim build. Needed because
# system gcc 4.8.5 is C89 by default and git 2.43.5 uses C99 declarations.
source /opt/rh/devtoolset-11/enable

cd ~/.local/src
curl -fsSL -O https://mirrors.edge.kernel.org/pub/software/scm/git/git-2.43.5.tar.xz
tar xf git-2.43.5.tar.xz
cd git-2.43.5
make prefix="$HOME/.local" NO_GETTEXT=1 NO_TCLTK=1 -j"$(nproc)"
make prefix="$HOME/.local" NO_GETTEXT=1 NO_TCLTK=1 install
```

Verify: `~/.local/bin/git --version` → `git version 2.43.5`.

After this, `PATH=$HOME/.local/bin:$PATH nvim` cloned all 57 plugins
listed in kickstart's config without further intervention.

### 4. Fix #2 — wire up a working clangd and clang-tidy

**Symptoms** when opening `test/functional/fixtures/shell-test.c`:

```
W325: Ignoring swapfile from Nvim process 29170
Error running clang-tidy: ENOENT: no such file or directory
Client clangd quit with exit code 1 and signal 0.
```

`~/.local/state/nvim/lsp.log` showed the real reason for clangd:

```
clangd: /lib64/libc.so.6: version `GLIBC_2.18' not found
        (required by clangd)
```

Mason had downloaded clangd 22.1.0, which is built for modern glibc.
`clang-tidy` was not on `PATH` at all (Mason doesn't auto-install it just
because nvim-lint asks for it).

Fix: pull the SCL `llvm-toolset-7.0` RPMs (LLVM 7.0.1, the newest LLVM in
the CentOS 7 SCL repos — built against glibc 2.17), extract them locally,
and create wrapper scripts in `~/.local/bin` that set `LD_LIBRARY_PATH` and
exec the LLVM 7 binaries. Then point Mason's broken `clangd` symlink at the
wrapper so nvim-lspconfig picks it up too.

```sh
# 4a. Stage LLVM 7.0.1 RPMs from CentOS Vault, same pattern as devtoolset-11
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

# 4b. SCL enable scripts hardcode /opt/rh/<scl>, so make the symlink there
sudo mkdir -p /opt/rh
sudo ln -sfn /tmp/llvm7/root/opt/rh/llvm-toolset-7.0 /opt/rh/llvm-toolset-7.0

# 4c. Wrapper scripts that set LD_LIBRARY_PATH before exec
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

# 4d. Repoint Mason's broken symlink at the wrapper
rm -f ~/.local/share/nvim/mason/bin/clangd
ln -sf ~/.local/bin/clangd ~/.local/share/nvim/mason/bin/clangd

# 4e. Clean up the orphan swap (only if you have one)
rm -f ~/.local/state/nvim/swap/*.swp
```

Verify: `clangd --version` → `clangd version 7.0.1`, `clang-tidy --version`
also reports 7.0.1.

### 5. Make `~/.local/bin` permanent on PATH

```sh
echo 'export PATH=$HOME/.local/bin:$PATH' >> ~/.bashrc
```

(or `~/.bash_profile` depending on your shell setup). Open a new shell and
`nvim` works on its own.

## Re-running this later

You only need to redo the parts whose outputs were thrown away. None of the
steps above touch shared system state besides three SCL symlinks under
`/opt/rh/`, so the work is mostly stashed under `~/.local` and `/tmp/`.

| If you have …                        | … you can skip                          |
|--------------------------------------|------------------------------------------|
| `~/.local/bin/git --version` ≥ 2.19  | Step 3 (git build)                       |
| `/opt/rh/devtoolset-11/enable` works | The devtoolset-11 part of `BUILD_REPORT` |
| `~/.local/bin/clangd --version` 7.0.1 | Step 4 (LLVM 7 staging)                 |
| `~/.config/nvim` symlink present     | Step 2                                   |
| `~/.local/bin/ctags --version`       | Step 1                                   |

A few specific gotchas worth knowing for next time:

- **`/tmp/dts11`, `/tmp/llvm7`, `/tmp/rhgit227` survive only until reboot.**
  After a reboot the `/opt/rh/devtoolset-11` and `/opt/rh/llvm-toolset-7.0`
  symlinks will dangle. Either move the extracted trees somewhere persistent
  (`/opt/dts11`, `/opt/llvm7`) and re-link, or re-run the extraction.
- **`yum install libcurl-devel expat-devel`** only needs to happen once.
  Both are now in your RPM database.
- **`:Mason` may overwrite the clangd symlink** if you let it update clangd.
  Re-run `ln -sf ~/.local/bin/clangd ~/.local/share/nvim/mason/bin/clangd`
  if that happens. The same applies to any LSP whose Mason build needs
  glibc 2.18+ — `pylsp` already has this problem; treat it the same way
  (find a CentOS-7-compatible Python build or use the system pylsp).
- **Don't run `:MasonUpdate` for `clang-tidy`** if nvim-lint asks for it.
  Mason's clang-tidy is broken on CentOS 7 the same way; our wrapper at
  `~/.local/bin/clang-tidy` is found via `PATH` and is enough.
- **If you delete `.deps/` in the nvim source tree** and rebuild, you'll
  hit the tree-sitter `le16toh` link error again — re-apply the
  `_BSD_SOURCE` patch from `BUILD_REPORT.md` (or just run
  `./build-neovim.sh`, which handles it).
- **Lazy.nvim updates plugins via partial clone.** Make sure `~/.local/bin`
  is on the `PATH` *of the shell that launched nvim* — vim's `$PATH` is
  inherited, and the system `git` 1.8 still exists.

## Quick health check

A one-liner to confirm everything is wired up on a new shell:

```sh
export PATH=$HOME/.local/bin:$PATH
for tool in nvim git ctags clangd clang-tidy; do
  printf "%-12s %s\n" "$tool" "$(command -v "$tool" || echo MISSING)"
done
nvim --headless +'lua print(vim.fn.exepath("clangd"))' +qa
```

Expected: every tool resolves under `~/.local/bin` (or to the Mason
wrapper for `clangd`), and the final line prints a path to a wrapper —
not directly to the Mason clangd_22.1.0 binary.
