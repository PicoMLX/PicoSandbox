#!/bin/sh
# Run against the installed tools disk, offline, in a dedicated test account.
set -eu
cd "$(dirname "$0")/.."
BIN=${BIN:-.build/debug/sandbox-spike}
probe=$(cat <<'GUEST'
set -eu
test -s /opt/tools/fil/REVISION
test -s /opt/tools/fil/LICENSE
test -s /opt/tools/fil/THIRD_PARTY_NOTICES.md
test ! -e /opt/tools/fil/.env.local
test ! -e /opt/tools/fil/.fil
test -s /opt/tools/fil-node/LICENSE
grep -q ' /opt/tools [^ ]* ro[, ]' /proc/mounts

PORT=14747 /opt/tools/bin/fil &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null || true; wait "$pid" || true' EXIT
/opt/tools/fil-node/bin/node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';

const url = 'http://127.0.0.1:14747';
const signal = AbortSignal.timeout(30000);
let page;
while (!page) {
    try {
        page = await fetch(url, { signal });
    } catch (error) {
        if (error.cause?.code !== 'ECONNREFUSED') throw error;
        await sleep(250);
    }
}
assert.equal(page.status, 200);
assert.equal(await page.text(), readFileSync('/opt/tools/fil/dist/index.html', 'utf8'));
const mcp = await fetch(url + '/mcp', {
    method: 'POST', signal, headers: { 'content-type': 'application/json' }, body: '{}'
});
assert.equal(mcp.status, 401);
JS
test "$(stat -c %a /root/.fil)" = 700
test "$(stat -c %a /root/.fil/vault.key)" = 600
test -d /root/.fil/db
if /usr/bin/flock -n /root/.fil.lock true; then
    echo "Fil did not hold the account lock" >&2
    exit 1
fi
kill -TERM "$pid"
wait "$pid"
trap - EXIT
/usr/bin/flock -n /root/.fil.lock true
echo "Fil package checks passed"
GUEST
)

# The CLI reports a failed guest command in its output, even when the VM ran successfully.
root=${PICO_SANDBOX_DATA:-$HOME/Library/Application Support/PicoSandbox}
report=$("$BIN" run --root "$root" --no-network --account fil-package-check --timeout 90 "$probe")
printf '%s\n' "$report"
printf '%s\n' "$report" | grep -qx 'Fil package checks passed'
printf '%s\n' "$report" | grep -qx 'exit 0'
