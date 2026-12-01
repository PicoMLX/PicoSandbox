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

1. **Containerization already does the base-plus-clone part.**
   - Its `SnapshotManager` unpacks an image once into an ext4 file and gives each container an APFS clone of it.
   - Account disks use it directly, and our own code only handles checkpoints and the restore journal.
2. **Pause and resume exist only on the VM.** `LinuxContainer` 0.57.0 has no pause or resume, so they go through `withVirtualMachineInstance`, outside the container's own state.
3. **The ext4 disks have no journal.**
   - The guest logs "mounted filesystem … r/w without journal".
   - A crash while a sandbox writes can leave its disk inconsistent, and nothing checks it at boot.
   - Needs a fix before the private preview: add a journal, or check the disk before boot.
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

## Not done yet

- A Developer ID-signed app, and a run on macOS 26 (only 27.2.1 is tested).
- The benchmark with a Pico model loaded and generating, and the build benchmark, which needs the `node:22-bookworm` image (381 MB, not downloaded yet).
- The `container run` baseline, which needs Apple's `container` CLI installed.
- Licences for the kernel and `vminitd`.
- The filtered network.
