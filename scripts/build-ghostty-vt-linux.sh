#!/bin/zsh
# Builds libghostty-vt for Linux, for a remote host's keeper (docs/adr/0001-remote-terminals-run-sides-keeper.md),
# from the same pinned Ghostty commit as scripts/build-ghostty-vt.sh, into
# Packages/SideSessions/GhosttyVtLinux (git-ignored): the headers, a module map, and a static library
# per architecture under lib/<arch>. ARCH=aarch64 (the default) or x86_64. Built against musl, as the
# keeper is: zig cross-compiles it from the Mac; scripts/build-keeper-linux.sh builds the keeper.
set -euo pipefail
cd "$(dirname "$0")/.."
commit=${GHOSTTY_COMMIT:-c7f68a7f48c6a5b357689eb8c2328bc2dab5d8ed}
arch=${ARCH:-aarch64}
src=${GHOSTTY_SRC:-build/ghostty}
out=Packages/SideSessions/GhosttyVtLinux
stamp="$commit $arch-linux-musl"
if [[ -f $out/lib/$arch/.commit && "$(cat $out/lib/$arch/.commit)" == "$stamp" ]]; then echo "libghostty-vt for $arch Linux already built."; exit 0; fi
if [[ ! -d $src ]]; then git clone -q https://github.com/ghostty-org/ghostty "$src"; fi
git -C "$src" fetch -q origin "$commit" && git -C "$src" checkout -q "$commit"
prefix=$PWD/build/ghostty-vt-$arch-linux
(cd "$src" && zig build -Demit-lib-vt -Doptimize=ReleaseFast -Dtarget=$arch-linux-musl --prefix "$prefix")
rm -rf "$out/include" "$out/lib/$arch" && mkdir -p "$out/lib/$arch"
# The headers are the same for every architecture.
cp -R "$prefix/include" "$out/include"
# Static only: the keeper carries it, so the host needs nothing installed.
cp "$prefix/lib/libghostty-vt.a" "$out/lib/$arch/"
cat > "$out/module.modulemap" <<'MAP'
module GhosttyVt [system] {
    header "include/ghostty/vt.h"
    link "ghostty-vt"
    export *
}
MAP
echo "$stamp" > "$out/lib/$arch/.commit"
echo "libghostty-vt $commit for $arch Linux built into $out."
