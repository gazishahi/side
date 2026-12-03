#!/bin/zsh
# Builds libghostty-vt for Linux, for a remote host's keeper (docs/adr/0001-remote-terminals-run-sides-keeper.md),
# from the same pinned Ghostty commit as scripts/build-ghostty-vt.sh, into
# Packages/SideSessions/GhosttyVtLinux (git-ignored): the headers, a module map, and the static library.
# ARCH=aarch64 (the default) or x86_64. Zig cross-compiles it from the Mac; the keeper is then built
# on Linux (scripts/build-keeper-linux.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
commit=${GHOSTTY_COMMIT:-c7f68a7f48c6a5b357689eb8c2328bc2dab5d8ed}
arch=${ARCH:-aarch64}
src=${GHOSTTY_SRC:-build/ghostty}
out=Packages/SideSessions/GhosttyVtLinux
stamp="$commit $arch-linux-gnu"
if [[ -f $out/.commit && "$(cat $out/.commit)" == "$stamp" ]]; then echo "libghostty-vt for $arch Linux already built."; exit 0; fi
if [[ ! -d $src ]]; then git clone -q https://github.com/ghostty-org/ghostty "$src"; fi
git -C "$src" fetch -q origin "$commit" && git -C "$src" checkout -q "$commit"
prefix=$PWD/build/ghostty-vt-$arch-linux
(cd "$src" && zig build -Demit-lib-vt -Doptimize=ReleaseFast -Dtarget=$arch-linux-gnu --prefix "$prefix")
rm -rf "$out" && mkdir -p "$out/lib"
cp -R "$prefix/include" "$out/include"
# Static only: the keeper carries it, so the host needs nothing installed.
cp "$prefix/lib/libghostty-vt.a" "$out/lib/"
cat > "$out/module.modulemap" <<'MAP'
module GhosttyVt [system] {
    header "include/ghostty/vt.h"
    link "ghostty-vt"
    export *
}
MAP
echo "$stamp" > "$out/.commit"
echo "libghostty-vt $commit for $arch Linux built into $out."
