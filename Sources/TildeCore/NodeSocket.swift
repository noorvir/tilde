import CryptoKit
import Foundation
import Network

/// A node's door to Tilde: a Unix socket on this Mac in a folder only this user can open, which
/// the node's ssh link forwards the node's own socket to. Whoever connects is that node, as only
/// its link reaches the socket. A connection speaks MCP's stdio framing, the one `tproxy`
/// pipes from the node's agents: one JSON-RPC message per line each way.
public final class NodeSocket: @unchecked Sendable {
    public let path: String
    private let node: String
    private let mcp: MCPServer
    private let listener: NWListener
    private let queue = DispatchQueue(label: "tilde.node-socket")
    private let maxLine = 10 * 1024 * 1024
    /// Calls handled at once for the node, across its connections, as on the port.
    private let maxCalls = 8
    /// Reply bytes a connection may have waiting to go; a reader further behind is cut off.
    private let maxQueued = 64 * 1024 * 1024
    @MainActor private var openCalls = 0

    /// The socket for a node: named for the host, as the host is in no other place on the Mac.
    public static func path(for host: String, folder: URL = defaultFolder) -> String {
        let name = SHA256.hash(data: Data(host.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("\(name).sock").path
    }

    public static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tilde/links")
    }

    public init(node: String, mcp: MCPServer, folder: URL = defaultFolder) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        path = Self.path(for: node, folder: folder)
        unlink(path)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        listener = try NWListener(using: parameters)
        self.node = node
        self.mcp = mcp
    }

    public func start() {
        listener.stateUpdateHandler = { [path] state in
            if case .ready = state {
                chmod(path, 0o600)
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    public func stop() {
        listener.cancel()
        unlink(path)
        Task { @MainActor in
            isStopped = true
            let current = activeConnections
            activeConnections = [:]
            for (_, entry) in current {
                entry.session.calls.values.forEach { $0.cancel() }
                entry.connection.cancel()
            }
        }
    }

    /// One connection: the agent's MCP session, from `initialize` on, its calls being handled,
    /// and its replies not yet sent; read and written on the main actor.
    @MainActor private final class Session {
        var id: String?
        /// The id of the agent's tproxy, which it sends first on each connection.
        var proxy: String?
        var calls: [UUID: Task<Void, Never>] = [:]
        var queued = 0
    }

    @MainActor private var isStopped = false
    @MainActor private var activeConnections: [ObjectIdentifier: (connection: NWConnection, session: Session)] = [:]

    /// The MCP session of each tproxy, newest last, so that an agent whose link dropped gets
    /// its session back when tproxy connects again, without a new `initialize`.
    @MainActor private var proxySessions: [(proxy: String, session: String)] = []

    @MainActor private func remember(_ session: Session) {
        guard let proxy = session.proxy, let id = session.id else {
            return
        }
        proxySessions.removeAll { $0.proxy == proxy }
        proxySessions.append((proxy, id))
        proxySessions.removeFirst(max(0, proxySessions.count - 100))
    }

    private func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        Task { @MainActor [weak self] in
            guard let self, !self.isStopped else {
                connection.cancel()
                return
            }
            let session = Session()
            self.activeConnections[key] = (connection, session)
            connection.stateUpdateHandler = { [weak self] state in
                if case .cancelled = state {
                    Task { @MainActor in
                        guard let self, let entry = self.activeConnections.removeValue(forKey: key) else {
                            return
                        }
                        entry.session.calls.values.forEach { $0.cancel() }
                    }
                } else if case .failed = state {
                    connection.cancel()
                }
            }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data(), session: session)
        }
    }

    /// Each line is handled at once, so a ping still gets its answer during a long wait.
    @MainActor private func receive(on connection: NWConnection, buffer: Data, session: Session) {
        let key = ObjectIdentifier(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self, !self.isStopped, self.activeConnections[key] != nil else {
                    return
                }

                var buffer = buffer
                if let data {
                    buffer.append(data)
                }
                var offset = buffer.startIndex
                while let end = buffer[offset...].firstIndex(of: 0x0A) {
                    let lineSlice = buffer[offset..<end]
                    offset = buffer.index(after: end)
                    guard !lineSlice.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) else {
                        continue
                    }
                    let line = Data(lineSlice)
                    guard let message = JSONRPCRequest.parse(line) else {
                        self.send(MCPServer.parseError, on: connection, session: session)
                        continue
                    }
                    // tproxy's id, before any other line: its session, if it had one.
                    if message.method == "tproxy/connect", let proxy = message.params?["id"]?.stringValue {
                        session.proxy = proxy
                        session.id = self.proxySessions.last { $0.proxy == proxy }?.session
                        continue
                    }
                    guard self.openCalls < self.maxCalls else {
                        self.refuse(message, on: connection, session: session)
                        continue
                    }
                    self.openCalls += 1
                    let call = UUID()
                    session.calls[call] = Task { @MainActor in
                        let caller = MCPServer.Caller(session: session.id, node: self.node)
                        let reply = await self.mcp.receive(message, from: caller)

                        switch reply {
                        case .none:
                            break
                        case .message(let line, let made):
                            session.id = made ?? session.id
                            self.send(line, on: connection, session: session)
                        case .stream(let messages):
                            for await line in messages {
                                self.send(line, on: connection, session: session)
                            }
                        }
                        self.remember(session)
                        session.calls[call] = nil
                        self.openCalls -= 1
                    }
                }
                if offset > buffer.startIndex {
                    buffer = offset < buffer.endIndex ? Data(buffer[offset...]) : Data()
                }

                if isComplete || error != nil || buffer.count > self.maxLine {
                    connection.cancel()
                    session.calls.values.forEach { $0.cancel() }
                } else {
                    self.receive(on: connection, buffer: buffer, session: session)
                }
            }
        }
    }

    @MainActor private func send(_ reply: Data, on connection: NWConnection, session: Session) {
        let data = reply + Data("\n".utf8)
        guard session.queued == 0 || session.queued + data.count <= maxQueued else {
            connection.cancel()
            return
        }
        session.queued += data.count
        connection.send(content: data, completion: .contentProcessed { _ in
            Task { @MainActor in
                session.queued -= data.count
            }
        })
    }

    /// A call over the limit gets an error at once; a notification over it is dropped.
    @MainActor private func refuse(_ message: JSONRPCRequest, on connection: NWConnection, session: Session) {
        guard let id = message.id, id != .null else {
            return
        }
        let reply = MCPServer.error(id: id, code: -32000, message: "Too many calls at once from this machine. Call again when one has returned.")
        send(reply, on: connection, session: session)
    }
}
