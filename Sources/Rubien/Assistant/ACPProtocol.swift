import Foundation
#if canImport(CoreFoundation)
import CoreFoundation  // CFGetTypeID/CFBooleanGetTypeID (via CodexRPCID): not re-exported on Linux
#endif

// MARK: - Agent Client Protocol codec (verified against agy 1.5.23)
//
// The PURE half of the Antigravity integration: line framing, JSON-RPC frame
// classification, the typed subset of ACP v1 that Rubien uses, tool-identity
// normalization, the tool allowlist, and the per-turn mapping from `session/update`
// notifications to `AgentEvent`s. Pure Foundation and side-effect free so it is part
// of the portable Assistant subset (Linux) and fixture tests drive it directly. The
// Mac-only process and correlation layer is `ACPConnection`; the provider is
// `AntigravityProvider`.
//
// Tolerance: unknown methods, update kinds, and fields are ignored, never fatal. A
// line that is not a JSON object decodes to `nil`.

/// A JSON-RPC id, type-preserving. ACP agents number their own requests
/// independently of the client, so an agent→client request id is echoed verbatim.
typealias ACPMessageID = CodexRPCID

/// A JSON object crossing an actor boundary. Values come straight from
/// `JSONSerialization` and are never mutated after decoding.
struct ACPJSONObject: @unchecked Sendable {
    let value: [String: Any]

    init(_ value: [String: Any]) { self.value = value }
}

// MARK: - Framing

/// Byte-level newline framing for the agent's stdout. Lines split on LF only,
/// with a trailing CR removed, so CRLF-terminated frames decode the same as LF
/// frames on every platform. (A `String` split on "\n" is grapheme-aware: on Linux
/// "\r\n" is one grapheme and would never split.)
struct ACPLineFramer {
    private var buffer = Data()

    init() {}

    /// Append a chunk and return every line it completed.
    mutating func append(_ chunk: Data) -> [String] {
        buffer.append(chunk)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var line = buffer[buffer.startIndex..<newline]
            if line.last == 0x0D { line = line.dropLast() }
            lines.append(String(decoding: line, as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        return lines
    }

    /// The unterminated remainder at EOF, if any.
    mutating func finish() -> String? {
        defer { buffer.removeAll() }
        var rest = buffer
        if rest.last == 0x0D { rest = rest.dropLast() }
        return rest.isEmpty ? nil : String(decoding: rest, as: UTF8.self)
    }
}

// MARK: - Errors

/// A JSON-RPC error object returned by the agent.
struct ACPRemoteError: Error, Sendable, Equatable {
    let code: Int
    let message: String

    /// `session/new` (and any session request) while signed out.
    static let authenticationRequired = -32000
    /// `session/load` of an unknown session id.
    static let sessionNotFound = -32002
    /// `session/resume` failures (and generic internal errors).
    static let internalError = -32603
    static let methodNotFound = -32601

    init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any] else { return nil }
        self.code = ACPProtocol.int(object["code"]) ?? Self.internalError
        self.message = object["message"] as? String ?? "Unknown error"
    }

    var isAuthenticationRequired: Bool { code == Self.authenticationRequired }
}

// MARK: - Inbound classification

enum ACPInbound: @unchecked Sendable {
    /// A response to one of the client's requests.
    case response(id: ACPMessageID, result: [String: Any]?, error: ACPRemoteError?)
    /// An agent→client request needing a response (`session/request_permission`).
    case request(id: ACPMessageID, method: String, params: [String: Any])
    /// A one-way notification (`session/update`).
    case notification(method: String, params: [String: Any])
}

// MARK: - Typed results

/// The `initialize` result subset Rubien depends on.
struct ACPInitializeResult: Sendable, Equatable {
    let protocolVersion: Int?
    /// `agentCapabilities._meta.antigravity.systemPrompt.append` — whether
    /// `session/new` accepts Rubien's instructions as an appended system prompt.
    let supportsSystemPromptAppend: Bool
    let supportsResume: Bool
    let supportsLoad: Bool
    let supportsClose: Bool
    let supportsImages: Bool
    let supportsEmbeddedContext: Bool
    let agentVersion: String?
    /// `authMethods[].id`, in the agent's order (`oauth-personal`, …).
    let authMethodIDs: [String]

    init(_ result: [String: Any]) {
        protocolVersion = ACPProtocol.int(result["protocolVersion"])
        let capabilities = result["agentCapabilities"] as? [String: Any] ?? [:]
        let meta = (capabilities["_meta"] as? [String: Any])?["antigravity"] as? [String: Any]
        let systemPrompt = meta?["systemPrompt"] as? [String: Any]
        supportsSystemPromptAppend = systemPrompt?["append"] as? Bool == true
        let session = capabilities["sessionCapabilities"] as? [String: Any] ?? [:]
        supportsResume = session["resume"] != nil
        supportsLoad = session["load"] != nil || capabilities["loadSession"] as? Bool == true
        supportsClose = session["close"] != nil
        let prompt = capabilities["promptCapabilities"] as? [String: Any] ?? [:]
        supportsImages = prompt["image"] as? Bool == true
        supportsEmbeddedContext = prompt["embeddedContext"] as? Bool == true
        agentVersion = (result["agentInfo"] as? [String: Any])?["version"] as? String
        authMethodIDs = (result["authMethods"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }
}

/// One `configOptions` entry (`model`, `thought_level`, `mode`).
struct ACPConfigOption: Sendable, Equatable {
    struct Choice: Sendable, Equatable {
        let value: String
        let name: String
    }

    let id: String
    let name: String?
    let currentValue: String?
    let options: [Choice]

    static let modelID = "model"
    static let thoughtLevelID = "thought_level"

    init(id: String, name: String?, currentValue: String?, options: [Choice]) {
        self.id = id
        self.name = name
        self.currentValue = currentValue
        self.options = options
    }

    init?(json: Any?) {
        guard let object = json as? [String: Any], let id = object["id"] as? String else { return nil }
        self.id = id
        name = object["name"] as? String
        currentValue = object["currentValue"] as? String
        options = (object["options"] as? [Any] ?? []).compactMap { raw in
            guard let option = raw as? [String: Any], let value = option["value"] as? String
            else { return nil }
            return Choice(value: value, name: option["name"] as? String ?? value)
        }
    }

    static func list(_ json: Any?) -> [ACPConfigOption] {
        (json as? [Any] ?? []).compactMap { ACPConfigOption(json: $0) }
    }
}

extension Array where Element == ACPConfigOption {
    func option(_ id: String) -> ACPConfigOption? { first { $0.id == id } }
}

/// The `session/new`, `session/resume`, `session/load`, and
/// `session/set_config_option` result subset: the session id (new only) and the
/// applied configuration.
struct ACPSessionSetup: Sendable, Equatable {
    let sessionID: String?
    let configOptions: [ACPConfigOption]

    init(_ result: [String: Any]) {
        sessionID = result["sessionId"] as? String
        configOptions = ACPConfigOption.list(result["configOptions"])
    }

    var model: String? { configOptions.option(ACPConfigOption.modelID)?.currentValue }
    var thoughtLevel: String? { configOptions.option(ACPConfigOption.thoughtLevelID)?.currentValue }
}

/// `session/prompt` stop reasons.
enum ACPStopReason: Sendable, Equatable {
    case endTurn
    case cancelled
    case maxTokens
    case maxTurnRequests
    case refusal
    case other(String)

    init(_ raw: String?) {
        switch raw {
        case "end_turn": self = .endTurn
        case "cancelled": self = .cancelled
        case "max_tokens": self = .maxTokens
        case "max_turn_requests": self = .maxTurnRequests
        case "refusal": self = .refusal
        default: self = .other(raw ?? "missing")
        }
    }
}

/// The `session/prompt` result.
struct ACPPromptResult: Sendable, Equatable {
    let stopReason: ACPStopReason
    let usage: AgentUsage?

    init(stopReason: ACPStopReason, usage: AgentUsage?) {
        self.stopReason = stopReason
        self.usage = usage
    }

    init(_ result: [String: Any]) {
        stopReason = ACPStopReason(result["stopReason"] as? String)
        usage = Self.usage(result["usage"] as? [String: Any])
    }

    /// `cachedWriteTokens` maps to cache creation; Antigravity reports no cost.
    static func usage(_ object: [String: Any]?) -> AgentUsage? {
        guard let object else { return nil }
        let usage = AgentUsage(
            inputTokens: ACPProtocol.int(object["inputTokens"]),
            outputTokens: ACPProtocol.int(object["outputTokens"]),
            cacheReadTokens: ACPProtocol.int(object["cachedReadTokens"]),
            cacheCreationTokens: ACPProtocol.int(object["cachedWriteTokens"]))
        return usage.isEmpty ? nil : usage
    }
}

// MARK: - Tool calls and session updates

/// A `tool_call` / `tool_call_update` payload, or the `toolCall` of a permission
/// request. `input` is `rawInput` (else `args`) without Antigravity's added
/// `toolSummary` key.
struct ACPToolCall: @unchecked Sendable {
    let toolCallID: String
    /// The agent's tool name. The identity Rubien keys on — never `title`.
    let name: String?
    let title: String?
    let status: String?
    let kind: String?
    let input: [String: Any]
    let rawOutput: Any?
    /// The first text item of `content` (`{type:"content", content:{type:"text"}}`).
    let contentText: String?
    let locations: [String]

    init?(json: Any?) {
        guard let object = json as? [String: Any],
              let id = object["toolCallId"] as? String, !id.isEmpty
        else { return nil }
        toolCallID = id
        name = (object["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        title = object["title"] as? String
        status = object["status"] as? String
        kind = object["kind"] as? String
        input = ACPToolIdentity.strippedInput(
            object["rawInput"] as? [String: Any] ?? object["args"] as? [String: Any] ?? [:])
        rawOutput = object["rawOutput"]
        contentText = (object["content"] as? [Any])?.lazy.compactMap { raw -> String? in
            guard let item = raw as? [String: Any] else { return nil }
            if let nested = item["content"] as? [String: Any],
               nested["type"] as? String == "text" {
                return nested["text"] as? String
            }
            return item["type"] as? String == "text" ? item["text"] as? String : nil
        }.first
        locations = (object["locations"] as? [Any] ?? []).compactMap {
            ($0 as? [String: Any])?["path"] as? String
        }
    }

    /// The tool's textual result: `rawOutput` when it is a string, else the
    /// first content text.
    var outputText: String? {
        (rawOutput as? String) ?? contentText
    }
}

/// The `session/update` kinds Rubien maps. Anything else is `.other` and ignored.
enum ACPSessionUpdate: @unchecked Sendable {
    case agentMessageChunk(String)
    case agentThoughtChunk(String)
    case userMessageChunk(String)
    case toolCall(ACPToolCall)
    case toolCallUpdate(ACPToolCall)
    case configOptionUpdate([ACPConfigOption])
    case usageUpdate(used: Int?, size: Int?)
    case sessionInfo(title: String?)
    case other(String)

    /// Decode `session/update` params into the session id and the update.
    static func decode(_ params: [String: Any]) -> (sessionID: String?, update: ACPSessionUpdate)? {
        guard let update = params["update"] as? [String: Any],
              let kind = update["sessionUpdate"] as? String
        else { return nil }
        let sessionID = params["sessionId"] as? String
        func text() -> String {
            let content = update["content"] as? [String: Any]
            return content?["type"] as? String == "text" ? content?["text"] as? String ?? "" : ""
        }
        let decoded: ACPSessionUpdate
        switch kind {
        case "agent_message_chunk": decoded = .agentMessageChunk(text())
        case "agent_thought_chunk": decoded = .agentThoughtChunk(text())
        case "user_message_chunk": decoded = .userMessageChunk(text())
        case "tool_call":
            guard let call = ACPToolCall(json: update) else { decoded = .other(kind); break }
            decoded = .toolCall(call)
        case "tool_call_update":
            guard let call = ACPToolCall(json: update) else { decoded = .other(kind); break }
            decoded = .toolCallUpdate(call)
        case "config_option_update":
            decoded = .configOptionUpdate(ACPConfigOption.list(update["configOptions"]))
        case "usage_update":
            decoded = .usageUpdate(used: ACPProtocol.int(update["used"]), size: ACPProtocol.int(update["size"]))
        case "session_info_update":
            decoded = .sessionInfo(title: update["title"] as? String)
        default:
            decoded = .other(kind)
        }
        return (sessionID, decoded)
    }
}

/// A `session/request_permission` request.
struct ACPPermissionRequest: @unchecked Sendable {
    struct Option: Sendable, Equatable {
        let optionID: String
        let name: String?
        let kind: String?
    }

    let sessionID: String?
    let toolCall: ACPToolCall
    let options: [Option]

    init?(params: [String: Any]) {
        guard let call = ACPToolCall(json: params["toolCall"]) else { return nil }
        sessionID = params["sessionId"] as? String
        toolCall = call
        options = (params["options"] as? [Any] ?? []).compactMap { raw in
            guard let option = raw as? [String: Any],
                  let id = option["optionId"] as? String else { return nil }
            return Option(optionID: id, name: option["name"] as? String, kind: option["kind"] as? String)
        }
    }

    /// The option answering a one-shot allow or deny. Rubien never selects an
    /// "always" option: a conversation-wide grant is remembered in-app.
    func optionID(allow: Bool) -> String? {
        let kind = allow ? "allow_once" : "reject_once"
        return options.first { $0.kind == kind }?.optionID
    }
}

// MARK: - Tool identity and the allowlist

enum ACPToolIdentity {
    /// Antigravity's eager MCP prefix: `mcp_<server>_<tool>`.
    static let rubienEagerPrefix = "mcp_\(MCPContentChannel.serverName)_"
    /// The lazy MCP dispatcher (custom agents and config-file servers).
    static let lazyMCPTool = "call_mcp_tool"

    /// Normalize a tool identity to the names the controller's policy already
    /// recognizes: `mcp_rubien_rubien_get_reference` and
    /// `call_mcp_tool {ServerName:"rubien", ToolName:"rubien_get_reference"}` both
    /// become `rubien/rubien_get_reference`. A lazy call to another server becomes
    /// `<server>/<tool>`; everything else keeps its own name.
    static func normalizedName(name: String?, input: [String: Any]) -> String? {
        guard let name, !name.isEmpty else { return nil }
        if name == lazyMCPTool {
            let server = input["ServerName"] as? String ?? ""
            let tool = input["ToolName"] as? String ?? ""
            guard !server.isEmpty, !tool.isEmpty else { return name }
            return "\(server)/\(tool)"
        }
        if name.hasPrefix(rubienEagerPrefix), name.count > rubienEagerPrefix.count {
            return "\(MCPContentChannel.serverName)/\(name.dropFirst(rubienEagerPrefix.count))"
        }
        return name
    }

    /// `rawInput` without Antigravity's `toolSummary` annotation.
    static func strippedInput(_ input: [String: Any]) -> [String: Any] {
        var input = input
        input.removeValue(forKey: "toolSummary")
        return input
    }

    /// For the lazy shape, the tool's own arguments; otherwise the input itself.
    static func toolArguments(name: String?, input: [String: Any]) -> [String: Any] {
        if name == lazyMCPTool { return input["Arguments"] as? [String: Any] ?? [:] }
        return input
    }
}

/// Decision 2: the Antigravity tools Rubien lets a turn use. Anything else —
/// `schedule`, the subagent tools, `swarm`, `send_message`, `run_workflow`,
/// `ask_question`, a tool added by a future release — ends the turn. Fail-closed.
enum ACPToolPolicy {
    static let allowedBuiltins: Set<String> = [
        "read_file", "write_file", "edit_file", "run_command", "search_web",
        "manage_task", "update_steps",
    ]

    static func isAllowed(_ normalizedName: String) -> Bool {
        if allowedBuiltins.contains(normalizedName) { return true }
        let prefix = "\(MCPContentChannel.serverName)/"
        return normalizedName.hasPrefix(prefix) && normalizedName.count > prefix.count
    }
}

// MARK: - Encoders

enum ACPProtocol {
    static let protocolVersion = 1

    /// Classify one inbound line, or `nil` if it isn't a JSON object. `id` with
    /// `method` is an agent→client request; `id` alone a response; `method`
    /// alone a notification.
    static func decodeInbound(line rawLine: String) -> ACPInbound? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.first == "{",
              let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let id = ACPMessageID(json: object["id"])
        let method = object["method"] as? String
        switch (id, method) {
        case let (id?, method?):
            return .request(id: id, method: method, params: object["params"] as? [String: Any] ?? [:])
        case let (id?, nil):
            let error = object["error"].flatMap { ACPRemoteError(json: $0) }
            // A response without an object result (`null`, or a scalar) is still a
            // completed request: `{}` is the canonical empty result.
            let result = object["result"] as? [String: Any] ?? (error == nil ? [:] : nil)
            return .response(id: id, result: result, error: error)
        case let (nil, method?):
            return .notification(method: method, params: object["params"] as? [String: Any] ?? [:])
        default:
            return nil
        }
    }

    /// Split a recorded transcript into lines, normalizing CRLF first (see
    /// `ACPLineFramer` for why a plain "\n" split is not enough on Linux).
    static func lines(in text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .filter { !$0.isEmpty }
    }

    static func request(id: Int, method: String, params: [String: Any]) -> String {
        encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    static func notification(method: String, params: [String: Any]) -> String {
        encode(["jsonrpc": "2.0", "method": method, "params": params])
    }

    static func response(id: ACPMessageID, result: [String: Any]) -> String {
        encode(["jsonrpc": "2.0", "id": id.jsonValue, "result": result])
    }

    static func errorResponse(id: ACPMessageID, code: Int, message: String) -> String {
        encode(["jsonrpc": "2.0", "id": id.jsonValue, "error": ["code": code, "message": message]])
    }

    // MARK: Params

    static func initializeParams(clientVersion: String) -> [String: Any] {
        [
            "protocolVersion": protocolVersion,
            // Rubien serves no files or terminals: the agent uses its own tools.
            "clientCapabilities": [
                "fs": ["readTextFile": false, "writeTextFile": false],
                "terminal": false,
            ],
            "clientInfo": ["name": "rubien", "title": "Rubien", "version": clientVersion],
        ]
    }

    /// `session/new`. `systemPromptAppend` is Antigravity's undocumented seed key
    /// (validated by agy 1.5.23: `missing 'append' key`); it persists with the
    /// conversation, so it is sent only here.
    static func sessionNewParams(
        cwd: String, mcpServers: [[String: Any]], systemPromptAppend: String?
    ) -> [String: Any] {
        var params: [String: Any] = ["cwd": cwd, "mcpServers": mcpServers]
        if let systemPromptAppend, !systemPromptAppend.isEmpty {
            params["_meta"] = ["antigravity": ["systemPrompt": ["append": systemPromptAppend]]]
        }
        return params
    }

    /// `session/resume` and `session/load` share their params.
    static func sessionAttachParams(
        sessionID: String, cwd: String, mcpServers: [[String: Any]]
    ) -> [String: Any] {
        ["sessionId": sessionID, "cwd": cwd, "mcpServers": mcpServers]
    }

    static func setConfigOptionParams(sessionID: String, configID: String, value: String) -> [String: Any] {
        ["sessionId": sessionID, "configId": configID, "value": value]
    }

    static func promptParams(sessionID: String, blocks: [ACPPromptBlock]) -> [String: Any] {
        ["sessionId": sessionID, "prompt": blocks.map(\.json)]
    }

    static func sessionParams(sessionID: String) -> [String: Any] {
        ["sessionId": sessionID]
    }

    /// A `session/request_permission` result.
    static func permissionOutcome(selectedOptionID: String?) -> [String: Any] {
        guard let selectedOptionID else { return ["outcome": ["outcome": "cancelled"]] }
        return ["outcome": ["outcome": "selected", "optionId": selectedOptionID]]
    }

    // MARK: Helpers

    static func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// An integer JSON value (never a Boolean bridged to `NSNumber`).
    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return number.intValue
    }

    /// The model catalog a session's `configOptions` describe: every model option,
    /// each with the session's thinking levels (Antigravity's levels are not
    /// per-model). Nil when the options carry no model list.
    static func modelCatalog(from options: [ACPConfigOption]) -> AgentModelCatalog? {
        guard let models = options.option(ACPConfigOption.modelID), !models.options.isEmpty
        else { return nil }
        let efforts = (options.option(ACPConfigOption.thoughtLevelID)?.options ?? []).map {
            AgentEffortInfo(value: $0.value, label: $0.name, description: nil)
        }
        return AgentModelCatalog(
            models: models.options.map {
                AgentModelInfo(
                    id: $0.value, displayName: $0.name, description: nil,
                    efforts: efforts, defaultEffort: nil, isDefault: false, hidden: false)
            },
            fetchedOK: true)
    }

    static let maxDetailLength = 140

    static func trimmedDetail(_ value: String) -> String? {
        let collapsed = value.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count > maxDetailLength
            ? String(collapsed.prefix(maxDetailLength - 1)) + "…" : collapsed
    }
}

/// One `session/prompt` content block.
enum ACPPromptBlock: Sendable, Equatable {
    case text(String)
    case image(mimeType: String, base64Data: String)
    /// Embedded context (`promptCapabilities.embeddedContext`).
    case resource(uri: String, mimeType: String, text: String)

    var json: [String: Any] {
        switch self {
        case .text(let text):
            return ["type": "text", "text": text]
        case .image(let mimeType, let data):
            return ["type": "image", "mimeType": mimeType, "data": data]
        case .resource(let uri, let mimeType, let text):
            return ["type": "resource", "resource": ["uri": uri, "mimeType": mimeType, "text": text]]
        }
    }
}

// MARK: - Rubien instructions for Antigravity

enum AntigravitySeed {
    /// Antigravity's default agent can schedule work, delegate to subagents, and
    /// start swarms or workflows without asking. Rubien cancels a turn on first
    /// sight of those tools; this line keeps that rare.
    static let workInConversation =
        "Do all of the work yourself, in this conversation. Do not schedule tasks or timers, and do not delegate to subagents, swarms, or workflows."

    /// The instructions sent with `session/new`: the shared seed plus the line above.
    static func instructions(seed: String?) -> String {
        [seed?.trimmingCharacters(in: .whitespacesAndNewlines), workInConversation]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// The first-turn fallback when `initialize` does not advertise the seed key.
    static func contextBlock(seed: String?) -> String {
        "Instructions from Rubien for this whole conversation:\n\n" + instructions(seed: seed)
    }
}

// MARK: - Per-turn event mapping

struct ACPMappedEvent: Sendable, Equatable {
    let providerItemID: String?
    let event: AgentEvent
}

/// Maps one prompt's `session/update` stream to `AgentEvent`s (see the plan's
/// "ACP → Rubien mapping"). One instance per turn.
///
/// - Assistant text streams as deltas under a synthesized per-segment item id; a
///   segment is committed (`assistantMessageCompleted`) when a tool call starts
///   after it and at turn end, and the next segment gets a new id.
/// - Tool events carry the `toolCallId` as their item id and the normalized name.
/// - The first tool outside `ACPToolPolicy` sets `forbiddenTool`; the provider
///   cancels the prompt and every later update is ignored.
struct ACPTurnMapper {
    static let executorFailurePrefix = "⚠ failed to construct executor"

    private let textIDPrefix: String
    private var segment = 0
    private var segmentText = ""
    private var namesByCallID: [String: String] = [:]
    private var started: Set<String> = []
    private var terminal: Set<String> = []
    private var presentationOrdinals: [String: Int] = [:]
    private var nextPresentationOrdinal = 0
    private(set) var forbiddenTool: String?
    private(set) var sawExecutorFailure = false

    init(textIDPrefix: String) {
        self.textIDPrefix = textIDPrefix
    }

    var textItemID: String { "\(textIDPrefix):text:\(segment)" }

    /// The normalized name a call is known by (its own `name`, else the one its
    /// `tool_call` announced).
    func normalizedName(for call: ACPToolCall) -> String? {
        ACPToolIdentity.normalizedName(name: call.name, input: call.input)
            ?? namesByCallID[call.toolCallID]
    }

    mutating func map(_ update: ACPSessionUpdate) -> [ACPMappedEvent] {
        guard forbiddenTool == nil else { return [] }
        switch update {
        case .agentMessageChunk(let text):
            guard !text.isEmpty else { return [] }
            segmentText += text
            if !sawExecutorFailure, segmentText.utf8.count < 512,
               segmentText.trimmingCharacters(in: .whitespacesAndNewlines)
                .hasPrefix(Self.executorFailurePrefix) {
                sawExecutorFailure = true
            }
            return [ACPMappedEvent(providerItemID: textItemID, event: .assistantDelta(text: text))]
        case .toolCall(let call), .toolCallUpdate(let call):
            var events = start(call)
            guard forbiddenTool == nil else { return [] }
            events += settle(call)
            return events
        case .agentThoughtChunk, .userMessageChunk, .configOptionUpdate, .usageUpdate,
             .sessionInfo, .other:
            return []
        }
    }

    /// Announce a call once (from `tool_call`, a late `tool_call_update`, or a
    /// permission request), committing any assistant text before it.
    mutating func start(_ call: ACPToolCall) -> [ACPMappedEvent] {
        guard forbiddenTool == nil else { return [] }
        guard !started.contains(call.toolCallID) else { return [] }
        guard let name = normalizedName(for: call), ACPToolPolicy.isAllowed(name) else {
            forbiddenTool = ACPToolIdentity.normalizedName(name: call.name, input: call.input)
                ?? call.name ?? "an unnamed tool"
            return []
        }
        started.insert(call.toolCallID)
        namesByCallID[call.toolCallID] = name
        if ChatPaperPresentation.isPresentationTool(name) {
            presentationOrdinals[call.toolCallID] = nextPresentationOrdinal
            nextPresentationOrdinal += 1
        }
        var events = flushText()
        events.append(ACPMappedEvent(
            providerItemID: call.toolCallID,
            event: .toolUseStarted(name: name, detail: Self.detail(for: call, name: name))))
        return events
    }

    /// Terminal statuses: `completed` completes (or presents) the chip, `failed`
    /// denies it with the agent's own reason.
    private mutating func settle(_ call: ACPToolCall) -> [ACPMappedEvent] {
        guard let name = namesByCallID[call.toolCallID],
              !terminal.contains(call.toolCallID) else { return [] }
        switch call.status {
        case "completed":
            terminal.insert(call.toolCallID)
            var events: [ACPMappedEvent] = []
            if ChatPaperPresentation.isPresentationTool(name),
               let group = ChatPaperPresentation.decodeToolResult(call.rawOutput) {
                let ordinal = presentationOrdinals[call.toolCallID] ?? nextPresentationOrdinal
                events.append(ACPMappedEvent(
                    providerItemID: call.toolCallID,
                    event: .paperPresentation(callID: call.toolCallID, ordinal: ordinal, group: group)))
            }
            events.append(ACPMappedEvent(
                providerItemID: call.toolCallID, event: .toolUseCompleted(name: name)))
            return events
        case "failed":
            terminal.insert(call.toolCallID)
            let reason = call.outputText.flatMap(Self.firstLine) ?? "Failed"
            return [ACPMappedEvent(
                providerItemID: call.toolCallID, event: .toolDenied(name: name, reason: reason))]
        default:
            return []
        }
    }

    /// Commit the open text segment and advance the segment id.
    mutating func flushText() -> [ACPMappedEvent] {
        guard !segmentText.isEmpty else { return [] }
        let event = ACPMappedEvent(
            providerItemID: textItemID,
            event: .assistantMessageCompleted(text: segmentText))
        segmentText = ""
        segment += 1
        return [event]
    }

    /// The terminal events for a prompt result: committed text, any notice, and
    /// `turnCompleted` with the mapped outcome and usage.
    mutating func finish(_ result: ACPPromptResult) -> [ACPMappedEvent] {
        var events = flushText()
        let outcome: AgentTurnOutcome
        var notice: String?
        if forbiddenTool != nil {
            outcome = .interrupted
        } else {
            switch result.stopReason {
            case .endTurn:
                if sawExecutorFailure {
                    outcome = .failed
                    notice = "Antigravity couldn’t start its agent with Rubien’s configuration. Check that `agy` is up to date, then try again."
                } else {
                    outcome = .succeeded
                }
            case .cancelled:
                outcome = .interrupted
            case .maxTokens:
                outcome = .failed
                notice = "Antigravity stopped because the response reached its token limit."
            case .maxTurnRequests:
                outcome = .failed
                notice = "Antigravity stopped because the turn reached its request limit."
            case .refusal:
                outcome = .failed
                notice = "Antigravity declined to continue this request."
            case .other(let raw):
                outcome = .failed
                notice = "Antigravity ended the turn unexpectedly (\(raw))."
            }
        }
        if let notice {
            events.append(ACPMappedEvent(providerItemID: nil, event: .providerNotice(notice)))
        }
        events.append(ACPMappedEvent(
            providerItemID: nil,
            event: .turnCompleted(outcome: outcome, usage: result.usage)))
        return events
    }

    // MARK: Details

    /// A one-line chip detail. File tools' titles are workspace-relative paths, so
    /// prefer the absolute `Path`/`locations`; commands show the command line.
    static func detail(for call: ACPToolCall, name: String) -> String? {
        let input = call.input
        switch name {
        case "read_file", "write_file", "edit_file":
            return (input["Path"] as? String ?? call.locations.first).flatMap(ACPProtocol.trimmedDetail)
        case "run_command":
            return (input["CommandLine"] as? String ?? call.title).flatMap(ACPProtocol.trimmedDetail)
        case "search_web":
            return (input["Query"] as? String ?? input["query"] as? String ?? call.title)
                .flatMap(ACPProtocol.trimmedDetail)
        default:
            if name.hasPrefix("\(MCPContentChannel.serverName)/") {
                return summarize(ACPToolIdentity.toolArguments(name: call.name, input: input))
            }
            return call.title.flatMap(ACPProtocol.trimmedDetail)
        }
    }

    /// An approval card's summary: the chip detail, else the title, else the name.
    static func approvalSummary(for call: ACPToolCall, name: String) -> String {
        detail(for: call, name: name) ?? call.title.flatMap(ACPProtocol.trimmedDetail) ?? name
    }

    /// Compact, sorted-key JSON of a Rubien tool's arguments (nil when empty).
    static func summarize(_ arguments: [String: Any]) -> String? {
        guard !arguments.isEmpty,
              JSONSerialization.isValidJSONObject(arguments),
              let data = try? JSONSerialization.data(
                withJSONObject: arguments, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return ACPProtocol.trimmedDetail(String(decoding: data, as: UTF8.self))
    }

    private static func firstLine(_ text: String) -> String? {
        ACPProtocol.lines(in: text).lazy.compactMap(ACPProtocol.trimmedDetail).first
    }
}
