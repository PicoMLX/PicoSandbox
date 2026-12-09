# PicoSandbox

Per-account Linux sandboxes for Pico, built on Apple's Containerization
package. PicoSandbox is a working name. It will be a separate app,
distributed outside the Mac App Store, for macOS 26 and later.

Status: spike. The plan is in `docs/plan.md`.

## Install

Download the app ZIP attached to the latest stable release when available. Quit any running copy of Pico Sandbox, unzip the download, move **Pico Sandbox.app** into **Applications**, and open it. [GitHub releases](https://github.com/PicoMLX/PicoSandbox/releases)

If your current version has no **Check for Updates…** command, install the first updater-enabled version this way once. With automatic updates enabled, the app downloads new versions in the background and installs a prepared update when you next quit. Choose **Check for Updates…** in its menu-bar menu to check immediately.

## Connect to Pico

Open Pico Sandbox on the same Mac as Pico. Its menu-bar status shows **Serving Pico** when it is ready. In Pico, choose **Add Connector**, select **Pico Sandbox**, and save the connection. Pico reads the address and access token from the shared app group. If the service is unavailable, check Pico Sandbox’s menu-bar status.

## Publish a stable update

1. Set a numeric marketing version and increment the integer build number, including when rebuilding a release. Archive the Release configuration in Xcode, distribute through **Direct Distribution**, and export the notarized app. Use the original bundle identifier and team TPKP4XK352.
2. On the release Mac, locate the `bin` directory in the project's resolved Sparkle artifact (`SourcePackages/artifacts/sparkle/Sparkle/bin`), or use the tools from the matching Sparkle release. The signing account in the login Keychain is `com.starlingprotocol.pico-sandbox`. Keep its backup in the team's private credential store. For a replacement release machine, restore the existing key with Sparkle's `generate_keys --account com.starlingprotocol.pico-sandbox -f <backup-file>`.
3. In an up-to-date worktree, prepare the update in a new directory. The script checks the stapled ticket, Developer ID signature, embedded update key and build number. It signs and verifies the final ZIP and prepares the feed against the existing release history.

   ```sh
   bash scripts/prepare-release.sh "/path/to/export/Pico Sandbox.app" "/path/to/Sparkle/bin" "/tmp/PicoSandbox-release"
   ```

4. In this repository's GitHub Releases, create a draft for the exact tag printed by the script, targeting the archived commit. Attach the generated ZIP under its original name, add release notes and publish it as a stable release. Keep each published archive immutable. Before promoting its feed, download the asset anonymously from the generated enclosure URL and compare its SHA-256 with the staged ZIP.
5. Copy the staged `appcast.xml` to `updates/appcast.xml`, review the diff, and merge it into `main`. Configure **Settings › Pages › Source › GitHub Actions** once. The **Publish update feed** workflow serves the file at [the stable update URL](https://picomlx.github.io/PicoSandbox/appcast.xml). Its manual dispatch on `main` can publish the initial empty feed or retry a deployment.
6. From a prior updater-enabled build installed in Applications, run **Check for Updates…**, complete the update, and confirm Pico reconnects. Test automatic download separately with an older build and automatic updates enabled. To withdraw an update, revert the feed entry. To repair users who already installed it, publish a higher build number.

## License

MIT. See `LICENSE`.
