#!/bin/bash
# Rebuild the static windowed-game host for its two native Apple platforms.
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
source_tree="$(cd "${1:?Pass the pinned vivecraft-visionos 1.0.3 checkout directory}" && pwd)"
revision=ef7b9ff6e8b2af537c171dd7b4d7408b2fe83c07
[[ "$(git -C "$source_tree" rev-parse HEAD)" == "$revision" ]] || { echo "Unexpected vivecraft-visionos revision" >&2; exit 1; }
build="$(mktemp -d "${TMPDIR:-/tmp}/vsp-host.XXXXXXXX")"
trap 'rm -rf "$build"' EXIT
cp "$source_tree/visionos/Sources/kl_app.c" "$build/"
patch -s -d "$build" -p0 < "$project/Tools/session.patch"
make -C "$source_tree" -j2 build/xros/libklepton.a build/xrsim/libklepton.a
includes=(-I "$source_tree/visionos/Sources" -I "$source_tree/runtime")
for area in jni libc gfx xr media guest diag; do includes+=(-I "$source_tree/runtime/$area"); done
for sdk in xros xrsimulator; do
    target=arm64-apple-xros27.0
    archdir=xros
    if [[ "$sdk" == xrsimulator ]]; then target+="-simulator"; archdir=xrsim; fi
    mkdir -p "$build/$sdk"
    xcrun --sdk "$sdk" clang -O2 -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
      '-DKL_TARGET_DEFAULT="vivecraft"' "${includes[@]}" -c "$build/kl_app.c" -o "$build/$sdk/app.o"
    xcrun libtool -static "$build/$sdk/app.o" "$source_tree/build/$archdir/libklepton.a" -o "$build/$sdk/libGameHost.a"
    strip -S "$build/$sdk/libGameHost.a"
done
xcodebuild -create-xcframework -library "$build/xros/libGameHost.a" \
    -library "$build/xrsimulator/libGameHost.a" -output "$build/GameHost.xcframework"
mkdir -p "$project/Vendor"
ditto "$build/GameHost.xcframework" "$project/Vendor/GameHost.xcframework"
