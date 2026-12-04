#if os(macOS)
import Foundation
import XCTest

@testable import Rubien

/// Decoder and mapper tests for the portable ACP layer (`ACPProtocol.swift`), driven
/// by sanitized agy 1.5.23 wire transcripts (Fixtures/agy-*.ndjson; each line is
/// `{"dir": "in"|"out", "msg": <JSON-RPC frame>}`).
final class ACPProtocolTests: XCTestCase {

    // MARK: Framing

    func testFramerSplitsLFAndCRLFAcrossChunks() {
        var framer = ACPLineFramer()
        XCTAssertEqual(framer.append(Data("{\"a\":1}\r\n{\"b\"".utf8)), ["{\"a\":1}"])
        XCTAssertEqual(framer.append(Data(":2}\n\n".utf8)), ["{\"b\":2}", ""])
        XCTAssertEqual(framer.append(Data("{\"c\":3}".utf8)), [])
        XCTAssertEqual(framer.finish(), "{\"c\":3}")
        XCTAssertNil(framer.finish())
    }

    func testFramerKeepsMultibyteSequencesSplitAcrossChunks() {
        var framer = ACPLineFramer()
        let bytes = Array("⚠ ok\n".utf8)
        XCTAssertEqual(framer.append(Data(bytes[0..<1])), [])
        XCTAssertEqual(framer.append(Data(bytes[1...])), ["⚠ ok"])
    }

    /// A multi-megabyte frame arriving in 64 KB chunks: one line, intact, with
    /// lines before and after it in the same chunks (the scan offset carries over).
    func testFramerReassemblesALongLineAcrossManyChunks() {
        var framer = ACPLineFramer()
        let long = String(repeating: "abcdefgh", count: 512 * 1024)  // 4 MiB
        let stream = Data("first\r\n\(long)\r\nlast\n".utf8)
        var lines: [String] = []
        var offset = 0
        while offset < stream.count {
            let end = min(offset + 64 * 1024, stream.count)
            lines += framer.append(stream.subdata(in: offset..<end))
            offset = end
        }
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.first, "first")
        XCTAssertEqual(lines[1].utf8.count, long.utf8.count)
        XCTAssertTrue(lines[1] == long)
        XCTAssertEqual(lines.last, "last")
        XCTAssertNil(framer.finish())
        // A CR split from its LF by a chunk boundary is still trimmed.
        XCTAssertEqual(framer.append(Data("x\r".utf8)), [])
        XCTAssertEqual(framer.append(Data("\ny".utf8)), ["x"])
        XCTAssertEqual(framer.finish(), "y")
    }

    func testTranscriptLinesNormalizeCRLF() {
        XCTAssertEqual(ACPProtocol.lines(in: "a\r\nb\n\r\nc"), ["a", "b", "c"])
    }

    // MARK: Classification

    func testDecodeInboundClassifiesFrames() throws {
        guard case .response(let id, let result, let error)? = ACPProtocol.decodeInbound(
            line: #"{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}"#)
        else { return XCTFail("response") }
        XCTAssertEqual(id, .number(4))
        XCTAssertEqual(result?["stopReason"] as? String, "end_turn")
        XCTAssertNil(error)

        guard case .response(_, let nullResult, nil)? = ACPProtocol.decodeInbound(
            line: #"{"jsonrpc":"2.0","id":5,"result":null}"#)
        else { return XCTFail("null result") }
        XCTAssertNotNil(nullResult)

        guard case .response(_, nil, let remote?)? = ACPProtocol.decodeInbound(
            line: #"{"jsonrpc":"2.0","id":6,"error":{"code":-32000,"message":"Authentication required"}}"#)
        else { return XCTFail("error") }
        XCTAssertTrue(remote.isAuthenticationRequired)

        // Agent→client ids are their own numbering and may be strings: verbatim.
        guard case .request(let requestID, let method, _)? = ACPProtocol.decodeInbound(
            line: #"{"jsonrpc":"2.0","id":"2","method":"session/request_permission","params":{}}"#)
        else { return XCTFail("request") }
        XCTAssertEqual(requestID, .string("2"))
        XCTAssertEqual(method, "session/request_permission")
        XCTAssertTrue(ACPProtocol.response(id: requestID, result: [:]).contains(#""id":"2""#))

        guard case .notification("session/update", _)? = ACPProtocol.decodeInbound(
            line: #"{"jsonrpc":"2.0","method":"session/update","params":{"x":1},"extra":true}"#)
        else { return XCTFail("notification") }

        XCTAssertNil(ACPProtocol.decodeInbound(line: "Loaded cached credentials."))
        XCTAssertNil(ACPProtocol.decodeInbound(line: "[1,2]"))
    }

    // MARK: Typed results

    func testInitializeAndSessionNewFromTranscript() throws {
        let records = try fixture("basic")
        let initialize = try XCTUnwrap(response(to: 1, in: records))
        let info = ACPInitializeResult(initialize)
        XCTAssertEqual(info.protocolVersion, 1)
        XCTAssertTrue(info.supportsSystemPromptAppend)
        XCTAssertTrue(info.supportsResume)
        XCTAssertTrue(info.supportsLoad)
        XCTAssertTrue(info.supportsClose)
        XCTAssertTrue(info.supportsImages)
        XCTAssertTrue(info.supportsEmbeddedContext)
        XCTAssertEqual(info.agentVersion, "1.5.23")
        XCTAssertEqual(info.authMethodIDs, ["oauth-personal", "oauth-business", "gemini-api-key", "agent-platform"])
        XCTAssertFalse(ACPInitializeResult([:]).supportsSystemPromptAppend)
        XCTAssertEqual(ACPInitializeResult([:]).authMethodIDs, [])

        let setup = ACPSessionSetup(try XCTUnwrap(response(to: 2, in: records)))
        XCTAssertEqual(setup.sessionID, "00000000-0000-4000-8000-000000000001")
        XCTAssertEqual(setup.model, "gemini-4-neon")
        XCTAssertEqual(setup.thoughtLevel, "high")

        let catalog = try XCTUnwrap(ACPProtocol.modelCatalog(from: setup.configOptions))
        XCTAssertTrue(catalog.fetchedOK)
        XCTAssertEqual(catalog.models.first?.id, "gemini-4-neon")
        XCTAssertTrue(catalog.models.contains { $0.id == "gemini-4-hydrogen" })
        XCTAssertEqual(catalog.models.first?.efforts.map(\.value), ["low", "medium", "high", "xhigh"])

        // The set_config_option replies carry the applied values.
        let applied = ACPSessionSetup(try XCTUnwrap(response(to: 4, in: records)))
        XCTAssertNotNil(applied.model)
        XCTAssertNotNil(applied.thoughtLevel)
    }

    func testPromptResultUsageAndStopReasons() {
        let result = ACPPromptResult([
            "stopReason": "end_turn",
            "usage": ["inputTokens": 20317, "outputTokens": 114, "cachedReadTokens": 3,
                      "cachedWriteTokens": 4, "thoughtTokens": 54, "totalTokens": 20431],
        ])
        XCTAssertEqual(result.stopReason, .endTurn)
        XCTAssertEqual(result.usage?.inputTokens, 20317)
        XCTAssertEqual(result.usage?.outputTokens, 114)
        XCTAssertEqual(result.usage?.cacheReadTokens, 3)
        XCTAssertEqual(result.usage?.cacheCreationTokens, 4)
        XCTAssertEqual(ACPStopReason("cancelled"), .cancelled)
        XCTAssertEqual(ACPStopReason("max_tokens"), .maxTokens)
        XCTAssertEqual(ACPStopReason("refusal"), .refusal)
        XCTAssertEqual(ACPStopReason(nil), .other("missing"))
    }

    // MARK: Tool identity and policy

    func testToolNamesNormalizeBothMCPShapes() {
        XCTAssertEqual(
            ACPToolIdentity.normalizedName(name: "mcp_rubien_rubien_list_references", input: [:]),
            "rubien/rubien_list_references")
        XCTAssertEqual(
            ACPToolIdentity.normalizedName(
                name: "call_mcp_tool",
                input: ["ServerName": "rubien", "ToolName": "rubien_get_reference", "Arguments": ["id": 1]]),
            "rubien/rubien_get_reference")
        XCTAssertEqual(
            ACPToolIdentity.normalizedName(name: "call_mcp_tool", input: ["ServerName": "other", "ToolName": "x"]),
            "other/x")
        XCTAssertEqual(ACPToolIdentity.normalizedName(name: "read_file", input: [:]), "read_file")
        XCTAssertNil(ACPToolIdentity.normalizedName(name: nil, input: [:]))

        let call = ACPToolCall(json: [
            "toolCallId": "call_1", "name": "run_command",
            "rawInput": ["CommandLine": "ls", "toolSummary": "List"],
        ])
        XCTAssertNil(call?.input["toolSummary"])
        XCTAssertEqual(call?.input["CommandLine"] as? String, "ls")
    }

    func testAllowlistIsFailClosed() {
        for name in ["read_file", "write_file", "edit_file", "run_command", "search_web",
                     "manage_task", "update_steps", "rubien/rubien_get_reference"] {
            XCTAssertTrue(ACPToolPolicy.isAllowed(name), name)
        }
        for name in ["schedule", "invoke_subagent", "define_subagent", "swarm", "send_message",
                     "run_workflow", "ask_question", "call_mcp_tool", "other/x", "rubien/",
                     "a_future_tool"] {
            XCTAssertFalse(ACPToolPolicy.isAllowed(name), name)
        }
    }

    // MARK: Encoders

    func testRequestEncoders() throws {
        let params = ACPProtocol.sessionNewParams(cwd: "/w", mcpServers: [], systemPromptAppend: "seed")
        let meta = try XCTUnwrap(params["_meta"] as? [String: Any])
        let append = ((meta["antigravity"] as? [String: Any])?["systemPrompt"] as? [String: Any])?["append"]
        XCTAssertEqual(append as? String, "seed")
        XCTAssertNil(ACPProtocol.sessionNewParams(cwd: "/w", mcpServers: [], systemPromptAppend: nil)["_meta"])

        let allow = ACPProtocol.permissionOutcome(selectedOptionID: "allow")["outcome"] as? [String: Any]
        XCTAssertEqual(allow?["outcome"] as? String, "selected")
        XCTAssertEqual(allow?["optionId"] as? String, "allow")
        let cancelled = ACPProtocol.permissionOutcome(selectedOptionID: nil)["outcome"] as? [String: Any]
        XCTAssertEqual(cancelled?["outcome"] as? String, "cancelled")

        let blocks = ACPProtocol.promptParams(sessionID: "s", blocks: [
            .text("hi"),
            .image(mimeType: "image/png", base64Data: "AAA="),
            .resource(uri: "file:///tmp/a.md", mimeType: "text/markdown", text: "# A"),
        ])["prompt"] as? [[String: Any]]
        XCTAssertEqual(blocks?.map { $0["type"] as? String }, ["text", "image", "resource"])
        XCTAssertEqual((blocks?[2]["resource"] as? [String: Any])?["text"] as? String, "# A")

        let channel = MCPContentChannel(
            cliURL: URL(fileURLWithPath: "/Apps/Rubien.app/Contents/Helpers/rubien-cli"),
            libraryRoot: URL(fileURLWithPath: "/lib"))
        let entry = channel.acpServerEntry(readOnly: false)
        XCTAssertEqual(entry["name"] as? String, "rubien")
        XCTAssertEqual(entry["args"] as? [String], ["mcp"])
        let env = try XCTUnwrap(entry["env"] as? [[String: String]])
        XCTAssertEqual(env.map { $0["name"] }, env.map { $0["name"] }.sorted { ($0 ?? "") < ($1 ?? "") })
        XCTAssertTrue(env.contains { $0["name"] == "RUBIEN_LIBRARY_ROOT" && $0["value"] == "/lib" })
        XCTAssertTrue(env.contains {
            $0["name"] == MCPContentChannel.appPresentationEnvironmentKey
                && $0["value"] == MCPContentChannel.appPresentationEnvironmentValue
        })
        XCTAssertEqual(channel.acpServerEntry(readOnly: true)["args"] as? [String], ["mcp", "--read-only"])
    }

    func testSeedCarriesTheWorkInConversationLine() {
        let instructions = AntigravitySeed.instructions(seed: "You are Rubien's assistant.")
        XCTAssertTrue(instructions.hasPrefix("You are Rubien's assistant."))
        XCTAssertTrue(instructions.hasSuffix(AntigravitySeed.workInConversation))
        XCTAssertEqual(AntigravitySeed.instructions(seed: nil), AntigravitySeed.workInConversation)
        XCTAssertTrue(AntigravitySeed.contextBlock(seed: "S").contains("S\n\n" + AntigravitySeed.workInConversation))
    }

    // MARK: Mapping recorded turns

    func testBasicTurnWithApprovedRubienTool() throws {
        let events = try replayPrompt(fixture("basic"), promptID: 5)
        let tool = "rubien/rubien_list_references"
        XCTAssertEqual(events.first { if case .toolUseStarted = $0.event { return true }; return false }?.event,
                       .toolUseStarted(name: tool, detail: events.toolDetail))
        XCTAssertTrue(events.contains { $0.event == .toolUseCompleted(name: tool) && $0.providerItemID == "call_7165133601399296893" })
        let text = events.compactMap { if case .assistantMessageCompleted(let text) = $0.event { return text }; return nil }
        XCTAssertEqual(text.count, 1)
        XCTAssertTrue(text[0].contains("Attention Is All You Need"))
        guard case .turnCompleted(let completion)? = events.last?.event else { return XCTFail("no completion") }
        XCTAssertEqual(completion.outcome, .succeeded)
        XCTAssertNotNil(completion.usage?.inputTokens)
        // Text deltas share one synthesized item id with their commit.
        let ids = Set(events.filter {
            if case .assistantDelta = $0.event { return true }
            if case .assistantMessageCompleted = $0.event { return true }
            return false
        }.map(\.providerItemID))
        XCTAssertEqual(ids, ["test:text:0"])
    }

    func testDeniedCommandBecomesToolDenied() throws {
        let events = try replayPrompt(fixture("deny"), promptID: 6)
        let denied = events.compactMap { event -> (String, String)? in
            if case .toolDenied(let name, let reason) = event.event { return (name, reason) }
            return nil
        }
        XCTAssertEqual(denied.count, 1)
        XCTAssertEqual(denied.first?.0, "run_command")
        XCTAssertTrue(denied.first?.1.hasPrefix("permission check failed") == true)
        XCTAssertLessThanOrEqual(denied.first?.1.count ?? 0, ACPProtocol.maxDetailLength)
        XCTAssertEqual(events.last?.event, .turnCompleted(outcome: .succeeded, usage: events.lastUsage))
    }

    func testCancelledPromptIsInterrupted() throws {
        let events = try replayPrompt(fixture("cancel"), promptID: 7)
        guard case .turnCompleted(let completion)? = events.last?.event else { return XCTFail("no completion") }
        XCTAssertEqual(completion.outcome, .interrupted)
        XCTAssertTrue(events.contains { if case .assistantMessageCompleted = $0.event { return true }; return false })
    }

    func testExecutorErrorTextFailsTheTurn() throws {
        let events = try replayPrompt(fixture("executor-error"), promptID: 5)
        guard case .turnCompleted(let completion)? = events.last?.event else { return XCTFail("no completion") }
        XCTAssertEqual(completion.outcome, .failed)
        XCTAssertTrue(events.contains { if case .providerNotice = $0.event { return true }; return false })
    }

    func testLazyMCPCallNormalizesToRubienTool() throws {
        let events = try replayPrompt(fixture("lazy-mcp"), promptID: 5)
        let started = events.compactMap { event -> String? in
            if case .toolUseStarted(let name, _) = event.event { return name }
            return nil
        }
        XCTAssertEqual(started.count, 1)
        XCTAssertTrue(started[0].hasPrefix("rubien/rubien_"), started[0])
        XCTAssertTrue(events.contains { $0.event == .toolUseCompleted(name: started[0]) })
    }

    func testLoadReplayDecodesButIsNotATurn() throws {
        let records = try fixture("load-replay")
        let updates = records.filter { $0.dir == "in" && $0.msg["method"] as? String == "session/update" }
            .compactMap { ACPSessionUpdate.decode($0.msg["params"] as? [String: Any] ?? [:]) }
        XCTAssertFalse(updates.isEmpty)
        XCTAssertTrue(updates.contains { if case .userMessageChunk = $0.update { return true }; return false })
        XCTAssertNotNil(response(to: 2, in: records))
    }

    func testPresentationToolEmitsCardsBeforeCompletion() throws {
        var mapper = ACPTurnMapper(textIDPrefix: "test")
        let cards = #"{"items":[{"authors":"Vaswani et al.","badge":"Library","kind":"library","referenceId":1,"title":"Attention Is All You Need","year":2017}]}"#
        let base: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "call_p", "name": "mcp_rubien_rubien_present_document_cards",
            "status": "in_progress", "rawInput": ["items": [["referenceId": 1]], "toolSummary": "Show"],
        ]
        var completed = base
        completed["sessionUpdate"] = "tool_call_update"
        completed["status"] = "completed"
        completed["rawOutput"] = cards
        var events = mapper.map(try XCTUnwrap(ACPSessionUpdate.decode(["sessionId": "s", "update": base])).update)
        events += mapper.map(try XCTUnwrap(ACPSessionUpdate.decode(["sessionId": "s", "update": completed])).update)
        let name = "rubien/rubien_present_document_cards"
        XCTAssertEqual(events.count, 3)
        guard case .paperPresentation(let callID, let ordinal, let group) = events[1].event else {
            return XCTFail("expected cards, got \(events)")
        }
        XCTAssertEqual(callID, "call_p")
        XCTAssertEqual(ordinal, 0)
        XCTAssertEqual(group.items.first?.title, "Attention Is All You Need")
        XCTAssertEqual(events[2], ACPMappedEvent(providerItemID: "call_p", event: .toolUseCompleted(name: name)))
    }

    func testForbiddenToolStopsMappingAndInterrupts() throws {
        var mapper = ACPTurnMapper(textIDPrefix: "test")
        _ = mapper.map(.agentMessageChunk("Let me schedule that."))
        let schedule = try XCTUnwrap(ACPToolCall(json: ["toolCallId": "c1", "name": "schedule", "status": "in_progress"]))
        XCTAssertTrue(mapper.map(.toolCall(schedule)).isEmpty)
        XCTAssertEqual(mapper.forbiddenTool, "schedule")
        XCTAssertTrue(mapper.map(.agentMessageChunk("more")).isEmpty)
        let events = mapper.finish(ACPPromptResult(stopReason: .cancelled, usage: nil))
        XCTAssertEqual(events.last?.event, .turnCompleted(outcome: .interrupted, usage: nil))
        XCTAssertEqual(events.first?.event, .assistantMessageCompleted(text: "Let me schedule that."))
    }

    func testTextSegmentsGetNewIDsAfterTools() throws {
        var mapper = ACPTurnMapper(textIDPrefix: "t")
        let first = mapper.map(.agentMessageChunk("a"))
        let read = try XCTUnwrap(ACPToolCall(json: [
            "toolCallId": "c", "name": "read_file", "status": "completed", "rawInput": ["Path": "/tmp/x.md"],
        ]))
        let tool = mapper.map(.toolCall(read))
        let second = mapper.map(.agentMessageChunk("b"))
        XCTAssertEqual(first.first?.providerItemID, "t:text:0")
        XCTAssertEqual(tool.first?.event, .assistantMessageCompleted(text: "a"))
        XCTAssertEqual(tool[1].event, .toolUseStarted(name: "read_file", detail: "/tmp/x.md"))
        XCTAssertEqual(second.first?.providerItemID, "t:text:1")
    }

    // MARK: Scheduled denial (Phase 4)

    func testDenyReportsAStartedCallOnceAndScheduledForbiddenToolsFail() throws {
        var mapper = ACPTurnMapper(textIDPrefix: "s", forbiddenToolOutcome: .failed)
        let write = try XCTUnwrap(ACPToolCall(json: [
            "toolCallId": "w", "name": "write_file", "status": "pending", "rawInput": ["Path": "/tmp/x.md"],
        ]))
        let unknown = try XCTUnwrap(ACPToolCall(json: ["toolCallId": "u", "name": "write_file"]))
        XCTAssertTrue(mapper.deny(unknown, reason: "no").isEmpty, "a call never started has no chip to deny")
        _ = mapper.start(write)
        XCTAssertEqual(mapper.deny(write, reason: "no"),
                       [ACPMappedEvent(providerItemID: "w", event: .toolDenied(name: "write_file", reason: "no"))])
        XCTAssertTrue(mapper.deny(write, reason: "no").isEmpty)
        let schedule = try XCTUnwrap(ACPToolCall(json: ["toolCallId": "c", "name": "schedule"]))
        _ = mapper.start(schedule)
        XCTAssertEqual(mapper.forbiddenTool, "schedule")
        let events = mapper.finish(ACPPromptResult(stopReason: .cancelled, usage: nil))
        XCTAssertEqual(events.last?.event, .turnCompleted(outcome: .failed, usage: nil))
    }

    // MARK: Provider History (Phase 4)

    func testInitializeAdvertisesList() {
        let with = ACPInitializeResult(["agentCapabilities": ["sessionCapabilities": ["list": [:], "load": [:]]]])
        XCTAssertTrue(with.supportsList)
        XCTAssertFalse(ACPInitializeResult(["agentCapabilities": ["sessionCapabilities": ["load": [:]]]]).supportsList)
    }

    func testSessionListDecodesEntriesCursorsAndDates() {
        let page = ACPSessionList([
            "sessions": [
                ["sessionId": "a", "cwd": "/w", "title": "  Attention  ", "updatedAt": "2026-12-03T10:00:00.250Z"],
                ["id": "b", "title": " ", "updatedAt": "2026-12-03T10:00:00Z"],
                ["sessionId": "c", "updatedAt": 1_764_756_000_000],
                ["sessionId": "d", "updatedAt": true],
                ["title": "no id"],
            ],
            "nextCursor": "5",
        ])
        XCTAssertEqual(page.sessions.map(\.sessionID), ["a", "b", "c", "d"])
        XCTAssertEqual(page.sessions[0].title, "Attention")
        XCTAssertEqual(page.sessions[0].cwd, "/w")
        XCTAssertNil(page.sessions[1].title)
        XCTAssertEqual(page.nextCursor, "5")
        let base = Date(timeIntervalSince1970: 1_764_756_000)
        XCTAssertEqual(page.sessions[0].updatedAt?.timeIntervalSince1970 ?? 0,
                       ISO8601DateFormatter().date(from: "2026-12-03T10:00:00Z")!.timeIntervalSince1970 + 0.25,
                       accuracy: 0.001)
        XCTAssertEqual(page.sessions[2].updatedAt, base, "milliseconds are recognized")
        XCTAssertEqual(ACPProtocol.date(1_764_756_000), base)
        XCTAssertNil(page.sessions[3].updatedAt, "a JSON boolean is not a timestamp")
        XCTAssertNil(ACPSessionList(["sessions": [], "nextCursor": ""]).nextCursor)
        XCTAssertEqual(ACPProtocol.sessionListParams(cwd: "/w", cursor: nil) as NSDictionary, ["cwd": "/w"])
        XCTAssertEqual(ACPProtocol.sessionListParams(cwd: "/w", cursor: "5") as NSDictionary,
                       ["cwd": "/w", "cursor": "5"])
    }

    /// agy 1.5.23 lists `cwd` percent-encoded (`Rubien%20Assistant`); a `file://`
    /// URL decodes as a URL. Both the listed and the decoded path are candidates.
    func testListedCWDDecodesPercentEncodingAndFileURLs() {
        let encoded = ACPSessionInfo(json: ["sessionId": "a", "cwd": "/Users/x/Documents/Rubien%20Assistant"])
        XCTAssertEqual(encoded?.cwdPaths, ["/Users/x/Documents/Rubien%20Assistant", "/Users/x/Documents/Rubien Assistant"])
        let url = ACPSessionInfo(json: ["sessionId": "b", "cwd": "file:///Users/x/Documents/Rubien%20Assistant"])
        XCTAssertEqual(url?.cwdPaths.last, "/Users/x/Documents/Rubien Assistant")
        let plain = ACPSessionInfo(json: ["sessionId": "c", "cwd": "/Users/x/Documents/Rubien Assistant"])
        XCTAssertEqual(plain?.cwdPaths, ["/Users/x/Documents/Rubien Assistant"])
        XCTAssertEqual(ACPSessionInfo(json: ["sessionId": "d", "cwd": "/w/100%"])?.cwdPaths, ["/w/100%"],
                       "an undecodable path is kept as listed")
        XCTAssertEqual(ACPSessionInfo(json: ["sessionId": "e"])?.cwdPaths, [])
        XCTAssertEqual(ACPProtocol.decodedPath(listedCWD: "FILE:///tmp/a%20b"), "/tmp/a b")
    }

    func testStrippingTheContextBlockLeavesOnlyTheUsersWords() {
        let seeded = AntigravitySeed.contextBlock(seed: "Be brief.") + "\n\nWhat is attention?"
        XCTAssertEqual(AntigravitySeed.strippingContextBlock(seeded), "What is attention?")
        XCTAssertEqual(AntigravitySeed.strippingContextBlock("  Plain question  "), "Plain question")
    }

    func testLoadReplayRendersTheConversationRows() throws {
        let records = try fixture("load-replay")
        let replay = ACPHistoryReplay(updates: records
            .filter { $0.dir == "in" && $0.msg["method"] as? String == "session/update" }
            .compactMap { ACPSessionUpdate.decode($0.msg["params"] as? [String: Any] ?? [:])?.update })
        let rows = replay.messages
        XCTAssertEqual(rows.map(\.role), [.user, .tool, .assistant, .user, .tool, .user, .assistant])
        XCTAssertEqual(rows.map(\.seq), Array(0..<rows.count))
        XCTAssertTrue(rows[0].body.hasPrefix("Use the rubien MCP tools"))
        XCTAssertEqual(replay.firstUserText, rows[0].body)
        XCTAssertEqual(try chip(rows[1]).name, "rubien/rubien_list_references")
        XCTAssertEqual(try chip(rows[1]).status, .completed)
        XCTAssertTrue(rows[2].body.contains("Attention Is All You Need"))
        XCTAssertEqual(try chip(rows[4]).name, "run_command")
        XCTAssertEqual(try chip(rows[4]).status, .denied, "a failed call shows as denied")
        XCTAssertTrue(rows[6].body.hasPrefix("1\n2\n3"))
        XCTAssertTrue(replay.referencedIDs.isEmpty, "list_references names no reference")
    }

    func testReplayAttributesRubienArgumentsAndSkipsForbiddenTools() throws {
        func update(_ json: [String: Any]) throws -> ACPSessionUpdate {
            try XCTUnwrap(ACPSessionUpdate.decode(["sessionId": "s", "update": json])?.update)
        }
        let seeded = AntigravitySeed.contextBlock(seed: "Be brief.") + "\n\nCompare these."
        let replay = ACPHistoryReplay(updates: [
            try update(["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": seeded]]),
            try update(["sessionUpdate": "tool_call", "toolCallId": "e", "name": "mcp_rubien_rubien_get_reference",
                        "status": "in_progress", "rawInput": ["id": 7, "toolSummary": "Get"]]),
            try update(["sessionUpdate": "tool_call_update", "toolCallId": "e", "status": "completed"]),
            try update(["sessionUpdate": "tool_call", "toolCallId": "l", "name": "call_mcp_tool",
                        "status": "completed",
                        "rawInput": ["ServerName": "rubien", "ToolName": "rubien_read_text",
                                     "Arguments": ["id": "12"]]]),
            try update(["sessionUpdate": "tool_call", "toolCallId": "x", "name": "schedule", "status": "completed"]),
            try update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Done."]]),
        ])
        XCTAssertEqual(replay.referencedIDs, [7, 12])
        let rows = replay.messages
        XCTAssertEqual(rows.map(\.role), [.user, .tool, .tool, .assistant])
        XCTAssertEqual(rows[0].body, "Compare these.", "Rubien's seed never shows as the user's words")
        XCTAssertEqual(try chip(rows[1]).name, "rubien/rubien_get_reference")
        XCTAssertEqual(try chip(rows[1]).status, .completed, "an update rewrites its chip in place")
        XCTAssertEqual(try chip(rows[2]).name, "rubien/rubien_read_text")
    }

    func testReplayShowsAPresentationAsItsCards() throws {
        let cards = #"{"items":[{"authors":"Vaswani et al.","badge":"Library","kind":"library","referenceId":1,"title":"Attention Is All You Need","year":2017}]}"#
        let call = try XCTUnwrap(ACPSessionUpdate.decode(["sessionId": "s", "update": [
            "sessionUpdate": "tool_call", "toolCallId": "p", "name": "mcp_rubien_rubien_present_document_cards",
            "status": "completed", "rawInput": ["items": [["referenceId": 1]]], "rawOutput": cards,
        ] as [String: Any]])?.update)
        let replay = ACPHistoryReplay(updates: [
            .userMessageChunk("Show it."), call, .agentMessageChunk("Here it is."),
        ])
        XCTAssertEqual(replay.messages.map(\.role), [.user, .assistant, .paper])
        XCTAssertTrue(replay.referencedIDs.isEmpty, "cards carry ids inside items, not as arguments")
    }

    // MARK: Helpers

    private func chip(_ row: ChatRenderMessage) throws -> ToolChipPayload {
        try JSONDecoder().decode(ToolChipPayload.self, from: Data(row.body.utf8))
    }

    private struct Record {
        let dir: String
        let msg: [String: Any]
    }

    private func fixture(_ name: String) throws -> [Record] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agy-\(name).ndjson")
        let text = try String(contentsOf: url, encoding: .utf8)
        return try ACPProtocol.lines(in: text).map { line in
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return Record(dir: try XCTUnwrap(object["dir"] as? String),
                          msg: try XCTUnwrap(object["msg"] as? [String: Any]))
        }
    }

    private func response(to id: Int, in records: [Record]) -> [String: Any]? {
        for record in records where record.dir == "in" {
            guard let line = String(data: try! JSONSerialization.data(withJSONObject: record.msg), encoding: .utf8),
                  case .response(.number(id), let result, nil)? = ACPProtocol.decodeInbound(line: line)
            else { continue }
            return result
        }
        return nil
    }

    /// Feed a prompt's inbound frames through the mapper the way the provider does.
    private func replayPrompt(_ records: [Record], promptID: Int) throws -> [ACPMappedEvent] {
        var mapper = ACPTurnMapper(textIDPrefix: "test")
        var events: [ACPMappedEvent] = []
        var inPrompt = false
        for record in records {
            let data = try JSONSerialization.data(withJSONObject: record.msg)
            let line = String(decoding: data, as: UTF8.self)
            if record.dir == "out" {
                if record.msg["method"] as? String == "session/prompt", record.msg["id"] as? Int == promptID {
                    inPrompt = true
                }
                continue
            }
            guard inPrompt, let inbound = ACPProtocol.decodeInbound(line: line) else { continue }
            switch inbound {
            case .notification("session/update", let params):
                if let decoded = ACPSessionUpdate.decode(params) { events += mapper.map(decoded.update) }
            case .request(_, "session/request_permission", let params):
                let request = try XCTUnwrap(ACPPermissionRequest(params: params))
                XCTAssertNotNil(request.optionID(allow: true))
                XCTAssertNotNil(request.optionID(allow: false))
                events += mapper.start(request.toolCall)
            case .response(.number(promptID), let result?, nil):
                events += mapper.finish(ACPPromptResult(result))
                return events
            default:
                continue
            }
        }
        XCTFail("prompt \(promptID) never completed")
        return events
    }
}

private extension Array where Element == ACPMappedEvent {
    var toolDetail: String? {
        for event in self { if case .toolUseStarted(_, let detail) = event.event { return detail } }
        return nil
    }

    var lastUsage: AgentUsage? {
        if case .turnCompleted(let completion)? = last?.event { return completion.usage }
        return nil
    }
}
#endif
