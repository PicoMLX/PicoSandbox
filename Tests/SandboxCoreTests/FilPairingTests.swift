import Foundation
import Synchronization
import Testing
@testable import SandboxCore

@MainActor @Suite struct FilPairingTests {
    @Test func onlyALocalWindowCanOfferOnePresentation() throws {
        let pairing = FilPairing()
        #expect(throws: SpikeError.self) { try pairing.claim("invented") }
        pairing.begin()
        let code = try #require(pairing.code)
        #expect(throws: SpikeError.self) { try pairing.claim("wrong") }
        let id = try pairing.claim(code)
        #expect(pairing.code == nil)
        #expect(throws: SpikeError.self) { try pairing.claim(code) }
        #expect(pairing.isWaiting(for: id))
        pairing.close()
        #expect(!pairing.present(.init(id: id, port: 1, token: "old")) {})
        #expect(pairing.session == nil)
    }

    @Test func closingRetiresOneRelayAndReleasesTheUpdateHold() throws {
        let activity = SandboxToolActivity()
        let pairing = FilPairing(activity: activity)
        pairing.begin()
        let id = try pairing.claim(#require(pairing.code))
        let times = Mutex(0)
        let session = FilSession(id: id, port: 1, token: "private")
        #expect(pairing.present(session) { times.withLock { $0 += 1 } })
        #expect(pairing.session?.id == id)
        #expect(!pairing.present(session) {})
        #expect(!activity.prepareForUpdate())
        pairing.begin()
        let code = try #require(pairing.code)
        pairing.end(id, message: "Stale shutdown")
        #expect(pairing.code == code)
        #expect(pairing.message == nil)
        pairing.close()
        #expect(times.withLock { $0 } == 1)
        #expect(activity.prepareForUpdate())
    }

    @Test func shutdownInvalidatesAPairedWindow() throws {
        let pairing = FilPairing()
        pairing.begin()
        let id = try pairing.claim(#require(pairing.code))
        #expect(pairing.present(.init(id: id, port: 1, token: "private")) {})
        pairing.end(id, message: "Disconnected")
        #expect(pairing.session == nil)
        #expect(pairing.message == "Disconnected")
        #expect(SandboxTools.openFil.annotations.readOnlyHint == false)
    }

    @Test func perBootSocketsAreSeparateAndPrivate() throws {
        let one = try FilSocket()
        let two = try FilSocket()
        #expect(one.url != two.url)
        #expect(one.url.path.utf8.count < 104)
        let attrs = try FileManager.default.attributesOfItem(atPath: one.url.deletingLastPathComponent().path)
        #expect(attrs[.posixPermissions] as? Int == 0o700)
        #expect(one.configuration.destination == one.url)
        #expect(one.configuration.source.path == FilSocket.guestPath)
    }

    @Test func bundledGuestScriptsAreAvailable() throws {
        for file in ["install-fil.sh", "serve-fil.mjs"] {
            let contents = try String(contentsOf: FilService.resource(file), encoding: .utf8)
            #expect(!contents.isEmpty)
        }
    }
}
