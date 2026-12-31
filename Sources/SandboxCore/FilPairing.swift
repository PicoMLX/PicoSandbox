import Foundation
import Observation

/// Minted on the Mac, never returned by a tool or written to a discovery record.
public struct FilSession: Identifiable, Sendable {
    public let id: UUID
    public let port: Int
    public let token: String
}

/// Only a person at the server Mac can initiate pairing. The short-lived code
/// accepts one incoming presentation; it cannot fetch a workspace or select
/// another account. The actual browser capability stays in the app.
@MainActor @Observable
public final class FilPairing {
    public private(set) var code: String?
    public private(set) var session: FilSession?
    public private(set) var message: String?
    private var request: UUID?
    private var deadline: ContinuousClock.Instant?
    private var expiry: Task<Void, Never>?
    private var disconnect: (@Sendable () -> Void)?
    private let activity: SandboxToolActivity

    public init(activity: SandboxToolActivity = SandboxToolActivity()) {
        self.activity = activity
    }

    public func begin() {
        close()
        let id = UUID()
        request = id
        let deadline = ContinuousClock.now + .seconds(120)
        self.deadline = deadline
        code = String(SandboxService.newToken().prefix(16))
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.end(id, message: "The pairing code expired. Start again to get a new code.")
        }
    }

    public func close() {
        expiry?.cancel()
        expiry = nil
        request = nil
        deadline = nil
        code = nil
        if session != nil { activity.endCall() }
        session = nil
        message = nil
        disconnect?()
        disconnect = nil
    }

    func claim(_ value: String) throws -> UUID {
        guard let request, let code, code == value, let deadline, ContinuousClock.now < deadline else {
            throw SpikeError("Open Fil from the Pico Sandbox menu on the server Mac and use the current pairing code.")
        }
        self.code = nil
        self.deadline = nil
        expiry?.cancel()
        expiry = nil
        return request
    }

    func isWaiting(for id: UUID) -> Bool {
        request == id && session == nil && code == nil
    }

    func present(_ session: FilSession, onClose: @escaping @Sendable () -> Void) -> Bool {
        guard isWaiting(for: session.id), activity.beginCall() else { return false }
        self.session = session
        disconnect = onClose
        return true
    }

    func end(_ id: UUID, message: String) {
        guard request == id else { return }
        close()
        self.message = message
    }
}
