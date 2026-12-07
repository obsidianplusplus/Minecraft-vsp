#!/bin/sh
# Xcode run-script build phase, after Copy Bundle Resources.
set -eu
exec /usr/bin/python3 -I "$(dirname "$0")/runtime_pack.py" embed
