# Per-user Linux sandboxes for Pico: plan

Draft 4, 2026-11-30. It's revised after Codex's review, adds a benchmark section, and makes the sandbox a separate app. Nothing is built yet.

## Goal

Give Pico's models a real Linux computer for each user. The model gets a shell, git, Python, Node and command-line tools such as `gog`. The sandbox:

- runs on the user's own Mac;
- keeps its files;
- can go back to an earlier version;
- starts quickly.

It's for Pico Server (several accounts) and Pico Studio on the Mac (one user).

**Not in the first version:**
- desktops, screenshots or computer use;
- macOS or Windows guests;
- iOS;
- machines in the cloud or on other Macs;
- third-party MCP clients, which come later with their own credentials;
- the Mac App Store.

## Alternatives

The local alternatives we looked at: smolvm, microsandbox, Docker Sandboxes, Apple's `container` CLI, Lume, Tart and OrbStack. None serves MCP over HTTP. smolvm and microsandbox are the fallback if building our own fails.

## What we're building on

- **Apple's [Containerization](https://github.com/apple/containerization) package** (Apache-2.0). It provides the VM, OCI images, ext4 disks, and running processes through `vminitd` over vsock. It runs each container in its own lightweight VM through Virtualization.framework.
  - **The layers:**
    - **Virtualization.framework** is part of macOS and closed source. It provides VMs, virtual devices, vsock, pause and resume, and saving a paused VM's memory to a file (macOS 14+).
    - **Containerization** is an open-source Swift package built on top. It adds Linux containers: OCI images, ext4 disks, a tuned kernel setup, and `vminitd` inside the guest for running processes.
    - **Apple's `container` CLI** is an app built on Containerization.
    - We'd use Containerization as a library, much as `container` does.
  - **Pause and resume:** Containerization wraps them.
  - **Saving a VM's memory to disk:** Containerization doesn't wrap this. Its `VZVirtualMachineInstance` exposes the underlying `vzVirtualMachine`, so the app could call `saveMachineStateTo(url:)` and `restoreMachineStateFrom(url:)` itself. Whether Containerization's VM configuration passes `validateSaveRestoreSupport()` is a spike question.
- **What Pico owns:** account isolation, disk recovery and resource limits.
- **Distribution:** outside the App Store, Developer ID and notarized. It needs macOS 26 and may use macOS 27 features. Pico Server stays on macOS 15.
- **The connection:** MCP over HTTP.

## Where it runs (Decision 1)

**Decided 2026-11-30: a separate app** (working name: the sandbox app).

**Why not the Xcode bridge.** Linux sandboxes are useful to people with no interest in Xcode, so they shouldn't ship inside PicoXcodeBridge. Draft 2 suggested bundling them only to reuse the bridge's plumbing.

**The app:**
- **Distribution:** Developer ID and notarized, macOS 26+, outside the App Store, with its own installer and updates.
- **Form:** a menu bar app with a settings window. It is long-lived and holds every sandbox.
- **The connection:**
  - It serves MCP over HTTP on 127.0.0.1 with its own token.
  - It publishes its discovery (port, token, status) in the shared app group under its own key, as the bridge does with `mcpBridge.discovery`.
  - The bridge already reaches the app group from outside the App Store, so the same setup applies here.
- **PicoCore** reads that discovery the way `MCPCompanionBridge` reads the bridge's.
- **The VM code** runs off the main thread. If a hang in it turns out to freeze the menu or the server, move it into a helper process then, not up front.
- **Code shared with the bridge** (the HTTP MCP server setup, token and discovery) is copied at first. Extract a small shared package only if both keep growing the same code.
- **The spike starts in this app's own repo,** and whatever survives the spike stays there.

## How it works

### The app

- **One sandbox per Pico account,** each with **one writable ext4 disk**, created as an APFS clone of the base image's disk.
- **Lifecycle.** A sandbox starts on demand and is put away when idle. Start with **one active VM**, and set the concurrency limit from the spike's measurements.
  - Pico's models need most of the unified memory on the same Mac, so the limits are part of the design.
  - **There are three ways to put a sandbox away.** The spike's benchmarks decide which ones to use, and after how long:
    - **Pause.** The VM stays in memory and resumes almost instantly. It frees no memory.
    - **Save to disk.** Write the paused VM's memory to a file, then stop it. This frees the memory, and running processes come back when it's restored. It costs disk space and save and restore time.
    - **Shut down.** A clean guest shutdown frees the memory, keeps the files, and loses running processes. The next command waits for a cold boot.
  - Guest memory freed inside the VM isn't returned to the Mac, so only saving to disk or shutting down gives memory back.
- **Commands** run through `vminitd` with a timeout (default 60 s). They return stdout, stderr and the exit code as separate fields. Files are written and read through exec, or Containerization's copy-in and copy-out.
- **Checkpoints (versioning).**
  - **First:** one manual checkpoint, taken after a clean guest shutdown, as an APFS clone of the user's disk file.
  - **Restore:** swap the clone in, keeping the state before the restore as a checkpoint so it can be undone. It must recover if the app quits during a restore: write the swap as a journaled step, and finish or roll it back at the next launch.
  - **A host disk budget** that counts checkpoints along with the disks.
  - **Later, once that works on macOS 26:** automatic checkpoints, retention rules, and macOS 27's DiskImageKit layered disks.
- **Network.**
  - **First prototype:** no network device and no host mounts, so it runs fully offline.
  - **Then:** an HTTP/HTTPS proxy on the host, reached over vsock, which decides what's allowed. Before turning it on:
    - test real git and package-manager workflows: `git clone https://…`, apt, pip and npm;
    - verify that it blocks the Mac, the LAN and link-local addresses, over **both IPv4 and IPv6**.
  - SSH and other raw TCP would need a userspace network stack, so that comes later if at all.
- **Kernel and init.**
  - Download Kata's kernel on first run, as `container system start` does, rather than shipping a GPL-2.0 binary.
  - `vminitd` comes from Containerization, either as a prebuilt init image or built with the `container` CLI.
- **Credentials for CLIs such as `gog`.** Hold off until we decide how to handle credentials kept on the disk and in its checkpoints. Then schedule `gog` sign-in.

### What the model sees (MCP tools)

One sandbox per account, created automatically, so there are no tools to create, list or pick machines.

| Tool | What it does | Pico preset |
|---|---|---|
| `run` | Runs a bounded shell command (`command`, `timeout_seconds`, `cwd`). Returns stdout, stderr and the exit code. Long output shows its last 2,000 lines or 50 KB; the whole output is saved in `/tmp/pico-run`, which keeps the newest 20 | Ask |
| `write_file` | Writes text to a path in the sandbox, making its folders | Ask |
| `read_file` | Reads a file, with offset and limit: up to 2,000 lines or 50 KB, then a line saying which offset continues | Allow |
| `edit_file` | Replaces exact text: a list of `old_text`/`new_text`, each matching one place in the original file | Ask |
| `grep` | Searches file contents with ripgrep: pattern, path, glob, ignore case, literal, context; 100 matches by default | Allow |
| `find` | Finds files by glob with fd; 1,000 results by default | Allow |
| `list_files` | Lists a folder, `/` after folders, hidden entries included; 500 by default | Allow |
| `share_file` | Sends one file, up to 25 MB, to the chat: an image as MCP image content, audio as audio, anything else as an embedded resource, each naming its `sandbox://` path. The VM copies at most 25 MB plus one byte first, so a growing or sparse file can't send more | Allow |
| `list_checkpoints` | Lists saved versions | Allow |
| `create_checkpoint` | Saves a version with a label. It stops the VM cleanly first. An account keeps its 10 newest; older ones go, automatic undo ones first | Ask |
| `delete_checkpoint` | Deletes a version, freeing the space only it kept | Ask |
| `restore_checkpoint` | Goes back to a version; undoable | Ask |
| `reset_sandbox` | Starts fresh from the base image; the old disk stays as a checkpoint | Ask |

### Accounts and access

- **The token is for Pico only.**
  - Whoever holds it can name any account, so it's published to Pico only, through the app group, and never shown in the app's UI for other clients.
  - Third-party MCP clients get their own sandbox-bound credentials in a later release.
- **The account travels in `_meta`.** The app reads the account from each `tools/call` in `_meta`, for example `"pico.ai/user": "<id>"`.
  - The app treats it as routing data from trusted Pico, which is safe only because of that token.
  - A call **without** an account is **rejected**. There is no shared default sandbox.
  - Pico Studio sends its own single user explicitly.
- **Where Pico gets the ID.** PicoCore already knows the account for each call: `ToolContext.userID` on the request. `ToolRegistry.execute` also binds it per call as `ToolExecutionContext.userID`. MCP tools are injected into the generation request (`MCPToolInjection`), so the spike checks that the MCP call path sees the right account.
  - PicoMCPClient adds it only for servers whose configuration asks for it, so ordinary MCP servers never receive account IDs.
  - It can be a salted hash, so account names never reach the app.
  - The pinned MCP SDK's `CallTool.Parameters` already has `_meta`.
- **Approvals** still run in Pico: the preset above, plus Pico Server's per-account `toolAccess`.

### Changes in PicoCore

- A catalog entry for the sandbox app that reads its discovery key, plus a preset and instructions.
- `_meta` with the account, for servers that ask for it.

### Images

- **Base image:** Ubuntu 24.04 or Debian slim (arm64), with git, curl, python3 and uv, node and jq; `gog` once credentials are decided.
  - It's built from a Dockerfile and published to GHCR with a version.
  - Target: under 1 GB.
- **Updates:** a new base version applies to new or reset sandboxes.

## Phase 0: spike

The first code in the sandbox app's own repo. No network device, no host mounts.

**First milestone (the pass line):**
- Pico runs a bounded command that writes a file, stops the VM, starts it again, and reads the file back.
- A second Pico account can neither read nor restore that disk.

Questions to answer, with numbers:

1. **Boot and exec** through Containerization from a Developer ID-signed app on macOS 26 and 27.
2. **Persistence:** files in `~`, `/tmp`, `/opt` and `/root` are still there after a stop and start.
3. **Checkpoint and restore:**
   - one manual checkpoint after a clean shutdown;
   - the right file contents after a restart and after a restore;
   - recovery when the app is killed during a restore;
   - disk use measured against a budget.
4. **Two accounts through Pico Server:**
   - concurrent calls from two accounts;
   - a reconnect;
   - a call without an account is rejected;
   - a real deny/approve flow (declining `run` doesn't execute it, approving does).
5. **Performance:** the benchmarks below, with and without a Pico model loaded. Apple's sub-second figure is for container startup under optimized conditions.
6. **Baseline:** the same steps with an ordinary Apple `container run`, the lower-effort option.
   - Not `container machine`: by default it mounts the Mac's home folder read-write and forwards the SSH agent, which is wrong for commands a model runs.
7. **Sources and licences** for the kernel and `vminitd`.

### Benchmarks

The spike includes a benchmark that runs the whole lifecycle from one command and writes the results to a JSON file. It runs each step 20 times and reports the median and the 95th percentile. It reruns unchanged on macOS 26 and 27 and on other Macs.

**Times:**

| Step | What it measures |
|---|---|
| First provisioning | Pull and unpack the base image, and make its ext4 disk. Once per base version |
| New sandbox | APFS clone of the base disk for a new account |
| Cold boot | Start the VM until the first command (`true`) returns |
| Command round trip | `true` and `echo` on a running VM; also writing and reading a 1 MB and a 100 MB file |
| Pause / resume | Until the next command returns |
| Save to disk / restore | The paused VM's memory to a file and back, until the next command returns. Also checks whether the connection to `vminitd` survives a restore or must be redialed |
| Shut down | A clean guest shutdown until the VM has stopped |
| Checkpoint / restore checkpoint | The clone and the journaled swap, plus the cold boot after a restore |
| Reset | A new disk from the base image, until the first command |

**Memory and disk:**
- Host memory used by the VM process:
  - after boot, at idle;
  - at its peak during a real build, for example `npm install` plus a small compile;
  - after pause, after save to disk, and after shutdown.
- The save file's size compared with the VM's memory setting.
- Disk use for the base image, one account's disk after the build, and each checkpoint. APFS clones share unchanged blocks, so this needs allocated size, not file size.

**Under load:**
- **Run everything twice:** with no model loaded, and with a mid-size Pico model loaded and generating.
- **Record the model's tokens per second** with and without a busy VM, so we can see what a sandbox costs Pico itself.

**Settings:** 1 and 2 vCPUs, and 1, 2 and 4 GB of memory.

**For comparison:**
- Run the same steps through `container run`.

**Filtered network, after the offline milestone passes:**
- real git and package-manager workflows through the proxy;
- the Mac, LAN and link-local addresses blocked over IPv4 and IPv6.

**Result:** the measurements, a go/no-go, and a revised plan. **No-go fallback:** smolvm or microsandbox behind the same app.

## After the spike

- **Private preview:**
  - the sandbox app with its menu bar, settings (on/off, limits, reset, checkpoints), notarized download and updates;
  - the PicoCore entry;
  - tests with Swift Testing, plus `xcodebuild test -scheme PicoCI` evidence.

  Four to six weeks in total looked plausible, including the spike. The app's own install and update work adds to that.
- **Shared release:** several accounts by default, concurrency limits set from the measurements, automatic checkpoints and retention, the filtered network, `gog` with a credentials plan, and admin controls. Estimate this after the spike proves the behaviors above.
- **Later:** credentials for third-party clients, background jobs, image updates in place, jj history, DiskImageKit, a userspace network stack for SSH, and an App Store review.

## Decisions for you

1. **Decided.** Pico Sandbox ships as a separate app and uses Sparkle for updates. Its final name remains open. [Installation and releases](../README.md#install)
2. Base distribution and tool list.
3. Starting limits: memory, vCPUs, disk budget, idle timeout. Concurrency comes from the spike.
4. Network default once the proxy exists: internet on or off, and whether to use an allow list.
5. On Pico Server: who may use sandboxes, and whether admins may read users' sandboxes.
6. Credentials kept on disks and in checkpoints, for `gog` and similar tools.

## Risks

- **Containerization is pre-1.0 and changes fast:** 0.49.0 shipped on Oct 9 and 0.57.0 on Nov 18, 2026. Pin a version and keep it behind one small layer in the app.
- **Memory competes with Pico's models.** Measure with a model loaded and start with one active VM.
- **Isolation between accounts** rests on the app's Pico-only token and on `_meta` being set only by Pico. Test it in the spike.
- **The proxy carries only HTTP and HTTPS,** and it must block IPv6 as well as IPv4.
- **Restores can be interrupted,** so they need journaled swaps and a disk budget.
- **A saved VM memory file must match its disk.** Restoring a checkpoint, or resetting, must delete any saved memory file first. Restoring old memory over a newer disk corrupts the file system.
- **Saved memory files contain whatever was in the guest's memory,** including any credentials. That belongs in the credentials decision.
- **GPL obligations if we ship the kernel.** Downloading it avoids that.
- **Found in the spike: the ext4 disks have no journal.** Containerization's formatter makes ext4 without one, and the guest boot log confirms "r/w without journal". A crash of the app or the Mac while a sandbox writes can leave the disk inconsistent, and nothing checks it at boot. Options: add a journal to each account disk (`tune2fs -O has_journal`) or check the disk before boot. Decide before the private preview.
- **Found in the spike: saving to disk breaks Containerization's own connection to `vminitd`.** New commands work after a restore, but the container's long-lived connection doesn't, so a normal stop fails afterwards. Using save to disk needs a redial in Containerization, as an upstream change or a small fork.
- **Found in the spike: disk files likely don't shrink.** An account disk that held a 512 MB file deleted in the guest still has those blocks allocated on the Mac (751 MB after one benchmark run). The disk budget needs a way to give space back (TRIM, or compacting on checkpoint). Not yet verified.

## References

- Containerization: https://github.com/apple/containerization (README "Design" section, `LinuxContainer`, `LinuxProcess`, the `cctl` examples, `kernel/`).
- `container machine` defaults: https://github.com/apple/container/blob/main/docs/container-machine.md
- How `container` installs its kernel: https://github.com/apple/container/blob/main/docs/tutorials/start-here.md
- Memory freed in the guest isn't returned to the Mac: https://github.com/apple/container/blob/main/docs/technical-overview.md
- APFS: https://developer.apple.com/documentation/foundation/about-apple-file-system · DiskImageKit: https://developer.apple.com/documentation/DiskImageKit
- How the Xcode bridge does its server, token and discovery, to copy from: `PicoXcodeBridge/Sources/XcodeBridgeCore/BridgeServer.swift` (`respond(to:)`). How PicoCore reads it: `Sources/PicoMCPClient/MCPCompanionBridge.swift`.
- Per-call identity: `Sources/PicoCore/Tools/Core/ToolExecutionContext.swift`.
