#!/bin/bash
# Called by build.sh with a disposable checkout and a build receipt directory.
set -eu -o pipefail
root="$1"; receipts="$2"
tools="$(cd "$(dirname "$0")" && pwd)"
cd "$root/work/native-image"
instance="$PWD/inst-26.2"
if [ -f "$receipts/capture-ready" ]; then
    test -s "$instance/bake/summary.txt"
    test -s "$instance/fgamedir/saves/Demo_World/level.dat"
    exit
fi
scripts/mkcp.sh
scripts/mkcp-fabric.sh
agent="$receipts/bake-agent"
mkdir -p "$agent/capture" "$agent/driver"
python3 -I - "$agent/BakeAgent.java" <<'PY'
import hashlib, sys
from pathlib import Path
src = Path("scripts/bake-src/BakeAgent.java").read_bytes()
if hashlib.sha256(src).hexdigest() != "0799587f278f581a247bf9e8adf5c1ec87017d6fb348e532c9862efa70be2d01":
    sys.exit("Unexpected upstream bake agent")
# The original helper waits a fixed number of seconds. Start its exact class walk once
# the demo driver has observed the local player in a fully loaded world.
text = src.decode().replace("Thread.sleep(at * 1000); fullPass();",
    'while (!Files.isRegularFile(out.resolve("demo-ready"))) Thread.sleep(300); fullPass();')
Path(sys.argv[1]).write_text(text)
PY
javac -cp "$(cat "$instance/fabric.cp")" -d "$agent/capture" "$agent/BakeAgent.java"
jar cfm "$agent/bakeagent.jar" scripts/bake-src/MANIFEST.MF -C "$agent/capture" .
javac -d "$agent/driver" "$tools/DemoBakeDriver.java"
printf 'Premain-Class: DemoBakeDriver\n' > "$agent/driver.mf"
jar cfm "$agent/driver.jar" "$agent/driver.mf" -C "$agent/driver" .
cd "$instance/fgamedir"
if [ -e "$instance/bake" ] || [ -e saves/Demo_World ]; then
    echo "Existing capture or Demo_World found. Preserve it separately before retrying this stage." >&2
    exit 1
fi
if [ -e options.txt ]; then cp -p options.txt "$receipts/options-before-capture.txt"; fi
cat >options.txt <<'OPTIONS'
version:4903
lang:en_us
onboardAccessibility:false
tutorialStep:none
enableVsync:true
renderDistance:3
simulationDistance:5
maxFps:30
narrator:0
pauseOnLostFocus:false
preferredGraphicsBackend:"opengl"
OPTIONS
mkdir -p config/voicechat
printf '\nmacos_check_microphone_permission=false\n' >>config/voicechat/voicechat-client.properties
"$JAVA_HOME/bin/java" -XstartOnFirstThread -Xmx2400m \
    "-javaagent:$agent/bakeagent.jar=$instance/bake" "-javaagent:$agent/driver.jar=$instance/bake" \
    -Dvivecraft.openxr.mobile=true -cp "$(cat "$instance/fabric.cp")" \
    net.fabricmc.loader.impl.launch.knot.KnotClient --demo --accessToken 0 --username DemoBake \
    --uuid 00000000-0000-0000-0000-000000000000 --version 26.2 --gameDir "$PWD" \
    --assetsDir "$instance/assets" --assetIndex "$(cat "$instance/asset-index-id.txt")" \
    --width 800 --height 530 2>&1 | tee "$receipts/capture.log"
test -s "$instance/fgamedir/saves/Demo_World/level.dat"
test -s "$instance/bake/summary.txt"
touch "$receipts/capture-ready"
