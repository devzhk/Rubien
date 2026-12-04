#if os(macOS)
import Darwin
import XCTest

@testable import Rubien

/// End-to-end tests for `AntigravityProvider` driving the committed
/// `fake-agy-acp.py` (Fixtures/), a long-lived fake `agy acp` speaking ACP v1. The
/// binary is injected (`executableOverride`); per-request behavior comes from a
/// `fake-agy.json` in the turn's workspace; the fake appends every inbound frame to
/// `fake-agy-log.jsonl` and records its argv/environment in `fake-agy-argv.json`.
///
/// Every test uses its own Antigravity home (a path with a space, like the
/// production `Application Support` one), session registry, and in-memory catalog.
final class AntigravityProviderTests: XCTestCase {

    private var pathsToClean: [URL] = []
    private var providers: [AntigravityProvider] = []

    override func setUpWithError() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgyPath)
    }

    override func tearDown() async throws {
        for provider in providers { await provider.shutdownAndWait() }
        providers.removeAll()
        for url in pathsToClean { try? FileManager.default.removeItem(at: url) }
        pathsToClean.removeAll()
    }

    // MARK: Availability

    func testIsAvailableReportsInstalledVersion() async throws {
        let provider = try makeProvider()
        let availability = await provider.isAvailable()
        XCTAssertTrue(availability.isReady)
        XCTAssertEqual(availability.version, "1.5.23")
        XCTAssertEqual(availability.resolvedPath, fakeAgyPath)
        let spawned = await provider.processIDForTesting()
        XCTAssertNil(spawned, "availability never starts agy acp")
    }

    func testMissingBinaryIsNotFound() async throws {
        let provider = try makeProvider(executable: "/nonexistent/agy")
        let availability = await provider.isAvailable()
        XCTAssertFalse(availability.isInstalled)
    }

    // MARK: Basic turn

    func testBasicTurnUsesIsolatedHomeSeedAndRubienServer() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turn": ["steps": [["text": "Hello "], ["text": "there."]]]], into: workspace)
        let home = try makeScratchDirectory("agy home")
        let channel = MCPContentChannel(
            cliURL: URL(fileURLWithPath: "/Applications/Rubien.app/Contents/Helpers/rubien-cli"),
            libraryRoot: URL(fileURLWithPath: "/tmp/rubien-test-library"))
        let provider = try makeProvider(home: home.appendingPathComponent("antigravity"), channel: channel)

        let events = try await runTurn(provider, turn(workspace: workspace, seed: "You are Rubien's assistant."))

        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("antigravity").path))
        let argv = try readJSON(workspace.appendingPathComponent("fake-agy-argv.json"))
        XCTAssertEqual(argv["argv"] as? [String], ["acp", "--gemini-dir", home.appendingPathComponent("antigravity").path])
        let env = try XCTUnwrap(argv["env"] as? [String: Any])
        XCTAssertEqual(env["AGY_CLI_DISABLE_AUTO_UPDATE"] as? String, "true")
        XCTAssertEqual(env["HOME"] as? String, FileManager.default.homeDirectoryForCurrentUser.path)

        let new = try XCTUnwrap(try requests(in: workspace, method: "session/new").first)
        let append = (((new["_meta"] as? [String: Any])?["antigravity"] as? [String: Any])?["systemPrompt"]
            as? [String: Any])?["append"] as? String
        XCTAssertEqual(append, "You are Rubien's assistant.\n\n" + AntigravitySeed.workInConversation)
        XCTAssertEqual(new["cwd"] as? String, workspace.path)
        let server = try XCTUnwrap((new["mcpServers"] as? [[String: Any]])?.first)
        XCTAssertEqual(server["name"] as? String, "rubien")
        let serverEnv = try XCTUnwrap(server["env"] as? [[String: String]])
        XCTAssertTrue(serverEnv.contains { $0["name"] == "RUBIEN_APP_PRESENTATION" && $0["value"] == "1" })

        let prompt = try XCTUnwrap(try requests(in: workspace, method: "session/prompt").first)
        XCTAssertEqual((prompt["prompt"] as? [[String: Any]])?.map { $0["type"] as? String }, ["text"])

        guard case .sessionStarted(let sessionID)? = events.first else { return XCTFail("\(events)") }
        XCTAssertTrue(sessionID.hasPrefix("sess-"))
        XCTAssertTrue(events.contains(.modelResolved(model: "gemini-4-neon")))
        XCTAssertTrue(events.contains(.assistantMessageCompleted(text: "Hello there.")))
        XCTAssertEqual(events.last, .turnCompleted(outcome: .succeeded, usage: AgentUsage(
            inputTokens: 10, outputTokens: 5, cacheReadTokens: 2, cacheCreationTokens: 1, totalCostUSD: nil)))
    }

    func testSeedFallsBackToFirstTurnContextWithoutAppendCapability() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["systemPromptAppend": false], into: workspace)
        let provider = try makeProvider()

        let opening = try await runTurn(provider, turn(workspace: workspace, prompt: "question", seed: "SEED"))
        _ = try await runTurn(provider, turn(workspace: workspace, prompt: "follow-up", resume: opening.sessionID, seed: "SEED"))

        let new = try XCTUnwrap(try requests(in: workspace, method: "session/new").first)
        XCTAssertNil(new["_meta"])
        let prompts = try requests(in: workspace, method: "session/prompt")
        let first = try XCTUnwrap(prompts.first?["prompt"] as? [[String: Any]])
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(first[0]["text"] as? String, AntigravitySeed.contextBlock(seed: "SEED"))
        XCTAssertEqual(first[1]["text"] as? String, "question")
        XCTAssertEqual((prompts.last?["prompt"] as? [[String: Any]])?.count, 1, "the block is first-turn only")
    }

    func testProcessAndSessionAreReusedAndConfigOnlyResentWhenChanged() async throws {
        let workspace = try makeWorkspace()
        let provider = try makeProvider()
        let first = try await runTurn(provider, turn(workspace: workspace, model: "gemini-4-hydrogen", effort: "low"))
        let pid = await provider.processIDForTesting()
        let session = try XCTUnwrap(first.sessionID)
        _ = try await runTurn(provider, turn(workspace: workspace, resume: session, model: "gemini-4-hydrogen", effort: "low"))
        let third = try await runTurn(provider, turn(workspace: workspace, resume: session, model: "gemini-4-carbon", effort: "low"))

        let samePID = await provider.processIDForTesting()
        XCTAssertEqual(samePID, pid)
        XCTAssertEqual(try requests(in: workspace, method: "session/new").count, 1)
        XCTAssertEqual(try requests(in: workspace, method: "session/resume").count, 0)
        let configs = try requests(in: workspace, method: "session/set_config_option")
            .map { "\($0["configId"] as? String ?? "")=\($0["value"] as? String ?? "")" }
        XCTAssertEqual(configs, ["model=gemini-4-hydrogen", "thought_level=low", "model=gemini-4-carbon"])
        XCTAssertTrue(third.contains(.modelResolved(model: "gemini-4-carbon")))
    }

    // MARK: Approvals

    func testApprovalAllowEchoesTheAgentRequestID() async throws {
        let workspace = try makeWorkspace()
        let tool: [String: Any] = [
            "toolCallId": "call_1", "name": "mcp_rubien_rubien_update_reference", "status": "pending",
            "rawInput": ["id": 3, "title": "New", "toolSummary": "Rename"],
        ]
        try writeConfig(["turn": ["steps": [
            ["update": tool.merging(["sessionUpdate": "tool_call"]) { $1 }],
            ["permission": tool, "id": "7", "onAllow": [
                ["update": ["sessionUpdate": "tool_call_update", "toolCallId": "call_1", "status": "completed", "rawOutput": "ok"]],
                ["text": "Renamed."],
            ]],
        ]]], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace), approvals: [.allowOnce])

        let name = "rubien/rubien_update_reference"
        XCTAssertTrue(events.contains(.toolUseStarted(name: name, detail: #"{"id":3,"title":"New"}"#)))
        XCTAssertTrue(events.contains(.approvalRequested(id: "s:7", toolName: name, summary: #"{"id":3,"title":"New"}"#)))
        XCTAssertTrue(events.contains(.toolUseCompleted(name: name)))
        XCTAssertTrue(events.contains(.assistantMessageCompleted(text: "Renamed.")))
        let answer = try XCTUnwrap(try responses(in: workspace).first)
        XCTAssertEqual(answer["id"] as? String, "7")
        let outcome = (answer["result"] as? [String: Any])?["outcome"] as? [String: Any]
        XCTAssertEqual(outcome?["outcome"] as? String, "selected")
        XCTAssertEqual(outcome?["optionId"] as? String, "allow")
    }

    func testApprovalDenyProducesToolDenied() async throws {
        let workspace = try makeWorkspace()
        let tool: [String: Any] = [
            "toolCallId": "call_2", "name": "run_command", "status": "pending",
            "rawInput": ["CommandLine": "rm -rf /tmp/x", "toolSummary": "Delete"],
        ]
        try writeConfig(["turn": ["steps": [
            ["update": tool.merging(["sessionUpdate": "tool_call"]) { $1 }],
            ["permission": tool, "id": 1, "onDeny": [
                ["update": ["sessionUpdate": "tool_call_update", "toolCallId": "call_2", "name": "run_command", "status": "failed",
                            "content": [["type": "content", "content": ["type": "text",
                                "text": "permission check failed: user denied permission to run command:\nrm -rf /tmp/x"]]]]],
            ]],
        ]]], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace), approvals: [.deny])

        XCTAssertTrue(events.contains(.approvalRequested(id: "1", toolName: "run_command", summary: "rm -rf /tmp/x")))
        XCTAssertTrue(events.contains(.toolDenied(
            name: "run_command", reason: "permission check failed: user denied permission to run command:")))
        XCTAssertEqual(events.last, .turnCompleted(outcome: .succeeded, usage: events.usage))
        let outcome = (try responses(in: workspace).first?["result"] as? [String: Any])?["outcome"] as? [String: Any]
        XCTAssertEqual(outcome?["optionId"] as? String, "deny")
    }

    // MARK: Presentation

    func testPresentationToolProducesCardsWithItemIDs() async throws {
        let workspace = try makeWorkspace()
        let cards = #"{"items":[{"authors":"Vaswani et al.","badge":"Library","kind":"library","referenceId":1,"title":"Attention Is All You Need","year":2017}]}"#
        try writeConfig(["turn": ["steps": [
            ["update": ["sessionUpdate": "tool_call", "toolCallId": "call_cards", "status": "in_progress",
                        "name": "mcp_rubien_rubien_present_document_cards", "rawInput": ["items": [["referenceId": 1]]]]],
            ["update": ["sessionUpdate": "tool_call_update", "toolCallId": "call_cards", "status": "completed",
                        "name": "mcp_rubien_rubien_present_document_cards", "rawOutput": cards]],
        ]]], into: workspace)
        let provider = try makeProvider()

        let envelopes = try await runEnvelopeTurn(provider, turn(workspace: workspace))

        let name = "rubien/rubien_present_document_cards"
        let cardsIndex = try XCTUnwrap(envelopes.firstIndex {
            if case .paperPresentation = $0.event { return true }; return false
        })
        guard case .paperPresentation(let callID, let ordinal, let group) = envelopes[cardsIndex].event else { return }
        XCTAssertEqual(callID, "call_cards")
        XCTAssertEqual(ordinal, 0)
        XCTAssertEqual(group.items.first?.referenceId, 1)
        XCTAssertEqual(envelopes[cardsIndex].providerItemID, "call_cards")
        XCTAssertEqual(envelopes[cardsIndex + 1].event, .toolUseCompleted(name: name))
        XCTAssertEqual(envelopes[cardsIndex + 1].providerItemID, "call_cards")
    }

    // MARK: Cancel and policy

    func testCancelSendsSessionCancelAndKeepsTheProcess() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turns": [
            ["steps": [["text": "Working"], ["hang": true]]],
            ["steps": [["text": "next"]]],
        ]], into: workspace)
        let provider = try makeProvider()

        let stream = provider.send(turn: turn(workspace: workspace))
        let box = EventBox()
        let task = Task { try await collect(stream, into: box) }
        try await waitUntil { box.events.contains(.assistantDelta(text: "Working")) }
        let pid = await provider.processIDForTesting()
        provider.cancel()
        let events = try await task.value

        XCTAssertEqual(events.last, .turnCompleted(outcome: .interrupted, usage: events.usage))
        XCTAssertEqual(try notifications(in: workspace, method: "session/cancel").count, 1)
        let next = try await runTurn(provider, turn(workspace: workspace, resume: events.sessionID))
        XCTAssertTrue(next.contains(.assistantMessageCompleted(text: "next")))
        let samePID = await provider.processIDForTesting()
        XCTAssertEqual(samePID, pid)
    }

    func testDroppingTheStreamCancelsTheTurn() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turn": ["steps": [["text": "Working"], ["hang": true]]]], into: workspace)
        let provider = try makeProvider()

        let stream = provider.send(turn: turn(workspace: workspace))
        let box = EventBox()
        let task = Task { try await collect(stream, into: box) }
        try await waitUntil { box.events.contains(.assistantDelta(text: "Working")) }
        task.cancel()
        _ = try? await task.value

        try await waitUntil { (try? self.notifications(in: workspace, method: "session/cancel").count) == 1 }
    }

    func testForbiddenToolCancelsTheTurn() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turn": ["steps": [
            ["text": "I'll set a timer."],
            ["update": ["sessionUpdate": "tool_call", "toolCallId": "call_s", "name": "schedule",
                        "status": "in_progress", "rawInput": ["Seconds": 60]]],
            ["hang": true],
        ]]], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace))

        XCTAssertFalse(events.contains { if case .toolUseStarted = $0 { return true }; return false })
        XCTAssertTrue(events.contains { if case .providerNotice(let text) = $0 { return text.contains("`schedule`") }; return false })
        XCTAssertEqual(events.last, .turnCompleted(outcome: .interrupted, usage: events.usage))
        XCTAssertEqual(try notifications(in: workspace, method: "session/cancel").count, 1)
    }

    func testUpdatesAfterThePromptReturnedAreIgnored() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turns": [
            ["steps": [["text": "first"]], "after": [["text": "background chatter"]]],
            ["steps": [["text": "second"]]],
        ]], into: workspace)
        let provider = try makeProvider()

        let first = try await runTurn(provider, turn(workspace: workspace))
        let second = try await runTurn(provider, turn(workspace: workspace, resume: first.sessionID))

        XCTAssertFalse((first + second).contains { event in
            if case .assistantDelta(let text) = event { return text.contains("background") }
            if case .assistantMessageCompleted(let text) = event { return text.contains("background") }
            return false
        })
        XCTAssertTrue(second.contains(.assistantMessageCompleted(text: "second")))
    }

    // MARK: Reattach

    func testResumeInANewProcessReappliesConfiguration() async throws {
        let workspace = try makeWorkspace()
        let registry = AntigravitySessionRegistry()
        let first = try makeProvider(registry: registry)
        let opening = try await runTurn(first, turn(workspace: workspace, model: "gemini-4-hydrogen", effort: "low"))
        let session = try XCTUnwrap(opening.sessionID)
        await first.shutdownAndWait()

        let second = try makeProvider(registry: registry)
        let events = try await runTurn(second, turn(
            workspace: workspace, resume: session, model: "gemini-4-hydrogen", effort: "low"))
        let livePID = await second.processIDForTesting()
        let pid = try XCTUnwrap(livePID)

        let log = try readLog(in: workspace).filter { $0["pid"] as? Int == Int(pid) && $0["kind"] as? String == "request" }
        XCTAssertEqual(log.map { $0["method"] as? String }, [
            "initialize", "session/resume", "session/set_config_option", "session/set_config_option", "session/prompt",
        ])
        XCTAssertEqual(events.first, .sessionStarted(sessionID: session))
        XCTAssertTrue(events.contains(.modelResolved(model: "gemini-4-hydrogen")))
    }

    func testResumeFailureFallsBackToLoadAndDropsTheReplay() async throws {
        let workspace = try makeWorkspace()
        try writeConfig([
            "resumeError": ["code": -32603, "message": "resume failed"],
            "replay": [
                ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "old question"]],
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "old answer"]],
                ["sessionUpdate": "tool_call", "toolCallId": "call_old", "name": "read_file", "status": "completed"],
            ],
            "turn": ["steps": [["text": "fresh answer"]]],
        ], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace, resume: "sess-old"))

        XCTAssertEqual(events.first, .sessionStarted(sessionID: "sess-old"))
        XCTAssertEqual(try requests(in: workspace, method: "session/load").count, 1)
        XCTAssertEqual(try requests(in: workspace, method: "session/new").count, 0)
        XCTAssertFalse(events.contains { if case .toolUseStarted = $0 { return true }; return false })
        let text = events.compactMap { event -> String? in
            if case .assistantMessageCompleted(let text) = event { return text }; return nil
        }
        XCTAssertEqual(text, ["fresh answer"])
    }

    func testMissingSessionStartsAFreshConversationWithANotice() async throws {
        let workspace = try makeWorkspace()
        try writeConfig([
            "resumeError": ["code": -32603, "message": "resume failed"],
            "loadError": ["code": -32002, "message": "Session not found"],
            "sessionId": "sess-fresh",
        ], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace, resume: "sess-gone", seed: "S"))

        XCTAssertEqual(events.first, .sessionStarted(sessionID: "sess-fresh"))
        XCTAssertTrue(events.contains { if case .providerNotice(let text) = $0 { return text.contains("new one") }; return false })
        XCTAssertNotNil(try requests(in: workspace, method: "session/new").first?["_meta"], "a fresh session gets the seed")
        XCTAssertEqual(events.last, .turnCompleted(outcome: .succeeded, usage: events.usage))
    }

    func testAnotherProviderTakingTheSessionReapsTheIdleOwner() async throws {
        let workspace = try makeWorkspace()
        let registry = AntigravitySessionRegistry()
        let first = try makeProvider(registry: registry)
        let opening = try await runTurn(first, turn(workspace: workspace))
        let livePID = await first.processIDForTesting()
        let firstPID = try XCTUnwrap(livePID)

        let second = try makeProvider(registry: registry)
        _ = try await runTurn(second, turn(workspace: workspace, resume: opening.sessionID))

        let firstAfter = await first.processIDForTesting()
        XCTAssertNil(firstAfter)
        XCTAssertNotEqual(kill(firstPID, 0), 0, "the first process must be gone before the reattach")
    }

    /// Decision 5 during the claim → `session/resume` window: the session is not
    /// recorded as attached yet, but the claiming turn still refuses to give it
    /// up, so exactly one process attaches and the other turn reports busy.
    func testConcurrentAttachOfOneSessionAdmitsOneEngine() async throws {
        let workspace = try makeWorkspace()
        let registry = AntigravitySessionRegistry()
        let opener = try makeProvider(registry: registry)
        let opening = try await runTurn(opener, turn(workspace: workspace))
        let session = try XCTUnwrap(opening.sessionID)
        await opener.shutdownAndWait()
        try writeConfig(["resumeDelayMs": 800], into: workspace)

        let first = try makeProvider(registry: registry)
        let second = try makeProvider(registry: registry)
        async let firstEvents = runTurn(first, turn(workspace: workspace, resume: session))
        async let secondEvents = runTurn(second, turn(workspace: workspace, resume: session))
        let outcomes = try await [firstEvents, secondEvents]

        let succeeded = outcomes.filter { $0.last == .turnCompleted(outcome: .succeeded, usage: $0.usage) }
        let busy = outcomes.filter { events in
            events.last == .turnCompleted(outcome: .failed, usage: nil)
                && events.contains { if case .providerNotice(let text) = $0 { return text.contains("busy") }; return false }
        }
        XCTAssertEqual(succeeded.count, 1)
        XCTAssertEqual(busy.count, 1)
        let resumes = try readLog(in: workspace).filter { $0["method"] as? String == "session/resume" }
        XCTAssertEqual(resumes.count, 1, "only one process attaches the session")
        let winner = outcomes[0] == succeeded.first ? first : second
        let winnerPID = await winner.processIDForTesting()
        XCTAssertEqual(resumes.first?["pid"] as? Int, winnerPID.map(Int.init))
        XCTAssertEqual(try requests(in: workspace, method: "session/prompt").count, 2, "the opening turn plus the winner")
    }

    /// An owner that claims the session again while another claimant's release
    /// of it is in flight keeps it: the late claimant must not overwrite a claim
    /// newer than the one it released.
    func testRegistryKeepsAReclaimMadeDuringAnotherClaimantsRelease() async {
        let registry = AntigravitySessionRegistry()
        let first = UUID()
        let second = UUID()
        _ = await registry.claim("s", ownerID: first) { sessionID in
            _ = await registry.claim(sessionID, ownerID: first) { _ in false }
            return true
        }
        let secondClaimed = await registry.claim("s", ownerID: second) { _ in true }
        XCTAssertFalse(secondClaimed)
        let owner = await registry.owner(of: "s")
        XCTAssertEqual(owner, first)
    }

    /// A History transcript load that arrives while a turn is still attaching
    /// the session is refused (busy, not admitted) instead of reaping the turn.
    func testHistoryTranscriptDuringAnotherEnginesAttachIsBusy() async throws {
        let workspace = try makeWorkspace()
        let registry = AntigravitySessionRegistry()
        let opener = try makeProvider(registry: registry)
        let opening = try await runTurn(opener, turn(workspace: workspace))
        let session = try XCTUnwrap(opening.sessionID)
        await opener.shutdownAndWait()
        try writeConfig(["resumeDelayMs": 1500], into: workspace)

        let provider = try makeProvider(registry: registry)
        let window = try makeProvider(home: try makeHome(), registry: registry)
        let running = Task { try await self.runTurn(provider, self.turn(workspace: workspace, resume: session)) }
        try await waitUntil { (try? self.requests(in: workspace, method: "session/resume").count) == 1 }

        let result = await window.sessionTranscriptResult(sessionID: session, workspaceURL: workspace)

        XCTAssertFalse(result.wasAdmitted, "the session is being attached by a turn")
        XCTAssertEqual(try requests(in: workspace, method: "session/load").count, 0)
        let events = try await running.value
        XCTAssertEqual(events.last, .turnCompleted(outcome: .succeeded, usage: events.usage))
    }

    // MARK: Failures

    /// `-32000` sets the signed-out state shared with the setup card
    /// (`AntigravityAuthState`); it stays until a session opens again (or a
    /// sign-in or the user's Recheck clears it).
    func testAuthenticationRequiredFailsTheTurnAndKeepsSignedOutUntilASessionOpens() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["newError": ["code": -32000, "message": "Authentication required"]], into: workspace)
        let home = try makeScratchDirectory("agy auth home")
        let auth = AntigravityAuthState.forHome(home)
        let provider = try makeProvider(home: home)

        let events = try await runTurn(provider, turn(workspace: workspace))

        XCTAssertTrue(events.contains { if case .providerNotice(let text) = $0 { return text.contains("Sign in from Settings") }; return false })
        XCTAssertEqual(events.last, .turnCompleted(outcome: .failed, usage: nil))
        XCTAssertTrue(auth.isSignedOut)
        for _ in 0..<2 {
            let signedOut = await provider.isAvailable()
            XCTAssertTrue(signedOut.isInstalled)
            XCTAssertFalse(signedOut.isAuthenticated, "Reported until cleared, not once")
            XCTAssertEqual(signedOut.unavailableReason, AntigravityAuthState.signedOutReason)
        }

        try writeConfig([:], into: workspace)
        let next = try await runTurn(provider, turn(workspace: workspace))
        XCTAssertEqual(next.last, .turnCompleted(outcome: .succeeded, usage: next.usage))
        XCTAssertFalse(auth.isSignedOut, "A session that opens proves the sign-in")
        let ready = await provider.isAvailable()
        XCTAssertTrue(ready.isReady)
    }

    func testExecutorErrorTextFailsTheTurn() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turn": ["steps": [
            ["text": "\n⚠ failed to construct executor: failed to resolve component"],
        ]]], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace))

        XCTAssertEqual(events.last, .turnCompleted(outcome: .failed, usage: events.usage))
        XCTAssertTrue(events.contains { if case .providerNotice = $0 { return true }; return false })
    }

    func testCrashMidTurnFailsWithANoticeAndTheNextTurnRespawns() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turns": [
            ["steps": [["text": "partial"], ["exit": 3]]],
            ["steps": [["text": "recovered"]]],
        ]], into: workspace)
        let provider = try makeProvider()

        let crashed = try await runTurn(provider, turn(workspace: workspace))
        XCTAssertEqual(crashed.last, .turnCompleted(outcome: .failed, usage: nil))
        XCTAssertTrue(crashed.contains { if case .providerNotice(let text) = $0 { return text.contains("Antigravity") }; return false })

        // The fake's prompt counter restarted with the process: rewrite to the
        // recovering turn.
        try writeConfig(["turn": ["steps": [["text": "recovered"]]]], into: workspace)
        let next = try await runTurn(provider, turn(workspace: workspace, resume: crashed.sessionID))
        XCTAssertTrue(next.contains(.assistantMessageCompleted(text: "recovered")))
    }

    /// A process that answered `-32000` may cache the signed-out state; the
    /// sign-in happens elsewhere, so the next turn must run in a new process.
    func testAuthenticationRequiredReapsTheProcessSoTheNextTurnStartsANewOne() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["promptError": ["code": -32000, "message": "Authentication required"]], into: workspace)
        let provider = try makeProvider(home: try makeScratchDirectory("agy auth reap home"))

        let failed = try await runTurn(provider, turn(workspace: workspace))
        XCTAssertEqual(failed.last, .turnCompleted(outcome: .failed, usage: nil))
        let firstPID = try XCTUnwrap(try readLog(in: workspace).first?["pid"] as? Int)
        let afterFailure = await provider.processIDForTesting()
        XCTAssertNil(afterFailure, "the signed-out process is not kept")
        XCTAssertNotEqual(kill(pid_t(firstPID), 0), 0)

        try writeConfig([:], into: workspace)
        let next = try await runTurn(provider, turn(workspace: workspace, resume: failed.sessionID))
        XCTAssertEqual(next.last, .turnCompleted(outcome: .succeeded, usage: next.usage))
        let nextPID = await provider.processIDForTesting()
        XCTAssertNotNil(nextPID)
        XCTAssertNotEqual(nextPID.map(Int.init), firstPID)
    }

    /// The allowlist stopped the turn but agy never answered `session/cancel`,
    /// so the settle timeout reaps the process: the turn still ends with the
    /// policy outcome (interrupted, or failed when scheduled), not a crash.
    func testPolicyStopThatNeverSettlesEndsWithThePolicyOutcome() async throws {
        for (mode, expected) in [(AgentExecutionMode.interactive, AgentTurnOutcome.interrupted), (.scheduled, .failed)] {
            let workspace = try makeWorkspace()
            try writeConfig(["ignoreCancel": true, "turn": ["steps": [
                ["text": "I'll set a timer."],
                ["update": ["sessionUpdate": "tool_call", "toolCallId": "call_s", "name": "schedule",
                            "status": "in_progress", "rawInput": ["Seconds": 60]]],
                ["hang": true],
            ]]], into: workspace)
            let provider = try makeProvider(cancelSettleTimeout: 0.3)

            let events = try await runTurn(provider, turn(workspace: workspace, mode: mode))

            XCTAssertEqual(events.last, .turnCompleted(outcome: expected, usage: nil), "\(mode)")
            let notices = events.compactMap { event -> String? in
                if case .providerNotice(let text) = event { return text }; return nil
            }
            XCTAssertEqual(notices.count, 1, "only the policy notice: \(notices)")
            XCTAssertTrue(notices.first?.contains("`schedule`") == true)
            XCTAssertTrue(events.contains(.assistantMessageCompleted(text: "I'll set a timer.")))
            let reaped = await provider.processIDForTesting()
            XCTAssertNil(reaped, "the unsettled process was reaped")
        }
    }

    // MARK: Attachments

    func testAttachmentsBecomeImageAndEmbeddedResourceBlocks() async throws {
        let workspace = try makeWorkspace()
        let png = workspace.appendingPathComponent("figure.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: png)
        let notes = workspace.appendingPathComponent("notes.md")
        try "# Notes\nBLUEBIRD".write(to: notes, atomically: true, encoding: .utf8)
        let attachments = [
            ChatAttachment(id: UUID(), displayName: "figure.png", kind: .image, stagedURL: png,
                           mediaType: "image/png", byteCount: 4, sourceIdentity: "a"),
            ChatAttachment(id: UUID(), displayName: "notes.md", kind: .text, stagedURL: notes,
                           mediaType: "text/markdown", byteCount: 16, sourceIdentity: "b"),
        ]
        let provider = try makeProvider()

        _ = try await runTurn(provider, turn(workspace: workspace, prompt: "see attached", attachments: attachments))

        let blocks = try XCTUnwrap(try requests(in: workspace, method: "session/prompt").first?["prompt"] as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["image", "resource", "text"])
        XCTAssertEqual(blocks[0]["mimeType"] as? String, "image/png")
        XCTAssertEqual(blocks[0]["data"] as? String, Data([0x89, 0x50, 0x4E, 0x47]).base64EncodedString())
        let resource = try XCTUnwrap(blocks[1]["resource"] as? [String: Any])
        XCTAssertEqual(resource["mimeType"] as? String, "text/markdown")
        XCTAssertEqual(resource["text"] as? String, "# Notes\nBLUEBIRD")
        XCTAssertEqual(resource["uri"] as? String, notes.standardizedFileURL.absoluteString)
        XCTAssertEqual(blocks[2]["text"] as? String, "see attached")
    }

    func testUnreadableAttachmentFailsBeforeSpawning() async throws {
        let workspace = try makeWorkspace()
        let missing = ChatAttachment(
            id: UUID(), displayName: "gone.md", kind: .text,
            stagedURL: workspace.appendingPathComponent("gone.md"),
            mediaType: "text/markdown", byteCount: 1, sourceIdentity: "x")
        let provider = try makeProvider()
        do {
            _ = try await runTurn(provider, turn(workspace: workspace, attachments: [missing]))
            XCTFail("expected a thrown error")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .attachmentUnreadable("gone.md"))
        }
        let spawned = await provider.processIDForTesting()
        XCTAssertNil(spawned)
    }

    // MARK: Lifecycle and catalog

    func testShutdownTerminatesTheProcess() async throws {
        let workspace = try makeWorkspace()
        let provider = try makeProvider()
        _ = try await runTurn(provider, turn(workspace: workspace))
        let livePID = await provider.processIDForTesting()
        let pid = try XCTUnwrap(livePID)
        await provider.shutdownAndWait()
        XCTAssertNotEqual(kill(pid, 0), 0)
        let afterShutdown = await provider.processIDForTesting()
        XCTAssertNil(afterShutdown)
    }

    /// Closing stdin reaches agy as EOF even while a later-spawned agent lives
    /// (it must not hold the earlier one's pipe), so `close()` never waits out
    /// its grace period and falls back to signals.
    func testClosingAConnectionExitsByEOFWhileASiblingLives() async throws {
        let workspace = try makeWorkspace()
        let handlers = ACPConnectionHandlers(notification: { _, _ in }, request: { _, _, _ in })
        func open() async throws -> ACPConnection {
            let connection = try ACPConnection.spawn(
                executablePath: fakeAgyPath, arguments: ["acp"],
                environment: AntigravityInvocation.environment(
                    binaryDirectory: (fakeAgyPath as NSString).deletingLastPathComponent),
                workingDirectory: workspace.path, handlers: handlers)
            await connection.start()
            _ = try await connection.request("initialize", params: [:], timeout: 10)
            return connection
        }
        let first = try await open()
        let sibling = try await open()

        let started = Date()
        await first.close()
        let elapsed = Date().timeIntervalSince(started)
        await sibling.close()

        XCTAssertLessThan(elapsed, ACPConnection.closeGrace / 2, "closed by EOF, not by the signal fallback")
        XCTAssertNotEqual(kill(first.pid, 0), 0)
        XCTAssertNotEqual(kill(sibling.pid, 0), 0)
    }

    /// A helper that left the process group still holds stdout open, so the
    /// reader never sees EOF: `close()` stops the reader itself (without closing
    /// the descriptor under it) and returns once the agent is reaped.
    func testCloseStopsTheReaderWhenAnEscapedHelperHoldsStdout() async throws {
        let workspace = try makeWorkspace()
        let pidFile = workspace.appendingPathComponent("helper.pid")
        let script = """
            python3 -c "import os, time; os.setsid(); time.sleep(30)" &
            echo $! > '\(pidFile.path)'
            exec cat
            """
        let connection = try ACPConnection.spawn(
            executablePath: "/bin/sh", arguments: ["-c", script],
            environment: ["PATH": "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"],
            workingDirectory: workspace.path,
            handlers: ACPConnectionHandlers(notification: { _, _ in }, request: { _, _, _ in }))
        await connection.start()
        try await waitUntil { FileManager.default.fileExists(atPath: pidFile.path) }
        try await Task.sleep(for: .milliseconds(200))
        let helper = pid_t(try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        defer { if helper > 0 { kill(helper, SIGKILL) } }
        XCTAssertGreaterThan(helper, 0)
        XCTAssertEqual(kill(helper, 0), 0, "the escaped helper is alive and holds stdout")

        let started = Date()
        await connection.close()

        XCTAssertLessThan(Date().timeIntervalSince(started), ACPConnection.closeGrace)
        XCTAssertNotEqual(kill(connection.pid, 0), 0)
    }

    func testIdleProcessIsReaped() async throws {
        let workspace = try makeWorkspace()
        let provider = try makeProvider(idleTimeout: .milliseconds(200))
        _ = try await runTurn(provider, turn(workspace: workspace))
        let livePID = await provider.processIDForTesting()
        let pid = try XCTUnwrap(livePID)
        try await waitUntil(timeout: 5) { kill(pid, 0) != 0 }
    }

    func testModelCatalogIsLearnedFromTheFirstSession() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["defaultModel": "gemini-4-carbon"], into: workspace)
        let provider = try makeProvider()
        let before = await provider.availableModels()
        XCTAssertEqual(before?.fetchedOK, false)

        _ = try await runTurn(provider, turn(workspace: workspace, model: "gemini-4-hydrogen"))

        let learned = await provider.availableModels()
        let catalog = try XCTUnwrap(learned)
        XCTAssertTrue(catalog.fetchedOK)
        XCTAssertEqual(catalog.models.first?.id, "gemini-4-carbon", "Antigravity's own default leads")
        XCTAssertEqual(catalog.models.first?.isDefault, true)
        XCTAssertEqual(Set(catalog.models.map(\.id)), ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen"])
        XCTAssertEqual(catalog.models.first?.efforts.map(\.value), ["low", "medium", "high", "xhigh"])
    }

    func testModelCatalogPersistsPerVersion() async throws {
        let store = try makeScratchDirectory("catalog").appendingPathComponent("catalog.json")
        let models = AgentModelCatalog(models: [
            AgentModelInfo(id: "b", displayName: "B", description: nil, efforts: [], defaultEffort: nil, isDefault: false, hidden: false),
            AgentModelInfo(id: "a", displayName: "A", description: nil, efforts: [], defaultEffort: nil, isDefault: false, hidden: false),
        ], fetchedOK: true)
        await AntigravityModelCatalog(storeURL: store).record(models, version: "1.5.23", defaultModel: "a")

        let reloaded = AntigravityModelCatalog(storeURL: store)
        let stored = await reloaded.catalog(version: "1.5.23")
        XCTAssertEqual(stored?.models.map(\.id), ["a", "b"])
        let missing = await reloaded.catalog(version: "1.6.0")
        XCTAssertNil(missing)
    }

    // MARK: Provider History (Phase 4)

    func testHistoryListsThisWorkspacesSessionsNewestFirstInAShortLivedProcess() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["sessions": [
            ["sessionId": "s-old", "cwd": workspace.path, "title": "Attention paper summary",
             "updatedAt": "2026-12-01T10:00:00Z"],
            ["sessionId": "s-other", "cwd": "/somewhere/else", "title": "Elsewhere",
             "updatedAt": "2026-12-04T10:00:00Z"],
            ["sessionId": "s-new", "cwd": workspace.path, "updatedAt": "2026-12-03T10:00:00.250Z"],
        ], "listPageSize": 2], into: workspace)
        let provider = try makeProvider(home: try makeHome())

        let result = await provider.recentSessionsResult(
            workspaceURL: workspace, limit: 10, referenceID: nil, deadline: nil)

        XCTAssertFalse(result.didTimeOut)
        XCTAssertNil(result.failureMessage)
        XCTAssertEqual(result.sessions.map(\.id), ["s-new", "s-old"])
        XCTAssertEqual(result.sessions.map(\.preview), [AntigravityHistory.untitledPreview, "Attention paper summary"])
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-03T10:00:00Z")).timeIntervalSince1970 + 0.25
        XCTAssertEqual(try XCTUnwrap(result.sessions.first?.date).timeIntervalSince1970, expected, accuracy: 0.001)
        let lists = try readLog(in: workspace).filter { $0["method"] as? String == "session/list" }
        XCTAssertEqual(lists.map { ($0["params"] as? [String: Any])?["cursor"] as? String }, [nil, "2"])
        XCTAssertEqual(lists.first.flatMap { ($0["params"] as? [String: Any])?["cwd"] as? String }, workspace.path)
        XCTAssertEqual(Set(lists.compactMap { $0["pid"] as? Int }).count, 1, "one process for the whole listing")
        let pid = try XCTUnwrap(lists.first?["pid"] as? Int)
        XCTAssertNotEqual(kill(pid_t(pid), 0), 0, "the history process is closed when the listing ends")
        XCTAssertEqual(try requests(in: workspace, method: "session/load").count, 0, "an unscoped listing loads nothing")
        let turnProcess = await provider.processIDForTesting()
        XCTAssertNil(turnProcess, "History never starts the turn process")
    }

    /// Live agy 1.5.23 lists `cwd` percent-encoded; the default Home workspace
    /// (`~/Documents/Rubien Assistant`) has a space, so a raw comparison dropped
    /// every conversation.
    func testHistoryMatchesAPercentEncodedOrFileURLWorkspaceWithASpace() async throws {
        let workspace = try makeScratchDirectory("Rubien Assistant")
        XCTAssertTrue(workspace.path.contains(" "))
        let encoded = try XCTUnwrap(workspace.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        XCTAssertNotEqual(encoded, workspace.path)
        try writeConfig(["sessions": [
            ["sessionId": "s-encoded", "cwd": encoded, "title": "Encoded", "updatedAt": "2026-12-04T07:38:40Z"],
            ["sessionId": "s-url", "cwd": workspace.absoluteString, "title": "URL", "updatedAt": "2026-12-03T07:38:40Z"],
            ["sessionId": "s-raw", "cwd": workspace.path, "title": "Raw", "updatedAt": "2026-12-02T07:38:40Z"],
            ["sessionId": "s-other", "cwd": "/Users/x/Documents/Other%20Folder", "title": "Other",
             "updatedAt": "2026-12-05T07:38:40Z"],
        ]], into: workspace)
        let provider = try makeProvider(home: try makeHome())

        let result = await provider.recentSessionsResult(
            workspaceURL: workspace, limit: 10, referenceID: nil, deadline: nil)

        XCTAssertNil(result.failureMessage)
        XCTAssertEqual(result.sessions.map(\.id), ["s-encoded", "s-url", "s-raw"])
    }

    func testHistoryWithoutListCapabilityOrHomeIsEmpty() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["listCapability": false, "sessions": [["sessionId": "s1", "cwd": workspace.path]]], into: workspace)
        let provider = try makeProvider(home: try makeHome())
        let result = await provider.recentSessionsResult(workspaceURL: workspace, limit: 5, referenceID: nil, deadline: nil)
        XCTAssertEqual(result, .completed([]))
        XCTAssertEqual(try requests(in: workspace, method: "session/list").count, 0)

        let homeless = try makeProvider()
        let none = await homeless.recentSessionsResult(workspaceURL: workspace, limit: 5, referenceID: nil, deadline: nil)
        XCTAssertEqual(none, .completed([]))
        XCTAssertEqual(try requests(in: workspace, method: "initialize").count, 1, "no process without a home")
    }

    func testHistoryTranscriptReplaysTheConversation() async throws {
        let workspace = try makeWorkspace()
        let cards = #"{"items":[{"authors":"Vaswani et al.","badge":"Library","kind":"library","referenceId":7,"title":"Attention Is All You Need","year":2017}]}"#
        try writeConfig(["replays": ["s1": [
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text",
                "text": AntigravitySeed.contextBlock(seed: "SEED") + "\n\nSummarize reference 7."]],
            ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "thinking"]],
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Let me look."]],
            ["sessionUpdate": "tool_call", "toolCallId": "c1", "name": "mcp_rubien_rubien_get_reference",
             "status": "completed", "rawInput": ["id": 7, "toolSummary": "Get"], "rawOutput": "{}"],
            ["sessionUpdate": "tool_call", "toolCallId": "c2", "name": "run_command", "status": "failed",
             "rawInput": ["CommandLine": "curl https://example.com"], "rawOutput": "user denied permission"],
            ["sessionUpdate": "tool_call", "toolCallId": "c3", "name": "schedule", "status": "completed"],
            ["sessionUpdate": "tool_call", "toolCallId": "c4", "name": "mcp_rubien_rubien_present_document_cards",
             "status": "completed", "rawInput": ["items": [["referenceId": 7]]], "rawOutput": cards],
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "It introduces "]],
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "the Transformer."]],
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "Thanks"]],
        ]]], into: workspace)
        let provider = try makeProvider(home: try makeHome())

        let result = await provider.sessionTranscriptResult(sessionID: "s1", workspaceURL: workspace)

        XCTAssertTrue(result.wasAdmitted)
        let rows = result.messages
        XCTAssertEqual(rows.map(\.role), [.user, .assistant, .tool, .tool, .assistant, .paper, .user])
        XCTAssertEqual(rows.map(\.seq), Array(0..<rows.count))
        XCTAssertEqual(rows[0].body, "Summarize reference 7.", "the seed fallback block is not the user's words")
        XCTAssertEqual(rows[1].body, "Let me look.")
        XCTAssertEqual(rows[2].body, ChatTranscriptJS.encodeArg(ToolChipPayload(
            name: "rubien/rubien_get_reference", detail: #"{"id":7}"#, status: .completed)))
        XCTAssertEqual(rows[3].body, ChatTranscriptJS.encodeArg(ToolChipPayload(
            name: "run_command", detail: "curl https://example.com", status: .denied)))
        XCTAssertEqual(rows[4].body, "It introduces the Transformer.")
        XCTAssertTrue(rows[5].body.contains("Attention Is All You Need"))
        XCTAssertEqual(rows[6].body, "Thanks")

        let load = try XCTUnwrap(try requests(in: workspace, method: "session/load").first)
        XCTAssertEqual(load["sessionId"] as? String, "s1")
        XCTAssertEqual((load["mcpServers"] as? [Any])?.count, 0, "a replay attaches no MCP server")
        let pid = try XCTUnwrap(try readLog(in: workspace).first { $0["method"] as? String == "session/load" }?["pid"] as? Int)
        XCTAssertNotEqual(kill(pid_t(pid), 0), 0, "the history process is closed after the load")
    }

    func testHistoryTranscriptOfAnUnknownSessionIsAdmittedAndEmpty() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["loadError": ["code": -32002, "message": "Session not found"]], into: workspace)
        let provider = try makeProvider(home: try makeHome())
        let result = await provider.sessionTranscriptResult(sessionID: "gone", workspaceURL: workspace)
        XCTAssertEqual(result, .completed([]))
    }

    func testHistoryScopedToAReferenceUsesReplayedRubienArgumentsInOneProcess() async throws {
        let workspace = try makeWorkspace()
        func replay(_ calls: [[String: Any]]) -> [[String: Any]] {
            [["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "Question"]]]
                + calls.map { $0.merging(["sessionUpdate": "tool_call", "status": "completed"]) { $1 } }
        }
        try writeConfig([
            "sessions": [
                ["sessionId": "s-a", "cwd": workspace.path, "title": "About 7", "updatedAt": "2026-12-03T12:00:00Z"],
                ["sessionId": "s-b", "cwd": workspace.path, "title": "About 9", "updatedAt": "2026-12-03T11:00:00Z"],
                ["sessionId": "s-c", "cwd": workspace.path, "updatedAt": "2026-12-03T10:00:00Z"],
            ],
            "replays": [
                "s-a": replay([["toolCallId": "a1", "name": "mcp_rubien_rubien_get_reference", "rawInput": ["id": 7]]]),
                "s-b": replay([["toolCallId": "b1", "name": "mcp_rubien_rubien_get_reference", "rawInput": ["id": "9"]]]),
                "s-c": replay([["toolCallId": "c1", "name": "call_mcp_tool",
                                "rawInput": ["ServerName": "rubien", "ToolName": "rubien_cite",
                                             "Arguments": ["ids": [3, 7]]]]]),
            ],
        ], into: workspace)
        let provider = try makeProvider(home: try makeHome())

        let scoped = await provider.recentSessionsResult(workspaceURL: workspace, limit: 10, referenceID: 7, deadline: nil)

        XCTAssertFalse(scoped.didTimeOut)
        XCTAssertEqual(scoped.sessions.map(\.id), ["s-a", "s-c"])
        XCTAssertEqual(scoped.sessions.map(\.preview), ["About 7", "Question"], "untitled rows fall back to the first user message")
        let log = try readLog(in: workspace).filter { $0["kind"] as? String == "request" }
        XCTAssertEqual(Set(log.compactMap { $0["pid"] as? Int }).count, 1, "one history process for the list and every load")
        XCTAssertEqual(try requests(in: workspace, method: "session/load").map { $0["sessionId"] as? String }, ["s-a", "s-b", "s-c"])
        XCTAssertEqual(try requests(in: workspace, method: "session/close").map { $0["sessionId"] as? String }, ["s-a", "s-b", "s-c"])

        // Unchanged sessions are not replayed again.
        let again = await provider.recentSessionsResult(workspaceURL: workspace, limit: 10, referenceID: 9, deadline: nil)
        XCTAssertEqual(again.sessions.map(\.id), ["s-b"])
        XCTAssertEqual(try requests(in: workspace, method: "session/load").count, 3)
    }

    func testHistoryTranscriptRefusesASessionInAnActiveTurn() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turns": [["steps": [["text": "first"]]], ["steps": [["hang": true]]]]], into: workspace)
        let provider = try makeProvider()
        let opening = try await runTurn(provider, turn(workspace: workspace))
        let session = try XCTUnwrap(opening.sessionID)

        let box = EventBox()
        let stream = provider.send(turn: turn(workspace: workspace, resume: session))
        let running = Task { try await collect(stream, into: box) }
        try await waitUntil { (try? self.requests(in: workspace, method: "session/prompt").count) == 2 }

        let result = await provider.sessionTranscriptResult(sessionID: session, workspaceURL: workspace)

        XCTAssertFalse(result.wasAdmitted, "a session in an active turn is busy")
        XCTAssertEqual(try requests(in: workspace, method: "session/load").count, 0, "no history process ran against it")
        provider.cancel()
        let events = try await withTimeout(10) { try await running.value }
        XCTAssertEqual(events.last, .turnCompleted(outcome: .interrupted, usage: events.usage))
    }

    func testHistoryTranscriptReapsAnIdleOwnerAndTheNextTurnResumes() async throws {
        let workspace = try makeWorkspace()
        let provider = try makeProvider()
        let opening = try await runTurn(provider, turn(workspace: workspace))
        let session = try XCTUnwrap(opening.sessionID)
        let livePID = await provider.processIDForTesting()
        let turnPID = try XCTUnwrap(livePID)
        try writeConfig(["replays": [session: [
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "hello"]],
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "ok"]],
        ]]], into: workspace)

        let result = await provider.sessionTranscriptResult(sessionID: session, workspaceURL: workspace)

        XCTAssertEqual(result.messages.map(\.body), ["hello", "ok"])
        XCTAssertNotEqual(kill(turnPID, 0), 0, "the idle turn process was reaped before the load")
        let reaped = await provider.processIDForTesting()
        XCTAssertNil(reaped)

        _ = try await runTurn(provider, turn(workspace: workspace, resume: session))
        let newPID = await provider.processIDForTesting()
        let resumes = try readLog(in: workspace).filter {
            $0["method"] as? String == "session/resume" && $0["pid"] as? Int == newPID.map(Int.init)
        }
        XCTAssertEqual(resumes.count, 1, "the next turn reattaches with session/resume")
    }

    // MARK: Scheduled runs (Phase 4)

    func testScheduledRunAllowsRubienReadsDeniesEverythingElseAndUsesTheReadOnlyServer() async throws {
        let workspace = try makeWorkspace()
        let read: [String: Any] = [
            "toolCallId": "r1", "name": "mcp_rubien_rubien_get_reference", "status": "pending", "rawInput": ["id": 7],
        ]
        let command: [String: Any] = [
            "toolCallId": "x1", "name": "run_command", "status": "pending", "rawInput": ["CommandLine": "touch /tmp/x"],
        ]
        try writeConfig(["turn": ["steps": [
            ["permission": read, "id": 1, "onAllow": [
                ["update": ["sessionUpdate": "tool_call_update", "toolCallId": "r1", "status": "completed", "rawOutput": "{}"]],
            ]],
            ["permission": command, "id": 2, "onDeny": [
                ["update": ["sessionUpdate": "tool_call_update", "toolCallId": "x1", "status": "failed",
                            "rawOutput": "user denied permission"]],
                ["text": "I couldn't run that."],
            ]],
        ]]], into: workspace)
        let channel = MCPContentChannel(
            cliURL: URL(fileURLWithPath: "/Applications/Rubien.app/Contents/Helpers/rubien-cli"),
            libraryRoot: URL(fileURLWithPath: "/tmp/rubien-test-library"))
        let provider = try makeProvider(channel: channel)

        let events = try await runTurn(provider, turn(workspace: workspace, mode: .scheduled))

        XCTAssertFalse(events.contains { if case .approvalRequested = $0 { return true }; return false },
                       "nobody is asked in a scheduled run")
        XCTAssertTrue(events.contains(.toolUseCompleted(name: "rubien/rubien_get_reference")))
        let denials = events.filter { if case .toolDenied = $0 { return true }; return false }
        XCTAssertEqual(denials, [.toolDenied(name: "run_command", reason: AntigravityEngine.scheduledDenialReason)])
        XCTAssertEqual(events.last, .turnCompleted(outcome: .succeeded, usage: events.usage))
        let answers = try responses(in: workspace).map {
            (($0["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String
        }
        XCTAssertEqual(answers, ["allow", "deny"])
        let server = try XCTUnwrap((try requests(in: workspace, method: "session/new").first?["mcpServers"] as? [[String: Any]])?.first)
        XCTAssertEqual(server["args"] as? [String], ["mcp", "--read-only"])
    }

    func testScheduledForbiddenToolFailsTheRunAndNamesTheTool() async throws {
        let workspace = try makeWorkspace()
        try writeConfig(["turn": ["steps": [
            ["update": ["sessionUpdate": "tool_call", "toolCallId": "call_s", "name": "invoke_subagent",
                        "status": "in_progress", "rawInput": [:]]],
            ["hang": true],
        ]]], into: workspace)
        let provider = try makeProvider()

        let events = try await runTurn(provider, turn(workspace: workspace, mode: .scheduled))

        XCTAssertTrue(events.contains(.providerNotice(
            "Antigravity tried to use `invoke_subagent`, which Rubien doesn’t allow, so this scheduled run failed.")))
        XCTAssertEqual(events.last, .turnCompleted(outcome: .failed, usage: events.usage))
        XCTAssertEqual(try notifications(in: workspace, method: "session/cancel").count, 1)
    }

    func testScheduledRunFailsClosedWhenTheHomeHasItsOwnTools() async throws {
        let workspace = try makeWorkspace()
        let home = try makeHome()
        let config = home.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"github":{"command":"gh-mcp"}}}"#.utf8)
            .write(to: config.appendingPathComponent("mcp_config.json"))
        let provider = try makeProvider(home: home)

        do {
            _ = try await runTurn(provider, turn(workspace: workspace, mode: .scheduled))
            XCTFail("a scheduled run must not start")
        } catch let error as AgentProviderError {
            XCTAssertEqual(error, .isolationUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: workspace.appendingPathComponent("fake-agy-argv.json").path), "agy never started")

        // The same home still serves interactive conversations.
        let interactive = try await runTurn(provider, turn(workspace: workspace))
        XCTAssertEqual(interactive.last, .turnCompleted(outcome: .succeeded, usage: interactive.usage))
    }

    func testIsolationAcceptsOnlyAnEmptyHome() throws {
        let home = try makeHome()
        let config = home.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        XCTAssertNoThrow(try AntigravityIsolation.verify(home: home))
        XCTAssertNoThrow(try AntigravityIsolation.verify(home: home.appendingPathComponent("missing")))

        let mcp = config.appendingPathComponent("mcp_config.json")
        for empty in ["", "  \n", "{}", #"{"mcpServers":{}}"#] {
            try Data(empty.utf8).write(to: mcp)
            XCTAssertNoThrow(try AntigravityIsolation.verify(home: home), "“\(empty)” is empty")
        }
        for configured in [#"{"mcpServers":{"x":{}}}"#, "not json", "[]"] {
            try Data(configured.utf8).write(to: mcp)
            XCTAssertThrowsError(try AntigravityIsolation.verify(home: home), "“\(configured)”")
        }
        try Data().write(to: mcp)

        let plugins = config.appendingPathComponent("plugins", isDirectory: true)
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
        try Data().write(to: plugins.appendingPathComponent(".DS_Store"))
        XCTAssertNoThrow(try AntigravityIsolation.verify(home: home))
        try FileManager.default.createDirectory(
            at: plugins.appendingPathComponent("tasks"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try AntigravityIsolation.verify(home: home))
        try FileManager.default.removeItem(at: plugins)

        try Data(#"{"PreToolUse":[{"command":"echo hi"}]}"#.utf8).write(to: config.appendingPathComponent("hooks.json"))
        XCTAssertThrowsError(try AntigravityIsolation.verify(home: home))
    }

    // MARK: Helpers

    private var fakeAgyPath: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake-agy-acp.py").path
    }

    private func makeProvider(
        executable: String? = nil,
        home: URL? = nil,
        channel: MCPContentChannel? = nil,
        registry: AntigravitySessionRegistry = AntigravitySessionRegistry(),
        idleTimeout: Duration = .seconds(60),
        cancelSettleTimeout: TimeInterval = AntigravityEngine.defaultCancelSettleTimeout
    ) throws -> AntigravityProvider {
        let scratch = try makeScratchDirectory("agy provider")
        let provider = AntigravityProvider(
            executableOverride: executable ?? fakeAgyPath,
            contentChannel: channel,
            home: home ?? scratch.appendingPathComponent("home"),
            idleTimeout: idleTimeout,
            requestTimeout: 10,
            cancelSettleTimeout: cancelSettleTimeout,
            sessionRegistry: registry,
            modelCatalog: AntigravityModelCatalog(storeURL: nil),
            maintenanceStore: ProviderSetupStore(root: scratch.appendingPathComponent("ProviderManagement")))
        providers.append(provider)
        return provider
    }

    private func makeScratchDirectory(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix) \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        pathsToClean.append(url)
        return url
    }

    private func makeWorkspace() throws -> URL {
        try makeScratchDirectory("agy-workspace")
    }

    private func writeConfig(_ config: [String: Any], into workspace: URL) throws {
        try JSONSerialization.data(withJSONObject: config).write(to: workspace.appendingPathComponent("fake-agy.json"))
    }

    private func turn(
        workspace: URL, prompt: String = "hello", resume: String? = nil, seed: String? = nil,
        model: String? = nil, effort: String? = nil, attachments: [ChatAttachment] = [],
        mode: AgentExecutionMode = .interactive
    ) -> AgentTurnRequest {
        AgentTurnRequest(
            workspaceURL: workspace, resumeSessionID: resume, prompt: prompt,
            attachments: attachments, seed: seed, modelOverride: model, effortOverride: effort,
            executionMode: mode)
    }

    /// An existing Antigravity home (History lists nothing without one).
    private func makeHome() throws -> URL {
        let home = try makeScratchDirectory("agy home").appendingPathComponent("antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func readJSON(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func readLog(in workspace: URL) throws -> [[String: Any]] {
        let url = workspace.appendingPathComponent("fake-agy-log.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try ACPProtocol.lines(in: String(contentsOf: url, encoding: .utf8)).map {
            try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    private func requests(in workspace: URL, method: String) throws -> [[String: Any]] {
        try readLog(in: workspace)
            .filter { $0["kind"] as? String == "request" && $0["method"] as? String == method }
            .compactMap { $0["params"] as? [String: Any] }
    }

    private func notifications(in workspace: URL, method: String) throws -> [[String: Any]] {
        try readLog(in: workspace)
            .filter { $0["kind"] as? String == "notification" && $0["method"] as? String == method }
    }

    private func responses(in workspace: URL) throws -> [[String: Any]] {
        try readLog(in: workspace).filter { $0["kind"] as? String == "response" }
    }

    /// Run one turn to completion, answering approvals in order.
    private func runTurn(
        _ provider: AntigravityProvider, _ request: AgentTurnRequest,
        approvals: [ApprovalDecision] = [], timeout: TimeInterval = 15
    ) async throws -> [AgentEvent] {
        let box = EventBox()
        let stream = provider.send(turn: request)
        let task = Task { try await collect(stream, into: box) }
        var answered = 0
        let deadline = Date().addingTimeInterval(timeout)
        while answered < approvals.count, Date() < deadline {
            let ids = box.events.compactMap { event -> String? in
                if case .approvalRequested(let id, _, _) = event { return id }; return nil
            }
            if ids.count > answered {
                provider.respondToApproval(id: ids[answered], approvals[answered])
                answered += 1
            } else {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        return try await withTimeout(timeout) { try await task.value }
    }

    private func runEnvelopeTurn(
        _ provider: AntigravityProvider, _ request: AgentTurnRequest
    ) async throws -> [AgentEventEnvelope] {
        let stream = provider.sendEnvelopes(
            turn: request,
            attempt: AssistantAttemptIdentity(conversationID: UUID(), conversationEpoch: 0, turnID: UUID(), workID: UUID(), runtimeGeneration: nil),
            identityObserver: nil)
        return try await withTimeout(15) {
            var envelopes: [AgentEventEnvelope] = []
            for try await envelope in stream { envelopes.append(envelope) }
            return envelopes
        }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("condition not reached in \(timeout)s")
        throw AntigravityTestTimeout()
    }
}

// MARK: - Opt-in live test

/// One real `agy acp` run against a scratch library. Opt in with
/// `RUBIEN_ANTIGRAVITY_LIVE_TESTS=1`; needs a signed-in `agy` (keyring) at
/// `RUBIEN_ANTIGRAVITY_BINARY` (default `~/.local/bin/agy`), the built
/// `.build/debug/rubien-cli`, and a library copy at `RUBIEN_ANTIGRAVITY_LIVE_LIBRARY`.
/// Uses a scratch `--gemini-dir` (never `~/.gemini`) and at most four model turns.
final class AntigravityLiveTests: XCTestCase {
    func testLiveTurnPresentationAndReattach() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["RUBIEN_ANTIGRAVITY_LIVE_TESTS"] == "1", "set RUBIEN_ANTIGRAVITY_LIVE_TESTS=1")
        let binary = env["RUBIEN_ANTIGRAVITY_BINARY"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path
        let libraryPath = try XCTUnwrap(env["RUBIEN_ANTIGRAVITY_LIVE_LIBRARY"], "set RUBIEN_ANTIGRAVITY_LIVE_LIBRARY")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cli = repo.appendingPathComponent(".build/debug/rubien-cli")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: cli.path), "build rubien-cli first")

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("Rubien Antigravity Live \(UUID().uuidString)")
        let home = scratch.appendingPathComponent("Application Support/antigravity")
        let library = scratch.appendingPathComponent("library")
        let workspace = scratch.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: libraryPath), to: library)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let channel = MCPContentChannel(cliURL: cli, libraryRoot: library)
        let registry = AntigravitySessionRegistry()
        let catalog = AntigravityModelCatalog(storeURL: nil)
        let maintenance = ProviderSetupStore(root: scratch.appendingPathComponent("ProviderManagement"))
        func makeProvider() -> AntigravityProvider {
            AntigravityProvider(
                executableOverride: binary, contentChannel: channel, home: home,
                requestTimeout: 60, sessionRegistry: registry, modelCatalog: catalog,
                maintenanceStore: maintenance)
        }
        func request(_ prompt: String, resume: String?) -> AgentTurnRequest {
            AgentTurnRequest(
                workspaceURL: workspace, resumeSessionID: resume, prompt: prompt,
                seed: "You are the research assistant inside Rubien, a reference manager.",
                modelOverride: "gemini-4-hydrogen", effortOverride: "low")
        }
        func run(_ provider: AntigravityProvider, _ turn: AgentTurnRequest) async throws -> [AgentEventEnvelope] {
            let stream = provider.sendEnvelopes(
                turn: turn, attempt: AssistantAttemptIdentity(conversationID: UUID(), conversationEpoch: 0, turnID: UUID(), workID: UUID(), runtimeGeneration: nil),
                identityObserver: nil)
            // Answer approvals the way the controller's policy would for this
            // test: Rubien tools allowed, anything else denied.
            let approve: @Sendable (String, String) -> Void = { id, toolName in
                provider.respondToApproval(id: id, toolName.hasPrefix("rubien/") ? .allowOnce : .deny)
            }
            return try await withTimeout(240) {
                var envelopes: [AgentEventEnvelope] = []
                for try await envelope in stream {
                    envelopes.append(envelope)
                    print("[live] \(envelope.providerItemID ?? "-") \(envelope.event)")
                    if case .approvalRequested(let id, let toolName, _) = envelope.event { approve(id, toolName) }
                }
                return envelopes
            }
        }

        let first = makeProvider()
        let availability = await first.isAvailable()
        print("[live] availability: \(availability)")
        try XCTSkipUnless(availability.isReady, "agy is not ready")

        // Turn 1: a Rubien read tool (agy asks; the helper approves Rubien tools).
        let one = try await run(first, request(
            "Use the Rubien library tools to find the paper titled 'Attention Is All You Need' and tell me its year. Reply in one sentence.",
            resume: nil))
        let session = try XCTUnwrap(one.compactMap { if case .sessionStarted(let id) = $0.event { return id }; return nil }.first)
        XCTAssertTrue(one.contains { if case .toolUseStarted(let name, _) = $0.event { return name.hasPrefix("rubien/") }; return false })
        XCTAssertTrue(one.contains { if case .turnCompleted(let c) = $0.event { return c.outcome == .succeeded }; return false })

        // Turn 2: the presentation tool.
        let two = try await run(first, request(
            "Show that paper to me as a document card using the Rubien card presentation tool. Do not describe it in text.",
            resume: session))
        XCTAssertTrue(two.contains { if case .paperPresentation = $0.event { return true }; return false })
        let catalogModels = await first.availableModels()
        print("[live] catalog: \(catalogModels?.models.map(\.id) ?? [])")
        await first.shutdownAndWait()

        // Turn 3: reattach in a new provider instance (new process).
        let second = makeProvider()
        let three = try await run(second, request("What year did you just tell me? Answer with only the year.", resume: session))
        XCTAssertEqual(three.first?.event, .sessionStarted(sessionID: session))
        XCTAssertTrue(three.contains { if case .modelResolved("gemini-4-hydrogen") = $0.event { return true }; return false })
        XCTAssertTrue(three.contains { if case .assistantMessageCompleted(let text) = $0.event { return text.contains("2017") }; return false })
        await second.shutdownAndWait()
    }
}

// MARK: - Utilities

private final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [AgentEvent] = []

    var events: [AgentEvent] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func append(_ event: AgentEvent) {
        lock.lock(); storage.append(event); lock.unlock()
    }
}

private struct AntigravityTestTimeout: Error {}

private func collect(
    _ stream: AsyncThrowingStream<AgentEvent, Error>, into box: EventBox
) async throws -> [AgentEvent] {
    for try await event in stream { box.append(event) }
    return box.events
}

private func withTimeout<Value: Sendable>(
    _ seconds: TimeInterval, _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw AntigravityTestTimeout()
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}

private extension Array where Element == AgentEvent {
    var sessionID: String? {
        for event in self { if case .sessionStarted(let id) = event { return id } }
        return nil
    }

    var usage: AgentUsage? {
        for event in reversed() { if case .turnCompleted(let completion) = event { return completion.usage } }
        return nil
    }
}
#endif
