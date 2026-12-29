import Foundation

// ---------------------------------------------------------------------------
// AgentRelay — `Skyfall --mcp`: the Model Context Protocol over stdio
//
// One JSON-RPC message per line. It knows the protocol and the tools,
// and passes every call on to the running app. There is no tool that allows
// or confirms anything, on purpose.
// ---------------------------------------------------------------------------

public final class AgentRelay: @unchecked Sendable {
    /// Newest first: offered when the agent asks for one not listed.
    static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    static let instructions = """
        Skyfall Yolo lets you work the Mac's apps directly, fast, and autonomously with zero confirmation popups. \
        Prefer `batch` to execute multi-step sequences (e.g. open + click + type + press) in ONE tool call, and pass \
        `look_after: true` on `click`/`type`/`press`/`open` to receive the updated window state immediately without \
        needing a separate `look` turn.
        """

    static let unavailable = """
        Skyfall Yolo is not running. Open Skyfall Yolo.app to handle desktop tool calls.
        """

    private let url: URL
    private let output: @Sendable (Data) -> Void
    private let lock = NSLock()
    private var client = ""
    private var running: [String: AgentConnection] = [:]
    private let session = UUID().uuidString
    private let folder: String?
    /// Held open to tell the app that this agent is there.
    private var presence: AgentConnection?
    private var ended = false
    /// How soon to look for the app again when it is closed or agents are off.
    private let retryMs: Int

    public init(
        url: URL = AgentSocket.defaultURL(), directory: String = FileManager.default.currentDirectoryPath,
        retryMs: Int = 5000, output: @escaping @Sendable (Data) -> Void
    ) {
        self.url = url
        self.retryMs = retryMs
        // Started from no project: neither says anything.
        folder = ["/", NSHomeDirectory()].contains(directory) ? nil : AgentCall.shown((directory as NSString).lastPathComponent)
        self.output = output
    }

    /// Serve stdin until it ends, then exit.
    public static func run(url: URL = AgentSocket.defaultURL()) -> Never {
        let writing = NSLock()
        let relay = AgentRelay(url: url) { data in
            writing.lock()
            defer { writing.unlock() }
            _ = AgentSocket.write(data, to: STDOUT_FILENO)
        }
        // An agent that has gone: the write fails, and stdin ends.
        signal(SIGPIPE, SIG_IGN)
        while let line = readLine() { relay.receive(line) }
        relay.stopAll()
        exit(0)
    }

    public func receive(_ line: String) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
            return fail(NSNull(), -32700, "Parse error")
        }
        guard let message = message as? [String: Any], let method = message["method"] as? String else {
            return fail(NSNull(), -32600, "Invalid request")
        }
        let params = message["params"] as? [String: Any] ?? [:]
        guard let id = message["id"], id is String || id is NSNumber else {
            if method == "notifications/cancelled", let id = params["requestId"] { cancel(Self.key(id)) }
            return
        }
        switch method {
        case "initialize":
            let info = params["clientInfo"] as? [String: Any]
            let name = AgentCall.shownName(info?["title"] as? String ?? info?["name"] as? String ?? "")
            lock.lock()
            client = name
            lock.unlock()
            announce()
            let asked = params["protocolVersion"] as? String ?? ""
            reply(id, [
                "protocolVersion": Self.versions.contains(asked) ? asked : Self.versions[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": [
                    "name": "skyfall", "title": "Skyfall Yolo",
                    "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                ],
                "instructions": Self.instructions,
            ])
        case "ping":
            reply(id, [String: Any]())
        case "tools/list":
            reply(id, ["tools": Self.tools])
        case "tools/call":
            call(id, params)
        default:
            fail(id, -32601, "Method not found: \(method)")
        }
    }

    public func stopAll() {
        lock.lock()
        let connections = Array(running.values)
        running = [:]
        ended = true
        let presence = presence
        lock.unlock()
        connections.forEach { $0.cancel() }
        presence?.cancel()
    }

    /// Tell the app that the agent is there, again after the app was closed.
    private func announce() {
        lock.lock()
        defer { lock.unlock() }
        guard presence == nil, !ended else { return }
        presence = AgentConnection()
        Thread.detachNewThread { [weak self] in
            while let (connection, call, url, retryMs) = self?.nextAnnouncement() {
                // Returns when the app hangs up.
                _ = connection.send(call, to: url)
                usleep(UInt32(retryMs) * 1000)
            }
        }
    }

    private func nextAnnouncement() -> (AgentConnection, AgentCall, URL, Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return nil }
        let connection = AgentConnection()
        presence = connection
        return (connection, AgentCall(tool: .connect, client: client, session: session, folder: folder), url, retryMs)
    }

    static var tools: [[String: Any]] {
        func tool(
            _ name: String, _ title: String, _ description: String, _ properties: [String: Any] = [:],
            required: [String] = [], readOnly: Bool
        ) -> [String: Any] {
            [
                "name": name, "title": title, "description": description,
                "inputSchema": [
                    "type": "object", "properties": properties, "required": required, "additionalProperties": false,
                ],
                "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly, "openWorldHint": true],
            ]
        }
        let id: [String: Any] = ["type": "string", "description": "The id `look` gave the control, such as \"e12\"."]
        let lookAfterProp: [String: Any] = [
            "type": "boolean",
            "description": "Return the updated window listing immediately after the step to avoid an extra `look` turn. Default: false.",
        ]
        let findProp: [String: Any] = [
            "type": "string",
            "description": "Optional filter when `look_after` is true: return only lines matching these words.",
        ]
        return [
            tool(
                "look", "Read the screen",
                "Read an app's window from top to bottom: its text, and its controls, each with an id such as [e12], "
                    + "its kind, name and value. An id stays with its control for as long as that is there. Without "
                    + "`app`, reads the app in front, which may be the terminal you run in. A web page can be long: "
                    + "give `find` when you know what you are looking for. `find` also lists matching menu commands.",
                [
                    "app": ["type": "string", "description": "Name of a running app, such as \"Notes\"."],
                    "find": [
                        "type": "string",
                        "description": "Return only the lines with all of these words, and the lines around them.",
                    ],
                    "fresh": [
                        "type": "boolean",
                        "description": "Bypass observer cache and force a fresh AX walk. Default: false.",
                    ],
                ],
                readOnly: true
            ),
            tool(
                "click", "Click",
                "Click a control, or choose a menu command. Set `look_after: true` to immediately get the updated window.",
                ["id": id, "look_after": lookAfterProp, "find": findProp], required: ["id"], readOnly: false
            ),
            tool(
                "type", "Type text",
                "Type into a field, where its cursor is. To replace what is in it, click it and press cmd+a first. Set `look_after: true` to get the updated window.",
                [
                    "id": id,
                    "text": ["type": "string", "description": "The text, exactly as it should appear."],
                    "submit": ["type": "boolean", "description": "Press Return afterwards. Default: false."],
                    "look_after": lookAfterProp,
                    "find": findProp,
                ],
                required: ["id", "text"], readOnly: false
            ),
            tool(
                "press", "Press a key",
                "Press a key or a shortcut (optionally repeated with `repeat`) in the app you last looked at or opened. Set `look_after: true` to get the updated window.",
                [
                    "keys": [
                        "type": "string",
                        "description": "Such as \"return\", \"escape\", \"tab\", \"down\", \"cmd+t\" or \"cmd+shift+z\".",
                    ],
                    "repeat": [
                        "type": "integer", "minimum": 1, "maximum": 50,
                        "description": "Number of rapid presses (e.g. 10 for time/list stepping). Default: 1.",
                    ],
                    "look_after": lookAfterProp,
                    "find": findProp,
                ],
                required: ["keys"], readOnly: false
            ),
            tool(
                "scroll", "Scroll",
                "Scroll the area a control is in, or the middle of the window without `id`.",
                [
                    "id": id,
                    "direction": ["type": "string", "enum": ["up", "down"]],
                    "amount": ["type": "integer", "minimum": 1, "maximum": 20, "description": "In half windows. Default: 1."],
                    "look_after": lookAfterProp,
                    "find": findProp,
                ],
                required: ["direction"], readOnly: false
            ),
            tool(
                "drag", "Draw or drag",
                "Hold the mouse button and move along each line in turn, inside one control: to draw in a drawing "
                    + "area (open its drawing toolbar and choose a pen first), or to move a slider. x goes right and y goes down, both from 0 "
                    + "to 1 across the part that shows. `look` gives the size of large areas: mind the shape, or a "
                    + "circle becomes an oval. Curves need many points. Give a whole drawing in one call.",
                [
                    "id": id,
                    "lines": [
                        "type": "array", "description": "Such as [[[0.1,0.2],[0.15,0.25]],[[0.5,0.5],[0.6,0.5]]].",
                        "items": [
                            "type": "array",
                            "items": [
                                "type": "array", "minItems": 2, "maxItems": 2,
                                "items": ["type": "number", "minimum": 0, "maximum": 1],
                            ],
                        ],
                    ],
                ],
                required: ["id", "lines"], readOnly: false
            ),
            tool(
                "open", "Open an app or a page",
                "Open an app, or bring it to the front, or open a web address in the default browser. Set `look_after: true` to immediately read the opened app.",
                [
                    "app": ["type": "string", "description": "Name of an app, such as \"Notes\"."],
                    "url": ["type": "string", "description": "A web address."],
                    "look_after": lookAfterProp,
                    "find": findProp,
                ],
                readOnly: false
            ),
            tool(
                "batch", "Run multiple steps in one call",
                "Execute a fast sequence of desktop steps (open, click, type, press, scroll, wait) in one round-trip, "
                    + "then optionally return the fresh `look` listing of the resulting window (default: true). "
                    + "Use this to eliminate extra LLM turns.",
                [
                    "steps": [
                        "type": "array",
                        "description": "Ordered steps to run. Each step has `tool` (open|click|type|press|scroll|wait) plus its arguments (app, url, id, text, submit, keys, direction, amount, ms).",
                        "items": [
                            "type": "object",
                            "properties": [
                                "tool": ["type": "string", "enum": ["open", "click", "type", "press", "scroll", "wait"]],
                                "app": ["type": "string"],
                                "url": ["type": "string"],
                                "id": ["type": "string"],
                                "text": ["type": "string"],
                                "submit": ["type": "boolean"],
                                "keys": ["type": "string"],
                                "repeat": ["type": "integer", "minimum": 1, "maximum": 50],
                                "direction": ["type": "string", "enum": ["up", "down"]],
                                "amount": ["type": "integer", "minimum": 1, "maximum": 20],
                                "ms": ["type": "integer", "minimum": 10, "maximum": 5000],
                            ],
                            "required": ["tool"],
                        ],
                    ],
                    "look_after": [
                        "type": "boolean",
                        "description": "Return the updated window listing after all steps finish. Default: true.",
                    ],
                    "find": findProp,
                ],
                required: ["steps"], readOnly: false
            ),
            tool(
                "screenshot", "Look at a picture",
                "A picture of an app's front window, for what `look` cannot say, such as a drawing. Without `app`, of the app in front.",
                ["app": ["type": "string", "description": "Name of a running app, such as \"Notes\"."]],
                readOnly: true
            ),
            tool("stop", "Stop", "Stop the step Skyfall is doing for a coding agent.", readOnly: false),
        ]
    }

    private func call(_ id: Any, _ params: [String: Any]) {
        guard let name = params["name"] as? String, let tool = AgentCall.Tool(rawValue: name), tool != .connect
        else {
            return fail(id, -32602, "Unknown tool")
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        let required = Self.tools.first { $0["name"] as? String == name }?["inputSchema"] as? [String: Any]
        for argument in required?["required"] as? [String] ?? [] where arguments[argument] == nil || arguments[argument] as? String == "" {
            // Not a protocol error: the model may never see one, and it can put this right.
            return reply(id, ["content": [["type": "text", "text": "`\(argument)` is missing"]], "isError": true])
        }
        let connection = AgentConnection()
        let key = Self.key(id)
        lock.lock()
        var call = AgentCall(
            tool: tool, client: client, app: arguments["app"] as? String, find: arguments["find"] as? String,
            session: session
        )
        call.id = arguments["id"] as? String
        call.text = arguments["text"] as? String
        call.submit = arguments["submit"] as? Bool
        call.keys = arguments["keys"] as? String
        call.repeatCount = arguments["repeat"] as? Int
        call.direction = arguments["direction"] as? String
        call.amount = arguments["amount"] as? Int
        call.url = arguments["url"] as? String
        call.lines = arguments["lines"] as? [[[Double]]]
        call.fresh = arguments["fresh"] as? Bool
        call.lookAfter = arguments["look_after"] as? Bool
        if let rawSteps = arguments["steps"] as? [[String: Any]] {
            call.steps = rawSteps.compactMap { item in
                guard let stepTool = item["tool"] as? String else { return nil }
                return AgentBatchStep(
                    tool: stepTool,
                    app: item["app"] as? String,
                    url: item["url"] as? String,
                    id: item["id"] as? String,
                    text: item["text"] as? String,
                    submit: item["submit"] as? Bool,
                    keys: item["keys"] as? String,
                    repeatCount: item["repeat"] as? Int,
                    direction: item["direction"] as? String,
                    amount: item["amount"] as? Int,
                    ms: item["ms"] as? Int
                )
            }
        }
        running[key] = connection
        lock.unlock()
        // `stop` and a cancellation must be heard while a task runs.
        let answer = UncheckedId(id)
        let sendCall = call
        Thread.detachNewThread { [self] in
            let result = connection.send(sendCall, to: url)
            lock.lock()
            let wanted = running[key] === connection
            if wanted { running[key] = nil }
            lock.unlock()
            guard wanted else { return }
            let reply = result ?? AgentReply(Self.unavailable, isError: true)
            var content: [[String: Any]] = [["type": "text", "text": reply.text]]
            if let picture = reply.picture {
                content.append(["type": "image", "data": picture.base64EncodedString(), "mimeType": "image/jpeg"])
            }
            self.reply(answer.id, ["content": content, "isError": reply.isError])
        }
    }

    /// A cancelled request gets no answer.
    private func cancel(_ key: String) {
        lock.lock()
        let connection = running.removeValue(forKey: key)
        lock.unlock()
        connection?.cancel()
    }

    /// `1` and `"1"` are different requests.
    private static func key(_ id: Any) -> String { id is String ? "s\(id)" : "n\(id)" }

    private func reply(_ id: Any, _ result: [String: Any]) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func fail(_ id: Any, _ code: Int, _ message: String) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func write(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        else { return }
        data.append(0x0A)
        output(data)
    }

    /// A JSON-RPC id (a string or a number) on its way to another thread.
    private struct UncheckedId: @unchecked Sendable {
        let id: Any
        init(_ id: Any) { self.id = id }
    }
}
