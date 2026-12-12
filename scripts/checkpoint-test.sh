#!/bin/sh
# Checkpoint, restore and crash-recovery test for one throwaway account.
#
# For each step of a restore, the process is killed with SIGKILL right after
# that step, then the next command must either roll back (the disk is
# unchanged) or finish the restore (the disk holds the checkpoint).
set -u
cd "$(dirname "$0")/.."
BIN="${BIN:-.build/out/Products/Debug/sandbox-spike}"
ACCOUNT="${ACCOUNT:-ckpt-test-$(date +%s)}"
failures=0

state() {  # prints the content of ~/state in the account's sandbox
    "$BIN" run --account "$ACCOUNT" 'cat ~/state 2>/dev/null || echo none' | sed -n '/^--- stdout$/{n;p;}'
}
write() {
    "$BIN" run --account "$ACCOUNT" "echo $1 > ~/state" > /dev/null
}
expect() {  # expect <label> <actual> <wanted>
    if [ "$2" = "$3" ]; then echo "ok    $1: $2"; else echo "FAIL  $1: got '$2', wanted '$3'"; failures=$((failures + 1)); fi
}
latest() {  # latest checkpoint ID with the given label
    "$BIN" checkpoints --account "$ACCOUNT" | awk '{print $1}' | grep -- "-$1\$" | tail -1
}

echo "account: $ACCOUNT"
write v1
"$BIN" checkpoint --account "$ACCOUNT" --label v1
V1=$(latest v1)

write v2
"$BIN" restore --account "$ACCOUNT" --checkpoint "$V1"
expect "restore" "$(state)" v1
"$BIN" restore --account "$ACCOUNT" --checkpoint "$(latest before-restore)" > /dev/null
expect "undo the restore" "$(state)" v2

for step in journal undo clone swap prune; do
    write v3
    "$BIN" restore --account "$ACCOUNT" --checkpoint "$V1" --crash-after "$step"
    case $step in
        journal) wanted=v3 ;;  # the undo checkpoint doesn't exist yet: roll back
        *) wanted=v1 ;;        # the old disk is saved: finish the restore
    esac
    expect "killed after '$step'" "$(state)" "$wanted"
done

write v4
"$BIN" reset --account "$ACCOUNT"
expect "reset" "$(state)" none
"$BIN" restore --account "$ACCOUNT" --checkpoint "$(latest before-reset)" > /dev/null
expect "undo the reset" "$(state)" v4

echo "--- checkpoints"
"$BIN" checkpoints --account "$ACCOUNT"
echo "failures: $failures"
exit "$failures"
