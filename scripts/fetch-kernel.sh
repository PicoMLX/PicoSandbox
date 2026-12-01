#!/bin/sh
# Fetches the Linux kernel the spike boots: the same Kata release and digest
# that Apple's container CLI pins (ContainerSystemConfig.KernelConfig in
# apple/container). Only the kernel images are kept; the archive is deleted.
#
# Downloading at first run, instead of shipping the kernel, keeps the GPL-2.0
# kernel out of our app bundle.
set -eu

DATA="${PICO_SANDBOX_DATA:-$HOME/Library/Application Support/PicoSandbox}"
VERSION=4.3.1
URL="https://github.com/kata-containers/kata-containers/releases/download/$VERSION/kata-static-$VERSION-arm64.tar.zst"
DIGEST=2c5bf7cde334ad5307d482f45cceda496f91c9b6b96f5278c47f4f4eac1bbae6
ARCHIVE="$DATA/downloads/kata-static-$VERSION-arm64.tar.zst"
KERNELS="$DATA/kernels/kata-$VERSION"

mkdir -p "$DATA/downloads" "$KERNELS"
curl -fL --retry 3 -C - -o "$ARCHIVE" "$URL"
echo "$DIGEST  $ARCHIVE" | shasum -a 256 -c -

# Kernel images live in ./opt/kata/share/kata-containers/. Keep the plain
# kernel (Containerization's own tests boot it as vmlinux.container) and the
# -debug one that Apple's container CLI defaults to.
zstd -dc "$ARCHIVE" | tar -x -C "$KERNELS" --strip-components 5 \
    './opt/kata/share/kata-containers/vmlinux-6.18.56-208' \
    './opt/kata/share/kata-containers/vmlinux-6.18.56-208-debug'
rm "$ARCHIVE"
ls -la "$KERNELS"
