#!/bin/sh
# Hard-kill test for the journaled disks. A sandbox writes continuously, the host process is
# killed with SIGKILL (no unmount, no sync), and the next boot must mount the disk after
# replaying the journal, with the earlier data intact and the disk writable.
set -u
cd "$(dirname "$0")/.."
BIN="${BIN:-.build/out/Products/Debug/sandbox-spike}"
ACCOUNT="${ACCOUNT:-crash-test-$(date +%s)}"
echo "account: $ACCOUNT"

echo "== 1. clean boot: is the disk journaled? write a marker"
"$BIN" run --account "$ACCOUNT" 'echo before-crash > /root/marker && sync && dmesg | grep "EXT4-fs (vdb)"' | sed -n '/^--- stdout$/,$p'

echo "== 2. write continuously, then SIGKILL the host process after 6 s"
"$BIN" run --account "$ACCOUNT" --timeout 120 '
    i=0
    while true; do
        i=$((i + 1))
        echo "$i" > "/root/file.$((i % 500))"
        dd if=/dev/urandom of=/root/blob bs=1M count=4 conv=notrunc status=none
        mkdir -p "/root/dir.$((i % 50))" && echo "$i" > "/root/dir.$((i % 50))/n"
    done' > /dev/null 2>&1 &
writer=$!
sleep 6
kill -9 "$writer"
wait "$writer" 2>/dev/null
sleep 1
echo "killed; Virtualization VM processes left: $(pgrep -f Virtualization.VirtualMachine | wc -l | tr -d ' ')"

echo "== 3. boot again: journal recovery, marker, and a new write"
"$BIN" run --account "$ACCOUNT" '
    dmesg | grep -i -E "EXT4-fs \(vdb\)|jbd2|recover"
    echo "marker: $(cat /root/marker)"
    echo "files: $(ls /root | wc -l)"
    echo after-crash > /root/after && sync && echo "new write: $(cat /root/after)"' | sed -n '/^--- stdout$/,$p'
