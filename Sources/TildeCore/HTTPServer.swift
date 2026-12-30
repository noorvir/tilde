import Foundation
import Network

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    /// Header names are lowercased.
    public let headers: [String: String]
    public let body: Data
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data
    /// When set, the server sends `body` first, then each chunk as it arrives, and closes the
    /// connection when the stream ends. Used for server-sent events.
    public var stream: AsyncStream<Data>?

    public init(status: Int, headers: [String: String] = [:], body: Data = Data(), stream: AsyncStream<Data>? = nil) {
        self.status = status
        self.headers = headers
        self.body = body
        self.stream = stream
    }
}

/// Minimal HTTP/1.1 server on the loopback interface. One request per connection;
/// requests are handled concurrently so long-polling calls do not block others. A caller
/// that closes its connection cancels the task that handles its request.
public final class HTTPServer: @unchecked Sendable {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    public enum Status: Sendable, Equatable {
        case starting
        case ready(port: UInt16)
        case failed(String)
    }

    private let listener: NWListener
    private let handler: Handler
    private let queue = DispatchQueue(label: "tilde.http")
    private let maxBodySize = 10 * 1024 * 1024
    private var isStopped = false
    /// Open connections at most. A new one past it closes the oldest that has not sent its
    /// request yet, so idle sockets cannot lock agents out; long polls keep theirs.
    private let maxConnections = 64
    /// A request's header must arrive this soon after its connection opens, and the whole
    /// request this soon.
    private let headerTimeout: TimeInterval = 2
    private let readTimeout: TimeInterval = 10
    /// Requests one caller (one `Authorization` value) may have open at once, such as long
    /// polls, so one caller cannot take every connection; nil for no limit.
    private let maxRequestsPerCaller: Int?
    // Read and written on `queue` only: the open connections, oldest first.
    private var connections: [Reading] = []

    public init(port: UInt16, maxRequestsPerCaller: Int? = nil, handler: @escaping Handler) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true

        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw URLError(.badURL)
        }
        listener = try NWListener(using: parameters, on: endpointPort)
        self.maxRequestsPerCaller = maxRequestsPerCaller
        self.handler = handler
    }

    public func start(onStatus: @escaping @Sendable (Status) -> Void) {
        listener.stateUpdateHandler = { [listener] state in
            switch state {
            case .ready:
                onStatus(.ready(port: listener.port?.rawValue ?? 0))
            case .failed(let error), .waiting(let error):
                onStatus(.failed(error.localizedDescription))
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        onStatus(.starting)
        listener.start(queue: queue)
    }

    public func stop() {
        listener.cancel()
        queue.async { [self] in
            isStopped = true
            for reading in connections {
                reading.cancel()
            }
            connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !isStopped else {
            connection.cancel()
            return
        }
        if connections.count >= maxConnections {
            guard let oldest = connections.first(where: { !$0.isDone && !$0.isCancelled }) else {
                connection.cancel()
                return
            }
            oldest.cancel()
        }
        let reading = Reading(connection: connection)
        connections.append(reading)
        connection.stateUpdateHandler = { [weak self] state in
            // A failed connection is cancelled too, so it counts down once, here.
            if case .cancelled = state {
                reading.markCancelled()
                self?.connections.removeAll { $0 === reading }
            }
        }
        connection.start(queue: queue)
        let headerWork = DispatchWorkItem { [weak reading] in
            if let reading, !reading.hasHeader, !reading.isCancelled {
                reading.cancel()
            }
        }
        reading.headerTimeoutWork = headerWork
        queue.asyncAfter(deadline: .now() + headerTimeout, execute: headerWork)
        let readWork = DispatchWorkItem { [weak reading] in
            if let reading, !reading.isDone, !reading.isCancelled {
                reading.cancel()
            }
        }
        reading.readTimeoutWork = readWork
        queue.asyncAfter(deadline: .now() + readTimeout, execute: readWork)
        receive(on: connection, buffer: Data(), reading: reading)
    }

    /// A connection and how far its request has arrived; read and written on `queue` only.
    private final class Reading: @unchecked Sendable {
        let connection: NWConnection
        var headerEnd: Int?
        var hasHeader: Bool { headerEnd != nil }
        var isDone = false
        var isCancelled = false
        /// The `Authorization` of a request being handled, when callers are limited.
        var caller: String?
        /// Handles the request and sends its response; cancelled when the connection ends.
        var task: Task<Void, Never>?
        var headerTimeoutWork: DispatchWorkItem?
        var readTimeoutWork: DispatchWorkItem?

        init(connection: NWConnection) {
            self.connection = connection
        }

        func cancelTimeouts() {
            headerTimeoutWork?.cancel()
            headerTimeoutWork = nil
            readTimeoutWork?.cancel()
            readTimeoutWork = nil
        }

        func markCancelled() {
            isCancelled = true
            cancelTimeouts()
            task?.cancel()
            task = nil
        }

        func cancel() {
            markCancelled()
            connection.cancel()
        }
    }

    private static let headerDelimiter = Data("\r\n\r\n".utf8)

    private func receive(on connection: NWConnection, buffer: Data, reading: Reading) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !reading.isCancelled else {
                return
            }
            var buffer = buffer
            let previousCount = buffer.count
            if let data {
                buffer.append(data)
            }
            if reading.headerEnd == nil {
                let searchStart = max(0, previousCount - 3)
                if let range = buffer.range(of: Self.headerDelimiter, in: searchStart..<buffer.count) {
                    reading.headerEnd = range.lowerBound
                    reading.headerTimeoutWork?.cancel()
                    reading.headerTimeoutWork = nil
                }
            }

            switch Self.parse(buffer, headerEnd: reading.headerEnd, maxBodySize: self.maxBodySize) {
            case .incomplete where error == nil && !isComplete:
                self.receive(on: connection, buffer: buffer, reading: reading)
            case .incomplete:
                reading.cancel()
            case .invalid(let status):
                reading.isDone = true
                reading.cancelTimeouts()
                self.send(HTTPResponse(status: status), on: connection)
            case .request(let request):
                reading.isDone = true
                reading.cancelTimeouts()
                if let limit = self.maxRequestsPerCaller, let caller = request.headers["authorization"] {
                    guard self.connections.filter({ $0.caller == caller }).count < limit else {
                        self.send(HTTPResponse(status: 429), on: connection)
                        return
                    }
                    reading.caller = caller
                }
                let handler = self.handler
                reading.task = Task {
                    let response = await handler(request)
                    guard !Task.isCancelled else {
                        return
                    }
                    self.send(response, on: connection)
                    if let stream = response.stream {
                        await self.send(stream, on: connection)
                    }
                }
                self.cancelWhenClosed(connection)
            }
        }
    }

    /// After its request a caller sends nothing more, so the end of its bytes, or an error,
    /// is the caller going away: nobody reads the response then.
    private func cancelWhenClosed(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                connection.cancel()
            } else {
                self?.cancelWhenClosed(connection)
            }
        }
    }

    enum ParseResult {
        case incomplete
        case invalid(status: Int)
        case request(HTTPRequest)
    }

    /// A request from the bytes so far, or whether more must come, or the error status.
    static func parse(_ buffer: Data, headerEnd knownHeaderEnd: Int? = nil, maxBodySize: Int) -> ParseResult {
        let headerEnd: Range<Data.Index>
        if let knownHeaderEnd {
            headerEnd = knownHeaderEnd..<(knownHeaderEnd + 4)
        } else if let found = buffer.range(of: Self.headerDelimiter) {
            headerEnd = found
        } else {
            return buffer.count > 64 * 1024 ? .invalid(status: 431) : .incomplete
        }
        guard let head = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) else {
            return .invalid(status: 400)
        }

        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let firstLine = lines.first else {
            return .invalid(status: 400)
        }
        let requestLine = firstLine.split(separator: " ")
        // The target is a path, such as /mcp, with an optional query.
        guard requestLine.count >= 2, requestLine[1].hasPrefix("/") else {
            return .invalid(status: 400)
        }

        var headers: [String: String] = [:]
        headers.reserveCapacity(max(0, lines.count - 1))
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                continue
            }
            let name = Self.trimmedSpaces(line[..<colon]).lowercased()
            headers[name] = String(Self.trimmedSpaces(line[line.index(after: colon)...]))
        }

        if headers["transfer-encoding"] != nil {
            return .invalid(status: 411)
        }
        // Digits only: Int() also takes a sign, and a negative length would end in a crash.
        let length: Int
        if let lengthText = headers["content-length"] {
            guard !lengthText.isEmpty, lengthText.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let parsed = Int(lengthText) else {
                return .invalid(status: 400)
            }
            length = parsed
        } else {
            length = 0
        }
        if length > maxBodySize {
            return .invalid(status: 413)
        }

        let bodyStart = headerEnd.upperBound
        guard buffer.count - bodyStart >= length else {
            return .incomplete
        }

        let body = length == 0 ? Data() : Data(buffer[bodyStart..<(bodyStart + length)])
        let target = requestLine[1]
        let path = String(target[..<(target.firstIndex(of: "?") ?? target.endIndex)])
        return .request(HTTPRequest(method: String(requestLine[0]), path: path, headers: headers, body: body))
    }

    private static func trimmedSpaces(_ slice: Substring) -> Substring {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, slice[start] == " " || slice[start] == "\t" {
            start = slice.index(after: start)
        }
        while end > start {
            let prev = slice.index(before: end)
            if slice[prev] == " " || slice[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return slice[start..<end]
    }

    /// Sends the head and the body, and closes the connection unless a stream follows.
    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        var headers = response.headers
        if response.stream == nil {
            headers["Content-Length"] = String(response.body.count)
        }
        headers["Connection"] = "close"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"

        var payload = Data(head.utf8)
        payload.append(response.body)
        guard response.stream == nil else {
            connection.send(content: payload, completion: .idempotent)
            return
        }
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Sends each chunk as it arrives. Without a length, the end of the stream is marked by
    /// closing the connection.
    private func send(_ stream: AsyncStream<Data>, on connection: NWConnection) async {
        for await chunk in stream {
            connection.send(content: chunk, completion: .idempotent)
        }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        default: return "Status"
        }
    }
}
