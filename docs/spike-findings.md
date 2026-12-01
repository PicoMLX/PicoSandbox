# Phase 0 spike: findings so far

Started 2026-11-30. These are results from the command-line spike (`sandbox-spike`), which has no MCP server or Pico connection yet.

**Setup:**
- Mac: Apple M5 Max, 128 GB, macOS 27.2.1, Xcode 27.2.
- Containerization 0.57.0, pinned exactly.
- Kernel: Kata 4.3.1, `vmlinux-6.18.56-208`. It's the release Apple's `container` CLI pins, checked against the same sha256.
- `vminit` 0.57.0, from `ghcr.io/apple/containerization/vminit`.
- Base image: `ubuntu:24.04`, arm64.
- Signing: an ad-hoc signed command-line tool with the virtualization entitlement. It isn't yet a Developer ID-signed app.

## What works

- **Boot and commands.**
  - Ubuntu 24.04.5 boots on kernel 6.18.56 and runs commands through `vminitd`.
  - The guest has only `lo`: no network device and no shared folders from the Mac.
- **Persistence across separate boots.**
  - One run writes files in `~`, `/tmp`, `/opt` and `/root`, and the next run, a fresh VM, reads them all back.
  - An 8 MB random file still matches its checksum.
- **A second account** gets its own disk and sees none of the first account's files.
  - This is checked at the disk level only. Through Pico (MCP, `_meta`, the token, approvals) is still to do.
- **Time limit.** A command past its limit is killed (exit 137), and the VM still stops cleanly.
- **Checkpoint, restore and reset, with crash recovery.**
  - `scripts/checkpoint-test.sh` passes all 8 checks: restore, undo a restore, reset, undo a reset, and SIGKILL after each step of a restore.
  - Killed before the old disk was saved, a restore rolls back. Killed at any later step, the next command finishes it.
- **Saving a running VM's memory to disk** (`save-probe`) works in Virtualization:
  - A 1.1 GB VM saved to a 68 MB file in 0.17 s.
  - It stopped in 0.01 s, which frees its memory, and was restored and resumed in 0.27 s.
  - A background loop kept running, and new commands worked.
  - **But** the container's own long-lived connection to `vminitd` broke, so the normal stop failed afterwards. See below.

## Numbers

**How they were measured:**
- `scripts/bench-matrix.sh` ran on 2026-11-30, with no Pico model loaded.
- Other work was running on the Mac at the time, so some p95 values are noisy, notably 2 vCPU with 1 GB.
- The raw results are in `benchmarks/*.json`, and the tables come from `scripts/bench-table.py`.
- Each run starts from a fresh clone of the base image.
- Memory is the physical footprint of Virtualization's VM process. Each VM has its own process.

**Seconds, median (p95), 20 runs each:**

| | 1 vCPU, 1 GB | 1 vCPU, 2 GB | 1 vCPU, 4 GB | 2 vCPU, 1 GB | 2 vCPU, 2 GB | 2 vCPU, 4 GB | 2 vCPU, 1 GB, debug kernel |
|---|---|---|---|---|---|---|---|
| Cold boot to first command | 0.327 (0.38) | 0.359 (0.39) | 0.292 (0.30) | 0.340 (0.99) | 0.300 (0.49) | 0.316 (0.53) | 0.379 (0.40) |
| Command round trip | 0.020 (0.03) | 0.023 (0.03) | 0.009 (0.02) | 0.013 (0.09) | 0.008 (0.03) | 0.008 (0.05) | 0.008 (0.01) |
| Resume to first command | 0.021 (0.02) | 0.021 (0.03) | 0.015 (0.02) | 0.028 (0.09) | 0.023 (0.04) | 0.020 (0.03) | 0.019 (0.03) |
| Shut down | 0.018 (0.02) | 0.022 (0.03) | 0.014 (0.02) | 0.020 (0.09) | 0.014 (0.02) | 0.014 (0.02) | 0.014 (0.01) |
| Checkpoint | 0.008 (0.01) | 0.009 (0.02) | 0.007 (0.01) | 0.010 (0.02) | 0.008 (0.01) | 0.007 (0.01) | 0.007 (0.01) |
| Restore checkpoint | 0.030 (0.03) | 0.031 (0.04) | 0.024 (0.03) | 0.028 (0.04) | 0.025 (0.03) | 0.025 (0.03) | 0.023 (0.03) |
| Reset to first command | 0.364 (0.41) | 0.391 (0.41) | 0.320 (0.36) | 0.461 (1.16) | 0.333 (0.47) | 0.352 (0.41) | 0.403 (0.42) |
| Copy in 100 MB | 0.220 (0.34) | 0.278 (0.70) | 0.158 (0.26) | 0.245 (0.57) | 0.183 (0.28) | 0.161 (0.25) | 0.162 (0.23) |
| Copy out 100 MB | 0.189 (0.32) | 0.224 (0.41) | 0.117 (0.15) | 0.240 (1.06) | 0.129 (0.28) | 0.120 (0.22) | 0.119 (0.15) |

**The VM's memory on the Mac, MB (median physical footprint):**

| | 1 vCPU, 1 GB | 1 vCPU, 2 GB | 1 vCPU, 4 GB | 2 vCPU, 1 GB | 2 vCPU, 2 GB | 2 vCPU, 4 GB | 2 vCPU, 1 GB, debug kernel |
|---|---|---|---|---|---|---|---|
| Idle after boot | 258 | 282 | 389 | 259 | 284 | 391 | 284 |
| After the guest writes 512 MB | 786 | 811 | 918 | 824 | 861 | 974 | 840 |
| After the guest frees it | 786 | 811 | 918 | 824 | 861 | 974 | 840 |
| Paused | 786 | 811 | 918 | 824 | 861 | 974 | 840 |
| After shutdown | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

**Disk on the Mac (allocated):**
- The base image snapshot is 138 MB.
- An account disk after one run is 751 MB. It shares blocks with the base, but still holds the 512 MB that was deleted in the guest.

**What the numbers say:**
- **Starting is cheap.** Cold boot to first command takes 0.29–0.36 s in every size. vCPUs and memory barely matter. The debug kernel adds about 0.05 s, so the plain kernel stays the default.
- **Stopping is cheap, and it's the only thing that frees memory.**
  - Shutdown takes about 0.02 s and returns everything.
  - Pausing keeps all of it.
  - Memory the guest frees stays with the VM until shutdown.
- **Proposal for idle sandboxes:**
  - Shut a sandbox down soon after its last command, after seconds to a minute rather than many minutes.
  - Pause is only worth it to save about 0.3 s, and it holds the memory.
  - Saving to disk is only worth it to keep processes running across idle time. It needs the Containerization change above.
- **Checkpoints and restores** take 0.01–0.03 s, so a checkpoint before every risky command would be affordable. Disk space is the limit, not time.
- **Copying files** in or out runs at roughly 0.4–0.8 GB/s for 100 MB. 1 MB takes under 10 ms.

## Findings that change the plan

1. **Containerization already does most of the base-plus-clone part.**
   - Its `SnapshotManager` unpacks an image once into an ext4 file and gives each container an APFS clone of it.
   - It makes those snapshots without a journal, so since the journal fix (finding 3) the spike unpacks the base itself with `EXT4Unpacker` and clones it with `clonefile`. Our own code also handles checkpoints and the restore journal.
2. **Pause and resume exist only on the VM.** `LinuxContainer` 0.57.0 has no pause or resume, so they go through `withVirtualMachineInstance`, outside the container's own state.
3. **The ext4 disks had no journal. Fixed on 2026-11-30.**
   - **The problem:** the guest logged "mounted filesystem … r/w without journal", so a crash while a sandbox wrote could leave its disk inconsistent, and nothing checked it at boot.
   - **The fix:** Containerization's `SnapshotManager` can't make a journaled disk, but its `EXT4Unpacker` can (`journal: .default`). So the base image is now unpacked once into `store/bases/<digest>.ext4` with a JBD2 journal, and every account disk is an APFS clone of it.
   - **Capacity:** each account disk can hold 64 GiB, down from `SnapshotManager`'s 512 GiB. That gives a 128 MiB journal, written only as it's used; at over 128 GiB it would be 1 GiB. The base takes 110 MB on disk.
   - **Proof (`scripts/crash-test.sh`):** a clean boot logged "with ordered data mode". A sandbox then wrote continuously, and its host process was SIGKILLed after 6 s, with no unmount or sync and no VM process left behind. The next boot logged "EXT4-fs (vdb): recovery complete", the earlier marker and all 552 entries written during the crash run were intact, and a new write worked.
   - **Older disks:** disks made before this change have no journal. Resetting a sandbox gives it a journaled disk.
4. **Saving to disk needs a Containerization change.**
   - Virtualization's save and restore work, but Containerization keeps its agent connection across the restore.
   - Its source already notes this as an open question ("vended vsock connections for pause and resume").
   - Using save to disk means a redial, as an upstream change or a small fork. The spike reaches the VM's private queue by reflection, which is not for real code.
5. **Memory isn't returned until shutdown.**
   - An idle VM uses about 260 MB on the Mac.
   - After the guest writes 512 MB, it uses about 820 MB, and it stays there after the guest frees the memory. Pausing frees nothing.
   - Only shutdown, or saving to disk, gives memory back.
6. **Disk files likely don't shrink.**
   - After one benchmark run, which wrote and deleted 512 MB in the guest, the account disk had 751 MB allocated, against 138 MB for the base.
   - The disk budget needs TRIM or compaction. Not yet verified.
7. **A timed-out command's child processes could outlive it.** The command-line spike's time limit kills only the `sh` that runs the command.
   - **Fixed in the MCP server:** `run` uses the guest's `timeout`, which kills the whole process group.
   - The smoke test checks that a background child is gone.

## The MCP server (`sandbox-spike serve`)

**Built:**
- **The server:**
  - MCP over streamable HTTP on 127.0.0.1:7438, with the same request checks as PicoXcodeBridge: no Origin header, a loopback Host, and a bearer token compared in constant time.
  - One MCP session per client, through the SDK's `StatefulHTTPServerTransport`. A stateless server would refuse a second `initialize`, so a reconnect would fail.
  - A new token is made at every launch and never stored, so Pico reconnects after a restart. See "Through Pico Server" below.
  - The command-line tool writes the port and token to `discovery.json`, because it can't write to an app group's defaults. The app publishes them to the app group.
- **Accounts:**
  - The account comes from `_meta["pico.ai/user"]` on every `tools/call`. A call without it is rejected.
  - The ID is hashed into the sandbox name (`u-<16 hex>`), so it never appears in paths or logs.
- **Running sandboxes:**
  - One VM per account, booted on first use and shut down after `--idle-seconds` (default 60).
  - At most `--max-running` VMs (default 2). Starting another shuts down the least recently used idle one.
  - Calls for one account run one at a time; different accounts run in parallel.
  - The server holds the account's lock while its VM runs, so the command-line tool can't restore the disk underneath it.
- **`run`:** wraps the command in the guest's `timeout -k 5 N`, which kills the command's whole process group. This settles finding 7: a time limit no longer leaves children behind.
- **The seven tools from the plan,** with output capped at 64,000 characters per stream and files at 4 MB.

**Checked:**
- **`scripts/mcp-smoke.py`, 10 of 10:**
  - a wrong token gets 401, and a call without an account is rejected;
  - the tool list is right;
  - Alice writes and reads a file, and Bob can't see it;
  - `run` reports stdout, stderr and the exit code;
  - the time limit stops a command and its background child.
- **Through PicoCore's real tool path:** PicoCore branch `claude/pico-sandbox`, `PicoSandboxTests.twoAccountsGetSeparateSandboxes`, passed against this server. It covered discovery, the token, `_meta` from `ToolExecutionContext.userID`, the preset's approval flags, and two accounts with separate disks.
- **Timing:** an account's first call boots its VM in about 0.3 s. Later calls take 0.008–0.03 s.

## The signed app

- **Build:** "Pico Sandbox" (`App/`, `PicoSandbox.xcodeproj`) is a menu-bar app that links `SandboxCore`, the same code the command-line tool uses.
  - It signs automatically with team TPKP4XK352, hardened runtime and no App Sandbox.
  - Its entitlements are the app group `group.com.starlingprotocol.pico` and virtualization.
  - Bundle ID `com.starlingprotocol.pico-sandbox`. Xcode registered the app ID and the group.
- **Behavior:**
  - It serves on 127.0.0.1:7438.
  - It writes `picoSandbox.discovery` (version, port, token, status) to the app group, and marks it `stopped` on Quit after shutting every sandbox down cleanly.
- **Checks:**
  - `scripts/mcp-smoke.py` passes 10 of 10 against it.
  - VMs boot in about 0.3 s inside the signed app.

## Through Pico Server (2026-11-30)

**Setup:**
- Pico Server Debug from `main` b16419aa, with PicoCore 2b78b84a and the app group `.pico`.
- Sign-in on, with two new test accounts.
- The Pico Sandbox integration was added from the catalog, and Inkling-2-Mini answered.

**All passed:**
- **Tools offered:** both accounts see the seven tools through Pico Server's `/mcp`. `read_file` and `list_checkpoints` don't ask; the other five require approval.
- **Approve (Responses API):** account A asked for `echo marker > /root/live.txt && cat /root/live.txt`. The turn paused with `mcp_approval_request`, and once approved the sandbox returned the marker.
  - The sandbox log shows a new disk for A's account.
- **Separate accounts:** account B, approved, ran `cat /root/live.txt` and got "No such file", in its own new sandbox.
- **Decline:** B's declined `touch` never reached the sandbox. The log has no call for it, and a later `ls` showed no file.
- **At the same time:** both accounts ran `sleep 3; …` in parallel. Each call took 3.04 s, and both finished in the same second.
- **Web UI:** account A connected with its access key at `127.0.0.1:7426`.
  - Pico's approval card showed the exact command. **Allow once** ran it, and the reply showed A's marker.
  - **Deny** on a second command showed "Declined", and nothing reached the sandbox.
- **Idle shutdown:** B's VM shut down after 60 s without a call.

**Found: reconnecting after a restart failed, and is fixed on the sandbox side.**
- When the app restarted with the same port and token, Pico Server's next call got "Transport error: Session expired", and every retry got "Bad request".
- PicoCore's `MCPClientManager.ensureConnected` replaces a connection only when its address or token changes, or when a legacy SSE stream drops.
- When a streamable-HTTP server forgets the session, the MCP spec says the client starts a new one with `initialize`. PicoCore doesn't, so the connection stays broken until Pico restarts.
- **Fix here:** the app now makes a new token at every launch, as DBngin does. Pico re-reads the published token before every turn, so it reconnects. Checked twice: after a restart, A's file was still there and B's command ran.
- **Still open in PicoCore:** this affects any HTTP MCP server that forgets sessions. PicoXcodeBridge, for example, ends a session after 30 idle minutes.

## The filtered network (2026-11-30)

**How it works:**
- **No network device.** Sandboxes still have no network device, so there's no route out of the VM.
- **The way out:** with `--network` (off by default), each running sandbox gets its own HTTP(S) proxy on the Mac (`EgressProxy`), listening on a Unix socket.
  - Containerization relays that socket into the guest (`UnixSocketConfiguration`, direction `.into`).
  - A small Perl forwarder in the guest listens on `127.0.0.1:3128`. Ubuntu's minimal image has `perl-base`, but no socat or Python.
  - Commands get `http_proxy`/`https_proxy`.
- **What the proxy handles:**
  - **HTTPS:** goes through `CONNECT`, so the proxy sees the host name but never the content.
  - **Plain HTTP:** forwarded on port 80, one request per connection. Ubuntu's mirror uses HTTP, so this is needed.
- **The policy** (`EgressProxy.isAllowed`):
  - The proxy resolves names on the Mac and checks every address. It then connects to the address it checked, so a name can't be re-pointed in between.
  - Only public unicast addresses on ports 80 and 443 are allowed.
  - Blocked:
    - IPv4 loopback, private ranges, carrier-grade NAT, link-local (including 169.254.169.254), multicast, reserved, documentation and benchmarking ranges;
    - IPv6 outside 2000::/3;
    - special blocks inside 2000::/3 (2001::/23, 2001:db8::/32, 6to4, 3fff::/20);
    - the Mac's own current addresses, read from `getifaddrs` on every connection.
  - IPv4-mapped and NAT64 addresses are checked as the IPv4 address inside them.
- **Policy tests:** `Tests/SandboxCoreTests/EgressPolicyTests.swift`, 8 tests with 55 cases. Run them with `swift test --filter EgressPolicyTests`.

**Live checks (`scripts/network-test.sh`):**
- **Real workflows (`tools`), in one 18 s command:**
  - `apt-get update` fetched 36.7 MB in 3 s, and `apt-get install` added `ca-certificates`, `curl`, `git` and `python3-pip`;
  - `curl https://example.com` returned 200;
  - `git clone` of a GitHub repo over HTTPS;
  - `pip download six`;
  - the npm registry answered over HTTPS.
  - The proxy logged 63 HTTP requests to `ports.ubuntu.com` and one HTTPS tunnel each to github.com, pypi.org, files.pythonhosted.org, registry.npmjs.org and example.com.
- **Blocked (`blocked`), all refused with 403:**
  - every one of the Mac's own addresses: its LAN IPv4 addresses, nine public IPv6 addresses, unique-local and link-local;
  - `192.168.1.1`, `10.0.0.1`, `172.16.0.1`, `169.254.169.254`, `fe80::1`, `fd00::1` and `100.100.100.100`;
  - `[::ffff:127.0.0.1]`, and `localtest.me` (which resolves to 127.0.0.1);
  - ports 8080 and 8443.
  - `https://example.com` still worked.
  - Through the proxy explicitly, `localhost`, `127.0.0.1`, `[::1]`, `2130706433`, `0x7f000001`, `0.0.0.0` and `localhost:7426` were all refused.
  - Without the proxy, those loopback names reach only the VM's own loopback, where nothing listens.
- **Through the MCP server** (`serve --network`):
  - the sandbox booted "with the filtered network" in 0.32 s;
  - `CONNECT example.com:443` got 200 and `http://192.168.1.1/` got 403, each logged against the account's hashed name.

**Limits and open points:**
- **HTTP(S) only.** SSH, raw TCP, UDP, ping and the guest's own DNS don't work: there's no route, and names resolve only on the Mac, through the proxy. `git` over SSH won't work; HTTPS remotes do.
- **The router's public IPv4.** If the router forwards port 80 or 443 to this Mac, a sandbox could reach the Mac through the public IPv4 address, which isn't one of the Mac's own addresses. Blocking it means learning that address (for example over STUN). Not done.
- **No allow list or bandwidth limit yet.** The network default (on or off, and whether to use an allow list) is still decision 4 in the plan.
- **The proxy sees host names, not content,** and logs one line per connection.

## The allowlist, with the network on by default (2026-11-30)

**Decided:** the network is on by default, limited to an allowlist that an admin can edit.

**How it works:**
- **The policy:** `NetworkPolicy` has three modes: off, allowed hosts only (the default), and any public host.
  - Entries are exact hosts (`pypi.org`) or subdomain wildcards (`*.githubusercontent.com`, which doesn't match the bare domain). Matching ignores case and a trailing dot.
  - The proxy asks for the policy on every new connection, so a change applies at once.
  - The checks against the Mac, the LAN, link-local and ports other than 80 and 443 apply in every mode.
- **Refusals:** a refused host gets a 403 naming the fix: "example.com isn't on this Mac's sandbox allowlist. An admin can add it in Pico Sandbox's settings." The proxy logs the reason.
- **The default list:** 21 package sources:
  - Ubuntu, PyPI and astral.sh;
  - npm, Yarn and nodejs.org;
  - GitHub, including `*.github.com` and `*.githubusercontent.com`;
  - crates.io and the Rust downloads, the Go module proxy, RubyGems and Maven Central.
- **The app:**
  - It stores the policy as JSON in the shared app group `group.com.starlingprotocol.pico`, under `picoSandbox.network`. It writes the default on first launch, so Pico Server can read or edit the same settings later.
  - Its new Settings window (menu → Settings…, ⌘,) has an internet-access picker and a one-host-per-line list with "Restore Default Hosts". I haven't seen it on screen; it builds and the saved default was read back.
- **The command-line tool:** the network is on by default (`--no-network` turns it off), with `--allow-all-hosts` and a repeatable `--allow <host>`.
- **Image builds** (`provision`) allow any public host, because the build script is the admin's own.

**Checked:**
- **Tests:** `NetworkPolicyTests`, 6 tests, cover exact and wildcard matching, lookalikes (`evil-pypi.org`, `pypi.org.evil.com`, `xgithubusercontent.com`), blank entries, the modes, the default list and JSON. With `EgressPolicyTests`, `swift test` runs 14 tests and they all pass.
- **Through the app's MCP server:** PyPI and npm returned 200, and `objects.githubusercontent.com` answered with GitHub's own 404. `example.com` was refused with the allowlist message, and `192.168.1.1` with 403.
- **`scripts/network-test.sh allowlist`:**
  - with the default list, PyPI and GitHub returned 200 and `example.com` was refused;
  - with `--allow example.com`, it returned 200 while `www.example.com` was still refused;
  - with `--allow-all-hosts`, `example.com` returned 200.
- **`scripts/network-test.sh blocked`,** now run with any public host allowed: every Mac, LAN, link-local, metadata, unique-local and mapped address was still refused (26 × 403), and only `example.com` returned 200.

**Still to do:**
- PicoCore's Pico Sandbox instructions still say the sandbox has no network access.
- Pico Server could show the same setting, but doesn't yet.

## The tools image (2026-11-30)

**How it's built:**
- With no Docker on the Mac, `sandbox-spike provision <name> --script <file>` builds a named base inside a sandbox:
  - it boots a fresh copy of the journaled Ubuntu base with the filtered network and runs the script as root;
  - it shuts the VM down cleanly and keeps the disk as `store/bases/<name>.ext4`, with the script's output in `<name>.log`.
- New and reset sandboxes clone `tools` automatically once it exists, and the plain image until then. Existing sandboxes keep their disks.
- `images/tools.sh` follows the plan's base image list. Node 22, uv and DuckDB are checked against their published SHA-256 before installing: nodejs.org's `SHASUMS256.txt`, and the asset digests in GitHub's release API.
- Commands in every sandbox also get the defaults suited to a model: `PAGER=cat`, `GIT_PAGER=cat`, `NO_COLOR=1`, `TERM=dumb`, `DEBIAN_FRONTEND=noninteractive`, and no pip or npm notices.

**Result:**
- **Build time:** 39 s, with 4 vCPUs and 4 GB.
- **Tools:**
  - git 2.43, ripgrep 14.1, fd 9.0, jq 1.7, yq, Universal Ctags, tmux;
  - Python 3.12.3 with uv 0.13.10, Node 22.23.5 with npm 10.9 and corepack;
  - cmake 3.28, gcc 13.3, sqlite3 3.45, DuckDB 2.0.1, pdftotext 24.02, ast-grep 0.51;
  - numpy, pandas 2.1.4, matplotlib, openpyxl, python-docx, pypdf, pillow, beautifulsoup4, lxml and pyyaml, from Ubuntu's packages.
- **Startup:** a new sandbox cloned it and booted in 0.35 s.
- **Size:** 1.4 GB used inside the disk, against the plan's 1 GB target.
  - Python packages take 351 MB, shared libraries 235 MB, and Node, DuckDB, uv and ast-grep 221 MB.
  - The disk file takes 1.85 GB on the Mac, because blocks freed by the cleanup step stay allocated. That's the "disk files don't shrink" item.
  - It's stored once per Mac however many accounts clone it, so the size matters for building or downloading the image, not per account.
- **DuckDB's download:** 2.0 renamed its CLI download, from `duckdb_cli-linux-arm64.zip` to `duckdb-cli-linux-arm64.tar.gz`. The first build stopped there, at the checksum step.
- **Later the same day:** ffmpeg 6.1, ImageMagick 6.9, DejaVu fonts, and the Cairo and Pango development libraries were added for the tools disk's Manim. Rebuilt, the base takes 57 s, uses 1.9 GB inside the disk and 2.4 GB on the Mac.

## The tools disk (2026-11-30)

**Why a separate disk:**
- Large toolchains would otherwise be copied into every account's disk, and updating them would mean resetting every sandbox.
- Instead, one disk holds them, and every sandbox mounts it read-only at `/opt/tools`. Several VMs can share one file because Containerization's `"ro"` option makes Virtualization open it read-only (`VZDiskImageStorageDeviceAttachment(readOnly: true)`).
- Rebuilding it replaces the file. Running sandboxes keep the file they opened until they stop; the next boot gets the new one. Account disks don't change, so no one is reset.
- apt installs into `/usr`, so system libraries stay in the base. The disk holds only toolchains that live in one directory.

**How it's built:**
- `sandbox-spike build-tools --script images/opt-tools.sh` boots a copy of the current base, with a new, empty, sparse disk (32 GiB capacity) writable at `/opt/tools` and the network open, and runs the script as root.
- The script writes `KEY=VALUE` lines to `/opt/tools/environment`, and the build fails without it. The file is read back after the script, not taken from its output, which keeps only the first megabyte.
- Each sandbox reads that file from the disk it mounted, once when it boots, and its commands get those variables for as long as it runs. A rebuild can change paths, and a running sandbox still has the old disk, so it keeps the old variables. Tested: a sandbox running through a rebuild kept its Java paths, and one booted after it got the new disk's.
- The variables: PATH with the toolchains' `bin` directories, `JAVA_HOME`, `CARGO_HOME=/root/.cargo`, `GOPATH=/root/go` and `TEXMFVAR` under `/root/.cache`. Downloads, builds and caches go to the account's own disk, since `/opt/tools` is read-only.
- Each download is checked against a published SHA-256: go.dev's JSON, rustup's `.sha256` files, Adoptium's API, and GitHub's asset digests for pandoc and TinyTeX.
- The environment has the last word on duplicate variables, because Linux's `getenv` returns the first match: later entries replace earlier ones in place. That has a unit test.

**Result:**
- **Build time:** 36 s with 4 vCPUs and 4 GB, including building pycairo and ManimPango from source. The first try stopped at TinyTeX: its `tlmgr` refuses to install packages until it updates itself.
- **Contents:**

  | Tool | Version | Size |
  |---|---|---|
  | Go | 1.27.4 | 277 MB |
  | Rust (minimal profile, with clippy and rustfmt) | 1.100.1 | 527 MB |
  | Java (Temurin JDK) | 21.0.13 | 347 MB |
  | pandoc | 3.14 | 174 MB |
  | TinyTeX, with Manim's LaTeX packages | TeX Live 2026 | 303 MB |
  | Manim, in its own Python environment | 0.22.1 | 436 MB |

- **Size:** 2.1 GB used inside the disk and 2.2 GB on the Mac, once per Mac.
- **From a fresh sandbox (`scripts/tools-check.sh`):**
  - `/opt/tools` is read-only;
  - Go, Rust and Java each build and run a hello world;
  - pandoc converts Markdown to HTML, and pdflatex makes a PDF;
  - Manim renders a scene with a LaTeX formula and text: an 854×480 H.264 file.
- **Through the app:** `scripts/mcp-smoke.py` now reads the app's own record from the app group and checks that commands see the tools disk: 11 of 11 pass.
- **A catch:** the Manim environment uses the base's Python and its Cairo and Pango libraries. A sandbox cloned from an older base gets the tools disk on its next boot, but Manim fails there until a reset gives it the current base. The other toolchains need only the C library and gcc.

## Idle wakeups (2026-11-30)

A menu-bar app that runs all day should do nothing while idle. `scripts/wakeups.py` counts a process's wakeups without root (`top`'s IDLEW column reads 0 without it).

| The app with no sandboxes running | Wakeups in 30 s | Per second |
|---|---|---|
| Before: one loop checked for idle sandboxes every 2 s | 45 | 1.5 |
| After: each running sandbox has its own idle timer | 33 | 1.1 |

- Each sandbox's timer restarts after every operation, and stopping the sandbox cancels it. With no sandboxes running, the pool sets no timers.
- An idle sandbox still shuts down on time: 60.0 s after its last command, with the app's 60 s timeout.
- **What's left is Hummingbird's.** Every Hummingbird server runs a `DateCache` service that refreshes the HTTP `Date` header once a second (`AsyncTimerSequence(interval: .seconds(1))`). `ApplicationProtocol.run()` always starts it, so there's no option to turn it off. PicoXcodeBridge uses Hummingbird and measured 1.2 wakeups a second.

## Not done yet

- Hummingbird's once-a-second date timer, the last regular wakeup at idle: a change upstream, or serving through HummingbirdCore's `Server` directly.
- A Developer ID-signed app, and a run on macOS 26 (only 27.2.1 is tested).
- The benchmark with a Pico model loaded and generating, and the build benchmark, which needs the `node:22-bookworm` image (381 MB, not downloaded yet).
- The `container run` baseline, which needs Apple's `container` CLI installed.
- Licences for the kernel and `vminitd`.
- Disk files don't shrink, and there's no disk budget per account.
- Blocking the router's public IPv4 address.
- Letting admins add their own tools to the tools disk.
