"""Smoke test for the Pico Sandbox app, or `sandbox-spike serve`, over raw MCP HTTP.

Reads the port and token from the app's record in the shared app group, or from the
discovery.json that `sandbox-spike serve` writes, then checks:
- a wrong token is refused;
- a tool call without an account in _meta is rejected;
- two accounts each get their own sandbox: alice's file isn't visible to bob;
- the run tool reports exit codes and time limits, and leaves nothing running past them;
- the file tools: write_file makes folders, edit_file replaces exact text and keeps a script
  executable, grep, find and list_files look around (from the search folder, past a 1 MB line,
  through a link), read_file and run cut long output and say how to see the rest;
- share_file sends an image as image content and other files as resources, byte for byte, up to
  25 MB, refuses a file one byte over without leaving copies behind, and reports a missing file;
- commands see the tools disk, when one is built;
- first commands from three new accounts at once never run more than the app's two VMs.

Usage: python3 -I scripts/mcp-smoke.py [path/to/discovery.json] [--fil-only]
Use --fil-only on an isolated service to check private Fil edits and persistence.
"""
import base64
import hashlib
import json
import os
import plistlib
import re
import sys
import threading
import time
import urllib.error
import urllib.request

fil_only = "--fil-only" in sys.argv
if fil_only:
    sys.argv.remove("--fil-only")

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
        with urllib.request.urlopen(request, timeout=1000 if fil_only else 120) as response:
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
check("tools/list has the expected tools", names == ["run", "write_file", "read_file", "edit_file", "grep", "find",
                                                      "list_files", "share_file", "list_checkpoints", "create_checkpoint",
                                                      "delete_checkpoint", "restore_checkpoint", "reset_sandbox", "fil"]
      + (["fil_open"] if len(sys.argv) == 1 else []), names)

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

if fil_only:
    alice, bob = "fil-smoke-alice", "fil-smoke-bob"
    title = f"Sandbox {time.time_ns()}"

    def fil(args, user=alice):
        response = call("fil", args, user)
        result = response.get("result", {})
        if "error" in response or result.get("isError"):
            sys.exit(f"Fil smoke call failed: {response}")
        return result["content"][0]["text"]

    check("Fil rejects calls without an account", "error" in call("fil", {}, None))
    denied = call("fil", {"action": "call", "name": "generate"}, alice)
    check("Fil rejects generation", "error" in denied or denied["result"]["isError"])
    check("Alice can use the sandbox before Fil", not call("write_file", {
        "path": "/root/before-fil.txt", "content": title}, alice)["result"]["isError"])
    tools = json.loads(fil({"action": "list", "limit": 16}))["tools"]
    allowed = {t["name"] for t in tools}
    check("Fil lists free tools", {"create_canvas", "add_document"} <= allowed and
          not {"generate", "add_node"} & allowed)
    before = call("read_file", {"path": "/root/before-fil.txt"}, alice)
    check("Existing files survived installation", title in before["result"]["content"][0]["text"])
    schema = json.loads(fil({"action": "describe", "name": "add_prompt"}))["inputSchema"]
    check("Fil describes prompt input", "text" in schema["properties"])
    canvas = fil({"action": "call", "name": "create_canvas", "arguments": {"name": title}})
    match = re.search(r"Canvas id: ([a-f0-9-]{36})", canvas, re.I)
    if not match:
        sys.exit(f"No canvas ID in {canvas}")
    fields = {"canvas_id": match[1]}
    fil({"action": "call", "name": "add_prompt", "arguments": {**fields, "text": title + " prompt"}})
    fil({"action": "call", "name": "add_document", "arguments": {
        **fields, "name": title + " document", "text": "Local draft"}})
    read = {"action": "call", "name": "get_canvas", "arguments": fields}
    check("Alice can read her prompt", title + " prompt" in fil(read))
    check("Alice can read her document", title + " document" in fil(read))
    check("Bob cannot see Alice's canvas", title not in fil({"action": "call", "name": "list_canvases"}, bob))
    denied = call("fil", read, bob)
    check("Bob cannot read Alice's canvas by ID", "error" in denied or denied["result"]["isError"])
    checkpoint = call("create_checkpoint", {"label": "fil-smoke"}, alice)
    check("Alice can stop Fil and checkpoint", not checkpoint["result"]["isError"])
    check("Alice's edit survived a reboot", title + " prompt" in fil(read))
    sys.exit(failures)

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



def reply(tool, arguments, user="smoke-alice"):
    """The tool's text and whether it's an error."""
    result = call(tool, arguments, user)["result"]
    return result["content"][0]["text"], result["isError"]


call("run", {"command": "rm -rf /root/proj /root/long /root/src-link /tmp/pico-run"}, "smoke-alice")
_, error = reply("write_file", {"path": "/root/proj/src/deep/a.py", "content": "print('a')\n"})
text, _ = reply("read_file", {"path": "/root/proj/src/deep/a.py"})
check("write_file makes the folders a path needs", not error and text == "print('a')\n", text)
reply("write_file", {"path": "/root/proj/run.sh", "content": "#!/bin/sh\necho one\necho end\n"})
reply("run", {"command": "chmod +x /root/proj/run.sh"})
text, error = reply("edit_file", {"path": "/root/proj/run.sh", "edits": [{"old_text": "echo one", "new_text": "echo two"}]})
check("edit_file replaces exact text", not error and text.startswith("Replaced 1 block in /root/proj/run.sh."), text)
text, _ = reply("run", {"command": "/root/proj/run.sh"})
check("an edited script stays executable", text == "two\nend\n[exit 0]", repr(text))
text, error = reply("edit_file", {"path": "/root/proj/run.sh", "edits": [{"old_text": "echo", "new_text": "printf"}]})
check("edit_file refuses text that matches twice", error and "matches 2 places" in text, text)
text, error = reply("edit_file", {"path": "/root/proj/none.sh", "edits": [{"old_text": "a", "new_text": "b"}]})
check("edit_file reports a missing file", error and text.startswith("No such file: /root/proj/none.sh"), text)

text, error = reply("grep", {"pattern": "echo t", "path": "/root/proj"})
check("grep finds a line", not error and text == "/root/proj/run.sh:2: echo two", text)
reply("run", {"command": "git init -q /root/proj"})
text, error = reply("grep", {"pattern": "repositoryformatversion", "path": "/root/proj"})
check("grep skips .git", not error and text == "No matches found.", text)
text, error = reply("grep", {"pattern": "nowhere-to-be-found", "path": "/root/proj"})
check("grep says when nothing matched", not error and text == "No matches found.", text)
text, error = reply("grep", {"pattern": "x", "path": "/root/missing"})
check("grep reports a missing folder", error and "missing" in text, text)
text, error = reply("find", {"pattern": "*.py", "path": "/root/proj"})
check("find matches names at any depth", not error and text == "/root/proj/src/deep/a.py", text)
text, error = reply("find", {"pattern": "src/**/*.py", "path": "/root/proj"})
check("find matches a path from the search folder", not error and text == "/root/proj/src/deep/a.py", text)
text, error = reply("list_files", {"path": "/root/proj"})
check("list_files lists a folder, hidden entries too", not error and text == ".git/\nrun.sh\nsrc/", text)
text, error = reply("grep", {"pattern": "print", "path": "/root/proj/src", "glob": "deep/*.py"})
check("a grep glob with a slash starts at the search folder",
      not error and text == "/root/proj/src/deep/a.py:1: print('a')", text)
reply("run", {"command": "mkdir -p /root/long && ln -sfn /root/proj/src /root/src-link && "
                         "{ head -c 1100000 /dev/zero | tr '\\0' x; echo ' needle'; echo 'needle again'; } > /root/long/a.txt"})
text, error = reply("grep", {"pattern": "needle", "path": "/root/long"})
check("grep cuts a 1 MB line in the sandbox and still shows the next match",
      not error and text.startswith("/root/long/a.txt:1: " + "x" * 500 + "…\n/root/long/a.txt:2: needle again\n"), text[-200:])
text, error = reply("list_files", {"path": "/root/src-link"})
check("list_files follows a link to a folder", not error and text == "deep/", text)

# A 1x1 PNG, a PDF in a folder with a space, a file at the 25 MB limit and one a byte over.
PNG = r"""import struct, zlib
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
open("dot.png", "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
                           + chunk(b"IDAT", zlib.compress(b"\x00\xff\x00\x00")) + chunk(b"IEND", b""))
"""
reply("run", {"command": "rm -rf /root/share"})
reply("write_file", {"path": "/root/share/my docs/report.pdf", "content": "%PDF-1.7\n%%EOF\n"})
reply("write_file", {"path": "/root/share/png.py", "content": PNG})
reply("run", {"command": "cd /root/share && python3 png.py && head -c 26214400 /dev/urandom > limit.bin && "
                         "truncate -s 26214401 over.bin"})
text, _ = reply("run", {"command": "cd /root/share && sha256sum dot.png 'my docs/report.pdf' limit.bin"})
sums = {line.split("  ", 1)[1]: line.split()[0] for line in text.splitlines() if "  " in line}


def shared(path):
    result = call("share_file", {"path": path, "caption": "smoke"}, "smoke-alice")["result"]
    return result["content"], result["isError"]


content, error = shared("/root/share/dot.png")
data = base64.b64decode(content[1].get("data", "")) if len(content) == 2 else b""
check("share_file sends a PNG as image content",
      not error and content[0]["text"].startswith("Sent dot.png (") and content[0]["text"].endswith(", image/png).")
      and content[1]["type"] == "image" and content[1]["mimeType"] == "image/png"
      and content[1]["_meta"]["pico.ai/uri"] == "sandbox:///root/share/dot.png"
      and hashlib.sha256(data).hexdigest() == sums.get("dot.png"), content)
content, error = shared("/root/share/my docs/report.pdf")
resource = content[1].get("resource", {}) if len(content) == 2 else {}
check("share_file sends a PDF as a resource",
      not error and content[1]["type"] == "resource" and resource.get("mimeType") == "application/pdf"
      and resource.get("uri") == "sandbox:///root/share/my%20docs/report.pdf"
      and hashlib.sha256(base64.b64decode(resource.get("blob", ""))).hexdigest() == sums.get("my docs/report.pdf"),
      str(content)[:300])
content, error = shared("/root/share/limit.bin")
resource = content[1].get("resource", {}) if len(content) == 2 else {}
check("share_file sends a file of exactly 25 MB",
      not error and content[0]["text"] == "Sent limit.bin (25 MB, application/octet-stream)."
      and hashlib.sha256(base64.b64decode(resource.get("blob", ""))).hexdigest() == sums.get("limit.bin"),
      str(content)[:300])
content, error = shared("/root/share/over.bin")
check("share_file refuses a file one byte over", error and "over the 25 MB a shared file can be" in content[0]["text"],
      content)
content, error = shared("/root/share/none.png")
check("share_file reports a missing file", error and content[0]["text"].startswith("No such file: /root/share/none.png"),
      content)
text, error = reply("list_files", {"path": "/tmp/pico-share"})
check("share_file leaves no copies in the sandbox", not error and text == "(empty folder)", text)

reply("run", {"command": "seq 1 3000 > /root/proj/n.txt"})
text, _ = reply("read_file", {"path": "/root/proj/n.txt"})
check("read_file stops at 2,000 lines and says where to go on",
      text.endswith("2000\n\n[Showing lines 1-2000 of 3000. Use offset=2001 to continue.]"), text[-120:])
text, _ = reply("read_file", {"path": "/root/proj/n.txt", "offset": 2001})
check("read_file continues from offset", text.startswith("2001\n") and text.endswith("3000\n"), text[:20] + text[-20:])
text, _ = reply("run", {"command": "seq 1 5000"})
saved = text.split("Full output: ")[-1].split("]")[0]
check("run keeps the end of long output and says where the rest is",
      text.startswith("3001\n") and "5000\n\n[Showing the last 2000 of 5000 lines. Full output: /tmp/pico-run/" in text
      and text.endswith("[exit 0]"), text[:20] + text[-160:])
text, _ = reply("run", {"command": f"wc -l < {saved}"})
check("the full output is in the sandbox", text == "5000\n[exit 0]", text)
for _ in range(22):
    reply("run", {"command": "seq 1 3000"})
# Counted with list_files: a run call has its own output files in the folder while it runs.
text, _ = reply("list_files", {"path": "/tmp/pico-run"})
check("run keeps the newest 20 full outputs", len(text.splitlines()) == 20, text)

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
