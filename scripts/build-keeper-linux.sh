#!/bin/zsh
# Builds the session keeper for Linux hosts (docs/adr/0001-remote-terminals-run-sides-keeper.md):
# one fully static binary per architecture, against musl with Swift's Static Linux SDK, so it runs on
# any distribution without anything installed. Into build/keeper-linux/<arch>/: SideSessionKeeper,
# SideSessionKeeper.xz (what Side.app carries and copies to a host: a quarter the size) and
# version, the binary's own hash, which names its folder on a host (SIDE/RemoteKeeper.swift).
# Needs Docker; the SDK and the build cache live in Docker volumes. scripts/release.sh runs it.
set -euo pipefail
cd "$(dirname "$0")/.."
image=swift:6.1.3-noble
sdk=swift-6.1.3-RELEASE_static-linux-0.0.1
sdk_url=https://download.swift.org/swift-6.1.3-release/static-sdk/swift-6.1.3-RELEASE/$sdk.artifactbundle.tar.gz
sdk_checksum=7a741da46ce64cdbd6dd504a2617b211b88e7f66a9ada7ea4e55bcc9c06ff2b2
archs=(${=ARCHS:-aarch64 x86_64})
for arch in $archs; do ARCH=$arch zsh scripts/build-ghostty-vt-linux.sh; done
run() { docker run --rm -v side-swift-sdks:/root/.swiftpm -v side-keeper-build:/build -v "$PWD/Packages/SideSessions:/src:ro" -w /src $image "$@"; }
run sh -c "swift sdk list | grep -qx $sdk || swift sdk install $sdk_url --checksum $sdk_checksum"
for arch in $archs; do
    out=build/keeper-linux/$arch
    mkdir -p $out
    run swift build -c release --product SideSessionKeeper --swift-sdk $arch-swift-linux-musl \
        --scratch-path /build/$arch -Xlinker -L/src/GhosttyVtLinux/lib/$arch -Xlinker --strip-all
    docker run --rm -v side-keeper-build:/build -v "$PWD/$out:/out" $image \
        cp /build/$arch/$arch-swift-linux-musl/release/SideSessionKeeper /out/
    xz -9 -c $out/SideSessionKeeper > $out/SideSessionKeeper.xz
    shasum -a 256 $out/SideSessionKeeper | cut -c1-16 > $out/version
    echo "$arch: $out/SideSessionKeeper.xz ($(du -h $out/SideSessionKeeper.xz | cut -f1)), version $(cat $out/version)"
done
