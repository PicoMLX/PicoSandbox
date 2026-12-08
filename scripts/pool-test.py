"""Live tests for the sandbox pool's safety rules, against `sandbox-spike serve` with real VMs.

Each test starts its own server, with the options it needs, on a data folder you name, so
it never touches the app's sandboxes. Use a copy of the app's data folder (an APFS clone is
free): `cp -c -R ~/Library/Application\\ Support/PicoSandbox/{kernels,store} <root>/`.

- cancel: a reset that Pico cancels while it waits behind a running command never runs.
- stop-failure: when a VM fails to stop, its disk stays locked; checkpoints and boots are refused.
- free-space: below the free-space floor, sandboxes don't boot, and a running one that writes
  past it is stopped. Writes about 4 GB into the data folder, then deletes that account.
- delete-checkpoint: deleting a checkpoint waits for the command-line tool's lock, and first
  finishes a restore from it that a crash interrupted. Deletes its account afterwards.

Usage: python3 -I scripts/pool-test.py <sandbox-spike> <data-folder>
           [cancel|stop-failure|free-space|delete-checkpoint ...]
"""
import fcntl
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

BIN, ROOT = sys.argv[1], os.path.abspath(sys.argv[2])
TESTS = sys.argv[3:] or ["cancel", "stop-failure", "free-space", "delete-checkpoint"]
PORT = 7449
failures = 0


def check(label, ok, detail=""):
    global failures
    print(("ok    " if ok else "FAIL  ") + label + (f": {detail}" if detail and not ok else ""), flush=True)
    failures += 0 if ok else 1


class Server:
    """`sandbox-spike serve` on ROOT, with one MCP session."""

    def __init__(self, *options):
        discovery = os.path.join(ROOT, "discovery.json")
        if os.path.exists(discovery):
            os.remove(discovery)
        self.log = open(os.path.join(ROOT, "serve.log"), "a")
        self.process = subprocess.Popen(
            [BIN, "serve", "--root", ROOT, "--port", str(PORT), *options], stdout=self.log, stderr=self.log)
        for _ in range(600):
            if os.path.exists(discovery):
                break
            time.sleep(0.1)
        self.token = json.load(open(discovery))["token"]
        self.next_id = 100
        _, self.session, _ = self.post({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "pool-test", "version": "1"}}})
        self.post({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def post(self, message, timeout=180):
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   "Authorization": f"Bearer {self.token}", "MCP-Protocol-Version": "2025-11-25"}
        if getattr(self, "session", None):
            headers["Mcp-Session-Id"] = self.session
        request = urllib.request.Request(f"http://127.0.0.1:{PORT}/mcp", data=json.dumps(message).encode(),
                                         headers=headers, method="POST")
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                body, session = response.read().decode(), response.headers.get("Mcp-Session-Id")
        except urllib.error.HTTPError as error:
            return error.code, None, error.read().decode()
        data = [line[5:].strip() for line in body.splitlines() if line.startswith("data:") and line[5:].strip()]
        body = data[-1] if data else body
        return 200, session, json.loads(body) if body else None

    def call(self, tool, arguments, user, request_id=None, timeout=180):
        """The tool's text and whether it's an error."""
        if request_id is None:
            self.next_id += 1
            request_id = self.next_id
        _, _, body = self.post({"jsonrpc": "2.0", "id": request_id, "method": "tools/call", "params": {
            "name": tool, "arguments": arguments, "_meta": {"pico.ai/user": user}}}, timeout=timeout)
        result = body["result"]
        return result["content"][0]["text"], result["isError"]

    def stop(self):
        self.process.send_signal(signal.SIGINT)
        try:
            self.process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.log.close()


def account_folders():
    folder = os.path.join(ROOT, "accounts")
    return set(os.listdir(folder)) if os.path.isdir(folder) else set()


def test_cancel():
    """Pico cancels a reset while it waits behind a command on the same account."""
    user = f"pool-cancel-{int(time.time())}"
    server = Server()
    try:
        server.call("run", {"command": "echo one > /root/state"}, user)
        running = threading.Thread(target=server.call, args=("run", {"command": "sleep 6"}, user))
        running.start()
        time.sleep(1)
        def queued_reset():
            try:
                server.call("reset_sandbox", {}, user, request_id=777, timeout=20)
            except Exception:
                pass  # the server sends no answer to a cancelled request
        reset = threading.Thread(target=queued_reset, daemon=True)
        reset.start()
        time.sleep(1)
        server.post({"jsonrpc": "2.0", "method": "notifications/cancelled",
                     "params": {"requestId": 777, "reason": "the user pressed Stop"}})
        running.join()
        time.sleep(1)
        text, _ = server.call("list_checkpoints", {}, user)
        check("a cancelled reset made no undo checkpoint", "before-reset" not in text, text)
        text, _ = server.call("run", {"command": "cat /root/state"}, user)
        check("a cancelled reset left the disk alone", text.startswith("one"), text)
    finally:
        server.stop()


def test_stop_failure():
    """A VM whose stop fails keeps its disk locked, and the account refuses disk changes and boots."""
    user = f"pool-stuck-{int(time.time())}"
    before = account_folders()
    server = Server("--simulate-stop-failure")
    try:
        text, error = server.call("run", {"command": "echo up"}, user)
        check("the sandbox boots", not error and text.startswith("up"), text)
        (account,) = account_folders() - before
        text, error = server.call("create_checkpoint", {"label": "after-failed-stop"}, user)
        check("a checkpoint after a failed stop is refused", error and "didn't shut down cleanly" in text, text)
        checkpoints = os.path.join(ROOT, "accounts", account, "checkpoints")
        check("no checkpoint file was made", not os.path.isdir(checkpoints) or not os.listdir(checkpoints),
              os.listdir(checkpoints) if os.path.isdir(checkpoints) else "")
        text, error = server.call("run", {"command": "echo again"}, user)
        check("a second VM on the same disk is refused", error and "didn't shut down cleanly" in text, text)
        with open(os.path.join(ROOT, "accounts", account, "lock"), "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                locked = False
            except BlockingIOError:
                locked = True
        check("the disk stays locked against the command-line tool", locked)
    finally:
        server.stop()


def test_free_space():
    user = f"pool-space-{int(time.time())}"
    server = Server("--free-space-headroom-bytes=-1000000000")
    try:
        text, error = server.call("run", {"command": "echo up"}, user)
        check("below the floor, a sandbox doesn't boot", error and "GB free" in text, text)
    finally:
        server.stop()

    before = account_folders()
    # Room for about 2 GB more. The command writes 4 GB over 20 s or more, so the 5 s check
    # sees the floor crossed long before it finishes. Random data, in case zeros are kept sparse.
    server = Server("--free-space-headroom-bytes", "2000000000")
    try:
        started = time.time()
        text, error = server.call("run", {"command": (
            "for i in $(seq 1 40); do head -c 100M /dev/urandom > /root/fill$i; sync; "
            "sleep 0.5; done; echo wrote"), "timeout_seconds": 300}, user)
        seconds = time.time() - started
        check("a sandbox writing past the floor is stopped", "wrote" not in text, (round(seconds), text[-300:]))
        text, error = server.call("run", {"command": "echo up"}, user)
        check("and doesn't boot again until there's room", error and "GB free" in text, text)
    finally:
        server.stop()
        for account in account_folders() - before:
            shutil.rmtree(os.path.join(ROOT, "accounts", account))


def test_delete_checkpoint():
    user = f"pool-delete-{int(time.time())}"
    before = account_folders()
    server = Server()
    try:
        server.call("run", {"command": "echo one > /root/state"}, user)
        text, error = server.call("create_checkpoint", {"label": "one"}, user)
        check("a checkpoint is saved", not error, text)
        # Synced: `serve` exits on SIGINT without stopping its VMs.
        server.call("run", {"command": "echo two > /root/state && sync"}, user)
    finally:
        server.stop()
    (account,) = account_folders() - before
    folder = os.path.join(ROOT, "accounts", account)
    (checkpoint,) = [name[:-5] for name in os.listdir(os.path.join(folder, "checkpoints")) if name.endswith("-one.ext4")]
    try:
        server = Server()
        try:
            # The command-line tool holds the lock, as it does while it restores from a checkpoint.
            with open(os.path.join(folder, "lock"), "a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                text, error = server.call("delete_checkpoint", {"checkpoint": checkpoint}, user)
            check("deleting waits for the command-line tool's lock", error and "another process" in text, text)
            check("and keeps the checkpoint", os.path.exists(os.path.join(folder, "checkpoints", checkpoint + ".ext4")))
        finally:
            server.stop()

        # A restore from that checkpoint that dies after saving its undo checkpoint.
        subprocess.run([BIN, "restore", "--root", ROOT, "--account", account, "--checkpoint", checkpoint,
                        "--crash-after", "undo"], capture_output=True)
        check("an interrupted restore is pending", os.path.exists(os.path.join(folder, "restore.journal")))
        server = Server()
        try:
            text, error = server.call("delete_checkpoint", {"checkpoint": checkpoint}, user)
            check("the checkpoint is deleted", not error, text)
            text, error = server.call("run", {"command": "cat /root/state"}, user)
            check("the account still boots, with the restore finished", not error and text.startswith("one"), text)
        finally:
            server.stop()
    finally:
        shutil.rmtree(folder)


for name in TESTS:
    print(f"== {name}", flush=True)
    {"cancel": test_cancel, "stop-failure": test_stop_failure, "free-space": test_free_space,
     "delete-checkpoint": test_delete_checkpoint}[name]()
print(f"{failures} failed" if failures else "all passed")
sys.exit(1 if failures else 0)
