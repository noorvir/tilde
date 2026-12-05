import Foundation
import OSLog
import TildeSkill

/// Tilde's MCP server: `start_annotation`, `wait_for_annotation` and `get_report` on top of a
/// `SessionStore`, and sent feedback as resources. It takes JSON-RPC messages from any
/// transport through `receive`: the HTTP listeners and the nodes' sockets.
@MainActor
public final class MCPServer {
    private let store: SessionStore
    private let inbox: URL
    /// What agents on this Mac send as `Authorization: Bearer <token>`.
    let localToken: String
    /// Connected harnesses, keyed by their MCP session.
    private var clients: [String: Client] = [:]
    /// Keeps those, oldest first, as a harness keeps its session when Tilde restarts.
    private let clientsFile: URL?
    private static let keptClients = 200
    private let log = Logger(subsystem: "dev.tilde.app", category: "mcp")

    private let supportedVersions = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]

    public init(store: SessionStore, localToken: String, inbox: URL = inboxRoot, clientsFile: URL? = nil) {
        self.store = store
        self.localToken = localToken
        self.inbox = inbox
        self.clientsFile = clientsFile
        if let clientsFile, let data = try? Data(contentsOf: clientsFile), let saved = try? JSONDecoder().decode([SavedClient].self, from: data) {
            savedClients = saved
            clients = Dictionary(saved.map { ($0.id, Client(name: $0.name, node: $0.node)) }, uniquingKeysWith: { $1 })
        }
    }

    /// Who sent a message, as its transport knows it.
    struct Caller {
        /// The MCP session that an earlier `initialize` made.
        var session: String?
        /// The machine the message came from, nil for this Mac. It comes from the listener,
        /// never from the message.
        var node: String?
        /// What the caller's app calls itself, when its transport says so.
        var userAgent: String?
    }

    /// The answer to one message. Each `Data` is one JSON-RPC message, as JSON with no line
    /// break in it.
    enum Reply {
        /// A notification or a client's response needs no answer.
        case none
        /// `session` is the MCP session that an `initialize` made.
        case message(Data, session: String? = nil)
        /// Progress notifications, then the result, for a tool call that waits for the user
        /// and has a progress token. A reader that stops, such as a connection that ended,
        /// ends the wait.
        case stream(AsyncStream<Data>)
    }

    /// Who asked: the harness's display name, such as "Codex", and the machine it runs on
    /// when it came from a node.
    private struct Client {
        let name: String
        let node: String?
    }

    private struct SavedClient: Codable {
        let id: String
        let name: String
        var node: String?
    }
    private var savedClients: [SavedClient] = []

    private func saveClients() {
        guard let clientsFile else {
            return
        }
        do {
            let data = try JSONEncoder().encode(savedClients)
            try FileManager.default.createDirectory(at: clientsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: clientsFile, options: .atomic)
        } catch {
            log.error("could not save MCP clients: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Answers one JSON-RPC message, whatever carried it.
    func receive(_ message: JSONRPCRequest, from caller: Caller) async -> Reply {
        guard let id = message.id, let method = message.method else {
            return .none
        }
        let params = message.params ?? [:]

        switch method {
        case "initialize":
            return initialize(id: id, params: params, node: caller.node)
        case "ping":
            return .message(result(id: id, JSONObject()))
        case "tools/list":
            return .message(result(id: id, ToolsListResult(tools: tools)))
        case "tools/call":
            let call: ToolCall
            do {
                call = try ToolCall(params)
            } catch {
                return .message(result(id: id, toolError(error.message)))
            }

            let client = client(for: caller)
            if let token = params["_meta"]?.objectValue?["progressToken"], call.waitsForUser {
                return .stream(progressStream(id: id, call: call, client: client, progressToken: token))
            }
            let content = await run(call, for: client)
            return .message(result(id: id, content))
        case "resources/list":
            return .message(result(id: id, ResourcesListResult(resources: resources(for: caller.node))))
        case "resources/read":
            let uri = params["uri"]?.stringValue ?? ""
            guard let contents = readResource(uri, node: caller.node) else {
                return .message(Self.error(id: id, code: -32002, message: "Resource not found: \(uri)"))
            }
            return .message(result(id: id, ResourceReadResult(contents: contents)))
        default:
            return .message(Self.error(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    /// Ends an MCP session. Only the machine that made a session can end it.
    func end(session: String, node: String?) {
        guard clients[session]?.node == node else {
            return
        }
        clients.removeValue(forKey: session)
        savedClients.removeAll { $0.id == session }
        saveClients()
    }

    /// The JSON-RPC error for a message that is not a JSON object.
    nonisolated static var parseError: Data {
        error(id: .null, code: -32700, message: "Parse error")
    }

    nonisolated static func error(id: JSONValue, code: Int, message: String) -> Data {
        JSONValue.encodeData(ErrorResponse(id: id, error: ErrorBody(code: code, message: message)))
    }

    // MARK: - Methods

    private func initialize(id: JSONValue, params: JSONObject, node: String?) -> Reply {
        let requested = params["protocolVersion"]?.stringValue ?? ""
        let version = supportedVersions.contains(requested) ? requested : supportedVersions.last!

        let info = params["clientInfo"]?.objectValue ?? [:]
        let name = info["title"]?.stringValue ?? info["name"]?.stringValue ?? "Agent"
        let sessionID = UUID().uuidString
        let display = Self.displayName(forClient: name)
        // Lets new harness names be added to the list.
        log.notice("MCP client \(name, privacy: .public) shows as \(display, privacy: .public)")
        clients[sessionID] = Client(name: display, node: node)
        savedClients.append(SavedClient(id: sessionID, name: display, node: node))
        savedClients.removeFirst(max(0, savedClients.count - Self.keptClients))
        saveClients()

        let body = result(id: id, InitializeResult(
            protocolVersion: version,
            // No list-changed notifications: replies are per request, so the server cannot push.
            capabilities: Capabilities(),
            serverInfo: ServerInfo(name: "tilde", version: "0.2.0"),
            instructions: tildeSkillBody
        ))
        return .message(body, session: sessionID)
    }

    // MARK: - Progress

    /// Runs the tool call and gives a progress notification every 2 s until it returns.
    private func progressStream(id: JSONValue, call: ToolCall, client: Client, progressToken: JSONValue) -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()

        let ticker = Task {
            var progress = 0
            while !Task.isCancelled {
                let waited = call.waitedSession.flatMap(store.session).flatMap { $0.node == client.node ? $0 : nil }
                let session = waited ?? store.active
                let notification = ProgressNotification(
                    params: ProgressParams(progressToken: progressToken, progress: progress, message: progressMessage(notes: session?.noteCount ?? 0))
                )
                continuation.yield(JSONValue.encodeData(notification))
                progress += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
        let running = Task {
            let content = await run(call, for: client)
            ticker.cancel()
            continuation.yield(result(id: id, content))
            continuation.finish()
        }
        continuation.onTermination = { _ in
            ticker.cancel()
            running.cancel()
        }

        return stream
    }

    private func progressMessage(notes: Int) -> String {
        switch notes {
        case 0:
            return "Tilde is open on the user's screen, waiting for annotations"
        case 1:
            return "Tilde is open on the user's screen: 1 note so far"
        default:
            return "Tilde is open on the user's screen: \(notes) notes so far"
        }
    }

    // MARK: - Resources

    /// Sent feedback as resources, for clients that attach resources (for example with "@"):
    /// `tilde://feedback/latest` and one per recent batch of the caller's machine.
    private func resources(for node: String?) -> [ResourceInfo] {
        let folders = reportFolders(for: node, limit: 10)
        guard !folders.isEmpty else {
            return []
        }

        let latest = ResourceInfo(
            uri: "tilde://feedback/latest",
            name: "latest",
            title: "Latest Tilde feedback",
            description: "The annotations and screenshots the user sent most recently.",
            mimeType: "text/markdown"
        )
        let batches = folders.map { folder in
            let title = "Tilde feedback \(batchTitle(folder))"
            return ResourceInfo(
                uri: "tilde://feedback/\(folder.lastPathComponent)",
                name: folder.lastPathComponent,
                title: title,
                description: title,
                mimeType: "text/markdown"
            )
        }
        return [latest] + batches
    }

    /// The report as text, then each screenshot as a PNG blob, in report order.
    private func readResource(_ uri: String, node: String?) -> [ResourceContent]? {
        let prefix = "tilde://feedback/"
        guard uri.hasPrefix(prefix), let saved = savedReport(String(uri.dropFirst(prefix.count)), node: node) else {
            return nil
        }

        var contents: [ResourceContent] = [.text(uri: uri, mimeType: "text/markdown", text: saved.report)]
        for (name, data) in saved.images {
            contents.append(.blob(uri: "\(uri)/\(name)", mimeType: "image/png", blob: data.base64EncodedString()))
        }
        return contents
    }

    /// A sent report from the inbox, by its folder name or "latest", with its screenshots in
    /// report order. Any report can be read by its exact id, as a pasted report names it;
    /// "latest" and the lists show another machine only the reports for its own agents.
    private func savedReport(_ id: String, node: String?) -> (report: String, images: [(name: String, data: Data)])? {
        let folder = id == "latest" ? reportFolders(for: node, limit: 1).first : isReportID(id) ? inbox.appendingPathComponent(id) : nil
        guard let folder, let report = try? String(contentsOf: folder.appendingPathComponent("feedback.md"), encoding: .utf8) else {
            return nil
        }
        let images = inboxImageNames(folder).map { name in
            (name: name, data: (try? Data(contentsOf: folder.appendingPathComponent(name))) ?? Data())
        }
        return (report, images)
    }

    /// The newest reports the caller's machine may list: all of them on this Mac, else only
    /// the ones for agents on that machine.
    private func reportFolders(for node: String?, limit: Int) -> [URL] {
        guard let node else {
            return recentInboxFolders(root: inbox, limit: limit)
        }
        return Array(recentInboxFolders(root: inbox, limit: .max).filter { reportNode($0) == node }.prefix(limit))
    }

    /// "2026-10-28 17:17 · i like this! nice!": the time and the first comment of a batch.
    private func batchTitle(_ folder: URL) -> String {
        let name = folder.lastPathComponent
        let date = String(name.prefix(10))
        let time = name.dropFirst(11).prefix(5).replacingOccurrences(of: "-", with: ":")
        let report = (try? String(contentsOf: folder.appendingPathComponent("feedback.md"), encoding: .utf8)) ?? ""
        let comment = report.components(separatedBy: "\n").first { $0.hasPrefix("> ") }.map { String($0.dropFirst(2).prefix(60)) }
        guard let comment else {
            return "\(date) \(time)"
        }
        return "\(date) \(time) · \(comment)"
    }

    /// Screenshot file names of a saved batch, close-up then context per annotation. A note
    /// with no screenshot, such as one whose window closed before its picture, leaves a gap
    /// in the numbers.
    private func inboxImageNames(_ folder: URL) -> [String] {
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        let numbers = files.compactMap { name in
            name.wholeMatch(of: #/annotation-(\d+)(-context)?\.png/#).flatMap { Int($0.1) }
        }
        return Set(numbers).sorted().flatMap { number in
            [imageName(number), contextImageName(number)].filter(files.contains)
        }
    }

    /// The report, then each annotation's close-up and context image after its caption.
    private func feedbackContent(_ feedback: Feedback, folder: URL?) -> [ContentBlock] {
        var content: [ContentBlock] = [.text(reportText(for: feedback, folder: folder))]
        for (index, annotation) in feedback.annotations.enumerated() {
            let labelled = [(closeUpLabel(index + 1), annotation.image), (contextLabel(index + 1), annotation.contextImage)]
            for case let (label, image?) in labelled {
                content.append(.text(label))
                content.append(.image(image.base64EncodedString()))
            }
        }
        return content
    }

    private var tools: [JSONObject] {
        let waitSeconds: JSONValue = [
            "type": "number",
            "description": "How long to wait for the user before returning (0–600, default 45).",
        ]
        return [
            [
                "name": "start_annotation",
                "annotations": ["title": "Ask the user for visual feedback", "readOnlyHint": false, "destructiveHint": false, "openWorldHint": false],
                "description": "Opens Tilde for the user. Only when the user asks for it. Call first, no preamble. Returns the feedback (a report, and per annotation a close-up and a context screenshot), or a session_id that is still in progress.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "Web page to open in Tilde's browser, such as http://localhost:3000."],
                        "context": [
                            "type": "string",
                            "enum": ["window", "none"],
                            "description": "\"window\" (default) adds a screenshot of the window around each annotation with the target outlined. \"none\" sends only the close-ups.",
                        ],
                        "wait_seconds": waitSeconds,
                    ],
                ],
            ],
            [
                "name": "get_report",
                "annotations": ["title": "Read a Tilde report", "readOnlyHint": true, "openWorldHint": false],
                "description": "Reads a sent Tilde feedback report and its screenshots by id. Use it when the images of a pasted Tilde report are missing under ~/.tilde/inbox/<id>/ on this machine.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "The report's folder name in ~/.tilde/inbox/, such as 2026-11-04_00-13-48_14d2dc23."],
                    ],
                    "required": ["id"],
                ],
            ],
            [
                "name": "wait_for_annotation",
                "annotations": ["title": "Wait for visual feedback", "readOnlyHint": true, "openWorldHint": false],
                "description": "Waits for the user's feedback. Returns the feedback, a cancellation, or that the user is still annotating.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "session_id": ["type": "string", "description": "Session id returned by start_annotation."],
                        "wait_seconds": waitSeconds,
                    ],
                    "required": ["session_id"],
                ],
            ],
        ]
    }

    /// A `tools/call`, read once from its params.
    private enum ToolCall {
        case start(url: URL?, capturesContext: Bool, waitSeconds: Double)
        case wait(session: String, waitSeconds: Double)
        case report(id: String)

        /// What is wrong with a call, in words for the agent.
        struct Invalid: Error {
            let message: String
        }

        private static let defaultWaitSeconds = 45.0
        private static let maxWaitSeconds = 600.0

        init(_ params: JSONObject) throws(Invalid) {
            let name = params["name"]?.stringValue ?? ""
            let arguments = params["arguments"]?.objectValue ?? [:]
            let waitSeconds = min(max(arguments["wait_seconds"]?.doubleValue ?? Self.defaultWaitSeconds, 0), Self.maxWaitSeconds)

            switch name {
            case "start_annotation":
                var url: URL?
                if let text = arguments["url"]?.stringValue {
                    guard let parsed = URL(string: text), ["http", "https"].contains(parsed.scheme?.lowercased()) else {
                        throw Invalid(message: "Invalid url: \(text). Use an http or https address.")
                    }
                    url = parsed
                }

                let context = arguments["context"]?.stringValue ?? "window"
                guard context == "window" || context == "none" else {
                    throw Invalid(message: "Invalid context: \(context). Use \"window\" or \"none\".")
                }
                self = .start(url: url, capturesContext: context == "window", waitSeconds: waitSeconds)

            case "wait_for_annotation":
                guard let session = arguments["session_id"]?.stringValue else {
                    throw Invalid(message: "session_id is required")
                }
                self = .wait(session: session, waitSeconds: waitSeconds)

            case "get_report":
                self = .report(id: arguments["id"]?.stringValue ?? "")

            default:
                throw Invalid(message: "Unknown tool: \(name)")
            }
        }

        var waitsForUser: Bool {
            switch self {
            case .start(_, _, let waitSeconds), .wait(_, let waitSeconds):
                return waitSeconds > 0
            case .report:
                return false
            }
        }

        /// The session that the call waits for, when it names one.
        var waitedSession: String? {
            if case .wait(let session, _) = self {
                return session
            }
            return nil
        }
    }

    private func run(_ call: ToolCall, for client: Client) async -> ToolResult {
        switch call {
        case .start(let url, let capturesContext, let waitSeconds):
            let session = store.start(client: client.name, node: client.node, url: url, capturesContext: capturesContext)
            let state = await store.wait(for: session.id, node: client.node, seconds: waitSeconds)
            return toolResult(sessionID: session.id, state: state)

        case .wait(let sessionID, let waitSeconds):
            let state = await store.wait(for: sessionID, node: client.node, seconds: waitSeconds)
            return toolResult(sessionID: sessionID, state: state)

        case .report(let id):
            guard let saved = savedReport(id, node: client.node) else {
                return toolError("No Tilde report with id \(id)")
            }
            let images = saved.images.flatMap { [ContentBlock.text($0.name), .image($0.data.base64EncodedString())] }
            return ToolResult(content: [.text(saved.report)] + images)
        }
    }

    private func toolResult(sessionID: String, state: SessionStore.State?) -> ToolResult {
        guard let state else {
            return toolError("Unknown session_id: \(sessionID)")
        }

        switch state {
        case .queued:
            return text("Queued behind another annotation session. session_id: \(sessionID). Call wait_for_annotation with this session_id to keep waiting.")
        case .annotating:
            return text("The user is still annotating. session_id: \(sessionID). Call wait_for_annotation with this session_id to keep waiting.")
        case .cancelled:
            return text("The user cancelled the annotation session \(sessionID) without sending feedback.")
        case .sent(let feedback, let folder):
            return ToolResult(content: feedbackContent(withSavedImages(feedback, in: folder), folder: folder))
        }
    }

    /// A report with its pictures. The store keeps a finished session's report without those
    /// that are in its folder, so for an agent that asks again they come from there.
    private func withSavedImages(_ feedback: Feedback, in folder: URL?) -> Feedback {
        guard let folder else {
            return feedback
        }
        func saved(_ name: String) -> Data? {
            try? Data(contentsOf: folder.appendingPathComponent(name))
        }
        var feedback = feedback
        feedback.annotations = feedback.annotations.enumerated().map { index, annotation in
            Annotation(
                id: annotation.id, comment: annotation.comment, target: annotation.target, frame: annotation.frame,
                image: annotation.image ?? saved(imageName(index + 1)), contextImage: annotation.contextImage ?? saved(contextImageName(index + 1))
            )
        }
        return feedback
    }

    // MARK: - Helpers

    /// Who calls: the session's saved client, only for the machine that made the session.
    private func client(for caller: Caller) -> Client {
        if let session = caller.session, let client = clients[session], client.node == caller.node {
            return client
        }
        // An unknown session: the caller may still say who it is.
        log.notice("MCP session unknown, user agent \(caller.userAgent ?? "-", privacy: .public)")
        return Client(name: caller.userAgent.flatMap(Self.knownName(forClient:)) ?? "Agent", node: caller.node)
    }

    /// The harness's display name for an MCP `clientInfo.name`, such as "Codex" for
    /// "codex-mcp-client" or "rmcp" (the Rust MCP library that Codex uses). The HUD shows it
    /// with that app's icon, so the names match the agent apps that Tilde installs into.
    nonisolated static func displayName(forClient name: String) -> String {
        knownName(forClient: name) ?? name
    }

    nonisolated static func knownName(forClient name: String) -> String? {
        let lowercased = name.lowercased()
        let known: [(match: String, name: String)] = [
            ("claude-code", "Claude Code"),
            ("claude code", "Claude Code"),
            ("claude", "Claude"),
            ("codex", "Codex"),
            ("rmcp", "Codex"),
            ("cursor", "Cursor"),
            ("windsurf", "Windsurf"),
            ("devin", "Windsurf"),
            ("gemini", "Gemini CLI"),
            ("visual studio code", "VS Code"),
            ("vscode", "VS Code"),
            ("copilot", "VS Code"),
        ]
        return known.first { lowercased.contains($0.match) }?.name
    }

    private func text(_ value: String) -> ToolResult {
        ToolResult(content: [.text(value)])
    }

    private func toolError(_ message: String) -> ToolResult {
        ToolResult(content: [.text(message)], isError: true)
    }

    private func result<T: Encodable>(id: JSONValue, _ value: T) -> Data {
        JSONValue.encodeData(ResultResponse(id: id, result: value))
    }

    // MARK: - Wire types

    private struct ResultResponse<T: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: JSONValue
        let result: T
    }

    private struct ErrorResponse: Encodable {
        let jsonrpc = "2.0"
        let id: JSONValue
        let error: ErrorBody
    }

    private struct ErrorBody: Encodable {
        let code: Int
        let message: String
    }

    private struct ProgressNotification: Encodable {
        let jsonrpc = "2.0"
        let method = "notifications/progress"
        let params: ProgressParams
    }

    private struct ProgressParams: Encodable {
        let progressToken: JSONValue
        let progress: Int
        let message: String
    }

    private struct InitializeResult: Encodable {
        let protocolVersion: String
        let capabilities: Capabilities
        let serverInfo: ServerInfo
        let instructions: String
    }

    private struct Capabilities: Encodable {
        let tools: JSONObject = [:]
        let resources: JSONObject = [:]
    }

    private struct ServerInfo: Encodable {
        let name: String
        let version: String
    }

    private struct ToolsListResult: Encodable {
        let tools: [JSONObject]
    }

    private struct ResourceInfo: Encodable {
        let uri: String
        let name: String
        let title: String
        let description: String
        let mimeType: String
    }

    private struct ResourcesListResult: Encodable {
        let resources: [ResourceInfo]
    }

    private struct ResourceReadResult: Encodable {
        let contents: [ResourceContent]
    }

    private struct ResourceContent: Encodable {
        let uri: String
        let mimeType: String
        var text: String?
        var blob: String?

        static func text(uri: String, mimeType: String, text: String) -> Self {
            Self(uri: uri, mimeType: mimeType, text: text)
        }

        static func blob(uri: String, mimeType: String, blob: String) -> Self {
            Self(uri: uri, mimeType: mimeType, blob: blob)
        }
    }

    private struct ContentBlock: Encodable {
        let type: String
        var text: String?
        var data: String?
        var mimeType: String?

        static func text(_ value: String) -> Self {
            Self(type: "text", text: value)
        }

        static func image(_ base64: String) -> Self {
            Self(type: "image", data: base64, mimeType: "image/png")
        }
    }

    private struct ToolResult: Encodable {
        let content: [ContentBlock]
        var isError: Bool?
    }
}
