#!/bin/bash
# Produce a 26.2 game runtime locally from the AVPcraft source and verified dependencies.
# Usage: build.sh /absolute/path/to/build-directory
set -eu -o pipefail
tools="$(cd "$(dirname "$0")" && pwd)"
if [ "$#" != 1 ]; then echo "Usage: $0 <build directory>" >&2; exit 2; fi
mkdir -p "$1"
build="$(cd "$1" && pwd)"
case "$build" in *[[:space:]]*) echo "Choose a build path without whitespace (upstream script limitation)." >&2; exit 2;; esac
root="$build/avp-craft"
pinned=f2e37d355aa472b360bf88f355c8214f40ab5434
if ! [ -d "$root/.git" ]; then git clone https://github.com/zschwendi/avp-craft.git "$root"; git -C "$root" checkout --detach "$pinned"; fi
test "$(git -C "$root" rev-parse HEAD)" = "$pinned" || { echo "Unexpected AVPcraft revision in $root" >&2; exit 1; }
mkdir -p "$build/downloads" "$build/receipts"
cd "$root"
[ -x "$build/venv/bin/python3" ] || python3 -m venv "$build/venv"
PIP_CACHE_DIR="$build/pip-cache" "$build/venv/bin/python3" -m pip install --disable-pip-version-check \
    cmake==4.5.1 ninja==1.13.2 pillow==11.3.0
export PATH="$build/venv/bin:$PATH"
export JOBS="${JOBS:-2}"
export MCV=26.2
verify() { printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c -; }
fetch() {
    local url="$1" dest="$2" sha="$3"
    mkdir -p "$(dirname "$dest")"
    if ! [ -f "$dest" ]; then
        curl --fail --location --retry 3 --continue-at - --output "$dest.partial" "$url"
        verify "$sha" "$dest.partial"
        mv "$dest.partial" "$dest"
    fi
    verify "$sha" "$dest"
}
graal="$root/work/native-image/graalvm/graalvm-jdk-25.0.4+7.1/Contents/Home"
if ! [ -x "$graal/bin/native-image" ]; then
    archive="${GRAAL_ARCHIVE:-$build/downloads/graalvm-25.0.4-macos-arm64.tar.gz}"
    fetch https://download.oracle.com/graalvm/25/archive/graalvm-jdk-25.0.4_macos-aarch64_bin.tar.gz \
        "$archive" 0b79e23c133facbad2f7aa55a3b76d17bd59d2fa15e2735bb63391ace223fd13
    mkdir -p work/native-image/graalvm
    tar -xzf "$archive" -C work/native-image/graalvm
fi
"$graal/bin/native-image" --version
python3 -I work/natives/scripts/fetch-graphics-headers.py
vive="$root/work/vivecraft-openxr-26.2/VivecraftMod"
jar=build/canonical/vivecraft-26.2-1.3.15-fabric.jar
if ! [ -d "$vive/.git" ]; then
    git clone --filter=blob:none --no-checkout https://github.com/Vivecraft/VivecraftMod "$vive"
    git -C "$vive" checkout -b kl-mobile 13eafae1
    git -C "$vive" -c user.name=Build -c user.email=build@localhost am "$root"/work/vivecraft-openxr-26.2/patches/*.patch
fi
test "$(git -C "$vive" rev-parse 'HEAD^{tree}')" = bc542a09e32f6f9b74f54ddb4a37373d2b32c902
if ! [ -f "$vive/$jar" ]; then
    (
        cd "$vive"
        printf 'project.build.excludeForge=true\nproject.build.excludeNeoforge=true\n' >local.properties
        export JAVA_HOME="${VIVECRAFT_JDK:-$(/usr/libexec/java_home -v 25)}" GRADLE_USER_HOME="$build/gradle-cache"
        ./gradlew --no-daemon --max-workers=2 -I "$tools/pinned-freetype.gradle" :fabric:build -x test \
            -Pfabric_loom=1.15.5 -Pfabric_api_version=0.161.0+26.2
        mkdir -p build/canonical
        python3 "$root/work/vivecraft-openxr-26.2/canonicalize-vivecraft-jar.py" \
            build/libs/vivecraft-26.2-1.3.15-fabric.jar "$jar"
    )
fi
verify f317964c49f8e1dace17dcc4ea4a8d4f9d29c7e5a2888c61b73259f4355deac4 "$vive/$jar"
python3 -I "$tools/fetch_26_2.py" "$root"
# Native dependencies, for the desktop bake plus both visionOS ABI slices.
if ! [ -f "$build/receipts/natives-ready" ]; then
    fetch https://github.com/libffi/libffi/releases/download/v3.5.2/libffi-3.5.2.tar.gz \
        work/native-image/dl/libffi/libffi-3.5.2.tar.gz f3a3082a23b37c293a4fcd1053147b371f2ff91fa7ea1b2a52e335676bac82dc
    fetch https://codeload.github.com/freetype/freetype/tar.gz/refs/tags/VER-2-14-1 \
        work/natives/downloads/freetype-VER-2-14-1.tar.gz 44bd69d1f0750603410cfd4f26f1c5523c5a3a087a2dfa8639b757dc7c6677be
    work/natives/scripts/build-openal.sh xros xrsimulator
    work/natives/scripts/fetch-lwjgl341.sh
    work/native-image/scripts/t2/build-lwjgl341-natives.sh macosx
    work/native-image/scripts/t2/build-lwjgl341-natives-xros.sh
    work/native-image/scripts/t2/build-klglfw341.sh
    mkdir -p work/src
    ltw=work/src/PojavLauncherTeam_ltw
    if ! [ -d "$ltw/.git" ]; then
        git clone --filter=blob:none --no-checkout https://github.com/PojavLauncherTeam/ltw "$ltw"
        git -C "$ltw" checkout --detach 7703f1c29a1fd7f151484c38fb7563bb79ca8ccb
    fi
    test "$(git -C "$ltw" rev-parse HEAD)" = 7703f1c29a1fd7f151484c38fb7563bb79ca8ccb
    for platform in xros xrsimulator; do make -j"$JOBS" -C work/natives/ltw SDK="$platform" ANGLE_INC="$root/vendor/include"; done
    work/natives/scripts/build-svc.sh
    work/natives/scripts/build-openxr-shim.sh
    mkdir -p work/native-image/lwjgl-fork-t4/natives
    work/native-image/scripts/t8b/build-natives.sh
    touch "$build/receipts/natives-ready"
fi
export JAVA_HOME="$graal" PATH="$graal/bin:$PATH"
"$tools/capture.sh" "$root" "$build/receipts"
"$tools/compile.sh" "$root" "$build/receipts"
printf 'Runtime checkout for Tools/import-runtime.sh: %s\n' "$root"
