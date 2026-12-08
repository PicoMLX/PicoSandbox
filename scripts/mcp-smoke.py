"""Smoke test for the Pico Sandbox app, or `sandbox-spike serve`, over raw MCP HTTP.

Reads the port and token from the app's record in the shared app group, or from the
discovery.json that `sandbox-spike serve` writes, then checks:
- a wrong token is refused;
- a tool call without an account in _meta is rejected;
- two accounts each get their own sandbox: alice's file isn't visible to bob;
- the run tool reports exit codes and time limits, and leaves nothing running past them;
- commands see the tools disk, when one is built;
- first commands from three new accounts at once never run more than the app's two VMs.

Usage: python3 -I scripts/mcp-smoke.py [path/to/discovery.json]
"""
import json
import os
import plistlib
import sys
import threading
import time
import urllib.error
import urllib.request

if len(sys.argv) > 1:
    discovery = json.load(open(sys.argv[1]))
else:
    group = os.path.expanduser("~/Library/Group Containers/group.com.starlingprotocol.pico")
    with open(f"{group}/Library/Preferences/group.com.starlingprotocol.pico.plist", "rb") as defaults:
        discovery = json.loads(plistlib.load(defaults)["picoSandbox.discovery"])
url = f"http://127.0.0.1:{discovery['port']}/mcp"
failures = 0


def post(message, session=None, token=discovery["token"]):
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "Authorization": f"Bearer {token}",
        "MCP-Protocol-Version": "2025-11-25",
    }
    if session:
        headers["Mcp-Session-Id"] = session
    request = urllib.request.Request(url, data=json.dumps(message).encode(), headers=headers, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            body = response.read().decode()
            session_id = response.headers.get("Mcp-Session-Id")
            status = response.status
    except urllib.error.HTTPError as error:
        return error.code, None, error.read().decode()
    # Streamed responses arrive as SSE: take the last data: line.
    if body.startswith("event:") or body.startswith("data:") or "\ndata:" in body:
        data = [line[5:].strip() for line in body.splitlines() if line.startswith("data:") and line[5:].strip()]
        body = data[-1] if data else ""
    return status, session_id, json.loads(body) if body else None


def check(label, ok, detail=""):
    global failures
    print(("ok    " if ok else "FAIL  ") + label + (f": {detail}" if detail and not ok else ""))
    failures += 0 if ok else 1


status, _, _ = post({"jsonrpc": "2.0", "id": 0, "method": "ping"}, token="wrong")
check("wrong token refused with 401", status == 401, status)

status, session, body = post({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}}})
check("initialize starts a session", status == 200 and session, (status, body))
post({"jsonrpc": "2.0", "method": "notifications/initialized"}, session)

_, _, body = post({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, session)
names = [tool["name"] for tool in body["result"]["tools"]]
check("tools/list has the eight tools", names == ["run", "write_file", "read_file", "list_checkpoints",
                                                   "create_checkpoint", "delete_checkpoint", "restore_checkpoint",
                                                   "reset_sandbox"], names)

next_id = 10


def call(tool, arguments, user):
    global next_id
    next_id += 1
    params = {"name": tool, "arguments": arguments}
    if user is not None:
        params["_meta"] = {"pico.ai/user": user}
    _, _, body = post({"jsonrpc": "2.0", "id": next_id, "method": "tools/call", "params": params}, session)
    return body


body = call("run", {"command": "echo hi"}, None)
check("a call without an account is rejected", "error" in body and "pico.ai/user" in body["error"]["message"], body)

body = call("write_file", {"path": "/root/secret.txt", "content": "alice-only\n"}, "smoke-alice")
check("alice writes a file", body.get("result", {}).get("isError") is False, body)
text = call("read_file", {"path": "/root/secret.txt"}, "smoke-alice")["result"]["content"][0]["text"]
check("alice reads it back", text == "alice-only\n", text)
text = call("run", {"command": "cat /root/secret.txt"}, "smoke-bob")["result"]["content"][0]["text"]
check("bob can't see alice's file", "No such file" in text and "[exit 1]" in text, text)
text = call("run", {"command": "echo out; echo err >&2; exit 3"}, "smoke-bob")["result"]["content"][0]["text"]
check("run reports stdout, stderr and the exit code", text == "out\n[stderr]\nerr\n[exit 3]", repr(text))
text = call("run", {"command": "sleep 30 & sleep 30; echo never", "timeout_seconds": 2}, "smoke-bob")["result"]["content"][0]["text"]
check("run stops at its time limit", "[timed out after 2 s]" in text and "never" not in text, repr(text))
text = call("run", {"command": "ps -eo args | grep -c '^sleep 30' || true"}, "smoke-bob")["result"]["content"][0]["text"]
check("the time limit also killed the background child", text.startswith("0"), repr(text))
# timeout(1) sends KILL only while the command's shell lives; a worker that ignores TERM
# outlived it until run killed the rest of the group itself.
text = call("run", {"command": "sh -c 'trap \"\" TERM; sleep 61' & wait", "timeout_seconds": 2}, "smoke-bob")["result"]["content"][0]["text"]
text = call("run", {"command": "ps -eo args | grep -c '^sleep 61' || true"}, "smoke-bob")["result"]["content"][0]["text"]
check("the time limit killed a worker that ignores TERM", text.startswith("0"), repr(text))

tools = os.path.expanduser("~/Library/Application Support/PicoSandbox/store/tools/opt-tools.ext4")
if os.path.exists(tools):
    text = call("run", {"command": "go version && cargo --version && java -version 2>&1 | head -1 && manim --version"},
                "smoke-alice")["result"]["content"][0]["text"]
    check("commands see the tools disk", "go version" in text and "Manim" in text and text.endswith("[exit 0]"), repr(text))

# Each account boots on its first command. Boots suspend, so without a reserved slot all three
# would pass the limit check before any of them counted as running. The app allows two VMs.
MAX_RUNNING = 2
burst = [f"smoke-burst-{index}-{int(time.time())}" for index in range(3)]
outcomes = {}


def first_command(user):
    _, own, _ = post({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "burst", "version": "1"}}})
    post({"jsonrpc": "2.0", "method": "notifications/initialized"}, own)
    _, _, body = post({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
        "name": "run", "arguments": {"command": "sleep 3; echo up"}, "_meta": {"pico.ai/user": user}}}, own)
    outcomes[user] = body["result"]


threads = [threading.Thread(target=first_command, args=(user,)) for user in burst]
for thread in threads:
    thread.start()
for thread in threads:
    thread.join()
booted = [user for user, result in outcomes.items() if not result["isError"]]
refused = [result["content"][0]["text"] for result in outcomes.values() if result["isError"]]
check(f"three first commands at once boot at most {MAX_RUNNING} VMs",
      len(booted) <= MAX_RUNNING and all("busy" in text for text in refused), (booted, refused))

print(f"failures: {failures}")
sys.exit(failures)
