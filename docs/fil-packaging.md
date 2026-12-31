# Fil on the shared tools disk

The [installer](../Sources/SandboxCore/Resources/install-fil.sh) builds [Fil](https://github.com/MengTo/fil/tree/53af51c67eea6170bdc29c83d1f4c2921d472086) inside a disposable Ubuntu 24.04 arm64 guest. Pico Sandbox mounts the resulting disk read-only at `/opt/tools`. All accounts share the program files. Each account keeps its own database, files and keys in `/root/.fil` on its writable disk.

## First use

When there is no tools disk, an approved `fil` or `fil_open` call starts one shared build in a temporary VM. The builder uses at least 4 GiB of guest memory, a 6 GiB sparse tools disk and the configured internet policy. The resulting Fil-only disk used about 670 MiB in a clean build. Allow access to the Ubuntu package mirrors, `nodejs.org`, `codeload.github.com` and the npm registry during installation. Look in `store/tools/opt-tools.log` under the data directory if a download or build fails. An administrator can also prepare the disk before disabling internet access.

Only the account that requests Fil starts its own Fil process. It runs until that sandbox stops or the service needs a new browser origin. The Mac window keeps its VM active, uses a temporary WebKit data store and connects through an authenticated loopback relay. Closing the window closes the relay and its WebSockets. Checkpointing or resetting the sandbox disconnects the window. A checkpoint includes the Fil database and files.

## Build and verify

For a developer build, run `scripts/build.sh` and `scripts/fetch-kernel.sh` once from the repository root. Choose **one** of the following builds. A successful build replaces the entire shared tools disk. Restart running guests to pick up the new disk.

For the full tool set, including Fil, use the provisioned tools base. Skip the first command if you already have that base.

```sh
.build/debug/sandbox-spike provision tools --script images/tools.sh
.build/debug/sandbox-spike build-tools --memory 4096 --script images/opt-tools.sh
```

For a Fil-only disk on plain Ubuntu, use a separate development installation if you need to keep an existing full tools disk.

```sh
.build/debug/sandbox-spike build-tools --memory 4096 --script Sources/SandboxCore/Resources/install-fil.sh
```

Run `scripts/fil-package-check.sh` against either build. If you built with `--root`, set `PICO_SANDBOX_DATA` to that directory for the check. It boots the dedicated `fil-package-check` account without internet access, verifies the read-only mount, starts the manual launcher and compares the served page with the prebuilt HTML. It checks that MCP rejects an unauthenticated request, the data directory and key have private permissions, and the account lock is released on shutdown. The test leaves the account disk in place and can run again.

To exercise the MCP tools, use a disposable data directory with a kernel and base image. Start `.build/debug/sandbox-spike serve --root /path/to/test-data` and in another terminal run the following command.

```sh
python3 -I scripts/mcp-smoke.py /path/to/test-data/discovery.json --fil-only
```

The check creates test accounts, a document, a prompt and a checkpoint. It verifies that the second account cannot list or read the first account’s canvas, even by ID. Run once with no tools disk for automatic installation, then restart the server with `--no-network` and repeat for offline use. To exercise the Mac window, follow the [pairing steps](../README.md#use-fil-in-pico-sandbox) in the app, check that the canvas appears, close the window and verify that the old code fails.

## How it works

- The standalone installer uses Ubuntu package mirrors for missing build prerequisites, Node's release server, GitHub's source archives and the npm registry. It verifies both archives before extraction and installs Linux arm64 dependencies from the upstream lockfile with `npm ci --ignore-scripts`. When the host detects the marker in [images/opt-tools.sh](../images/opt-tools.sh), it copies the bundled installer to `/tmp/install-fil.sh` in the disposable guest. The full tools build runs it there.
- The private runtime lives at `/opt/tools/fil-node/bin/node`. Even guests created before Node was added to the base can use it. Neither launcher runs npm or downloads dependencies at startup.
- The managed service uses a Unix socket. For diagnostics inside a guest, `/opt/tools/bin/fil` runs the original server on guest loopback, with `PORT` defaulting to 4747. Both launchers take the same exclusive lock at `/root/.fil.lock` to keep two servers from opening one database. Stop the managed instance before using the manual launcher.
- No provider keys are needed to edit a canvas. The package includes no credentials and enables no outbound provider access. Processes with root access inside the same guest can read the account's files, including its vault key. Treat checkpoints as sensitive and keep production provider credentials out of a guest where untrusted commands can run.

## Update the package

Review the new source and its lockfile, then update the commit and archive digest together in the installer. Compare a new archive with the reviewed Git tree before accepting a changed digest. Check the [Node release checksums](https://nodejs.org/dist/v22.24.0/SHASUMS256.txt) when changing the runtime. Rebuild and repeat the offline check.

The installer retains Fil's upstream source, build inputs, `LICENSE`, `TRADEMARKS.md`, `THIRD_PARTY_NOTICES.md`, `licenses/` and installed package notices under `/opt/tools/fil`. Its `REVISION` file identifies the source commit. Node's licence is in `/opt/tools/fil-node/LICENSE`. Before redistributing a built disk, review [Fil's AGPL licence](https://github.com/MengTo/fil/blob/main/LICENSE), [branding terms](https://github.com/MengTo/fil/blob/main/TRADEMARKS.md) and [third-party notices](https://github.com/MengTo/fil/blob/main/THIRD_PARTY_NOTICES.md), including the separate libraries bundled by npm.
