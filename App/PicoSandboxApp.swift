import AppKit
import Combine
import SandboxCore
import Sparkle
import SwiftUI

@main
struct PicoSandboxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            SandboxMenu(controller: delegate.controller, updates: delegate.updates)
        } label: {
            Image(nsImage: delegate.controller.menuBarImage)
                .accessibilityLabel("Pico Sandbox")
            if delegate.updates?.availableVersion != nil {
                Text("↑").accessibilityLabel("Update available")
            }
        }
        .menuBarExtraStyle(.menu)

        Window("Fil in Pico Sandbox", id: FilWindow.id) {
            FilWindow(pairing: delegate.controller.filPairing)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .defaultSize(width: 1100, height: 760)
        .commandsRemoved()

        Settings {
            NetworkSettingsView(updates: delegate.updates)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = SandboxController()
    #if DEBUG
    let updates: SandboxUpdates? = nil
    #else
    private(set) lazy var updates: SandboxUpdates? = SandboxUpdates(activity: controller.activity)
    #endif
    private var terminationSignal: (any DispatchSourceSignal)?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // WebKit can close a socket while the VM is still relaying a response.
        // Let the write fail with EPIPE instead of terminating every sandbox.
        signal(SIGPIPE, SIG_IGN)
        // SIGTERM would skip applicationWillTerminate and leave the published status at
        // "running"; quit through AppKit instead, as PicoXcodeBridge does.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
        source.resume()
        terminationSignal = source
        controller.start()
        updates?.start()
    }

    /// Waits for every sandbox to shut down cleanly, so no disk is left mid-write.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        Task {
            await controller.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.publish(status: "stopped")
    }
}

// MARK: - Menu

struct SandboxMenu: View {
    let controller: SandboxController
    let updates: SandboxUpdates?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(controller.statusDescription)
        if let message = controller.lastError {
            Divider()
            Text(message)
        }
        Divider()
        Button("Open Fil…") {
            NSApp.activate()
            openWindow(id: FilWindow.id)
        }
        .disabled(controller.port == nil)
        Button("Settings…") {
            // A menu-bar app has to come to the front for its Settings window to show.
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")
        Button("Open Data Folder") { NSWorkspace.shared.open(SandboxService.defaultRoot) }
        Divider()
        if let updates {
            if let version = updates.availableVersion {
                Text("Version \(version) is available")
            }
            Button("Check for Updates…") { updates.checkForUpdates() }
                .disabled(!updates.canCheckForUpdates)
        }
        Button("Quit Pico Sandbox") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - Controller

/// Runs the sandbox server and tells Pico where it is.
@MainActor
@Observable
final class SandboxController {
    let activity: SandboxToolActivity
    let filPairing: FilPairing

    init() {
        let activity = SandboxToolActivity()
        self.activity = activity
        filPairing = FilPairing(activity: activity)
    }
    /// The app group Pico Server, Pico Studio and PicoXcodeBridge share.
    static let appGroups = ["group.com.starlingprotocol.pico"]
    static let port = 7438

    private(set) var port: Int?
    private(set) var lastError: String?
    private var token: String?
    private var serverTask: Task<Void, Never>?

    /// The Pico mark in a frame, with an SF Symbols badge while starting or after an error.
    var menuBarImage: NSImage {
        Self.menuBarImage(lastError != nil ? .picoSandboxTrianglebadgeExclamationmark
                          : port == nil ? .picoSandboxBadgeClock : .picoSandbox)
    }

    /// A symbol as the menu bar shows it, the frame and badge a lighter tone than the bars.
    /// MenuBarExtra drops a symbol's hierarchical tones, so the symbol is drawn into a template
    /// image, where its transparency carries them and the menu bar still tints it. Every state
    /// gets the badged symbols' size, with the frame top left, so the item keeps its width.
    private static func menuBarImage(_ resource: ImageResource) -> NSImage {
        let symbol = NSImage(resource: resource)
        let toned = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(hierarchicalColor: .black)) ?? symbol
        let size = NSImage(resource: .picoSandboxBadgeClock).size
        let image = NSImage(size: size, flipped: false) { _ in
            toned.draw(in: NSRect(origin: NSPoint(x: 0, y: size.height - toned.size.height), size: toned.size))
            return true
        }
        image.isTemplate = true
        return image
    }

    var statusDescription: String {
        if let port { return "Serving Pico on 127.0.0.1:\(port)" }
        return lastError == nil ? "Starting…" : "Stopped"
    }

    func start() {
        NetworkSettings.saveDefaultIfMissing()
        serverTask = Task {
            do {
                try await SandboxService.serve(
                    port: Self.port, idleSeconds: 60, maxRunning: 2, networkPolicy: { NetworkSettings.load() },
                    activity: activity, filPairing: filPairing
                ) { port, token in
                    await MainActor.run { self.didStart(port: port, token: token) }
                }
            } catch is CancellationError {
            } catch {
                didFail(error)
            }
        }
    }

    func stop() async {
        filPairing.close()
        serverTask?.cancel()
        await serverTask?.value
        publish(status: "stopped")
    }

    private func didStart(port: Int, token: String) {
        self.port = port
        self.token = token
        lastError = nil
        publish(status: "running")
    }

    private func didFail(_ error: any Error) {
        filPairing.close()
        lastError = "\(error)"
        publish(status: "failed")
        port = nil
    }

    /// Writes the port, token and status where Pico looks. Without a port there's nothing to
    /// connect to, so the entry is removed. The network settings (`NetworkSettings`) live in the
    /// same app group, so Pico Server can read them too.
    func publish(status: String) {
        for group in Self.appGroups {
            guard let defaults = UserDefaults(suiteName: group) else { continue }
            if let port, let token,
               let data = try? SandboxService.discoveryJSON(port: port, token: token, status: status) {
                defaults.set(data, forKey: SandboxService.discoveryKey)
            } else {
                defaults.removeObject(forKey: SandboxService.discoveryKey)
            }
        }
    }
}

// MARK: - Network settings

/// The network policy, kept in the shared app group so Pico Server can show or edit the same
/// settings later. The proxy reads it on every new connection, so a change applies at once.
enum NetworkSettings {
    static let appGroup = "group.com.starlingprotocol.pico"
    static let key = "picoSandbox.network"

    static func load() -> NetworkPolicy {
        guard let data = UserDefaults(suiteName: appGroup)?.data(forKey: key),
              let policy = try? JSONDecoder().decode(NetworkPolicy.self, from: data) else { return .default }
        return policy
    }

    static func save(_ policy: NetworkPolicy) {
        guard let data = try? JSONEncoder().encode(policy) else { return }
        UserDefaults(suiteName: appGroup)?.set(data, forKey: key)
    }

    /// Writes the default on first launch, so other apps in the group see what applies.
    static func saveDefaultIfMissing() {
        if UserDefaults(suiteName: appGroup)?.data(forKey: key) == nil { save(.default) }
    }
}

struct NetworkSettingsView: View {
    let updates: SandboxUpdates?
    @State private var mode = NetworkSettings.load().mode
    @State private var hosts = NetworkSettings.load().allowedHosts.joined(separator: "\n")

    var body: some View {
        Form {
            Picker("Internet access", selection: $mode) {
                Text("Allowed hosts only").tag(NetworkPolicy.Mode.allowList)
                Text("Any public website").tag(NetworkPolicy.Mode.anyPublicHost)
                Text("Off").tag(NetworkPolicy.Mode.off)
            }
            Section {
                TextEditor(text: $hosts)
                    .font(.body.monospaced())
                    .frame(minHeight: 240)
                Button("Restore Default Hosts") {
                    hosts = NetworkPolicy.defaultAllowedHosts.joined(separator: "\n")
                }
            } header: {
                Text("Allowed hosts")
            } footer: {
                Text("One host per line. *.example.com allows every subdomain of example.com, but not example.com itself.")
            }
            .disabled(mode != .allowList)
            Text("Whatever this says, sandboxes never reach this Mac, your local network or link-local addresses, and use only ports 80 and 443. Changes apply to the next connection.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let updates {
                Section("Updates") {
                    Toggle("Check for Updates Automatically", isOn: Binding(
                        get: { updates.automaticallyChecksForUpdates },
                        set: { updates.setAutomaticChecks($0) }
                    ))
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onChange(of: mode) { save() }
        .onChange(of: hosts) { save() }
    }

    private func save() {
        let list = hosts.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        NetworkSettings.save(NetworkPolicy(mode: mode, allowedHosts: list))
    }
}

// MARK: - Updates

@MainActor
@Observable
final class SandboxUpdates: NSObject, SPUUpdaterDelegate, @MainActor SPUStandardUserDriverDelegate {
    private let activity: SandboxToolActivity
    @ObservationIgnored private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self
    )
    @ObservationIgnored private var observations: Set<AnyCancellable> = []
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var availableVersion: String?

    init(activity: SandboxToolActivity) {
        self.activity = activity
    }

    func start() {
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
            .store(in: &observations)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] in self?.automaticallyChecksForUpdates = $0 }
            .store(in: &observations)
        controller.startUpdater()
    }

    func setAutomaticChecks(_ enabled: Bool) {
        controller.updater.automaticallyChecksForUpdates = enabled
    }

    func checkForUpdates() {
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { availableVersion = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        availableVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        availableVersion = nil
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        availableVersion = item.displayVersionString
        return false // Leave Sparkle in charge of installation on quit or at the user's request.
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        if activity.prepareForUpdate() { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Restart Pico Sandbox while work is running?")
        alert.informativeText = String(localized: "Restarting now closes Fil and can interrupt a command or checkpoint. Choose Install Later to finish your work.")
        alert.addButton(withTitle: String(localized: "Install Later"))
        alert.addButton(withTitle: String(localized: "Restart Now"))
        NSApp.activate()
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        return activity.prepareForUpdate(interruptActiveCalls: true)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        activity.resumeAfterUpdateAttempt()
    }
}
