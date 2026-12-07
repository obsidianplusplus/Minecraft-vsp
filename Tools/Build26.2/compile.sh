#!/bin/bash
set -eu -o pipefail
root="$1"; receipts="$2"
config_metadata="$(cd "$(dirname "$0")/config-metadata" && pwd)"
cd "$root"
instance="$root/work/native-image/inst-26.2"
if ! [ -e "$receipts/classpath-ready" ]; then
    test -s "$instance/fgamedir/saves/Demo_World/level.dat"
    test -s "$instance/bake/summary.txt"
    # Run all three published checks on the raw capture before touching the class overlay.
    python3 -I - <<'PY'
from pathlib import Path
import re
doc = Path("docs/KNOT-BAKE.md").read_text()
checks = re.findall(r'```python\n(.*?)\n```', doc, re.S)
assert len(checks) == 3
for code in checks:
    exec(code, {})
PY
    cd work/native-image
    scripts/t2/build-klglfw341.sh
    python3 -I scripts/prune_overlay.py "$instance/bake/classes" "$instance"/vanilla/lib/*.jar "$instance"/fabric/lib/*.jar
    python3 - "$instance/bake/classes/org/lwjgl" <<'PY'
from pathlib import Path
import sys
for name in ["VersionImpl", "system/CheckIntrinsics", "system/MemoryUtilTunables",
             "system/MultiReleaseTextDecoding", "system/StackWalkUtil"]:
    (Path(sys.argv[1]) / (name + ".class")).unlink(missing_ok=True)
PY
    scripts/mkcp-baked.sh
    scripts/m3a/build-launcher.sh
    python3 -I scripts/m3a/pin-gl-options.py "$instance/fgamedir/options.txt"
    bash scripts/t4/build-t4.sh
    touch "$receipts/classpath-ready"
fi
cd "$root/work/native-image"
export NATIVE_IMAGE_THREADS="${NATIVE_IMAGE_THREADS:-1}" NATIVE_IMAGE_HEAP="${NATIVE_IMAGE_HEAP:-10g}"
export T8OUT="$PWD/out/t8-26.2" LOGTAG="26.2-$(date +%Y%m%d-%H%M%S)"
export CPFILE="$instance/t4-ni.cp" CONFIG_DIRS="$instance/config/t23-trim,$instance/config/t23-extra,$config_metadata"
# A previously built image can link and pass its symbol checks while still
# lacking the field accessors needed to read the player's mod settings.
config_hash="$(shasum -a 256 "$config_metadata/reachability-metadata.json" | awk '{print $1}')"
if [ -d "$T8OUT" ] && [ "$(cat "$T8OUT/.vsp-config-sha256" 2>/dev/null || true)" != "$config_hash" ]; then
    previous="$(mktemp -d "$PWD/out/previous-26.2.XXXXXXXX")"
    mv "$T8OUT" "$previous/image"
    echo "Previous native image retained at $previous/image"
fi
mkdir -p "$T8OUT"
printf '%s\n' "$config_hash" > "$T8OUT/.vsp-config-sha256"
if ! [ -s "$T8OUT/ni/libminecraft.dylib" ]; then scripts/t8/build-shared.sh; fi
for sdk in xros xrsimulator; do
    if ! [ -s "$T8OUT/$sdk/libminecraft.dylib" ]; then scripts/t8/relink-xros.sh "$sdk"; fi
    lib="$T8OUT/$sdk/libminecraft.dylib"
    xcrun vtool -show-build "$lib"
    nm -gU "$lib" | awk '{print $3}' >"$receipts/exports-$sdk.txt"
    for symbol in _klmc_main _run_main _graal_create_isolate; do grep -qx "$symbol" "$receipts/exports-$sdk.txt"; done
    shasum -a 256 "$lib" | tee "$receipts/native-$sdk.sha256"
done
