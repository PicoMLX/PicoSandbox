#!/bin/sh
# Builds sandbox-spike and signs it ad hoc with the virtualization
# entitlement, which Virtualization.framework requires.
set -eu
cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"
swift build -c "$CONFIG" --product sandbox-spike
BIN="$(swift build -c "$CONFIG" --show-bin-path)/sandbox-spike"
codesign --force --sign - --timestamp=none --entitlements signing/vz.entitlements "$BIN"
echo "$BIN"
