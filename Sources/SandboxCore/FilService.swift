import AsyncHTTPClient
import Containerization
import Foundation
import NIOPosix

/// Each VM gets a fresh private path. An old VM's relay or a late connection
/// must never reach another boot, including after a checkpoint restore.
final class FilSocket: Sendable {
    static let guestPath = "/.pico-fil.sock"
    let url: URL

    init() throws {
        // sockaddr_un has a 104-byte path limit on Darwin.
        let folder = URL(filePath: "/private/tmp/pico-fil-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        url = folder.appending(path: "fil.sock")
    }

    var configuration: UnixSocketConfiguration {
        .init(source: URL(filePath: Self.guestPath), destination: url, direction: .outOf)
    }

    deinit {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// Use Fil's local session for the narrow offline tools exposed by FilTools.
/// Never follow a guest redirect, send a Pico credential, store an agent key
/// or give an HTTP response containing a session to the model.
struct FilClient: Sendable {
    let socket: FilSocket
    let port: Int
    private let http = HTTPClient(eventLoopGroup: MultiThreadedEventLoopGroup.singleton,
                                  configuration: .init(redirectConfiguration: .disallow))

    init(socket: FilSocket, port: Int) {
        self.socket = socket
        self.port = port
    }

    func stop() async { try? await http.shutdown() }

    private func request(_ path: String, body: Data? = nil, token: String? = nil) async throws -> Data {
        guard let url = URL(httpURLWithSocketPath: socket.url.path, uri: path) else {
            throw SpikeError("Invalid Fil socket path.")
        }
        var request = HTTPClientRequest(url: url.absoluteString)
        request.headers.add(name: "Host", value: "127.0.0.1:\(port)")
        if let body {
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(body)
        }
        if let token { request.headers.add(name: "Authorization", value: "Bearer \(token)") }
        let response = try await http.execute(request, timeout: .seconds(body == nil ? 2 : 30))
        guard response.status == .ok else { throw SpikeError("Fil returned HTTP \(response.status.code).") }
        let buffer = try await response.body.collect(upTo: path == "/mcp" ? 4 << 20 : 16 << 10)
        return Data(buffer.readableBytesView)
    }

    func waitUntilReady() async throws {
        let deadline = ContinuousClock.now + .seconds(35)
        repeat {
            try Task.checkCancellation()
            if let data = try? await request("/auth/v1/settings"),
               let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               settings["disable_signup"] as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw SpikeError("Fil didn’t start. Check the tools disk and close any manually started Fil process in this sandbox.")
    }

    func send(_ body: Data) async throws -> Data {
        struct Login: Decodable { let access_token: String }
        let token: String
        do {
            let session = try await request("/auth/v1/local", body: Data("{}".utf8))
            token = try JSONDecoder().decode(Login.self, from: session).access_token
            guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw SpikeError("Invalid session.")
            }
        } catch {
            throw SpikeError("Couldn’t connect to Fil in this sandbox.")
        }
        do {
            return try await request("/mcp", body: body, token: token)
        } catch {
            // Never replay a mutation on an ambiguous failure.
            throw SpikeError("Fil didn’t answer. Check the canvas before retrying an edit.")
        }
    }
}

struct FilService: Sendable {
    let process: LinuxProcess
    let client: FilClient

    static func resource(_ filename: String) throws -> URL {
        guard let url = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Resources") else {
            throw SpikeError("Missing Pico Sandbox resource \(filename).")
        }
        return url
    }

    static func start(in container: LinuxContainer, socket: FilSocket, port: Int) async throws -> FilService {
        let check = try await SandboxHost.exec(
            "test -x /opt/tools/fil-node/bin/node && test -f /opt/tools/fil/dist/index.html && test -x /usr/bin/flock",
            in: container, timeoutSeconds: 5)
        guard check.exitCode == 0 else {
            throw SpikeError("This tools disk predates Fil. Rebuild it with images/opt-tools.sh and restart Pico Sandbox.")
        }
        let script = try String(contentsOf: resource("serve-fil.mjs"), encoding: .utf8)
        let process = try await container.exec("fil-\(UUID().uuidString.prefix(8).lowercased())") { config in
            config.workingDirectory = "/opt/tools/fil"
            config.environmentVariables = [
                "HOME=/root", "PATH=/opt/tools/fil-node/bin:/usr/bin:/bin", "NODE_ENV=production",
                "FIL_DATA=/root/.fil", "FIL_SOCKET=\(FilSocket.guestPath)", "PORT=\(port)",
            ]
            config.arguments = [
                "/usr/bin/flock", "-n", "-F", "/root/.fil.lock",
                "/opt/tools/fil-node/bin/node", "--input-type=module", "--eval", script,
            ]
        }
        let service = FilService(process: process, client: FilClient(socket: socket, port: port))
        do {
            try await process.start()
            try await service.client.waitUntilReady()
            return service
        } catch {
            await service.stop()
            throw error
        }
    }

    func stop() async {
        await client.stop()
        try? await process.kill(.term)
        if (try? await process.wait(timeoutInSeconds: 5)) == nil {
            try? await process.kill(.kill)
            _ = try? await process.wait(timeoutInSeconds: 2)
        }
        try? await process.delete()
    }
}
