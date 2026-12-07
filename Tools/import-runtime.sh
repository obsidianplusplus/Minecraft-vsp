#!/bin/sh
# Usage: Tools/import-runtime.sh /path/to/prepared/avp-craft xros|xrsimulator
# Or: Tools/import-runtime.sh --release /path/to/vivecraft-visionos-1.0.<2-or-3>.ipa
set -eu
if [ "${1:-}" = "--release" ]; then
    shift
    exec /usr/bin/python3 -I "$(dirname "$0")/runtime_pack.py" import-release "$@"
fi
exec /usr/bin/python3 -I "$(dirname "$0")/runtime_pack.py" import "$@"
