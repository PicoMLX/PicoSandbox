import AppKit
import SandboxCore
import SwiftUI

@main
struct PicoSandboxApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            SandboxMenu(controller: delegate.controller)
        } label: {
            Image(systemName: delegate.controller.symbolName)
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = SandboxController()
    private var terminationSignal: (any DispatchSourceSignal)?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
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

    var body: some View {
        Text(controller.statusDescription)
        if let message = controller.lastError {
            Divider()
            Text(message)
        }
        Divider()
        Button("Open Data Folder") { NSWorkspace.shared.open(SandboxService.defaultRoot) }
        Divider()
        Button("Quit Pico Sandbox") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - Controller

/// Runs the sandbox server and tells Pico where it is.
@MainActor
@Observable
final class SandboxController {
    /// The app group Pico Server, Pico Studio and PicoXcodeBridge share.
    static let appGroups = ["group.com.starlingprotocol.pico"]
    static let port = 7438

    private(set) var port: Int?
    private(set) var lastError: String?
    private var token: String?
    private var serverTask: Task<Void, Never>?

    var symbolName: String {
        lastError != nil ? "exclamationmark.triangle" : port == nil ? "shippingbox" : "shippingbox.fill"
    }

    var statusDescription: String {
        if let port { return "Serving Pico on 127.0.0.1:\(port)" }
        return lastError == nil ? "Starting…" : "Stopped"
    }

    func start() {
        serverTask = Task {
            do {
                try await SandboxService.serve(port: Self.port, idleSeconds: 60, maxRunning: 2) { port, token in
                    await MainActor.run { self.didStart(port: port, token: token) }
                }
            } catch is CancellationError {
            } catch {
                didFail(error)
            }
        }
    }

    func stop() async {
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
        lastError = "\(error)"
        publish(status: "failed")
        port = nil
    }

    /// Writes the port, token and status where Pico looks. Without a port there's nothing to
    /// connect to, so the entry is removed.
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
