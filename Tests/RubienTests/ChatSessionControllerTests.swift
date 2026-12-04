#if os(macOS)
import XCTest
import GRDB
import RubienCore
@testable import Rubien

@MainActor
final class ChatSessionControllerTests: XCTestCase {

    func testAttachmentConversationReopensWithOwnHistoryAndSelection() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let siblingID = UUID().uuidString.lowercased()
        var parent = Reference(title: "Parent paper")
        try database.saveReference(&parent)
        _ = try database.createAssistantConversation(.init(provider: .claude,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(root),
            contextKind: .reference, referenceId: parent.id))
        _ = try database.createAssistantConversation(.init(provider: .claude,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(root),
            contextKind: .attachment, attachmentSyncId: siblingID))
        let provider = MockAgentProvider(kind: .claude)
        func controller() -> ChatSessionController {
            ChatSessionController(provider: provider, transcript: SpyTranscriptSink(),
                conversationContext: .attachment(.init(syncId: id, title: "Supplement")),
                readerDocumentContextProvider: { context, _ in
                    XCTAssertEqual(context.attachmentID, id)
                    return "Verified attachment body for \(id)"
                }, workspaceURL: root, gate: AssistantTurnGate(),
                initialAvailability: .installed(version: "test", path: "/fake/claude"),
                conversationDatabase: database)
        }
        let first = controller()
        first.stageSelection("selected passage")
        await runTurn(first, provider: provider, send: "Explain", events: [
            .sessionStarted(sessionID: "attachment-provider-session"), .turnCompleted(usage: nil)])
        let request = try XCTUnwrap(provider.lastRequest)
        XCTAssertTrue(request.prompt.contains("selected passage"))
        XCTAssertTrue(request.prompt.contains("Verified attachment body"))
        XCTAssertTrue(request.seed?.contains(id) == true)
        let history = await first.listRecentSessions(scopedToReference: true)
        XCTAssertEqual(history.count, 1)
        let saved = try XCTUnwrap(database.fetchAssistantConversation(id: history[0].id))
        XCTAssertEqual(saved.contextKind, .attachment)
        XCTAssertEqual(saved.attachmentSyncId, id)
        XCTAssertNil(saved.referenceId)
        first.teardown()
        let reopened = controller()
        reopened.resume(history[0])
        await waitUntil { !reopened.isResuming }
        await runTurn(reopened, provider: provider, send: "Continue", events: [.turnCompleted(usage: nil)])
        XCTAssertEqual(provider.lastRequest?.resumeSessionID, "attachment-provider-session")
        XCTAssertTrue(provider.lastRequest?.prompt.contains(id) == true)
        reopened.newConversation()
        await runTurn(reopened, provider: provider, send: "New", events: [.turnCompleted(usage: nil)])
        XCTAssertNil(provider.lastRequest?.resumeSessionID)
        XCTAssertTrue(provider.lastRequest?.seed?.contains(id) == true)
        let updated = await reopened.listRecentSessions(scopedToReference: true)
        XCTAssertEqual(updated.count, 2)
        reopened.teardown()
    }

    func testAttachmentContinuationResetsOnChangesFailureAndNewConversation() async throws {
        let provider = MockAgentProvider(kind: .claude)
        var context = "Full attachment context version one"
        let controller = ChatSessionController(provider: provider, transcript: SpyTranscriptSink(),
            conversationContext: .attachment(.init(syncId: UUID().uuidString, title: "Supplement")),
            readerDocumentContextProvider: { _, _ in context },
            readerDocumentContinuation: { _ in "Compact attachment pointers" },
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"))
        defer { controller.teardown() }
        await runTurn(controller, provider: provider, send: "First", events: [
            .sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])
        XCTAssertTrue(provider.lastRequest!.prompt.contains(context))
        await runTurn(controller, provider: provider, send: "Second", events: [.turnCompleted(usage: nil)])
        XCTAssertTrue(provider.lastRequest!.prompt.contains("Compact attachment pointers"))
        context = "Full attachment context version two"
        await runTurn(controller, provider: provider, send: "Changed notes", events: [.turnCompleted(usage: nil)])
        XCTAssertTrue(provider.lastRequest!.prompt.contains(context))
        await runTurn(controller, provider: provider, send: "Failed", events: [])
        await runTurn(controller, provider: provider, send: "Retry", events: [.turnCompleted(usage: nil)])
        XCTAssertTrue(provider.lastRequest!.prompt.contains(context))
        controller.newConversation()
        await runTurn(controller, provider: provider, send: "New", events: [.turnCompleted(usage: nil)])
        XCTAssertTrue(provider.lastRequest!.prompt.contains(context))
    }

    func testUnavailableAttachmentNeverDispatchesAndPreservesSelection() async {
        let provider = MockAgentProvider(kind: .codex)
        let controller = ChatSessionController(provider: provider, transcript: SpyTranscriptSink(),
            conversationContext: .attachment(.init(syncId: UUID().uuidString, title: "Missing")),
            readerDocumentContextProvider: { _, _ in throw ReferenceAttachmentError.removed },
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/codex"))
        controller.stageSelection("keep this")
        controller.send("Explain")
        await controller.turnTask?.value
        XCTAssertTrue(provider.requests.isEmpty)
        XCTAssertNotNil(controller.stagedSelection)
        XCTAssertFalse(controller.isResponding)
        controller.teardown()
    }

    func testReaderTeardownCancelsAttachmentPreparationAndAllowsResume() async throws {
        try await checkAttachmentPreparationCancellation(closeReader: true)
    }

    func testNewConversationCancelsAttachmentPreparationAndAllowsResume() async throws {
        try await checkAttachmentPreparationCancellation(closeReader: false)
    }

    private func checkAttachmentPreparationCancellation(closeReader: Bool) async throws {
        let database = try AppDatabase(DatabaseQueue())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var parent = Reference(title: "Parent paper")
        try database.saveReference(&parent)
        let store = ReferenceAttachmentStore(database: database, libraryRoot: root, validatePDF: { _ in })
        let source = root.appendingPathComponent("notes.md")
        try Data("Attachment text".utf8).write(to: source)
        let item = try store.importFile(at: source, referenceId: parent.id!).attachment
        let context = AssistantConversationContext.attachment(.init(syncId: item.syncId, title: item.displayName))
        let gate = AssistantTurnGate()
        let provider = MockAgentProvider(kind: .claude)
        let sink = SpyTranscriptSink()
        let started = expectation(description: "Attachment extraction started")
        let cancelled = expectation(description: "Attachment extraction received cancellation")
        var suspendExtraction = false
        let controller = ChatSessionController(provider: provider, transcript: sink,
            conversationContext: context,
            readerDocumentContextProvider: { context, workspace in
                if !suspendExtraction {
                    return try await AttachmentChatContext.prepare(context: context, workspace: workspace, store: store)
                }
                return try await AttachmentChatContext.prepare(context: context, workspace: workspace, store: store,
                    textExtractor: { _, _ in
                        started.fulfill()
                        // Model expensive synchronous PDF work, bounded even if cancellation breaks.
                        let deadline = Date().addingTimeInterval(5)
                        while !Task.isCancelled && Date() < deadline {
                            Thread.sleep(forTimeInterval: 0.001)
                        }
                        if Task.isCancelled { cancelled.fulfill() }
                        try Task.checkCancellation()
                        return "Late attachment text"
                    }, textCache: AttachmentTextCache())
            }, workspaceURL: root, gate: gate,
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database)
        defer { controller.teardown() }
        await runTurn(controller, provider: provider, send: "First question", events: [
            .sessionStarted(sessionID: "attachment-cancellation-session"), .turnCompleted(usage: nil)])
        let history = await controller.listRecentSessions(scopedToReference: true)
        let saved = try XCTUnwrap(history.first)
        suspendExtraction = true
        controller.send("Interrupted question")
        let interruptedTurn = controller.turnTask
        await fulfillment(of: [started], timeout: 2)
        let busy = await gate.isBusy(provider: .claude, sessionID: "attachment-cancellation-session")
        XCTAssertTrue(busy)
        if closeReader {
            controller.teardown()
        } else {
            controller.newConversation()
        }
        await fulfillment(of: [cancelled], timeout: 2)
        await interruptedTurn?.value
        let stillBusy = await gate.isBusy(provider: .claude, sessionID: "attachment-cancellation-session")
        XCTAssertFalse(stillBusy)
        XCTAssertEqual(provider.requests.count, 1, "Cancelled preparation must not dispatch a turn")
        XCTAssertFalse(sink.notices.contains { $0.contains("could not read this attachment") })
        if !closeReader { XCTAssertFalse(controller.isResponding) }

        let resumedProvider = MockAgentProvider(kind: .claude)
        let reopened = ChatSessionController(provider: resumedProvider, transcript: SpyTranscriptSink(),
            conversationContext: context,
            readerDocumentContextProvider: { context, workspace in
                try await AttachmentChatContext.prepare(context: context, workspace: workspace, store: store)
            }, workspaceURL: root, gate: gate,
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database)
        defer { reopened.teardown() }
        reopened.resume(saved)
        await waitUntil { !reopened.isResuming }
        await runTurn(reopened, provider: resumedProvider, send: "Continue", events: [.turnCompleted(usage: nil)])
        XCTAssertFalse(reopened.busyElsewhere)
        XCTAssertEqual(resumedProvider.lastRequest?.resumeSessionID, "attachment-cancellation-session")
        XCTAssertTrue(resumedProvider.lastRequest?.prompt.contains("Attachment text") == true)
    }

    // MARK: Fixtures

    private func makeController(
        provider: MockAgentProvider,
        sink: SpyTranscriptSink,
        gate: AssistantTurnGate = AssistantTurnGate(),
        webAccess: Bool = true,
        loadUserTools: Bool = false,
        initialAvailability: AgentAvailability? = .installed(version: "test", path: "/fake/claude")
    ) -> ChatSessionController {
        ChatSessionController(
            provider: provider,
            transcript: sink,
            reference: ChatReference(id: 1, title: "Attention", authors: "Vaswani et al."),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: gate,
            webAccess: webAccess,
            loadUserTools: loadUserTools,
            initialAvailability: initialAvailability)
    }

    func testAssistantActivityCountsFreshConversationOnceAndNeverCountsResume() async throws {
        let savedCapture = RubienPreferences.recordAssistantActivity
        RubienPreferences.recordAssistantActivity = true
        defer { RubienPreferences.recordAssistantActivity = savedCapture }

        let database = try AppDatabase(DatabaseQueue(path: ":memory:"))
        let provider = MockAgentProvider(kind: .claude)
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            activityDatabase: database)

        await runTurn(
            controller,
            provider: provider,
            send: "hello",
            events: [
                .sessionStarted(sessionID: "provider-1"),
                .sessionStarted(sessionID: "provider-1-rotated"),
                .turnCompleted(usage: nil),
            ])
        await waitUntil {
            (try? database.fetchReadingActivityStatistics().trackedTotals.assistantSessions) == 1
        }
        XCTAssertEqual(
            try database.fetchReadingActivityStatistics().trackedTotals.assistantSessions,
            1)

        controller.resume(AgentSessionSummary(
            id: "old-provider-session",
            preview: "Prior conversation",
            date: Date()))
        await runTurn(
            controller,
            provider: provider,
            send: "continue",
            events: [.sessionStarted(sessionID: "old-provider-session-rotated")])
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(
            try database.fetchReadingActivityStatistics().trackedTotals.assistantSessions,
            1)

        controller.newConversation()
        await runTurn(
            controller,
            provider: provider,
            send: "new topic",
            events: [.sessionStarted(sessionID: "provider-2")])
        await waitUntil {
            (try? database.fetchReadingActivityStatistics().trackedTotals.assistantSessions) == 2
        }
        XCTAssertEqual(
            try database.fetchReadingActivityStatistics().trackedTotals.assistantSessions,
            2)
    }

    func testInteractiveTurnPersistsAndHistoryRestoresFromRubienStore() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let provider = MockAgentProvider(kind: .claude)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        await runTurn(
            controller,
            provider: provider,
            send: "Summarize the paper",
            events: [
                .sessionStarted(sessionID: "local-history-session"),
                .assistantMessageCompleted(text: "A durable summary."),
                .turnCompleted(usage: nil),
            ]
        )

        let summaries = try database.fetchAssistantConversationSummaries()
        let stored = try XCTUnwrap(summaries.first)
        let detail = try XCTUnwrap(
            database.fetchAssistantConversationDetail(id: stored.conversation.id)
        )
        XCTAssertEqual(detail.entries.map(\.body), [
            "Summarize the paper", "A durable summary.",
        ])
        XCTAssertEqual(detail.turns.first?.status, .succeeded)
        XCTAssertEqual(
            detail.conversation.latestProviderSessionId,
            "local-history-session"
        )

        let history = await controller.listRecentSessions()
        XCTAssertEqual(history.map(\.id), [stored.conversation.id])
        controller.newConversation()
        controller.resume(try XCTUnwrap(history.first))
        await waitUntil { !controller.isResuming }
        guard case .loadTranscript(let restored)? = sink.calls.last else {
            return XCTFail("Expected a Rubien-owned transcript restore")
        }
        XCTAssertEqual(restored.map(\.body), [
            "Summarize the paper", "A durable summary.",
        ])
        XCTAssertTrue(provider.recentsCalls.isEmpty)
        XCTAssertTrue(provider.searches.isEmpty)
        XCTAssertEqual(provider.transcriptCallCount, 0)
    }

    func testStreamingRenderDoesNotWaitForTranscriptPersistence() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let provider = MockAgentProvider(kind: .codex)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/codex"),
            conversationDatabase: database
        )

        controller.send("Stream without database latency")
        let turnTask = controller.turnTask
        await provider.waitUntilStreaming()

        let writerBlocker = DatabaseWriterBlocker()
        let blockedWriter = Task.detached {
            try database.dbWriter.write { _ in
                writerBlocker.hold()
            }
        }
        await waitUntil { writerBlocker.hasEntered }
        XCTAssertTrue(writerBlocker.hasEntered)

        let delta = String(repeating: "x", count: 4_096)
        provider.emit(.assistantDelta(text: delta))
        await waitUntil {
            sink.calls.contains(.appendDelta(delta))
        }
        XCTAssertTrue(sink.calls.contains(.appendDelta(delta)))

        writerBlocker.release()
        _ = try await blockedWriter.value
        provider.emit(.assistantMessageCompleted(text: delta))
        provider.emit(.turnCompleted(usage: nil))
        provider.finishStream()
        await turnTask?.value
    }

    func testProviderHistoryImportAdoptsAvailableAttachmentBytes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-history-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("Workspace", isDirectory: true)
        let libraryRoot = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("notes.md")
        let sourceData = Data("provider-owned notes".utf8)
        try sourceData.write(to: source)
        let staging = AssistantAttachmentStore(workspaceURL: workspace)
        let staged = try await staging.stageFile(
            source,
            conversationID: UUID()
        )
        let database = try AppDatabase(DatabaseQueue())
        let durableStore = DurableAssistantAttachmentStore(
            database: database,
            libraryRoot: libraryRoot
        )
        let provider = MockAgentProvider(kind: .claude)
        let providerRows = [
            ChatRenderMessage(
                role: .user,
                body: "Read my notes",
                seq: 0,
                attachments: [ChatAttachmentPresentation(
                    id: staged.id,
                    displayName: staged.displayName,
                    kind: staged.kind,
                    byteCount: staged.byteCount,
                    isAvailable: true,
                    thumbnailDataURL: nil,
                    managedSourceURL: staged.stagedURL,
                    managedMediaType: staged.mediaType
                )]
            ),
            ChatRenderMessage(role: .assistant, body: "Done", seq: 1),
        ]
        provider.setTranscript(providerRows, for: "provider-with-attachment")
        provider.setTranscript(providerRows, for: "provider-copy-with-attachment")
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database,
            durableTranscriptAttachmentStore: durableStore
        )

        for sessionID in [
            "provider-with-attachment",
            "provider-copy-with-attachment",
        ] {
            let result = await controller.importProviderSession(AgentSessionSummary(
                id: sessionID,
                preview: "Read my notes",
                date: Date(timeIntervalSince1970: 1_800_000_000)
            ))
            guard case .opened = result else {
                return XCTFail("expected provider history import, got \(result)")
            }
        }
        let conversations = try database.fetchAssistantConversationSummaries()
            .map(\.conversation)
        XCTAssertEqual(conversations.count, 2)
        var storedAttachmentIDs = Set<String>()
        for conversation in conversations {
            let detail = try XCTUnwrap(
                database.fetchAssistantConversationDetail(id: conversation.id)
            )
            let attachment = try XCTUnwrap(detail.attachments.first)
            XCTAssertTrue(storedAttachmentIDs.insert(attachment.id).inserted)
            XCTAssertNotNil(attachment.relativePath)
            XCTAssertNotNil(attachment.sha256)
            let durableURL = await durableStore.resolvedURL(
                conversationID: conversation.id,
                attachment: attachment
            )
            XCTAssertEqual(try durableURL.map { try Data(contentsOf: $0) }, sourceData)
        }
    }

    func testHomeLocalHistoryExcludesReaderConversations() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let workspaceHash = AssistantSessionIdentity.workspaceHash(workspace)
        let library = try database.createAssistantConversation(.init(
            provider: .claude,
            workspaceIdentityHash: workspaceHash,
            contextKind: .library
        ))
        var reference = Reference(title: "Reader context")
        _ = try database.saveReference(&reference)
        let reader = try database.createAssistantConversation(.init(
            provider: .claude,
            workspaceIdentityHash: workspaceHash,
            contextKind: .reference,
            referenceId: try XCTUnwrap(reference.id)
        ))
        for (conversation, prompt) in [
            (library, "shared home topic"),
            (reader, "shared reader topic"),
        ] {
            let turn = AssistantTurn(
                conversationId: conversation.id,
                ordinal: 1
            )
            try database.beginAssistantTurn(
                turn,
                userEntry: .init(
                    turnId: turn.id,
                    sequence: 0,
                    kind: .user,
                    body: prompt
                )
            )
            XCTAssertTrue(try database.finishAssistantTurn(
                id: turn.id,
                status: .succeeded
            ))
        }
        let controller = ChatSessionController(
            provider: MockAgentProvider(kind: .claude),
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        let recent = await controller.listRecentSessions()
        let search = await controller.searchSessions("shared")
        XCTAssertEqual(recent.map(\.id), [library.id])
        XCTAssertEqual(search.map(\.id), [library.id])
    }

    func testInteractiveTranscriptWriteFailureKeepsProviderResponseRunning() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let provider = MockAgentProvider(kind: .claude)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        controller.send("Keep answering")
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        try await database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER failInteractiveAssistantCapture
                BEFORE INSERT ON assistantTranscriptEntry
                WHEN NEW.kind = 'assistant'
                BEGIN
                    SELECT RAISE(FAIL, 'injected transcript failure');
                END
                """)
        }

        provider.emit(.assistantDelta(text: String(repeating: "x", count: 4_096)))
        await waitUntil {
            sink.notices.contains { $0.contains("response will continue") }
        }
        provider.emit(.assistantMessageCompleted(text: "Complete despite storage failure."))
        provider.emit(.turnCompleted(usage: nil))
        provider.finishStream()
        await task?.value

        XCTAssertEqual(provider.cancelCount, 0)
        XCTAssertTrue(sink.calls.contains(
            .commitAssistantMessage("Complete despite storage failure.")
        ))
        XCTAssertEqual(controller.turnOutcome.phase, .succeeded)
        let stored = try XCTUnwrap(
            database.fetchAssistantConversationSummaries().first
        )
        let detail = try XCTUnwrap(
            database.fetchAssistantConversationDetail(id: stored.conversation.id)
        )
        XCTAssertEqual(detail.turns.first?.status, .failed)
        XCTAssertEqual(detail.turns.first?.failureKind, "storageFailure")
    }

    func testMissingLocalHistorySelectionNeverFallsThroughToProviderResume() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let provider = MockAgentProvider(kind: .claude)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        controller.resume(AgentSessionSummary(
            id: UUID().uuidString.lowercased(),
            preview: "Deleted local conversation",
            date: Date()
        ))
        await waitUntil { !controller.isResuming }

        XCTAssertEqual(provider.transcriptCallCount, 0)
        XCTAssertNil(controller.liveSessionID)
        XCTAssertTrue(sink.notices.contains { $0.contains("no longer available") })
    }

    func testScheduledLegacyImportResolvesLocalAliasBeforeProviderAvailability() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let sessionID = "already-imported-session"
        let job = try database.createScheduledJob(.init(
            name: "Morning papers",
            prompt: "Find recent papers",
            recurrence: .init(weekdayMask: 127, localMinuteOfDay: 8 * 60),
            provider: .claude
        ))
        let claim = try database.claimManualScheduledJob(id: job.id)
        XCTAssertTrue(try database.setScheduledJobRunProviderSessionID(
            id: claim.run.id,
            sessionID: sessionID
        ))
        XCTAssertTrue(try database.markScheduledJobRunStarted(id: claim.run.id))
        XCTAssertTrue(try database.finishScheduledJobRun(
            id: claim.run.id,
            status: .succeeded
        ))
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE scheduledJobRun
                    SET assistantTranscriptState = 'legacyEligible'
                    WHERE id = ?
                    """,
                arguments: [claim.run.id]
            )
        }

        let conversation = try database.createAssistantConversation(.init(
            provider: .claude,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(workspace),
            contextKind: .library
        ))
        let aliasKeyHash = AssistantSessionIdentity.aliasKeyHash(
            workspaceURL: workspace,
            provider: .claude,
            providerSessionID: sessionID
        )
        XCTAssertEqual(
            try database.claimAssistantSessionAlias(
                keyHash: aliasKeyHash,
                provider: .claude,
                conversationID: conversation.id,
                snapshot: .absent,
                allowTombstoneReclaim: false
            ),
            conversation.id
        )

        let provider = MockAgentProvider(
            kind: .claude,
            availability: .notFound(reason: "provider is offline")
        )
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .notFound(reason: "provider is offline"),
            conversationDatabase: database
        )
        let run = try XCTUnwrap(database.fetchScheduledJobRun(id: claim.run.id))

        let result = await controller.importScheduledLegacyResult(
            run,
            isRetry: false
        )
        XCTAssertEqual(result, .openLocal(conversationID: conversation.id))
    }

    func testScheduledLegacyImportPreservesEligibilityWhenMetadataIsBusy() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let job = try database.createScheduledJob(.init(
            name: "Morning papers",
            prompt: "Find recent papers",
            recurrence: .init(weekdayMask: 127, localMinuteOfDay: 8 * 60),
            provider: .codex
        ))
        let claim = try database.claimManualScheduledJob(id: job.id)
        XCTAssertTrue(try database.setScheduledJobRunProviderSessionID(
            id: claim.run.id,
            sessionID: "busy-session"
        ))
        XCTAssertTrue(try database.finishScheduledJobRun(
            id: claim.run.id,
            status: .succeeded
        ))
        try await database.dbWriter.write { db in
            try db.execute(
                sql: """
                    UPDATE scheduledJobRun
                    SET assistantTranscriptState = 'legacyEligible',
                        assistantTranscriptStatusCode = NULL
                    WHERE id = ?
                    """,
                arguments: [claim.run.id]
            )
        }
        let provider = MockAgentProvider(kind: .codex)
        provider.setTranscriptAdmission(false)
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/codex"),
            conversationDatabase: database
        )
        let run = try XCTUnwrap(database.fetchScheduledJobRun(id: claim.run.id))

        let result = await controller.importScheduledLegacyResult(
            run,
            isRetry: false
        )
        XCTAssertEqual(result, .unavailable)
        let stored = try XCTUnwrap(database.fetchScheduledJobRun(id: claim.run.id))
        XCTAssertEqual(stored.assistantTranscriptState, .legacyEligible)
        XCTAssertNil(stored.assistantTranscriptStatusCode)
    }

    func testUnknownStoredProviderOpensReadOnlyWithoutForeignContinuation() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let conversation = try database.createAssistantConversation(.init(
            provider: .unknown("future-provider"),
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(
                URL(fileURLWithPath: "/tmp/ws")
            ),
            contextKind: .library,
            latestProviderSessionId: "future-session",
            latestSessionTurnOrdinal: 1,
            latestSessionEventOrdinal: 0
        ))
        let turn = AssistantTurn(
            conversationId: conversation.id,
            ordinal: 1,
            status: .running
        )
        _ = try database.beginAssistantTurn(
            turn,
            userEntry: AssistantTranscriptEntry(
                turnId: turn.id,
                sequence: 0,
                kind: .user,
                body: "A future-provider conversation"
            )
        )
        XCTAssertTrue(try database.finishAssistantTurn(
            id: turn.id,
            status: .succeeded
        ))

        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: MockAgentProvider(kind: .claude),
            transcript: sink,
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        controller.resume(AgentSessionSummary(
            id: conversation.id,
            preview: "Future conversation",
            date: conversation.lastActivityAt
        ))
        await waitUntil { !controller.isResuming }

        XCTAssertNil(controller.liveSessionID)
        XCTAssertFalse(controller.canSend(draft: "Continue"))
        guard case .loadTranscript(let rows)? = sink.calls.last else {
            return XCTFail("Expected the stored transcript to remain readable")
        }
        XCTAssertEqual(rows.first?.body, "A future-provider conversation")
        XCTAssertTrue(rows.last?.body.contains("read-only") == true)
    }

    func testClearNotificationInvalidatesDeletedResumeIdentityBeforeNextSend() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let provider = MockAgentProvider(kind: .claude)
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        await runTurn(
            controller,
            provider: provider,
            send: "First prompt",
            events: [.assistantMessageCompleted(text: "First answer"), .turnCompleted(usage: nil)]
        )
        let deletedID = try XCTUnwrap(
            database.fetchAssistantConversationSummaries().first?.conversation.id
        )
        XCTAssertEqual(try database.clearAssistantConversations(), 1)
        NotificationCenter.default.post(
            name: .rubienAssistantConversationsDidChange,
            object: nil
        )
        await Task.yield()

        await runTurn(
            controller,
            provider: provider,
            send: "Second prompt",
            events: [.assistantMessageCompleted(text: "Second answer"), .turnCompleted(usage: nil)]
        )
        let replacement = try XCTUnwrap(
            database.fetchAssistantConversationSummaries().first?.conversation.id
        )
        XCTAssertNotEqual(replacement, deletedID)
        XCTAssertEqual(
            try database.fetchAssistantConversationDetail(id: replacement)?.entries.first?.body,
            "Second prompt"
        )
    }

    func testDeletedConversationCannotBeResurrectedBeforeObserverRuns() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let provider = MockAgentProvider(kind: .claude)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )
        await runTurn(
            controller,
            provider: provider,
            send: "First prompt",
            events: [.assistantMessageCompleted(text: "First answer"), .turnCompleted(usage: nil)]
        )
        let deletedID = try XCTUnwrap(
            database.fetchAssistantConversationSummaries().first?.conversation.id
        )
        try database.deleteAssistantConversation(id: deletedID)

        controller.send("Must not resurrect")
        await controller.turnTask?.value

        XCTAssertNil(try database.fetchAssistantConversation(id: deletedID))
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertTrue(sink.notices.contains { $0.contains("could not save") })
    }

    func testCrossProviderLocalResumeDoesNotProbeProvider() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let conversation = try database.createAssistantConversation(.init(
            provider: .codex,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(workspace),
            contextKind: .library,
            latestProviderSessionId: "codex-thread",
            latestSessionTurnOrdinal: 1,
            latestSessionEventOrdinal: 0
        ))
        let turn = AssistantTurn(conversationId: conversation.id, ordinal: 1)
        try database.beginAssistantTurn(
            turn,
            userEntry: .init(
                turnId: turn.id,
                sequence: 0,
                kind: .user,
                body: "Stored Codex conversation"
            )
        )
        XCTAssertTrue(try database.finishAssistantTurn(
            id: turn.id,
            status: .succeeded
        ))
        let claude = MockAgentProvider(kind: .claude)
        let codex = MockAgentProvider(kind: .codex)
        let controller = ChatSessionController(
            provider: claude,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            providerFactory: { kind in kind == .codex ? codex : claude },
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )

        controller.resume(AgentSessionSummary(
            id: conversation.id,
            preview: "Stored Codex conversation",
            date: conversation.lastActivityAt
        ))
        await waitUntil { !controller.isResuming }

        XCTAssertEqual(controller.providerKind, .codex)
        XCTAssertEqual(codex.availabilityCallCount, 0)
        XCTAssertEqual(codex.catalogCallCount, 0)
        XCTAssertEqual(codex.transcriptCallCount, 0)
        XCTAssertEqual(controller.liveSessionID, "codex-thread")
    }

    func testLocalResumeLoadsOlderTranscriptPageIncrementally() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let conversation = try database.createAssistantConversation(.init(
            provider: .claude,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(workspace),
            contextKind: .library
        ))
        let turn = AssistantTurn(conversationId: conversation.id, ordinal: 1)
        try database.beginAssistantTurn(
            turn,
            userEntry: .init(
                id: "entry-000",
                turnId: turn.id,
                sequence: 0,
                kind: .user,
                body: "Message 0"
            )
        )
        for sequence in 1...200 {
            try database.upsertAssistantTranscriptEntry(.init(
                id: String(format: "entry-%03d", sequence),
                turnId: turn.id,
                sequence: sequence,
                kind: .assistant,
                body: "Message \(sequence)"
            ))
        }
        XCTAssertTrue(try database.finishAssistantTurn(
            id: turn.id,
            status: .succeeded
        ))

        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: MockAgentProvider(kind: .claude),
            transcript: sink,
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            conversationDatabase: database
        )
        controller.resume(AgentSessionSummary(
            id: conversation.id,
            preview: "Message 0",
            date: conversation.lastActivityAt
        ))
        await waitUntil { !controller.isResuming }

        XCTAssertTrue(controller.canLoadOlderTranscript)
        guard case .loadTranscript(let newest)? = sink.calls.last else {
            return XCTFail("expected newest transcript page")
        }
        XCTAssertEqual(newest.count, 200)
        XCTAssertEqual(newest.first?.body, "Message 1")
        XCTAssertEqual(newest.last?.body, "Message 200")

        controller.loadOlderTranscript()
        await waitUntil { !controller.isLoadingOlderTranscript }

        XCTAssertFalse(controller.canLoadOlderTranscript)
        guard case .prependTranscript(let older)? = sink.calls.last else {
            return XCTFail("expected one prepended transcript page")
        }
        XCTAssertEqual(older.map(\.body), ["Message 0"])
    }

    func testFreshScheduledContinuationImmediatelyRestoresParentTranscript() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let job = try database.createScheduledJob(.init(
            name: "Morning papers",
            prompt: "Find papers",
            recurrence: .init(weekdayMask: 127, localMinuteOfDay: 480),
            provider: .codex
        ))
        let claim = try database.claimManualScheduledJob(id: job.id)
        let parent = try database.createAssistantConversation(.init(
            provider: .codex,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(workspace),
            contextKind: .library,
            scheduledJobRunId: claim.run.id
        ))
        let scheduledTurn = AssistantTurn(conversationId: parent.id, ordinal: 1)
        try database.beginAssistantTurn(
            scheduledTurn,
            userEntry: .init(
                id: "scheduled-entry-000",
                turnId: scheduledTurn.id,
                sequence: 0,
                kind: .user,
                body: "Find papers"
            )
        )
        for sequence in 1...200 {
            try database.upsertAssistantTranscriptEntry(.init(
                id: String(format: "scheduled-entry-%03d", sequence),
                turnId: scheduledTurn.id,
                sequence: sequence,
                kind: .assistant,
                body: "Scheduled result \(sequence)"
            ))
        }
        XCTAssertTrue(try database.recordScheduledAssistantSessionBinding(
            runID: claim.run.id,
            keyHash: "scheduled-continuation-alias",
            provider: .codex,
            providerSessionID: "codex-thread",
            conversationID: parent.id,
            turnOrdinal: 1,
            identityEventOrdinal: 201
        ))
        XCTAssertTrue(try database.finishScheduledAssistantCapture(
            runID: claim.run.id,
            turnID: scheduledTurn.id,
            runStatus: .succeeded,
            turnStatus: .succeeded
        ))
        XCTAssertTrue(try database.finishScheduledAssistantIdentity(runID: claim.run.id))
        let child = try database.createScheduledAssistantContinuation(runID: claim.run.id)
        XCTAssertTrue(
            try XCTUnwrap(
                database.fetchAssistantConversationDetail(id: child.id)
            ).entries.isEmpty
        )

        let provider = MockAgentProvider(kind: .codex)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/codex"),
            conversationDatabase: database
        )

        controller.resume(AgentSessionSummary(
            id: child.id,
            preview: job.name,
            date: child.lastActivityAt
        ))
        await waitUntil { !controller.isResuming }

        XCTAssertEqual(controller.liveSessionID, "codex-thread")
        XCTAssertTrue(controller.hasMessages)
        XCTAssertTrue(controller.canLoadOlderTranscript)
        guard case .loadTranscript(let restored)? = sink.calls.last else {
            return XCTFail("expected the scheduled parent transcript to load")
        }
        XCTAssertEqual(restored.first?.body, "Scheduled result 1")
        XCTAssertEqual(restored.dropLast().last?.body, "Scheduled result 200")
        XCTAssertEqual(restored.count, 201)
        XCTAssertEqual(restored.last?.role, .notice)
        XCTAssertEqual(
            restored.last?.body,
            "Scheduled task result ends here · Follow-up conversation below"
        )

        controller.loadOlderTranscript()
        await waitUntil { !controller.isLoadingOlderTranscript }

        XCTAssertFalse(controller.canLoadOlderTranscript)
        guard case .prependTranscript(let older)? = sink.calls.last else {
            return XCTFail("expected the oldest scheduled row to remain pageable")
        }
        XCTAssertEqual(older.map(\.body), ["Find papers"])

        await runTurn(
            controller,
            provider: provider,
            send: "Which result should I read first?",
            events: [.turnCompleted(usage: nil)]
        )
        XCTAssertEqual(provider.lastRequest?.resumeSessionID, "codex-thread")

        let reopenedSink = SpyTranscriptSink()
        let reopenedController = ChatSessionController(
            provider: MockAgentProvider(kind: .codex),
            transcript: reopenedSink,
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/codex"),
            conversationDatabase: database
        )
        reopenedController.resume(AgentSessionSummary(
            id: child.id,
            preview: job.name,
            date: child.lastActivityAt
        ))
        await waitUntil { !reopenedController.isResuming }

        XCTAssertTrue(reopenedController.canLoadOlderTranscript)
        guard case .loadTranscript(let reopened)? = reopenedSink.calls.last else {
            return XCTFail("expected the complete scheduled continuation to reload")
        }
        guard reopened.count > 200 else {
            return XCTFail("expected scheduled parent, boundary, and child rows")
        }
        XCTAssertEqual(reopened.first?.body, "Scheduled result 1")
        XCTAssertEqual(reopened[200].role, .notice)
        XCTAssertEqual(
            reopened[200].body,
            "Scheduled task result ends here · Follow-up conversation below"
        )
        XCTAssertEqual(reopened.last?.body, "Which result should I read first?")

        reopenedController.loadOlderTranscript()
        await waitUntil { !reopenedController.isLoadingOlderTranscript }

        XCTAssertFalse(reopenedController.canLoadOlderTranscript)
        guard case .prependTranscript(let reopenedOlder)? = reopenedSink.calls.last else {
            return XCTFail("expected the scheduled parent's oldest row")
        }
        XCTAssertEqual(reopenedOlder.map(\.body), ["Find papers"])
    }

    func testScheduledResultOpenedFromHistoryRemainsReadOnly() async throws {
        let database = try AppDatabase(DatabaseQueue())
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let job = try database.createScheduledJob(.init(
            name: "Morning papers",
            prompt: "Find papers",
            recurrence: .init(weekdayMask: 127, localMinuteOfDay: 480),
            provider: .codex
        ))
        let claim = try database.claimManualScheduledJob(id: job.id)
        let conversation = try database.createAssistantConversation(.init(
            provider: .codex,
            workspaceIdentityHash: AssistantSessionIdentity.workspaceHash(workspace),
            contextKind: .library,
            scheduledJobRunId: claim.run.id,
            latestProviderSessionId: "codex-thread",
            latestSessionTurnOrdinal: 1,
            latestSessionEventOrdinal: 0
        ))
        let turn = AssistantTurn(conversationId: conversation.id, ordinal: 1)
        try database.beginAssistantTurn(
            turn,
            userEntry: .init(
                turnId: turn.id,
                sequence: 0,
                kind: .user,
                body: "Stored scheduled result"
            )
        )
        XCTAssertTrue(try database.finishAssistantTurn(id: turn.id, status: .succeeded))
        let provider = MockAgentProvider(kind: .codex)
        let sink = SpyTranscriptSink()
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/codex"),
            conversationDatabase: database
        )

        controller.resume(AgentSessionSummary(
            id: conversation.id,
            preview: "Stored scheduled result",
            date: conversation.lastActivityAt
        ))
        await waitUntil { !controller.isResuming }

        XCTAssertFalse(controller.canSend(draft: "Continue here"))
        XCTAssertNil(controller.liveSessionID)
        XCTAssertEqual(provider.transcriptCallCount, 0)
        guard case .loadTranscript(let restored)? = sink.calls.last else {
            return XCTFail("expected the stored scheduled transcript")
        }
        XCTAssertEqual(
            restored.last?.body,
            "Scheduled Assistant results are read-only. Use Continue from the run to start a follow-up conversation."
        )
    }

    /// Drive one full turn: send, wait for the provider stream, feed events, finish.
    private func runTurn(
        _ controller: ChatSessionController,
        provider: MockAgentProvider,
        send prompt: String,
        events: [AgentEvent]
    ) async {
        controller.send(prompt)
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        for event in events { provider.emit(event) }
        provider.finishStream()
        await task?.value
    }

    /// Yield the main actor until `condition` holds — deterministic draining of the
    /// controller's async for-await loop (buffered mock events process one per turn).
    private func waitUntil(_ condition: @escaping () -> Bool, ticks: Int = 200) async {
        var n = 0
        while !condition() && n < ticks {
            // A yield-count is not a time bound: while image decoding runs on a
            // different executor, thousands of main-actor yields can complete
            // before that work advances. Give the worker a real scheduling
            // window so attachment tests wait for the state they assert.
            try? await Task.sleep(for: .milliseconds(1))
            n += 1
        }
    }

    func testTurnOutcomePublishesApprovalSuccessFailureAndCancellation() async {
        struct Boom: Error {}
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        controller.send("first")
        XCTAssertEqual(controller.turnOutcome.phase, .responding)
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.approvalRequested(id: "approval", toolName: "Write", summary: "write"))
        await waitUntil { controller.pendingApproval != nil }
        XCTAssertEqual(controller.turnOutcome.phase, .approvalRequired)
        controller.respond(to: controller.pendingApproval!, .allowOnce)
        XCTAssertEqual(controller.turnOutcome.phase, .responding)
        provider.emit(.turnCompleted(usage: nil))
        provider.finishStream()
        await firstTask?.value
        XCTAssertEqual(controller.turnOutcome.phase, .succeeded)

        controller.send("second")
        let secondTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.failStream(Boom())
        await secondTask?.value
        XCTAssertEqual(controller.turnOutcome.phase, .failed)

        controller.send("third")
        let thirdTask = controller.turnTask
        await provider.waitUntilStreaming()
        controller.stop()
        await thirdTask?.value
        XCTAssertEqual(controller.turnOutcome.phase, .cancelled)
    }

    func testTurnOutcomeFailsClosedForProviderFailureInterruptionAndMissingCompletion() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        await runTurn(
            controller,
            provider: provider,
            send: "provider failure",
            events: [.turnCompleted(outcome: .failed, usage: nil)])
        XCTAssertEqual(controller.turnOutcome.phase, .failed)

        await runTurn(
            controller,
            provider: provider,
            send: "provider interruption",
            events: [.turnCompleted(outcome: .interrupted, usage: nil)])
        XCTAssertEqual(controller.turnOutcome.phase, .failed)

        await runTurn(
            controller,
            provider: provider,
            send: "missing terminal event",
            events: [.assistantMessageCompleted(text: "partial result")])
        XCTAssertEqual(controller.turnOutcome.phase, .failed)
    }

    func testAttributionLookupBlocksSendUntilHistoryResumeIsAdopted() async {
        let provider = MockAgentProvider()
        let store = AssistantSessionAttributionStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("Rubien-attribution-\(UUID().uuidString).json"))
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            attributionStore: store)

        controller.resume(AgentSessionSummary(
            id: "history-session",
            preview: "Earlier work",
            date: Date()))
        XCTAssertTrue(controller.isResuming)
        XCTAssertFalse(controller.canSend(draft: "must not reach the old conversation"))
        controller.send("must not reach the old conversation")
        XCTAssertNil(controller.turnTask)
        XCTAssertTrue(provider.requests.isEmpty)

        await waitUntil { !controller.isResuming }
        XCTAssertTrue(controller.hasMessages)
        XCTAssertEqual(controller.liveSessionID, "history-session")
    }

    func testPaperPresentationsMergeByInvocationOrdinalAndPublishAfterProse() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        let first = ChatPaper(
            kind: .library,
            referenceId: 1,
            url: nil,
            title: "First",
            year: 2024,
            badge: "PDF"
        )
        let duplicate = ChatPaper(
            kind: .library,
            referenceId: 1,
            url: nil,
            title: "Duplicate title is ignored",
            year: 2024,
            badge: "PDF"
        )
        let second = ChatPaper(
            kind: .web,
            referenceId: nil,
            url: "https://example.com/second",
            title: "Second",
            year: 2025,
            badge: "Web candidate"
        )

        controller.handle(
            .paperPresentation(
                callID: "later",
                ordinal: 1,
                group: ChatPaperGroup(items: [duplicate, second])
            ),
            gen: controller.generation
        )
        controller.handle(
            .paperPresentation(
                callID: "earlier",
                ordinal: 0,
                group: ChatPaperGroup(items: [first])
            ),
            gen: controller.generation
        )
        controller.handle(
            .paperPresentation(
                callID: "earlier",
                ordinal: 0,
                group: ChatPaperGroup(items: [second])
            ),
            gen: controller.generation
        )
        XCTAssertFalse(sink.calls.contains { if case .addPaperGroup = $0 { return true }; return false })

        controller.handle(
            .assistantMessageCompleted(text: "Here are two papers."),
            gen: controller.generation
        )
        XCTAssertFalse(
            sink.calls.contains { if case .addPaperGroup = $0 { return true }; return false },
            "prose may precede later presentation calls, so it cannot finalize the group")

        controller.handle(.turnCompleted(usage: nil), gen: controller.generation)
        let published = sink.calls.compactMap { call -> ChatPaperGroup? in
            if case .addPaperGroup(let group) = call { return group }
            return nil
        }
        XCTAssertEqual(published.last?.items.map(\.title), ["First", "Second"])

        controller.handle(
            .toolUseCompleted(name: "mcp__rubien__rubien_present_document_cards"),
            gen: controller.generation
        )
        XCTAssertFalse(sink.calls.contains { call in
            if case .addToolChip = call { return true }
            return false
        }, "the app-private presentation tool must not leave a redundant chip")

        controller.replayTranscript()
        let restored = sink.calls.compactMap { call -> [ChatRenderMessage]? in
            if case .loadTranscript(let rows) = call { return rows }
            return nil
        }.last
        XCTAssertTrue(restored?.contains(where: { $0.role == .paper }) ?? false)
    }

    func testPresentationAfterAssistantProseJoinsTurnAndMalformedResultStaysVisible() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        let paper = ChatPaper(
            kind: .library,
            referenceId: 8,
            url: nil,
            title: "Later paper",
            year: nil,
            badge: "Library")

        controller.handle(
            .assistantMessageCompleted(text: "I found another option."),
            gen: controller.generation)
        controller.handle(
            .paperPresentation(
                callID: "after-prose",
                ordinal: 0,
                group: ChatPaperGroup(items: [paper])),
            gen: controller.generation)
        controller.handle(
            .toolUseCompleted(name: "mcp__rubien__rubien_present_document_cards"),
            gen: controller.generation)
        controller.handle(.turnCompleted(usage: nil), gen: controller.generation)

        XCTAssertTrue(sink.calls.contains { call in
            if case .addPaperGroup(let group) = call {
                return group.items.map(\.title) == ["Later paper"]
            }
            return false
        })

        controller.handle(
            .toolUseStarted(
                name: "mcp__rubien__rubien_present_document_cards",
                detail: nil),
            gen: controller.generation)
        controller.handle(
            .toolUseCompleted(name: "mcp__rubien__rubien_present_document_cards"),
            gen: controller.generation)
        XCTAssertTrue(sink.calls.contains { call in
            if case .addToolChip(let name, let detail, .completed) = call {
                return ChatPaperPresentation.isPresentationTool(name)
                    && detail == "Document-card presentation result was invalid"
            }
            return false
        })
    }

    private struct AttachmentFixture {
        let root: URL
        let workspace: URL
        let source: URL
        let store: AssistantAttachmentStore
        let controller: ChatSessionController
        let provider: MockAgentProvider
        let sink: SpyTranscriptSink
        let alternateProvider: MockAgentProvider?
    }

    private func makeAttachmentController(
        gate: AssistantTurnGate = AssistantTurnGate(),
        withProviderFactory: Bool = false,
        fileManager: FileManager = .default
    ) throws -> AttachmentFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Rubien-controller-attachments-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("notes.md")
        try Data("# Notes\nUseful context".utf8).write(to: source)

        let provider = MockAgentProvider(kind: .claude)
        let alternate = withProviderFactory ? MockAgentProvider(kind: .codex) : nil
        let sink = SpyTranscriptSink()
        let store = AssistantAttachmentStore(
            workspaceURL: workspace,
            fileManager: fileManager
        )
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            reference: ChatReference(id: 1, title: "Attention", authors: "Vaswani et al."),
            workspaceURL: workspace,
            gate: gate,
            providerFactory: withProviderFactory ? { kind in
                kind == .codex ? alternate! : provider
            } : nil,
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            attachmentStore: store
        )
        return AttachmentFixture(
            root: root,
            workspace: workspace,
            source: source,
            store: store,
            controller: controller,
            provider: provider,
            sink: sink,
            alternateProvider: alternate
        )
    }

    private func managedRegularFiles(in root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return [] }
        return enumerator.compactMap { item in
            guard
                let url = item as? URL,
                (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { return nil }
            return url
        }
    }

    /// Snapshot the two Codex default-pref keys and return a restorer, so a test
    /// exercising `selectModel`/`selectEffort` persistence can't leak into others
    /// (matches the inline save/restore idiom the switchProvider tests use for
    /// `assistantProviderKey`). Call as `let restore = …; defer { restore() }`.
    private func restoreCodexPrefsAfter() -> () -> Void {
        let d = UserDefaults.standard
        let mKey = RubienPreferences.assistantCodexModelKey
        let eKey = RubienPreferences.assistantCodexEffortKey
        let m = d.object(forKey: mKey)
        let e = d.object(forKey: eKey)
        return {
            if let m { d.set(m, forKey: mKey) } else { d.removeObject(forKey: mKey) }
            if let e { d.set(e, forKey: eKey) } else { d.removeObject(forKey: eKey) }
        }
    }

    // MARK: Paper mentions

    func testMentionSearchExcludesCurrentReferenceDeduplicatesAndLimits() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let candidates = [
            ChatReference(id: 1, title: "Current", authors: ""),
            ChatReference(id: 2, title: "BERT", authors: "Devlin"),
            ChatReference(id: 2, title: "BERT duplicate", authors: "Devlin"),
            ChatReference(id: 3, title: "RoBERTa", authors: "Liu"),
            ChatReference(id: 4, title: "T5", authors: "Raffel"),
        ]
        let controller = ChatSessionController(
            provider: provider,
            transcript: sink,
            reference: ChatReference(id: 1, title: "Current", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            mentionSearch: { query, limit in
                XCTAssertEqual(query, "bert")
                XCTAssertEqual(limit, 3)
                return candidates
            }
        )

        let results = await controller.searchMentionableReferences("  bert  ", limit: 2)
        XCTAssertEqual(results.map(\.id), [2, 3])
    }

    func testSendKeepsVisibleMentionAndAddsProviderOnlyReferenceContext() async throws {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)
        let bert = ChatReference(
            id: 42,
            title: "BERT",
            authors: "Devlin et al."
        )

        controller.send(
            "Compare @BERT with this paper",
            mentionedReferences: [PaperMentionSelection(reference: bert, range: 8..<13)]
        )
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        let request = try XCTUnwrap(provider.lastRequest)
        XCTAssertTrue(request.prompt.contains(#""id":42"#))
        XCTAssertTrue(request.prompt.contains("mentionedReferences"))

        provider.finishStream()
        await task?.value
        let visible = try XCTUnwrap(sink.calls.compactMap {
            if case .addUserMessage(let text) = $0 { return text }
            return nil
        }.first)
        XCTAssertEqual(visible, "Compare @BERT with this paper")
        XCTAssertFalse(visible.contains("mentionedReferences"))
    }

    func testSendOmitsContextForMentionWhoseTokenWasDeleted() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let bert = ChatReference(id: 42, title: "BERT", authors: "Devlin et al.")

        controller.send(
            "Compare the papers",
            mentionedReferences: [PaperMentionSelection(reference: bert, range: 8..<13)]
        )
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        XCTAssertFalse(provider.lastRequest?.prompt.contains("mentionedReferences") == true)
        provider.finishStream()
        await task?.value
    }

    func testSendValidatesRepeatedTitleMentionsBeforeTrimmingLeadingWhitespace() async throws {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let first = ChatReference(id: 41, title: "Same", authors: "First")
        let second = ChatReference(id: 42, title: "Same", authors: "Second")
        let raw = "  @Same vs @Same"

        controller.send(raw, mentionedReferences: [
            PaperMentionSelection(reference: first, range: 2..<7),
            PaperMentionSelection(reference: second, range: 11..<16),
        ])
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        let prompt = try XCTUnwrap(provider.lastRequest?.prompt)
        XCTAssertTrue(prompt.contains(#""id":41"#))
        XCTAssertTrue(prompt.contains(#""id":42"#))
        XCTAssertTrue(prompt.hasPrefix("@Same vs @Same"))
        provider.finishStream()
        await task?.value
    }

    /// A fresh Codex controller with the given model/effort seed and no catalog —
    /// tests that need a catalog call `setCatalog` on the returned provider first.
    private func makeCodexControllerRaw(
        modelOverride: String?, effortOverride: String?
    ) -> (ChatSessionController, MockAgentProvider) {
        let codex = MockAgentProvider(
            kind: .codex, availability: .installed(version: "t", path: "/fake/codex"))
        let controller = ChatSessionController(
            provider: codex, transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            webAccess: true, modelOverride: modelOverride, effortOverride: effortOverride,
            autoApprove: false, codexSandbox: .readOnly)
        return (controller, codex)
    }

    // MARK: Event mapping (direct)

    func testSessionStartedCapturesAndRotatesID() {
        let controller = makeController(provider: MockAgentProvider(), sink: SpyTranscriptSink())
        let g = controller.generation
        controller.handle(.sessionStarted(sessionID: "s1"), gen: g)
        XCTAssertEqual(controller.liveSessionID, "s1")
        controller.handle(.sessionStarted(sessionID: "s2"), gen: g)
        XCTAssertEqual(controller.liveSessionID, "s2", "the id rotates and the latest wins (D5)")
    }

    func testDeltasAndCompletionDriveRenderer() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        let g = controller.generation
        controller.handle(.assistantDelta(text: "He"), gen: g)
        controller.handle(.assistantDelta(text: "llo"), gen: g)
        controller.handle(.assistantMessageCompleted(text: "Hello"), gen: g)
        XCTAssertEqual(sink.calls, [.appendDelta("He"), .appendDelta("llo"), .commitAssistantMessage("Hello")])
    }

    func testStaleEventsAreDroppedByGeneration() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        // An event tagged with an old generation is ignored.
        controller.handle(.assistantDelta(text: "stale"), gen: controller.generation - 1)
        XCTAssertTrue(sink.calls.isEmpty)
    }

    func testToolChipEmittedOnceOnCompletionWithRememberedDetail() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        let g = controller.generation
        controller.handle(.toolUseStarted(name: "rubien_pdf_text", detail: "pages 1-3"), gen: g)
        XCTAssertTrue(sink.calls.isEmpty, "no chip on start — it waits for the terminal event")
        controller.handle(.toolUseCompleted(name: "rubien_pdf_text"), gen: g)
        XCTAssertEqual(sink.calls, [.addToolChip("rubien_pdf_text", "pages 1-3", .completed)])
    }

    func testConcurrentSameNameToolChipsMatchFIFO() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        let g = controller.generation
        controller.handle(.toolUseStarted(name: "rubien_pdf_text", detail: "pages 1-3"), gen: g)
        controller.handle(.toolUseStarted(name: "rubien_pdf_text", detail: "pages 8-9"), gen: g)
        controller.handle(.toolUseCompleted(name: "rubien_pdf_text"), gen: g)
        controller.handle(.toolUseCompleted(name: "rubien_pdf_text"), gen: g)
        XCTAssertEqual(sink.calls, [
            .addToolChip("rubien_pdf_text", "pages 1-3", .completed),
            .addToolChip("rubien_pdf_text", "pages 8-9", .completed),
        ])
    }

    func testToolDeniedEmitsDeniedChip() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        controller.handle(.toolDenied(name: "Write", reason: "blocked by sandbox"), gen: controller.generation)
        XCTAssertEqual(sink.calls, [.addToolChip("Write", "blocked by sandbox", .denied)])
    }

    func testApprovalRequestedSetsPendingAndRespondForwardsAndClears() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        controller.handle(.approvalRequested(id: "req-1", toolName: "Write", summary: "note.txt"), gen: controller.generation)
        let pending = try? XCTUnwrap(controller.pendingApproval)
        XCTAssertEqual(pending, .init(id: "req-1", toolName: "Write", summary: "note.txt"))

        controller.respond(to: pending!, .allowOnce)
        XCTAssertEqual(provider.approvals.map(\.0), ["req-1"])
        XCTAssertEqual(provider.approvals.first?.1, .allowOnce)
        XCTAssertNil(controller.pendingApproval)
    }

    func testStaleApprovalResponseIsNotForwarded() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let g = controller.generation
        controller.handle(.approvalRequested(id: "rA", toolName: "Write", summary: "a"), gen: g)
        let approvalA = controller.pendingApproval!

        controller.respond(to: approvalA, .allowOnce)
        XCTAssertEqual(provider.approvals.map(\.0), ["rA"])

        // Responding again to the SAME (already-answered, no-longer-queued) approval
        // — e.g. a double-click racing the state change — must be dropped.
        controller.respond(to: approvalA, .deny)
        XCTAssertEqual(provider.approvals.count, 1, "an already-answered approval must not be re-forwarded")
    }

    func testParallelApprovalsQueueInOrderAndSurfaceSequentially() {
        // The single-slot regression: two parallel prompting tools each raise a
        // request; the second must QUEUE behind the first, not overwrite it (an
        // overwritten request is never answered → claude blocks forever).
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let g = controller.generation
        controller.handle(.approvalRequested(id: "rA", toolName: "Write", summary: "a"), gen: g)
        controller.handle(.approvalRequested(id: "rB", toolName: "Bash", summary: "b"), gen: g)

        XCTAssertEqual(controller.pendingApprovals.map(\.id), ["rA", "rB"], "both queued, arrival order")
        XCTAssertEqual(controller.pendingApproval?.id, "rA", "the card shows the head")

        controller.respond(to: controller.pendingApproval!, .allowOnce)
        XCTAssertEqual(controller.pendingApproval?.id, "rB", "answering the head surfaces the next")

        controller.respond(to: controller.pendingApproval!, .deny)
        XCTAssertTrue(controller.pendingApprovals.isEmpty)
        XCTAssertEqual(provider.approvals.map(\.0), ["rA", "rB"], "every request got exactly one answer")
    }

    func testTurnEndClearsUnansweredQueuedApprovals() async {
        // The stream ending (turn done/killed) invalidates the queued requests —
        // their process is gone, so they're dropped, not answered.
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        await runTurn(controller, provider: provider, send: "go", events: [
            .approvalRequested(id: "w1", toolName: "Write", summary: "a"),
            .approvalRequested(id: "w2", toolName: "Write", summary: "b"),
        ])
        XCTAssertTrue(controller.pendingApprovals.isEmpty, "finalize clears the queue")
        XCTAssertTrue(provider.approvals.isEmpty, "dropped, not answered")
    }

    func testNewConversationClearsQueuedApprovals() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let g = controller.generation
        controller.handle(.approvalRequested(id: "w1", toolName: "Write", summary: "a"), gen: g)
        controller.handle(.approvalRequested(id: "b1", toolName: "Bash", summary: "b"), gen: g)
        controller.newConversation()
        XCTAssertTrue(controller.pendingApprovals.isEmpty)
    }

    func testAllowForConversationSweepsQueuedRequestsForTheSameTool() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let g = controller.generation
        controller.handle(.approvalRequested(id: "w1", toolName: "Write", summary: "a.md"), gen: g)
        controller.handle(.approvalRequested(id: "w2", toolName: "Write", summary: "b.md"), gen: g)
        controller.handle(.approvalRequested(id: "b1", toolName: "Bash", summary: "ls"), gen: g)

        // Granting Write for the conversation answers the queued Write too…
        controller.respond(to: controller.pendingApproval!, .allowForConversation)
        XCTAssertEqual(provider.approvals.map(\.0), ["w1", "w2"])
        XCTAssertTrue(provider.approvals.allSatisfy { $0.1 == .allowForConversation })
        // …but the different tool still prompts.
        XCTAssertEqual(controller.pendingApproval?.id, "b1", "a different tool is NOT swept")
    }

    func testAutoApproveAcceptsWithoutShowingACard() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        controller.autoApprove = true

        controller.handle(.approvalRequested(id: "rX", toolName: "Write", summary: "note.txt"), gen: controller.generation)

        XCTAssertNil(controller.pendingApproval, "auto mode never shows an approval card")
        XCTAssertEqual(provider.approvals.map(\.0), ["rX"])
        XCTAssertEqual(provider.approvals.first?.1, .allowForConversation)
    }

    func testProviderNoticeIsRendered() {
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: MockAgentProvider(), sink: sink)
        controller.handle(.providerNotice("Rate limit approaching."), gen: controller.generation)
        XCTAssertEqual(sink.notices, ["Rate limit approaching."])
    }

    // MARK: Turn flow (streamed)

    func testSendBuildsRequestAndDrivesAHappyTurn() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        await runTurn(controller, provider: provider, send: "hello", events: [
            .sessionStarted(sessionID: "s1"),
            .assistantDelta(text: "Hi"),
            .assistantMessageCompleted(text: "Hi"),
            .turnCompleted(usage: nil),
        ])

        XCTAssertEqual(sink.calls.first, .addUserMessage("hello"))
        XCTAssertTrue(sink.calls.contains(.appendDelta("Hi")))
        XCTAssertTrue(sink.calls.contains(.commitAssistantMessage("Hi")))
        XCTAssertFalse(controller.isResponding)
        XCTAssertNil(controller.statusText)
        XCTAssertEqual(controller.liveSessionID, "s1")

        let request = provider.lastRequest
        XCTAssertEqual(request?.prompt, "hello")
        XCTAssertNil(request?.resumeSessionID, "first turn is a new conversation")
        XCTAssertNotNil(request?.seed, "first turn carries the reference seed")
        XCTAssertEqual(request?.webAccess, true)
    }

    func testToolChipsRenderBeforeTheAnswerWhenToolsRunFirst() async {
        // The reader bug: claude ran its document tools BEFORE the first text,
        // but an eagerly pre-opened bubble pinned the answer ABOVE the chips.
        // Chronological order in the sink calls is the contract now.
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        await runTurn(controller, provider: provider, send: "summarize", events: [
            .toolUseStarted(name: "mcp__rubien__rubien_get", detail: nil),
            .toolUseCompleted(name: "mcp__rubien__rubien_get"),
            .assistantDelta(text: "The paper"),
            .assistantMessageCompleted(text: "The paper…"),
            .turnCompleted(usage: nil),
        ])

        let chipIndex = sink.calls.firstIndex { if case .addToolChip = $0 { return true }; return false }
        let deltaIndex = sink.calls.firstIndex { if case .appendDelta = $0 { return true }; return false }
        guard let chipIndex, let deltaIndex else {
            return XCTFail("expected both a chip and a delta: \(sink.calls)")
        }
        XCTAssertLessThan(chipIndex, deltaIndex, "the chip precedes the answer that used it")
    }

    func testInstructionsAreIncludedOnEveryTurnAndSessionIDIsRecapturedForResume() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        await runTurn(controller, provider: provider, send: "q1", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])
        await runTurn(controller, provider: provider, send: "q2", events: [.sessionStarted(sessionID: "s2"), .turnCompleted(usage: nil)])

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertNotNil(provider.requests[0].seed)
        XCTAssertNil(provider.requests[0].resumeSessionID)
        XCTAssertEqual(
            provider.requests[1].seed,
            provider.requests[0].seed,
            "Claude starts a fresh CLI process for each resumed turn, so Rubien instructions must be re-applied")
        XCTAssertEqual(provider.requests[1].resumeSessionID, "s1", "resume targets the id captured last turn")
    }

    func testWebAccessTogglePropagatesToRequest() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink(), webAccess: true)
        controller.webAccess = false
        await runTurn(controller, provider: provider, send: "q", events: [.turnCompleted(usage: nil)])
        XCTAssertEqual(provider.lastRequest?.webAccess, false)
    }

    func testUserToolsPosturePropagatesToRequest() async {
        let provider = MockAgentProvider()
        let controller = makeController(
            provider: provider, sink: SpyTranscriptSink(), loadUserTools: true)

        await runTurn(controller, provider: provider, send: "q", events: [.turnCompleted(usage: nil)])

        XCTAssertEqual(provider.lastRequest?.loadUserTools, true)
    }

    func testModelAndEffortSelectionPropagateToRequest() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        // The sidebar always shows/uses a concrete model+effort (defaults).
        await runTurn(controller, provider: provider, send: "q0", events: [.turnCompleted(usage: nil)])
        XCTAssertEqual(provider.lastRequest?.modelOverride, "opus")
        XCTAssertEqual(provider.lastRequest?.effortOverride, "high")

        // A picker change applies to the next turn.
        controller.modelOverride = "sonnet"
        controller.effortOverride = "medium"
        await runTurn(controller, provider: provider, send: "q", events: [.turnCompleted(usage: nil)])
        XCTAssertEqual(provider.lastRequest?.modelOverride, "sonnet")
        XCTAssertEqual(provider.lastRequest?.effortOverride, "medium")

        // nil (programmatic — no UI path) omits both flags.
        controller.modelOverride = nil
        controller.effortOverride = nil
        await runTurn(controller, provider: provider, send: "q2", events: [.turnCompleted(usage: nil)])
        XCTAssertNil(provider.lastRequest?.modelOverride)
        XCTAssertNil(provider.lastRequest?.effortOverride)
    }

    func testStageSelectionStagesTextAndBumpsFocusRequestEachTime() async {
        let controller = makeController(provider: MockAgentProvider(), sink: SpyTranscriptSink())
        XCTAssertNil(controller.stagedSelection)
        let start = controller.composerFocusRequest

        controller.stageSelection("first passage")
        XCTAssertEqual(controller.stagedSelection?.text, "first passage")
        XCTAssertNil(controller.stagedSelection?.pageNumber, "a web selection carries no page")
        XCTAssertEqual(controller.composerFocusRequest, start + 1)

        // Re-Asking the identical passage still bumps the token (equality-independent
        // focus) even though `stagedSelection` is unchanged.
        controller.stageSelection("first passage")
        XCTAssertEqual(controller.stagedSelection?.text, "first passage")
        XCTAssertEqual(controller.composerFocusRequest, start + 2)

        // A PDF selection carries its 1-based page number (§5.4).
        controller.stageSelection("figure caption", pageNumber: 7)
        XCTAssertEqual(controller.stagedSelection?.pageNumber, 7)
    }

    func testAutoApproveInitParamSeedsTheProperty() {
        // Settings ▸ Assistant seeds a new conversation's approval mode via this param.
        let auto = ChatSessionController(
            provider: MockAgentProvider(), transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(), autoApprove: true)
        XCTAssertTrue(auto.autoApprove)

        let ask = ChatSessionController(
            provider: MockAgentProvider(), transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate())
        XCTAssertFalse(ask.autoApprove, "defaults to Ask")
    }

    func testNewConversationAdoptsLatestSettingsDefaults() {
        // A reader stays open while the user changes Settings ▸ Assistant; "New
        // conversation" should adopt the new defaults (the reader can't be reopened
        // to pick them up because window reuse keeps the same session).
        var current = AssistantConversationDefaults(
            model: "opus", effort: "high", webAccess: true, autoApprove: false,
            loadUserTools: false)
        let controller = ChatSessionController(
            provider: MockAgentProvider(), transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            webAccess: current.webAccess, modelOverride: current.model,
            effortOverride: current.effort, autoApprove: current.autoApprove,
            defaultsProvider: { _, _ in current })

        current = AssistantConversationDefaults(
            model: "sonnet", effort: "medium", webAccess: false, autoApprove: true,
            loadUserTools: true)
        controller.newConversation()

        XCTAssertEqual(controller.modelOverride, "sonnet")
        XCTAssertEqual(controller.effortOverride, "medium")
        XCTAssertFalse(controller.webAccess)
        XCTAssertTrue(controller.autoApprove)
        XCTAssertTrue(controller.loadUserTools)
    }

    func testNewConversationAdoptsLatestSurfacePromptOverride() async throws {
        var current = AssistantConversationDefaults(
            model: "opus", effort: "high", webAccess: true, autoApprove: false,
            promptOverride: "Use the original reading prompt for {{reference}}.")
        let provider = MockAgentProvider()
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            promptOverride: current.promptOverride,
            defaultsProvider: { _, _ in current },
            initialAvailability: .installed(version: "test", path: "/fake/claude"))

        current.promptOverride = "Use the updated reading prompt for {{reference}}."
        controller.newConversation()
        await runTurn(
            controller,
            provider: provider,
            send: "hello",
            events: [.turnCompleted(usage: nil)])

        let seed = try XCTUnwrap(provider.lastRequest?.seed)
        XCTAssertTrue(seed.contains("Use the updated reading prompt for reference ID 1"))
        XCTAssertFalse(seed.contains("Use the original reading prompt"))
        XCTAssertTrue(seed.contains("reference ID 1"), "the reader placeholder is rendered")
    }

    // MARK: Provider switch (Phase 3b-3)

    /// Switching the backend is a hard cut: it shuts down the outgoing runtime,
    /// builds the new one from the factory, starts a fresh conversation, and adopts
    /// the NEW backend's model/effort/sandbox defaults (Claude/Codex slugs differ).
    func testSwitchProviderTearsDownOldRuntimeAndAdoptsNewBackendDefaults() async {
        let savedProvider = UserDefaults.standard.object(forKey: RubienPreferences.assistantProviderKey)
        defer {
            if let savedProvider {
                UserDefaults.standard.set(savedProvider, forKey: RubienPreferences.assistantProviderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RubienPreferences.assistantProviderKey)
            }
        }
        RubienPreferences.assistantProvider = .claude

        let claude = MockAgentProvider(kind: .claude)
        let codex = MockAgentProvider(kind: .codex)
        let factory: (AgentProviderKind) -> any AgentProvider = { $0 == .claude ? claude : codex }
        let defaults: (AgentProviderKind, AssistantConversationContext) -> AssistantConversationDefaults = { kind, _ in
            switch kind {
            case .claude:
                return AssistantConversationDefaults(model: "opus", effort: "high", webAccess: true, autoApprove: false)
            case .codex:
                return AssistantConversationDefaults(model: "gpt-5.5", effort: "medium", webAccess: false,
                                                     autoApprove: true, loadUserTools: true,
                                                     codexSandbox: .workspaceWrite,
                                                     promptOverride: "Use the switched-provider prompt.")
            case .antigravity:
                XCTFail("Antigravity is not used in this test")
                return AssistantConversationDefaults(model: nil, effort: nil, webAccess: true, autoApprove: false)
            }
        }
        let controller = ChatSessionController(
            provider: claude, transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            webAccess: true, modelOverride: "opus", effortOverride: "high",
            autoApprove: false, codexSandbox: .readOnly,
            providerFactory: factory, defaultsProvider: defaults)
        XCTAssertEqual(controller.providerKind, .claude)
        let genBefore = controller.generation

        controller.switchProvider(to: .codex)

        XCTAssertEqual(controller.providerKind, .codex)
        XCTAssertEqual(RubienPreferences.assistantProvider, .codex)
        XCTAssertEqual(controller.modelOverride, "gpt-5.5")
        XCTAssertEqual(controller.effortOverride, "medium")
        XCTAssertFalse(controller.webAccess)
        XCTAssertTrue(controller.autoApprove)
        XCTAssertTrue(controller.loadUserTools)
        XCTAssertEqual(controller.codexSandbox, .workspaceWrite)
        XCTAssertEqual(claude.cancelCount, 1, "the outgoing runtime is shut down (shutdown → cancel)")
        XCTAssertGreaterThan(controller.generation, genBefore, "a fresh conversation started")
        // A turn now sends to the NEW provider, carrying the new backend's sandbox.
        await waitUntil { controller.canSendWithCurrentAvailability }
        XCTAssertTrue(controller.canSendWithCurrentAvailability)
        controller.send("hi")
        await codex.waitUntilStreaming()
        XCTAssertEqual(codex.requests.count, 1)
        XCTAssertEqual(codex.lastRequest?.loadUserTools, true)
        XCTAssertEqual(codex.lastRequest?.codexSandbox, .workspaceWrite)
        XCTAssertTrue(
            codex.lastRequest?.seed?.contains("Use the switched-provider prompt.") == true)
        XCTAssertTrue(claude.requests.isEmpty, "the old provider gets no turns")
        codex.finishStream()
        await controller.turnTask?.value
    }

    /// Switching to the already-active backend does nothing (no teardown, no rebuild).
    func testSwitchProviderToSameKindIsNoOp() {
        let savedProvider = UserDefaults.standard.object(forKey: RubienPreferences.assistantProviderKey)
        defer {
            if let savedProvider {
                UserDefaults.standard.set(savedProvider, forKey: RubienPreferences.assistantProviderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RubienPreferences.assistantProviderKey)
            }
        }
        RubienPreferences.assistantProvider = .codex

        let claude = MockAgentProvider(kind: .claude)
        var built: [AgentProviderKind] = []
        let factory: (AgentProviderKind) -> any AgentProvider = { built.append($0); return claude }
        let controller = ChatSessionController(
            provider: claude, transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            providerFactory: factory)

        controller.switchProvider(to: .claude)

        XCTAssertTrue(built.isEmpty, "the factory is not invoked for a same-kind switch")
        XCTAssertEqual(claude.cancelCount, 0, "the live runtime is not torn down")
        XCTAssertEqual(controller.providerKind, .claude)
        XCTAssertEqual(RubienPreferences.assistantProvider, .codex, "same-kind no-op must not rewrite the remembered default")
    }

    /// Without a factory (tests / DEBUG harness) the backend can't be switched.
    func testSwitchProviderWithoutFactoryIsNoOp() {
        let claude = MockAgentProvider(kind: .claude)
        let controller = makeController(provider: claude, sink: SpyTranscriptSink())

        controller.switchProvider(to: .codex)

        XCTAssertEqual(controller.providerKind, .claude)
        XCTAssertEqual(claude.cancelCount, 0)
    }

    func testResumePointsNextTurnAtSessionAndReappliesInstructions() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(
            provider: provider, sink: sink, loadUserTools: true)
        let summary = AgentSessionSummary(id: "sess-123", preview: "Prior chat", date: Date(timeIntervalSince1970: 0))

        controller.resume(summary)
        await controller.resumeTask?.value
        XCTAssertEqual(controller.liveSessionID, "sess-123")
        XCTAssertTrue(controller.hasMessages, "resume shows the transcript, not the start page")
        // The mock has no readable store (empty transcript) → the preview notice
        // fallback still orients the user.
        XCTAssertTrue(
            sink.calls.contains { if case .addNotice(let md) = $0 { return md.contains("Prior chat") } else { return false } },
            "a notice with the preview orients the user when the store is unreadable")

        // Claude does not persist --append-system-prompt in its session, so the next
        // turn resumes the id and re-applies Rubien's instructions to the new process.
        await runTurn(controller, provider: provider, send: "continue", events: [.turnCompleted(usage: nil)])
        XCTAssertEqual(provider.lastRequest?.resumeSessionID, "sess-123")
        XCTAssertTrue(provider.lastRequest?.seed?.contains("Use LaTeX for mathematical notation") == true)
        XCTAssertTrue(provider.lastRequest?.seed?.contains("rubien_present_document_cards") == true)
        XCTAssertEqual(provider.lastRequest?.loadUserTools, true,
                       "History uses the pane's current tool posture; providers do not store this Rubien setting")
    }

    func testHistoryResumeUsesPromptOverrideForTheAdoptedSurface() async throws {
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Rubien-attribution-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = AssistantSessionAttributionStore(fileURL: storeURL)
        await store.record(
            sessionID: "reader-history",
            provider: .claude,
            workspaceURL: workspace,
            conversationId: UUID(),
            context: .reference(ChatReference(id: 9, title: "Paper", authors: "Author")))

        let provider = MockAgentProvider()
        let defaults: (AgentProviderKind, AssistantConversationContext) -> AssistantConversationDefaults = { _, context in
            let prompt: String
            switch context {
            case .library, .unclassifiedResume:
                prompt = "LIBRARY PROMPT"
            case .reference, .attachment:
                prompt = "READER PROMPT for {{reference}}"
            }
            return AssistantConversationDefaults(
                model: "opus", effort: "high", webAccess: true,
                autoApprove: false, promptOverride: prompt)
        }
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            promptOverride: "LIBRARY PROMPT",
            defaultsProvider: defaults,
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            attributionStore: store)

        controller.resume(AgentSessionSummary(
            id: "reader-history", preview: "Reader conversation", date: Date()))
        await waitUntil { controller.liveSessionID == "reader-history" }
        await runTurn(
            controller,
            provider: provider,
            send: "continue",
            events: [.turnCompleted(usage: nil)])

        let seed = try XCTUnwrap(provider.lastRequest?.seed)
        XCTAssertTrue(seed.contains("READER PROMPT for reference ID 9"))
        XCTAssertFalse(seed.contains("LIBRARY PROMPT"))
    }

    func testResumeRestoresTheConversationTranscript() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)
        let history = [
            ChatRenderMessage(role: .user, body: "What is attention?", seq: 0),
            ChatRenderMessage(role: .tool, body: #"{"name":"rubien_get","status":"completed"}"#, seq: 1),
            ChatRenderMessage(role: .assistant, body: "A weighted sum.", seq: 2),
        ]
        provider.setTranscript(history, for: "sess-777")

        controller.resume(AgentSessionSummary(id: "sess-777", preview: "What is attention?", date: Date(timeIntervalSince1970: 0)))
        await controller.resumeTask?.value

        // The pane is re-rendered from the restored rows — content, not a notice.
        guard case .loadTranscript(let msgs)? = sink.calls.last else {
            return XCTFail("expected a transcript load: \(sink.calls)")
        }
        XCTAssertEqual(msgs.map(\.role), [.user, .tool, .assistant])
        XCTAssertEqual(msgs.map(\.body), history.map(\.body))
        XCTAssertFalse(sink.calls.contains { if case .addNotice = $0 { return true }; return false },
                       "no notice when the real content is restored")

        // The restored rows seed the render log, so a pane toggle replays them.
        sink.calls.removeAll()
        controller.replayTranscript()
        guard case .loadTranscript(let replayed)? = sink.calls.last else {
            return XCTFail("expected replay: \(sink.calls)")
        }
        XCTAssertEqual(replayed.map(\.body), history.map(\.body))
    }

    func testSearchSessionsForwardsToTheProviderWithTheWorkspace() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let hit = AgentSessionSummary(
            id: "s1", preview: "Q", date: Date(timeIntervalSince1970: 0), matchSnippet: "…the match…")
        provider.setSearchResults([hit])

        let results = await controller.searchSessions("attention")
        XCTAssertEqual(results, [hit])
        XCTAssertEqual(provider.searches.map(\.query), ["attention"])
        XCTAssertEqual(provider.searches.map(\.limit), [25])
    }

    func testHistoryScopingPassesTheConversationsReferenceID() async {
        // "This document" scope → the provider gets THIS conversation's reference
        // id (makeController seeds id 1); unscoped → nil. Both listing and search.
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        _ = await controller.listRecentSessions(scopedToReference: true)
        _ = await controller.listRecentSessions()
        XCTAssertEqual(provider.recentsCalls.map(\.referenceID), [1, nil])

        _ = await controller.searchSessions("q", scopedToReference: true)
        _ = await controller.searchSessions("q")
        XCTAssertEqual(provider.searches.map(\.referenceID), [1, nil])
    }

    func testHomeHistoryTimeoutReturnsPartialRowsWithoutProgressiveRefetch() async throws {
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Rubien-attribution-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = AssistantSessionAttributionStore(fileURL: storeURL)
        let summary = AgentSessionSummary(
            id: "partial-home", preview: "Partial result", date: Date())
        await store.record(
            sessionID: summary.id,
            provider: .claude,
            workspaceURL: workspace,
            conversationId: UUID(),
            context: .library)
        let provider = MockAgentProvider()
        provider.setRecentResult(AgentSessionQueryResult(
            sessions: [summary], didTimeOut: true))
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            attributionStore: store)

        let result = await controller.loadRecentSessions(limit: 25)

        XCTAssertTrue(result.didTimeOut)
        XCTAssertEqual(result.sessions, [summary])
        XCTAssertEqual(provider.recentsCalls.map(\.limit), [50],
            "a timeout must stop Home's 50→500 progressive widening")
    }

    func testHomeHistoryProgressiveFetchesShareOneDeadline() async throws {
        let workspace = URL(fileURLWithPath: "/tmp/ws")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Rubien-attribution-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let provider = MockAgentProvider()
        provider.setRecentResult(.completed((0..<50).map {
            AgentSessionSummary(
                id: "foreign-\($0)", preview: "Foreign", date: Date())
        }))
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: workspace,
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            attributionStore: AssistantSessionAttributionStore(fileURL: storeURL))

        _ = await controller.loadRecentSessions(limit: 25)

        XCTAssertEqual(provider.recentsCalls.map(\.limit), [50, 100])
        let deadlines = provider.recentsCalls.compactMap(\.deadline)
        XCTAssertEqual(deadlines.count, 2)
        XCTAssertEqual(deadlines[0], deadlines[1],
            "widening rounds must consume one UI deadline, not restart it")
    }

    func testQuickSendAfterResumeStillPrependsTheRestoredHistory() async {
        // The race codex flagged: a follow-up send bumps `generation` before the
        // restore lands — the history must still prepend (same conversation),
        // keyed on `conversationEpoch`, not `generation`.
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)
        let history = [
            ChatRenderMessage(role: .user, body: "Old question", seq: 0),
            ChatRenderMessage(role: .assistant, body: "Old answer", seq: 1),
        ]
        provider.setTranscript(history, for: "sess-9")
        provider.holdTranscripts()

        controller.resume(AgentSessionSummary(id: "sess-9", preview: "Old question", date: Date(timeIntervalSince1970: 0)))
        controller.send("follow-up")
        await provider.waitUntilStreaming()  // the send's user row is rendered

        provider.releaseTranscripts()
        await controller.resumeTask?.value

        guard case .loadTranscript(let msgs)? = sink.calls.last else {
            return XCTFail("expected the merged transcript load: \(sink.calls)")
        }
        XCTAssertEqual(msgs.map(\.body), ["Old question", "Old answer", "follow-up"],
                       "history prepends the quick send's user row")

        // The still-streaming turn completes into the merged transcript.
        provider.emit(.assistantMessageCompleted(text: "Continued"))
        provider.finishStream()
        await controller.turnTask?.value
        XCTAssertTrue(sink.calls.contains(.commitAssistantMessage("Continued")))
    }

    func testRestoreIsDroppedWhenANewConversationSupersedesIt() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)
        provider.setTranscript([ChatRenderMessage(role: .user, body: "Old", seq: 0)], for: "sess-9")
        provider.holdTranscripts()

        controller.resume(AgentSessionSummary(id: "sess-9", preview: "Old", date: Date(timeIntervalSince1970: 0)))
        controller.newConversation()  // supersedes the pending restore
        sink.calls.removeAll()
        provider.releaseTranscripts()
        await controller.resumeTask?.value

        XCTAssertTrue(sink.calls.isEmpty, "a superseded restore renders nothing: \(sink.calls)")
        XCTAssertFalse(controller.hasMessages)
    }

    func testNewConversationKeepsLiveValuesWithoutADefaultsProvider() {
        let controller = ChatSessionController(
            provider: MockAgentProvider(), transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            modelOverride: "sonnet")
        controller.modelOverride = "fable"  // a per-conversation override
        controller.newConversation()
        XCTAssertEqual(controller.modelOverride, "fable", "no provider ⇒ keep the live values")
    }

    func testSilentReadToolClassification() {
        XCTAssertTrue(ChatSessionController.isSilentReadTool("mcp__rubien__rubien_get_reference"))
        XCTAssertTrue(ChatSessionController.isSilentReadTool("rubien/rubien_get_pdf_info"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("mcp__rubien__rubien_update_reference"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("mcp__rubien__rubien_create_scheduled_job"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("mcp__rubien__rubien_future_write"))
        XCTAssertTrue(ChatSessionController.isUnknownRubienTool("mcp__rubien__rubien_future_write"))
        XCTAssertFalse(ChatSessionController.isUnknownRubienTool("mcp__rubien__rubien_update_reference"))
        XCTAssertFalse(ChatSessionController.isUnknownRubienTool("mcp__rubien__rubien_create_scheduled_job"))
        XCTAssertTrue(ChatSessionController.isSilentReadTool("ToolSearch"))
        XCTAssertTrue(ChatSessionController.isSilentReadTool("Read"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("Write"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("Edit"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("Bash"))
        XCTAssertFalse(ChatSessionController.isSilentReadTool("mcp__other__thing"),
                       "other MCP servers are not auto-silent")
    }

    func testEveryCanonicalRubienToolUsesExactAccessClassification() {
        for name in RubienMCPToolPolicy.readToolNames {
            let qualified = "mcp__rubien__\(name)"
            XCTAssertTrue(ChatSessionController.isSilentReadTool(qualified), name)
            XCTAssertFalse(ChatSessionController.isUnknownRubienTool(qualified), name)
        }
        for name in RubienMCPToolPolicy.writeToolNames {
            let qualified = "mcp__rubien__\(name)"
            XCTAssertFalse(ChatSessionController.isSilentReadTool(qualified), name)
            XCTAssertFalse(ChatSessionController.isUnknownRubienTool(qualified), name)
        }
    }

    func testAskModeAutoApprovesReadsButStillPromptsForWrites() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let g = controller.generation  // Ask mode (autoApprove defaults false)

        // A read-only content-channel tool auto-runs — no card, even in Ask.
        controller.handle(.approvalRequested(id: "r1", toolName: "mcp__rubien__rubien_get_reference", summary: ""), gen: g)
        XCTAssertNil(controller.pendingApproval, "reads must not prompt in Ask mode")
        XCTAssertEqual(provider.approvals.map(\.0), ["r1"], "the read was auto-answered")

        // A known Rubien write prompts through the same native card.
        controller.handle(.approvalRequested(id: "w1", toolName: "mcp__rubien__rubien_update_reference", summary: "Update reference 1"), gen: g)
        XCTAssertEqual(controller.pendingApproval?.id, "w1", "Rubien writes show the card in Ask mode")
    }

    func testUnknownRubienToolIsDeniedEvenInAutoMode() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        controller.autoApprove = true

        controller.handle(
            .approvalRequested(id: "unknown-1", toolName: "mcp__rubien__rubien_future_mutation", summary: "future"),
            gen: controller.generation
        )

        XCTAssertNil(controller.pendingApproval)
        XCTAssertEqual(provider.approvals.map(\.0), ["unknown-1"])
        XCTAssertEqual(provider.approvals.first?.1, .deny)
    }

    func testKnownRubienWriteIsAutoApprovedInAutoMode() {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        controller.autoApprove = true

        controller.handle(
            .approvalRequested(id: "write-1", toolName: "rubien/rubien_update_reference", summary: "Update reference 1"),
            gen: controller.generation
        )

        XCTAssertNil(controller.pendingApproval)
        XCTAssertEqual(provider.approvals.map(\.0), ["write-1"])
        XCTAssertEqual(provider.approvals.first?.1, .allowForConversation)
    }

    func testAppPrivateSchedulingWriteUsesNormalApprovalModes() {
        let askProvider = MockAgentProvider()
        let askController = makeController(provider: askProvider, sink: SpyTranscriptSink())

        askController.handle(
            .approvalRequested(
                id: "schedule-ask",
                toolName: "mcp__rubien__rubien_create_scheduled_job",
                summary: "Create Morning papers at 08:00"
            ),
            gen: askController.generation
        )

        XCTAssertEqual(askController.pendingApproval?.id, "schedule-ask")
        XCTAssertTrue(askProvider.approvals.isEmpty)

        let autoProvider = MockAgentProvider()
        let autoController = makeController(provider: autoProvider, sink: SpyTranscriptSink())
        autoController.autoApprove = true
        autoController.handle(
            .approvalRequested(
                id: "schedule-auto",
                toolName: "rubien/rubien_create_scheduled_job",
                summary: "Create Morning papers at 08:00"
            ),
            gen: autoController.generation
        )

        XCTAssertNil(autoController.pendingApproval)
        XCTAssertEqual(autoProvider.approvals.map(\.0), ["schedule-auto"])
        XCTAssertEqual(autoProvider.approvals.first?.1, .allowForConversation)
    }

    func testStagedSelectionIsQuotedIntoTheMessageThenCleared() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)
        controller.stagedSelection = .init(text: "the scaled dot-product attention")

        await runTurn(controller, provider: provider, send: "explain this", events: [.turnCompleted(usage: nil)])

        let prompt = provider.lastRequest?.prompt ?? ""
        XCTAssertTrue(prompt.contains("> the scaled dot-product attention"))
        XCTAssertTrue(prompt.contains("explain this"))
        XCTAssertFalse(prompt.contains("(p. "), "no page label without a page number")
        XCTAssertNil(controller.stagedSelection, "the staged selection is consumed by the send")
    }

    func testPDFStagedSelectionCarriesItsPageLabelIntoTheQuote() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        controller.stageSelection("multi-head attention", pageNumber: 4)

        await runTurn(controller, provider: provider, send: "what is this?", events: [.turnCompleted(usage: nil)])

        let prompt = provider.lastRequest?.prompt ?? ""
        XCTAssertTrue(prompt.contains("> multi-head attention"), "the passage is quoted")
        XCTAssertTrue(prompt.contains("> (p. 4)"), "the page label rides inside the blockquote")
    }

    func testBusyInAnotherWindowIsSurfacedWithoutSpawning() async {
        let gate = AssistantTurnGate()
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink, gate: gate)

        // Turn 1 establishes session "s1".
        await runTurn(controller, provider: provider, send: "q1", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])
        XCTAssertEqual(controller.liveSessionID, "s1")

        // Another window holds the resume slot for (claude, s1).
        let held = await gate.tryAcquire(provider: .claude, sessionID: "s1")
        XCTAssertTrue(held)

        // Turn 2 must be refused, and must NOT reach the provider.
        controller.send("q2")
        await controller.turnTask?.value
        XCTAssertTrue(controller.busyElsewhere)
        XCTAssertTrue(sink.notices.contains { $0.lowercased().contains("busy in another window") })
        XCTAssertEqual(provider.requests.count, 1, "the busy turn never spawned a second process")
        XCTAssertFalse(controller.isResponding)
        XCTAssertFalse(sink.calls.contains(.addUserMessage("q2")), "a refused message must not be rendered")
    }

    func testIndependentClaudeConversationsRunConcurrentlyAcrossWindows() async {
        let gate = AssistantTurnGate()
        let firstProvider = MockAgentProvider(kind: .claude)
        let secondProvider = MockAgentProvider(kind: .claude)
        let first = makeController(
            provider: firstProvider,
            sink: SpyTranscriptSink(),
            gate: gate)
        let second = makeController(
            provider: secondProvider,
            sink: SpyTranscriptSink(),
            gate: gate)

        first.send("first")
        second.send("second")
        await firstProvider.waitUntilStreaming()
        await secondProvider.waitUntilStreaming()

        XCTAssertEqual(firstProvider.requests.map(\.prompt), ["first"])
        XCTAssertEqual(secondProvider.requests.map(\.prompt), ["second"])
        XCTAssertFalse(first.busyElsewhere)
        XCTAssertFalse(second.busyElsewhere)

        firstProvider.emit(.turnCompleted(usage: nil))
        secondProvider.emit(.turnCompleted(usage: nil))
        firstProvider.finishStream()
        secondProvider.finishStream()
        await first.turnTask?.value
        await second.turnTask?.value
    }

    func testCommitCallbackRunsOnlyAfterGateAdmission() async {
        let gate = AssistantTurnGate()
        let provider = MockAgentProvider()
        let controller = makeController(
            provider: provider,
            sink: SpyTranscriptSink(),
            gate: gate)

        await runTurn(
            controller,
            provider: provider,
            send: "first",
            events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])

        let held = await gate.tryAcquire(provider: .claude, sessionID: "s1")
        XCTAssertTrue(held)
        var commits = 0
        controller.send("refused") { commits += 1 }
        await controller.turnTask?.value
        XCTAssertEqual(commits, 0, "an attempted but gate-refused turn was never committed")

        await gate.release(provider: .claude, sessionID: "s1")
        controller.send("admitted") { commits += 1 }
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.turnCompleted(usage: nil))
        provider.finishStream()
        await task?.value
        XCTAssertEqual(commits, 1)
    }

    func testRetryAfterPreSessionFailureStartsFreshTurn() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        // First turn errors before any .sessionStarted (e.g. spawn failure).
        struct Boom: Error {}
        controller.send("q1")
        let task1 = controller.turnTask
        await provider.waitUntilStreaming()
        provider.failStream(Boom())
        await task1?.value
        XCTAssertNil(controller.liveSessionID)

        // Without a runtime session id, the retry must remain a fresh turn rather
        // than attempting to resume a session that never existed.
        await runTurn(controller, provider: provider, send: "q1-retry", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])
        XCTAssertEqual(provider.requests.map(\.prompt), ["q1", "q1-retry"])
        XCTAssertNil(provider.requests[1].resumeSessionID)
    }

    func testNewConversationDropsLateEventsFromTheDrainingTurn() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.send("q1")
        let oldTask = controller.turnTask
        await provider.waitUntilStreaming()
        // A rotated session id is in flight when the user starts a fresh conversation.
        provider.emit(.sessionStarted(sessionID: "s-late"))
        controller.newConversation()
        await oldTask?.value

        XCTAssertNil(controller.liveSessionID, "the late rotated id must not leak into the fresh conversation")
        XCTAssertTrue(sink.calls.contains(.reset))
        XCTAssertFalse(controller.isResponding)
    }

    func testGateSlotIsReleasedBeforeTheTurnTaskCompletes() async {
        let gate = AssistantTurnGate()
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink(), gate: gate)

        await runTurn(controller, provider: provider, send: "q1", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])
        // Turn 2 resumes s1 (a keyed acquire) and completes.
        await runTurn(controller, provider: provider, send: "q2", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])

        // Awaiting the turn guaranteed the slot was released — an immediate acquire wins.
        let free = await gate.tryAcquire(provider: .claude, sessionID: "s1")
        XCTAssertTrue(free, "the gate slot must be released before the turn task completes")
    }

    func testStopCancelsTheProviderWhileResponding() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.send("q")
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        XCTAssertTrue(controller.isResponding)

        controller.stop()  // consumer cancellation drives token-scoped provider teardown
        await task?.value

        XCTAssertEqual(provider.streamCancellationCount, 1)
        XCTAssertEqual(provider.cancelCount, 0)
        XCTAssertTrue(sink.notices.contains { $0.contains("Interrupted") })
        XCTAssertFalse(controller.isResponding)
    }

    func testMessagesSentWhileRespondingQueueAndMergeIntoNextTurn() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }

        XCTAssertTrue(controller.canSend(draft: "first follow-up"))
        controller.send("first follow-up")
        controller.send("second follow-up")

        XCTAssertEqual(controller.queuedMessageCount, 2)
        XCTAssertEqual(provider.requests.count, 1, "queued input must not overlap the live provider turn")

        provider.emit(.turnCompleted(usage: nil))
        provider.finishStream()
        await firstTask?.value
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.lastRequest?.prompt, "first follow-up\n\nsecond follow-up")
        XCTAssertEqual(provider.lastRequest?.resumeSessionID, "s1")
        XCTAssertEqual(controller.queuedMessageCount, 0, "the admitted merged batch leaves the queue")
        XCTAssertTrue(sink.calls.contains(.addUserMessage("first follow-up\n\nsecond follow-up")))

        let followUpTask = controller.turnTask
        provider.finishStream()
        await followUpTask?.value
    }

    func testQueuedMessagesCanBeEditedAndDeletedBeforeDispatch() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }

        controller.send("first follow-up")
        controller.send("delete this follow-up")
        let queued = controller.queuedMessages
        XCTAssertEqual(queued.map(\.text), ["first follow-up", "delete this follow-up"])

        XCTAssertEqual(
            controller.beginQueuedMessageEdit(id: queued[0].id),
            "first follow-up")
        XCTAssertNil(
            controller.beginQueuedMessageEdit(id: queued[1].id),
            "a second edit cannot replace an unsaved transaction")
        XCTAssertTrue(controller.updateQueuedMessageEdit(
            id: queued[0].id,
            text: "revised follow-up"))
        XCTAssertTrue(controller.commitQueuedMessageEdit(id: queued[0].id))
        controller.removeQueuedMessage(id: queued[1].id)
        XCTAssertEqual(controller.queuedMessages.map(\.text), ["revised follow-up"])

        provider.finishStream()
        await firstTask?.value
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.lastRequest?.prompt, "revised follow-up")

        let followUpTask = controller.turnTask
        provider.finishStream()
        await followUpTask?.value
    }

    func testOpenQueuedEditPausesDispatchUntilCommitted() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }

        controller.send("original follow-up")
        let queuedID = controller.queuedMessages[0].id
        XCTAssertEqual(
            controller.beginQueuedMessageEdit(id: queuedID),
            "original follow-up")
        XCTAssertTrue(controller.updateQueuedMessageEdit(
            id: queuedID,
            text: "revised but not saved"))
        XCTAssertFalse(controller.canSend(draft: "another message"))
        XCTAssertFalse(controller.interruptAndSendQueued())
        XCTAssertEqual(provider.cancelCount, 0)

        provider.finishStream()
        await firstTask?.value

        XCTAssertFalse(controller.isResponding)
        XCTAssertEqual(controller.queuedMessageCount, 1)
        XCTAssertEqual(provider.requests.count, 1, "an open editor pauses automatic dispatch")
        XCTAssertFalse(sink.calls.contains(.addUserMessage("original follow-up")))
        XCTAssertFalse(controller.canSend(draft: ""))

        XCTAssertTrue(controller.commitQueuedMessageEdit(id: queuedID))
        let followUpTask = controller.turnTask
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.lastRequest?.prompt, "revised but not saved")
        XCTAssertEqual(controller.queuedMessageCount, 0)

        provider.finishStream()
        await followUpTask?.value
    }

    func testIncrementalQueuedEditPreservesMentionBetweenChanges() async throws {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        let bert = ChatReference(id: 42, title: "BERT", authors: "Devlin et al.")
        let token = PaperMentions.token(for: bert)
        let raw = "  Before \(token) after"
        let tokenRange = try XCTUnwrap(raw.range(of: token))
        let lowerOffset = raw.distance(from: raw.startIndex, to: tokenRange.lowerBound)
        let upperOffset = raw.distance(from: raw.startIndex, to: tokenRange.upperBound)
        let selection = PaperMentionSelection(
            reference: bert,
            range: lowerOffset..<upperOffset)

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }

        controller.send(raw, mentionedReferences: [selection])
        let queuedID = controller.queuedMessages[0].id
        XCTAssertEqual(controller.beginQueuedMessageEdit(id: queuedID), raw)
        XCTAssertTrue(controller.updateQueuedMessageEdit(
            id: queuedID,
            text: "  Please Before \(token) after"))
        XCTAssertTrue(controller.updateQueuedMessageEdit(
            id: queuedID,
            text: "  Please Before \(token) after today"))
        XCTAssertTrue(controller.commitQueuedMessageEdit(id: queuedID))

        provider.finishStream()
        await firstTask?.value
        let followUpTask = controller.turnTask
        await provider.waitUntilStreaming()

        let prompt = try XCTUnwrap(provider.lastRequest?.prompt)
        XCTAssertTrue(prompt.hasPrefix("Please Before \(token) after today"))
        XCTAssertTrue(prompt.contains(#""id":42"#))

        provider.finishStream()
        await followUpTask?.value
    }

    func testGateRefusedQueuedBatchRemainsRetryable() async {
        let gate = AssistantTurnGate()
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink, gate: gate)

        await runTurn(
            controller,
            provider: provider,
            send: "first",
            events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])

        controller.send("current response")
        let currentTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s2"))
        await waitUntil { controller.liveSessionID == "s2" }
        controller.send("queued retry")

        let held = await gate.tryAcquire(provider: .claude, sessionID: "s2")
        XCTAssertTrue(held, "the live turn holds s1 while its rotated s2 can be occupied")

        provider.finishStream()
        await currentTask?.value
        await waitUntil { controller.busyElsewhere }

        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(controller.queuedMessageCount, 1)
        XCTAssertFalse(sink.calls.contains(.addUserMessage("queued retry")))

        let queuedID = controller.queuedMessages[0].id
        XCTAssertEqual(controller.beginQueuedMessageEdit(id: queuedID), "queued retry")
        XCTAssertFalse(controller.canSend(draft: ""))
        controller.cancelQueuedMessageEdit(id: queuedID)
        XCTAssertEqual(
            provider.requests.count,
            2,
            "cancelling an edit after gate refusal must still require an explicit retry")
        XCTAssertEqual(controller.queuedMessageCount, 1)

        await gate.release(provider: .claude, sessionID: "s2")
        controller.send("")
        let retryTask = controller.turnTask
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.requests.count, 3)
        XCTAssertEqual(provider.lastRequest?.prompt, "queued retry")
        XCTAssertEqual(controller.queuedMessageCount, 0)
        XCTAssertEqual(
            sink.calls.filter { $0 == .addUserMessage("queued retry") }.count,
            1)

        provider.finishStream()
        await retryTask?.value
    }

    func testSendCannotQueueDuplicateBeforeInitialTurnIsAdmitted() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        controller.send("retained Home draft")
        XCTAssertTrue(controller.isAwaitingTurnAdmission)
        XCTAssertFalse(controller.canSend(draft: "retained Home draft"))

        controller.send("retained Home draft")
        XCTAssertEqual(controller.queuedMessageCount, 0)

        let task = controller.turnTask
        await provider.waitUntilStreaming()
        XCTAssertFalse(controller.isAwaitingTurnAdmission)
        provider.finishStream()
        await task?.value
        XCTAssertEqual(provider.requests.count, 1)
    }

    func testInterruptAndSendQueuedCancelsCurrentTurnThenStartsFollowUp() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }
        controller.send("please focus on the result")

        controller.interruptAndSendQueued()
        await firstTask?.value
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.streamCancellationCount, 1)
        XCTAssertEqual(provider.cancelCount, 0)
        XCTAssertTrue(sink.notices.contains { $0.contains("Interrupted") })
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.lastRequest?.prompt, "please focus on the result")
        XCTAssertEqual(
            provider.requests[1].seed,
            provider.requests[0].seed,
            "a steered Claude turn must receive the same Rubien instructions after interruption")
        XCTAssertTrue(controller.isResponding)

        let followUpTask = controller.turnTask
        provider.finishStream()
        await followUpTask?.value
    }

    func testInterruptAndSendQueuedDoesNotWaitForProviderEOF() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }
        controller.send("steered follow-up")

        XCTAssertTrue(controller.interruptAndSendQueued())
        let firstTurnFinished = expectation(description: "cancelled first turn finished")
        Task {
            await firstTask?.value
            firstTurnFinished.fulfill()
        }
        await fulfillment(of: [firstTurnFinished], timeout: 2)
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.streamCancellationCount, 1)
        XCTAssertEqual(provider.cancelCount, 0)
        XCTAssertEqual(provider.requests.count, 2)
        XCTAssertEqual(provider.lastRequest?.prompt, "steered follow-up")

        provider.finishStream()
        await controller.turnTask?.value
    }

    func testInterruptedTurnDropsBufferedAssistantEventBeforeSteeredUserRow() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.send("initial question")
        let firstTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        await waitUntil { controller.liveSessionID == "s1" }
        controller.send("steered follow-up")

        let interruptedGeneration = controller.turnOutcome.generation
        controller.handle(
            .assistantDelta(text: "partial interrupted response"),
            gen: interruptedGeneration)
        let paper = ChatPaper(
            kind: .library,
            referenceId: 7,
            url: nil,
            title: "Completed before interruption",
            year: nil,
            badge: "Library")
        controller.handle(
            .paperPresentation(
                callID: "before-stop",
                ordinal: 0,
                group: ChatPaperGroup(items: [paper])),
            gen: interruptedGeneration)
        XCTAssertTrue(controller.interruptAndSendQueued())
        // Model the final event already buffered when cancellation won. It must
        // not cross the interruption notice into the steered turn's chronology.
        controller.handle(
            .assistantMessageCompleted(text: "late interrupted response"),
            gen: interruptedGeneration)

        await firstTask?.value
        await provider.waitUntilStreaming()

        XCTAssertFalse(sink.calls.contains(.commitAssistantMessage("late interrupted response")))
        let partialIndex = sink.calls.firstIndex(
            of: .commitAssistantMessage("partial interrupted response"))
        let interruptionIndex = try? XCTUnwrap(sink.calls.firstIndex {
            if case .addNotice(let text) = $0 { return text.contains("Interrupted") }
            return false
        })
        let steerIndex = sink.calls.firstIndex(of: .addUserMessage("steered follow-up"))
        let paperIndex = sink.calls.firstIndex {
            if case .addPaperGroup(let group) = $0 {
                return group.items.map(\.title) == ["Completed before interruption"]
            }
            return false
        }
        XCTAssertNotNil(partialIndex)
        XCTAssertNotNil(paperIndex)
        XCTAssertNotNil(interruptionIndex)
        XCTAssertNotNil(steerIndex)
        if let partialIndex, let paperIndex, let interruptionIndex, let steerIndex {
            XCTAssertLessThan(partialIndex, paperIndex)
            XCTAssertLessThan(paperIndex, interruptionIndex)
            XCTAssertLessThan(interruptionIndex, steerIndex)
        }

        provider.finishStream()
        await controller.turnTask?.value
    }

    func testNewConversationDiscardsQueuedMessagesFromCancelledTurn() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        controller.send("initial question")
        let oldTask = controller.turnTask
        await provider.waitUntilStreaming()
        controller.send("do not carry this forward")
        XCTAssertEqual(controller.queuedMessageCount, 1)

        controller.newConversation()
        await oldTask?.value

        XCTAssertEqual(controller.queuedMessageCount, 0)
        XCTAssertFalse(controller.hasQueuedMessages)
        XCTAssertEqual(provider.streamCancellationCount, 1)
        XCTAssertEqual(provider.cancelCount, 0)
        XCTAssertEqual(provider.requests.count, 1, "reset must not auto-dispatch the discarded queue")
    }

    func testHistoryResumeCannotDispatchQueueToOutgoingSession() async {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Rubien-attribution-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let provider = MockAgentProvider()
        let controller = ChatSessionController(
            provider: provider,
            transcript: SpyTranscriptSink(),
            conversationContext: .library,
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            initialAvailability: .installed(version: "test", path: "/fake/claude"),
            attributionStore: AssistantSessionAttributionStore(fileURL: storeURL))

        controller.send("outgoing turn")
        let outgoingTask = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "outgoing-session"))
        await waitUntil { controller.liveSessionID == "outgoing-session" }
        controller.send("queued for the outgoing session")

        controller.resume(AgentSessionSummary(
            id: "history-session",
            preview: "History",
            date: Date()))
        XCTAssertTrue(controller.isResuming)
        provider.finishStream()
        await outgoingTask?.value
        await waitUntil { !controller.isResuming }

        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertEqual(controller.queuedMessageCount, 0, "adopting History discards outgoing queued input")
        XCTAssertEqual(controller.liveSessionID, "history-session")
    }

    func testNewConversationResetsTranscriptAndSession() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)
        await runTurn(controller, provider: provider, send: "q1", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])

        controller.newConversation()
        XCTAssertTrue(sink.calls.contains(.reset))
        XCTAssertNil(controller.liveSessionID)

        // The next turn is a fresh conversation again: seed present, no resume.
        await runTurn(controller, provider: provider, send: "q2", events: [.turnCompleted(usage: nil)])
        XCTAssertNotNil(provider.lastRequest?.seed)
        XCTAssertNil(provider.lastRequest?.resumeSessionID)
    }

    func testHasMessagesDrivesTheQuickStartPageLifecycle() async {
        let gate = AssistantTurnGate()
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink(), gate: gate)
        XCTAssertFalse(controller.hasMessages, "fresh conversation shows the quick-start page")

        await runTurn(controller, provider: provider, send: "q1", events: [.sessionStarted(sessionID: "s1"), .turnCompleted(usage: nil)])
        XCTAssertTrue(controller.hasMessages, "first sent message hides the quick-start page")

        controller.newConversation()
        XCTAssertFalse(controller.hasMessages, "a new conversation shows it again")

        // A gate-refused turn renders nothing — the page must stay up.
        await runTurn(controller, provider: provider, send: "q2", events: [.sessionStarted(sessionID: "s2"), .turnCompleted(usage: nil)])
        _ = await gate.tryAcquire(provider: .claude, sessionID: "s2")
        controller.send("q3")
        await controller.turnTask?.value
        XCTAssertTrue(controller.busyElsewhere)
        XCTAssertTrue(controller.hasMessages, "q2 already rendered — but the refused q3 must not have changed state")
    }

    func testReplayTranscriptRestoresConversationOnPaneRemount() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        await runTurn(controller, provider: provider, send: "q1", events: [
            .sessionStarted(sessionID: "s1"),
            .assistantMessageCompleted(text: "answer one"),
            .toolUseStarted(name: "rubien_pdf_text", detail: "pages 1-2"),
            .toolUseCompleted(name: "rubien_pdf_text"),
            .providerNotice("a notice"),
            .turnCompleted(usage: nil),
        ])

        sink.calls.removeAll()  // simulate the pane being dismantled + remounted
        controller.replayTranscript()

        guard case .loadTranscript(let messages)? = sink.calls.last else {
            return XCTFail("replay should end with loadTranscript, got \(sink.calls)")
        }
        XCTAssertEqual(sink.calls.first, .reset, "replay resets the fresh WebView first")
        XCTAssertEqual(messages.map(\.role), [.user, .assistant, .tool, .notice])
        XCTAssertEqual(messages[0].body, "q1")
        XCTAssertEqual(messages[1].body, "answer one")
        XCTAssertTrue(messages[2].body.contains("rubien_pdf_text"), "tool rows restore from the chip JSON")
        XCTAssertEqual(messages.map(\.seq), [0, 1, 2, 3], "stable ordering")
    }

    func testReplayMidStreamReopensTheAssistantBubbleForOrdering() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        // Start a turn and stream partway: user rendered, a delta, a tool chip.
        controller.send("q1")
        let task = controller.turnTask
        await provider.waitUntilStreaming()
        provider.emit(.sessionStarted(sessionID: "s1"))
        provider.emit(.assistantDelta(text: "Let me check"))
        provider.emit(.toolUseStarted(name: "rubien_web_get", detail: "the article"))
        provider.emit(.toolUseCompleted(name: "rubien_web_get"))
        // Drain the buffered events (the tool chip is last, so its arrival proves
        // the delta before it processed too).
        await waitUntil { sink.calls.contains { if case .addToolChip = $0 { return true }; return false } }

        XCTAssertTrue(controller.isResponding)
        sink.calls.removeAll()  // pane toggled off then on → fresh WebView
        controller.replayTranscript()

        // Restored: reset, then the committed rows (user + tool — NOT the partial
        // delta). No pre-opened bubble: the continuing stream's next delta/commit
        // lazily opens one after the restored rows (chronological order).
        guard case .reset = sink.calls.first else { return XCTFail("expected reset first: \(sink.calls)") }
        guard case .loadTranscript(let msgs) = sink.calls[1] else { return XCTFail("expected loadTranscript: \(sink.calls)") }
        XCTAssertEqual(msgs.map(\.role), [.user, .tool], "partial deltas are not in the log")
        XCTAssertEqual(sink.calls.count, 2, "replay restores rows only — no eager bubble")

        // The turn finishes: its commit lazily opens the bubble and renders there.
        provider.emit(.assistantMessageCompleted(text: "Final answer"))
        provider.finishStream()
        await task?.value
        XCTAssertTrue(sink.calls.contains(.commitAssistantMessage("Final answer")))
    }

    func testReplayIsNoOpWhenFreshAndClearedByNewConversation() async {
        let provider = MockAgentProvider()
        let sink = SpyTranscriptSink()
        let controller = makeController(provider: provider, sink: sink)

        controller.replayTranscript()
        XCTAssertTrue(sink.calls.isEmpty, "nothing to replay on a fresh conversation")

        await runTurn(controller, provider: provider, send: "q1", events: [.assistantMessageCompleted(text: "a"), .turnCompleted(usage: nil)])
        controller.newConversation()
        sink.calls.removeAll()
        controller.replayTranscript()
        XCTAssertTrue(sink.calls.isEmpty, "newConversation clears the render log")
    }

    func testRecheckAvailabilityReflectsProvider() async {
        let provider = MockAgentProvider(availability: .notFound(reason: "not logged in"))
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        await controller.recheckAvailability()
        XCTAssertEqual(controller.availability?.isInstalled, false)
        XCTAssertEqual(controller.availability?.unavailableReason, "not logged in")
    }

    func testCanSendAllowsWhileCheckingButBlocksKnownUnreadyBackend() {
        let ready = makeController(provider: MockAgentProvider(), sink: SpyTranscriptSink())
        XCTAssertTrue(ready.canSendWithCurrentAvailability)

        // Unknown (probe still in flight) is allowed optimistically so the composer is
        // usable immediately; a doomed send degrades to a turn-failure notice.
        let checking = makeController(
            provider: MockAgentProvider(),
            sink: SpyTranscriptSink(),
            initialAvailability: nil)
        XCTAssertTrue(checking.canSendWithCurrentAvailability)

        // A KNOWN not-ready state still blocks send.
        let signedOut = makeController(
            provider: MockAgentProvider(),
            sink: SpyTranscriptSink(),
            initialAvailability: AgentAvailability(
                isInstalled: true,
                isAuthenticated: false,
                version: "test",
                resolvedPath: "/fake/claude",
                unavailableReason: "not signed in"))
        XCTAssertFalse(signedOut.canSendWithCurrentAvailability)
    }

    func testSendCallsProviderOptimisticallyWhileAvailabilityIsChecking() async {
        let provider = MockAgentProvider()
        let controller = makeController(
            provider: provider,
            sink: SpyTranscriptSink(),
            initialAvailability: nil)

        controller.send("hello")
        await provider.waitUntilStreaming()

        XCTAssertEqual(provider.requests.count, 1, "unknown availability sends optimistically")
        XCTAssertTrue(controller.isResponding)
        XCTAssertTrue(controller.hasMessages)

        provider.finishStream()
        await controller.turnTask?.value
    }

    func testSwitchProviderDropsStaleProbeFromOutgoingBackend() async {
        let savedProvider = UserDefaults.standard.object(forKey: RubienPreferences.assistantProviderKey)
        defer {
            if let savedProvider {
                UserDefaults.standard.set(savedProvider, forKey: RubienPreferences.assistantProviderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RubienPreferences.assistantProviderKey)
            }
        }
        let claude = MockAgentProvider(
            kind: .claude, availability: .installed(version: "c", path: "/fake/claude"))
        let codex = MockAgentProvider(
            kind: .codex, availability: .notFound(reason: "Codex not installed"))
        claude.holdAvailability()  // the outgoing backend's probe will land late
        let controller = ChatSessionController(
            provider: claude,
            transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "Attention", authors: "Vaswani et al."),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"),
            gate: AssistantTurnGate(),
            providerFactory: { (kind: AgentProviderKind) in kind == .codex ? codex : claude },
            initialAvailability: nil)

        // Start the slow Claude probe and park it mid-flight.
        let staleProbe = Task { await controller.recheckAvailability() }
        await claude.waitUntilAvailabilityProbing()

        // Switch to Codex; its fast probe lands notFound.
        controller.switchProvider(to: .codex)
        await waitUntil { controller.availability?.isInstalled == false }
        XCTAssertEqual(controller.providerKind, .codex)

        // Let the stale Claude "ready" probe finally return — it must be dropped, not
        // overwrite Codex's notFound.
        claude.releaseAvailability()
        await staleProbe.value

        XCTAssertEqual(controller.providerKind, .codex)
        XCTAssertFalse(
            controller.availability?.isReady ?? true,
            "a stale probe of the outgoing backend must not clobber the new backend's availability")
    }

    func testSupersededTurnBailsAfterGateAcquireWithoutRenderingOrDispatching() async {
        let provider = MockAgentProvider()
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())

        controller.send("hello")       // schedules the turn at the current generation
        controller.newConversation()   // supersedes it (bumps generation) before its body runs
        await controller.turnTask?.value

        XCTAssertTrue(provider.requests.isEmpty, "a superseded turn must not dispatch to the provider")
        XCTAssertFalse(controller.hasMessages, "a superseded turn must not render into the fresh conversation")
        XCTAssertFalse(controller.isResponding)
    }

    func testSendDoesNotCallProviderWhenBackendIsSignedOut() {
        let provider = MockAgentProvider()
        let controller = makeController(
            provider: provider,
            sink: SpyTranscriptSink(),
            initialAvailability: AgentAvailability(
                isInstalled: true,
                isAuthenticated: false,
                version: "test",
                resolvedPath: "/fake/claude",
                unavailableReason: "not signed in"))

        controller.send("hello")

        XCTAssertTrue(provider.requests.isEmpty)
        XCTAssertFalse(controller.isResponding)
        XCTAssertFalse(controller.hasMessages)
    }

    // MARK: Model auto-discovery (catalog + selection)

    private func makeCodexController(
        catalog: CodexCatalog?,
        defaults: ((AgentProviderKind, AssistantConversationContext) -> AssistantConversationDefaults)? = nil
    ) -> (ChatSessionController, MockAgentProvider) {
        let codex = MockAgentProvider(
            kind: .codex, availability: .installed(version: "t", path: "/fake/codex"))
        codex.setCatalog(catalog)
        let controller = ChatSessionController(
            provider: codex, transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            webAccess: true, modelOverride: nil, effortOverride: "medium",
            autoApprove: false, codexSandbox: .readOnly,
            defaultsProvider: defaults)
        return (controller, codex)
    }

    func testInitialAvailabilityLoadsCodexModelsAfterAuthCompletes() async {
        let models = ["first", "second"].map {
            CodexModelInfo(id: $0, displayName: $0, description: nil,
                           efforts: [], defaultEffort: nil, isDefault: false, hidden: false)
        }
        let (controller, codex) = makeCodexController(
            catalog: CodexCatalog(models: models, fetchedOK: true))
        controller.modelOverride = "saved-model"
        codex.holdAvailability()
        codex.holdCatalog()
        let check = Task { await controller.recheckAvailability() }
        await codex.waitUntilAvailabilityProbing()
        XCTAssertEqual(codex.catalogCallCount, 0, "Discovery must wait for auth, which can retire app-server")
        XCTAssertTrue(controller.isLoadingCodexModels)

        codex.releaseAvailability()
        await check.value
        await waitUntil { codex.catalogCallCount == 1 }
        XCTAssertEqual(codex.catalogCallCount, 1, "First mount must discover models without switching providers")
        XCTAssertTrue(controller.isLoadingCodexModels)
        codex.releaseCatalog()
        await waitUntil { !controller.isLoadingCodexModels }

        XCTAssertEqual(controller.codexModels.map(\.id), ["first", "second"])
        XCTAssertEqual(controller.modelOverride, "saved-model", "First discovery must preserve the user's selection")
        XCTAssertEqual(codex.catalogCallCount, 1)
    }

    func testUnavailableCodexDoesNotStartModelDiscovery() async {
        let provider = MockAgentProvider(kind: .codex, availability: .notFound(reason: "Missing"))
        let controller = makeController(provider: provider, sink: SpyTranscriptSink())
        await controller.recheckAvailability()
        XCTAssertEqual(provider.catalogCallCount, 0)
        XCTAssertFalse(controller.isLoadingCodexModels)
    }

    func testRefreshCodexCatalogPopulatesVisibleModels() async {
        let terra = CodexModelInfo(
            id: "gpt-5.6-terra", displayName: "GPT-5.6-Terra", description: nil,
            efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil),
                      CodexEffortInfo(value: "ultra", label: "Ultra", description: nil)],
            defaultEffort: "medium", isDefault: false, hidden: false)
        let ghost = CodexModelInfo(
            id: "ghost", displayName: "Ghost", description: nil,
            efforts: [], defaultEffort: nil, isDefault: false, hidden: true)
        let (controller, _) = makeCodexController(
            catalog: CodexCatalog(models: [terra, ghost], fetchedOK: true))

        controller.refreshCodexCatalog()
        await waitUntil { !controller.codexModels.isEmpty }

        XCTAssertEqual(controller.codexModels.map(\.id), ["gpt-5.6-terra"], "hidden models dropped")
        // The unset conversation seeds onto the first discovered model, which then
        // governs the effort list (no separate `.modelResolved` needed anymore).
        XCTAssertEqual(controller.modelOverride, "gpt-5.6-terra",
                       "discovery seeds the first model when none is pinned")
        XCTAssertEqual(controller.governingCodexModel?.id, "gpt-5.6-terra",
                       "the seeded model governs the effort list")
    }

    func testCatalogFailureLeavesModelsEmpty() async {
        let (controller, _) = makeCodexController(catalog: .unavailable)
        controller.refreshCodexCatalog()
        // Degrades to the empty list — the picker then shows only a pin (if any) and
        // nothing is seeded, which works on ANY codex (spec §4.7).
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(controller.codexModels.isEmpty)
        XCTAssertNil(controller.modelOverride, "no catalog ⇒ nothing to seed")
    }

    // MARK: Seed + remember (concrete-model default UX)

    /// Discovery seeds a pref-less conversation onto the first concrete model and
    /// its default effort once the catalog lands (the "First available" behavior).
    func testCatalogLoadSeedsFirstModelWhenUnset() async {
        let first = CodexModelInfo(
            id: "gpt-5.6-terra", displayName: "Terra", description: nil,
            efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil),
                      CodexEffortInfo(value: "medium", label: "Medium", description: nil)],
            defaultEffort: "medium", isDefault: false, hidden: false)
        let second = CodexModelInfo(
            id: "gpt-5.6-sol", displayName: "Sol", description: nil,
            efforts: [], defaultEffort: "low", isDefault: true, hidden: false)
        let (controller, codex) = makeCodexControllerRaw(modelOverride: nil, effortOverride: nil)
        codex.setCatalog(CodexCatalog(models: [first, second], fetchedOK: true))

        controller.refreshCodexCatalog()
        await waitUntil { controller.modelOverride != nil }

        XCTAssertEqual(controller.modelOverride, "gpt-5.6-terra",
                       "an unset conversation seeds to the first discovered model")
        XCTAssertEqual(controller.effortOverride, "medium",
                       "effort seeds to the seeded model's default")
    }

    /// A set pin (a remembered pick already loaded into the conversation) is NOT
    /// clobbered by the first-model seed when the catalog lands.
    func testCatalogLoadDoesNotOverrideAPinnedModel() async {
        let first = CodexModelInfo(
            id: "gpt-5.6-terra", displayName: "Terra", description: nil,
            efforts: [], defaultEffort: "medium", isDefault: false, hidden: false)
        let sol = CodexModelInfo(
            id: "gpt-5.6-sol", displayName: "Sol", description: nil,
            efforts: [], defaultEffort: "low", isDefault: true, hidden: false)
        let (controller, codex) = makeCodexControllerRaw(
            modelOverride: "gpt-5.6-sol", effortOverride: "low")
        codex.setCatalog(CodexCatalog(models: [first, sol], fetchedOK: true))

        controller.refreshCodexCatalog()
        await waitUntil { !controller.codexModels.isEmpty }

        XCTAssertEqual(controller.modelOverride, "gpt-5.6-sol",
                       "a set pin (remembered pick) is not overwritten by the first-model seed")
    }

    /// The gap the "New conversation" button left: a never-picked user (nil model
    /// default) who clicks New conversation once the catalog is ALREADY loaded must be
    /// re-seeded onto a concrete model synchronously — not dropped to a blank picker
    /// until some later fetch. `newConversation` re-reads a nil-model default, so the
    /// tail `seedCodexModelIfUnset()` is what closes it.
    func testNewConversationSeedsFirstModelWhenCatalogLoaded() async {
        let first = CodexModelInfo(
            id: "gpt-5.6-terra", displayName: "Terra", description: nil,
            efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil),
                      CodexEffortInfo(value: "medium", label: "Medium", description: nil)],
            defaultEffort: "medium", isDefault: false, hidden: false)
        let second = CodexModelInfo(
            id: "gpt-5.6-sol", displayName: "Sol", description: nil,
            efforts: [], defaultEffort: "low", isDefault: true, hidden: false)
        // A never-picked user: Settings hands back a nil model (no remembered pick).
        let nilModelDefaults: (AgentProviderKind, AssistantConversationContext) -> AssistantConversationDefaults = { _, _ in
            AssistantConversationDefaults(model: nil, effort: nil, webAccess: true, autoApprove: false)
        }
        let (controller, _) = makeCodexController(
            catalog: CodexCatalog(models: [first, second], fetchedOK: true),
            defaults: nilModelDefaults)

        // The catalog lands and seeds the first model (the existing fetch behavior).
        controller.refreshCodexCatalog()
        await waitUntil { controller.modelOverride != nil }
        XCTAssertEqual(controller.modelOverride, "gpt-5.6-terra", "the initial catalog fetch seeds")

        // Simulate the never-picked New-conversation state: the catalog is already
        // loaded but nothing is pinned. Without the tail seed in `newConversation` this
        // would stay nil (a blank picker) — the discriminator for this fix.
        controller.modelOverride = nil
        controller.newConversation()

        XCTAssertEqual(controller.modelOverride, "gpt-5.6-terra",
                       "New conversation re-seeds the first model synchronously when the catalog is loaded")
        XCTAssertEqual(controller.effortOverride, "medium",
                       "effort seeds to the seeded model's default too")
    }

    /// Picking a Codex model persists it as the remembered default; a Claude pick
    /// is a live per-conversation choice and must NOT touch the Codex pref.
    func testSelectModelPersistsPick() {
        let restore = restoreCodexPrefsAfter()
        defer { restore() }
        let (controller, _) = makeCodexControllerRaw(modelOverride: nil, effortOverride: "medium")

        controller.selectModel("gpt-5.6-sol")

        XCTAssertEqual(controller.modelOverride, "gpt-5.6-sol")
        XCTAssertEqual(RubienPreferences.assistantCodexModel, "gpt-5.6-sol",
                       "picking a Codex model remembers it as the default")

        // Claude model picks are live per-conversation — not remembered in the Codex pref.
        let before = RubienPreferences.assistantCodexModel
        let claude = ChatSessionController(
            provider: MockAgentProvider(kind: .claude), transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate())
        claude.selectModel("sonnet")
        XCTAssertEqual(claude.modelOverride, "sonnet")
        XCTAssertEqual(RubienPreferences.assistantCodexModel, before,
                       "a Claude model pick must not touch the Codex default")
    }

    /// Picking a Codex effort persists it; a Claude effort pick must not.
    func testSelectEffortPersistsPick() {
        let restore = restoreCodexPrefsAfter()
        defer { restore() }
        let (controller, _) = makeCodexControllerRaw(modelOverride: nil, effortOverride: "medium")

        controller.selectEffort("high")

        XCTAssertEqual(controller.effortOverride, "high")
        XCTAssertEqual(RubienPreferences.assistantCodexEffort, "high",
                       "picking a Codex effort remembers it as the default")

        // Claude effort is a live per-conversation choice — not remembered here.
        let before = RubienPreferences.assistantCodexEffort
        let claude = ChatSessionController(
            provider: MockAgentProvider(kind: .claude), transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate())
        claude.selectEffort("low")
        XCTAssertEqual(claude.effortOverride, "low")
        XCTAssertEqual(RubienPreferences.assistantCodexEffort, before,
                       "a Claude effort pick must not touch the Codex default")
    }

    func testSelectModelSnapsEffortToModelDefault() async {
        let restore = restoreCodexPrefsAfter()
        defer { restore() }
        let alpha = CodexModelInfo(
            id: "gpt-5.6-alpha", displayName: "Alpha", description: nil,
            efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil),
                      CodexEffortInfo(value: "xhigh", label: "xHigh", description: nil)],
            defaultEffort: "xhigh", isDefault: false, hidden: false)
        let sol = CodexModelInfo(
            id: "gpt-5.6-sol", displayName: "GPT-5.6-Sol", description: nil,
            efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil)],
            defaultEffort: "low", isDefault: false, hidden: false)
        let (controller, _) = makeCodexController(
            catalog: CodexCatalog(models: [alpha, sol], fetchedOK: true))
        controller.refreshCodexCatalog()
        await waitUntil { !controller.codexModels.isEmpty }
        // Discovery seeded the first model (alpha); pick the OTHER model and confirm
        // effort snaps to ITS default.
        controller.effortOverride = "xhigh"

        controller.selectModel("gpt-5.6-sol")

        XCTAssertEqual(controller.modelOverride, "gpt-5.6-sol")
        XCTAssertEqual(controller.effortOverride, "low",
                       "an explicit pick snaps effort to the model's defaultReasoningEffort (spec §3)")
        XCTAssertEqual(RubienPreferences.assistantCodexModel, "gpt-5.6-sol", "the pick is remembered")
    }

    /// A model offering the full effort ladder EXCEPT `ultra` — the shape that makes
    /// a persisted `ultra` (valid for sol/terra) unsupported once luna governs.
    private func makeLuna() -> CodexModelInfo {
        CodexModelInfo(
            id: "luna", displayName: "Luna", description: nil,
            efforts: [CodexEffortInfo(value: "low", label: "Low", description: nil),
                      CodexEffortInfo(value: "medium", label: "Medium", description: nil),
                      CodexEffortInfo(value: "high", label: "High", description: nil),
                      CodexEffortInfo(value: "xhigh", label: "xHigh", description: nil),
                      CodexEffortInfo(value: "max", label: "Max", description: nil)],
            defaultEffort: "medium", isDefault: false, hidden: false)
    }

    /// When the resolved codex-default model becomes known (`.modelResolved`), an
    /// effort the model can't accept is snapped to its default — codex's app-server
    /// rejects an unsupported effort on turn/start. A still-valid effort is untouched.
    func testModelResolvedSnapsUnsupportedEffort() async {
        let luna = makeLuna()
        let (controller, _) = makeCodexController(
            catalog: CodexCatalog(models: [luna], fetchedOK: true))
        controller.refreshCodexCatalog()
        await waitUntil { !controller.codexModels.isEmpty }

        // `ultra` persisted for another model; luna lacks it → snap to luna's default.
        controller.effortOverride = "ultra"
        controller.handle(.modelResolved(model: "luna"), gen: controller.generation)
        XCTAssertEqual(controller.effortOverride, "medium",
                       "an unsupported effort snaps to the resolved model's default")

        // A supported effort is NOT overridden.
        controller.effortOverride = "high"
        controller.handle(.modelResolved(model: "luna"), gen: controller.generation)
        XCTAssertEqual(controller.effortOverride, "high", "a valid effort is left alone")
    }

    /// The other entry point: a PINNED model whose efforts are unknown until the
    /// catalog loads. Once it does, an unsupported persisted effort is snapped.
    func testCatalogLoadSnapsUnsupportedEffortForPinnedModel() async {
        let luna = makeLuna()
        let (controller, _) = makeCodexController(
            catalog: CodexCatalog(models: [luna], fetchedOK: true))
        controller.modelOverride = "luna"    // pinned — governs the effort list
        controller.effortOverride = "ultra"  // persisted for another model; luna lacks it

        controller.refreshCodexCatalog()
        await waitUntil { !controller.codexModels.isEmpty }

        XCTAssertEqual(controller.effortOverride, "medium",
                       "the catalog load snaps a pinned model's unsupported effort to its default")
    }

    /// The Codex model is THREAD-scoped (spec §2.3): changing it once the
    /// conversation has content starts a fresh conversation — preserving the pick
    /// AND the live conversation's own settings. A `defaultsProvider` with
    /// CONFLICTING values proves the reset does not re-apply Settings defaults
    /// the way `newConversation()` would (plan-review #3).
    func testCodexModelChangeMidConversationStartsNewConversationPreservingSettings() async {
        let restore = restoreCodexPrefsAfter()
        defer { restore() }
        let conflictingDefaults: (AgentProviderKind, AssistantConversationContext) -> AssistantConversationDefaults = { _, _ in
            AssistantConversationDefaults(model: nil, effort: "medium",
                                          webAccess: true, autoApprove: false)
        }
        let (controller, codex) = makeCodexController(
            catalog: .unavailable, defaults: conflictingDefaults)
        controller.webAccess = false
        controller.autoApprove = true
        controller.effortOverride = "xhigh"
        await waitUntil { controller.canSendWithCurrentAvailability }
        controller.send("hi")
        await codex.waitUntilStreaming()
        codex.emit(.sessionStarted(sessionID: "TH-1"))
        codex.finishStream()
        await controller.turnTask?.value
        XCTAssertTrue(controller.hasMessages)
        XCTAssertEqual(controller.liveSessionID, "TH-1")
        let genBefore = controller.generation

        controller.selectModel("gpt-5.6-sol")

        XCTAssertEqual(controller.modelOverride, "gpt-5.6-sol", "the pick survives the reset")
        XCTAssertNil(controller.liveSessionID, "a fresh conversation — the old thread's model was fixed")
        XCTAssertGreaterThan(controller.generation, genBefore)
        XCTAssertTrue(controller.hasMessages, "the pane shows the reset notice, not the quick-start page")
        // The LIVE conversation's choices survive — this is NOT a provider switch,
        // so the conflicting Settings defaults must NOT have been re-applied.
        XCTAssertFalse(controller.webAccess)
        XCTAssertTrue(controller.autoApprove)
        XCTAssertEqual(controller.effortOverride, "xhigh",
                       "catalog empty ⇒ no defaultEffort known ⇒ effort preserved")
        // Re-selecting the SAME model is a no-op (no gratuitous reset).
        let genAfter = controller.generation
        controller.selectModel("gpt-5.6-sol")
        XCTAssertEqual(controller.generation, genAfter)
    }

    func testClaudeModelChangeMidConversationKeepsConversation() async {
        let claude = MockAgentProvider(kind: .claude)
        let controller = ChatSessionController(
            provider: claude, transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            webAccess: true, modelOverride: "opus", effortOverride: "high",
            autoApprove: false, codexSandbox: .readOnly)
        await waitUntil { controller.canSendWithCurrentAvailability }
        controller.send("hi")
        await claude.waitUntilStreaming()
        claude.emit(.sessionStarted(sessionID: "S-1"))
        claude.finishStream()
        await controller.turnTask?.value

        controller.selectModel("sonnet")

        XCTAssertEqual(controller.modelOverride, "sonnet")
        XCTAssertEqual(controller.liveSessionID, "S-1", "Claude models switch per turn — same conversation")
        XCTAssertTrue(controller.hasMessages)
    }

    func testResolvedModelClearedOnNewConversationAndCatalogClearedOnSwitchToClaude() async {
        let claude = MockAgentProvider(kind: .claude)
        let (controller, _) = makeCodexControllerWithFactory(claude: claude)
        controller.handle(.modelResolved(model: "gpt-5.6-terra"), gen: controller.generation)
        XCTAssertEqual(controller.resolvedModel, "gpt-5.6-terra")

        controller.newConversation()
        XCTAssertNil(controller.resolvedModel, "a fresh thread's resolution is unknown until thread/start")

        controller.refreshCodexCatalog()
        await waitUntil { !controller.codexModels.isEmpty }
        controller.switchProvider(to: .claude)
        XCTAssertTrue(controller.codexModels.isEmpty, "the catalog is Codex state; cleared on switch")
    }

    /// The `catalogFetchToken` analog of `testSwitchProviderDropsStaleProbeFromOutgoingBackend`:
    /// a codex model-list fetch parked mid-flight when a switch to Claude bumps the
    /// token must be dropped on return, not repopulate `codexModels` once Claude is
    /// the live backend.
    func testRefreshCodexCatalogDropsStaleFetchAfterProviderSwitch() async {
        let savedProvider = UserDefaults.standard.object(forKey: RubienPreferences.assistantProviderKey)
        defer {
            if let savedProvider {
                UserDefaults.standard.set(savedProvider, forKey: RubienPreferences.assistantProviderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RubienPreferences.assistantProviderKey)
            }
        }
        let claude = MockAgentProvider(kind: .claude)
        let (controller, codex) = makeCodexControllerWithFactory(claude: claude)
        codex.holdCatalog()  // the pre-switch codex fetch will land late

        // Start the slow codex catalog fetch and park it mid-flight, holding the
        // pre-switch token.
        controller.refreshCodexCatalog()
        await codex.waitUntilCatalogProbing()

        // Switch to Claude: synchronously invalidate and clear the old catalog
        // before the new backend's availability check starts.
        controller.switchProvider(to: .claude)
        XCTAssertEqual(controller.providerKind, .claude)

        // Let the stale codex fetch finally return — it must be dropped by the
        // token guard, not overwrite codexModels now that Claude is live.
        codex.releaseCatalog()
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(
            controller.codexModels.isEmpty,
            "a stale catalog fetch from the outgoing codex backend must not repopulate codexModels")
    }

    // MARK: Assistant attachments

    func testCanSendRequiresReadyContentAndNoStaging() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        XCTAssertFalse(fixture.controller.canSend(draft: "   "))
        XCTAssertTrue(fixture.controller.canSend(draft: "hello"))
        fixture.controller.stageAttachments([fixture.source])
        XCTAssertFalse(
            fixture.controller.canSend(draft: "hello"),
            "staging blocks an accidental partial send")
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        XCTAssertTrue(
            fixture.controller.canSend(draft: ""),
            "ready attachment permits attachment-only send")
    }

    func testRemovingPendingAttachmentDeletesItAndDisablesEmptySend() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let pending = try XCTUnwrap(fixture.controller.pendingAttachments.first)
        fixture.controller.removePendingAttachment(id: pending.id)
        await waitUntil({
            !FileManager.default.fileExists(atPath: pending.stagedURL.path)
        }, ticks: 5_000)
        XCTAssertFalse(fixture.controller.canSend(draft: ""))
    }

    func testAttachmentOnlyTurnUsesHiddenFallbackAndStructuredVisibleRow() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        XCTAssertTrue(fixture.controller.canSend(draft: ""))

        fixture.controller.send("")
        let task = fixture.controller.turnTask
        await fixture.provider.waitUntilStreaming()
        XCTAssertTrue(fixture.provider.lastRequest?.prompt.contains("Inspect the attached files.") == true)
        XCTAssertEqual(fixture.provider.lastRequest?.attachments.count, 1)
        fixture.provider.finishStream()
        await task?.value

        let payload = try XCTUnwrap(fixture.sink.calls.compactMap {
            if case .addUserPayload(let payload) = $0 { return payload }
            return nil
        }.first)
        XCTAssertEqual(payload.body, "", "the synthetic fallback is never visible")
        XCTAssertEqual(payload.attachments.map(\.displayName), [fixture.source.lastPathComponent])
        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
    }

    func testBusyGateKeepsPendingAttachmentForRetry() async throws {
        let gate = AssistantTurnGate()
        let firstProvider = MockAgentProvider()
        let first = makeController(provider: firstProvider, sink: SpyTranscriptSink(), gate: gate)
        let second = try makeAttachmentController(gate: gate)
        defer { try? FileManager.default.removeItem(at: second.root) }
        let summary = AgentSessionSummary(
            id: "shared", preview: "Shared session", date: Date(timeIntervalSince1970: 0))
        first.resume(summary)
        second.controller.resume(summary)
        await first.resumeTask?.value
        await second.controller.resumeTask?.value

        first.send("hold")
        await firstProvider.waitUntilStreaming()
        second.controller.stageAttachments([second.source])
        await waitUntil({ !second.controller.isStagingAttachments }, ticks: 5_000)
        second.controller.send("")
        let refusedTask = second.controller.turnTask
        await refusedTask?.value

        XCTAssertTrue(second.provider.requests.isEmpty)
        XCTAssertEqual(second.controller.pendingAttachments.count, 1)
        XCTAssertTrue(second.controller.busyElsewhere)
        firstProvider.finishStream()
        await first.turnTask?.value
    }

    func testAttachmentMutationIsFrozenWhileTurnAwaitsAdmission() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let second = fixture.root.appendingPathComponent("later.txt")
        try Data("later".utf8).write(to: second)

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let captured = try XCTUnwrap(fixture.controller.pendingAttachments.first)

        fixture.controller.send("")
        fixture.controller.removePendingAttachment(id: captured.id)
        fixture.controller.stageAttachments([second])

        XCTAssertEqual(fixture.controller.pendingAttachments.map(\.id), [captured.id])
        XCTAssertTrue(fixture.controller.stagingAttachments.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.stagedURL.path))

        await fixture.provider.waitUntilStreaming()
        XCTAssertEqual(fixture.provider.lastRequest?.attachments.map(\.id), [captured.id])
        fixture.provider.finishStream()
        await fixture.controller.turnTask?.value
        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captured.stagedURL.path))
    }

    func testNewConversationDeletesPendingWhileProviderSwitchRehomesIt() async throws {
        let savedProvider = UserDefaults.standard.object(forKey: RubienPreferences.assistantProviderKey)
        defer {
            if let savedProvider {
                UserDefaults.standard.set(savedProvider, forKey: RubienPreferences.assistantProviderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RubienPreferences.assistantProviderKey)
            }
        }
        let fixture = try makeAttachmentController(withProviderFactory: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let oldPath = try XCTUnwrap(fixture.controller.pendingAttachments.first?.stagedURL)

        fixture.controller.switchProvider(to: .codex)
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let movedPath = try XCTUnwrap(fixture.controller.pendingAttachments.first?.stagedURL)
        XCTAssertNotEqual(oldPath, movedPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPath.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedPath.path))

        fixture.controller.newConversation()
        await waitUntil({ !FileManager.default.fileExists(atPath: movedPath.path) }, ticks: 5_000)
        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
    }

    func testCodexModelChangeMidConversationRehomesPendingAttachments() async throws {
        let restore = restoreCodexPrefsAfter()
        defer { restore() }
        let savedProvider = UserDefaults.standard.object(forKey: RubienPreferences.assistantProviderKey)
        defer {
            if let savedProvider {
                UserDefaults.standard.set(savedProvider, forKey: RubienPreferences.assistantProviderKey)
            } else {
                UserDefaults.standard.removeObject(forKey: RubienPreferences.assistantProviderKey)
            }
        }
        let fixture = try makeAttachmentController(withProviderFactory: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        // Model-change resets are Codex-only: move the conversation there, then give
        // the thread content so `selectModel` takes its reset branch.
        fixture.controller.switchProvider(to: .codex)
        let codex = try XCTUnwrap(fixture.alternateProvider)
        fixture.controller.send("hi")
        await codex.waitUntilStreaming()
        codex.emit(.sessionStarted(sessionID: "TH-1"))
        codex.finishStream()
        await fixture.controller.turnTask?.value
        XCTAssertTrue(fixture.controller.hasMessages)

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let attachmentID = try XCTUnwrap(fixture.controller.pendingAttachments.first?.id)
        let oldPath = try XCTUnwrap(fixture.controller.pendingAttachments.first?.stagedURL)

        fixture.controller.selectModel("gpt-test-2")

        XCTAssertEqual(fixture.controller.modelOverride, "gpt-test-2")
        XCTAssertNil(fixture.controller.liveSessionID, "model change starts a fresh conversation")
        // The rehome starts synchronously; a competing pick during it is ignored,
        // mirroring switchProvider's staging guard.
        XCTAssertTrue(fixture.controller.isRehomingAttachments)
        fixture.controller.selectModel("gpt-test-3")
        XCTAssertEqual(fixture.controller.modelOverride, "gpt-test-2",
                       "a pick during rehome is ignored — mirrors switchProvider")

        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        XCTAssertEqual(fixture.controller.pendingAttachments.map(\.id), [attachmentID],
                       "pending attachments survive a Codex model change")
        let movedPath = try XCTUnwrap(fixture.controller.pendingAttachments.first?.stagedURL)
        XCTAssertNotEqual(oldPath, movedPath, "rehomed into the fresh conversation's directory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPath.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedPath.path))
    }

    func testAttachmentMutationIsFrozenDuringProviderRehome() async throws {
        let fixture = try makeAttachmentController(withProviderFactory: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let second = fixture.root.appendingPathComponent("later.txt")
        try Data("later".utf8).write(to: second)

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let capturedID = try XCTUnwrap(fixture.controller.pendingAttachments.first?.id)

        fixture.controller.switchProvider(to: .codex)
        XCTAssertTrue(fixture.controller.isRehomingAttachments)
        fixture.controller.removePendingAttachment(id: capturedID)
        fixture.controller.stageAttachments([second])

        XCTAssertEqual(fixture.controller.pendingAttachments.map(\.id), [capturedID])
        XCTAssertTrue(fixture.controller.stagingAttachments.isEmpty)
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        XCTAssertEqual(fixture.controller.pendingAttachments.map(\.id), [capturedID])
    }

    func testFailedProviderRehomeBlocksSendUntilPendingAttachmentIsRemoved() async throws {
        let fixture = try makeAttachmentController(withProviderFactory: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let pending = try XCTUnwrap(fixture.controller.pendingAttachments.first)
        try FileManager.default.removeItem(at: pending.stagedURL)

        fixture.controller.switchProvider(to: .codex)
        await waitUntil({ !fixture.controller.isRehomingAttachments }, ticks: 5_000)

        XCTAssertTrue(fixture.controller.hasAttachmentRehomeFailure)
        XCTAssertFalse(fixture.controller.canSend(draft: "question"))
        XCTAssertEqual(fixture.controller.pendingAttachments.map(\.id), [pending.id])
        XCTAssertTrue(fixture.controller.attachmentIssues.contains {
            $0.displayName == "Attachments"
        })

        fixture.controller.removePendingAttachment(id: pending.id)
        XCTAssertFalse(fixture.controller.hasAttachmentRehomeFailure)
        XCTAssertTrue(fixture.controller.canSend(draft: "question"))
    }

    func testRehomeRecoveryKeepsControllerOwnershipAndCanRetryThenRemove() async throws {
        let fileManager = ControllerRehomeRecoveryFileManager()
        let fixture = try makeAttachmentController(
            withProviderFactory: true,
            fileManager: fileManager
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let second = fixture.root.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: second)

        fixture.controller.stageAttachments([fixture.source, second])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        fileManager.armCleanupAndRestorationFailure()

        fixture.controller.switchProvider(to: .codex)
        await waitUntil({ !fixture.controller.isRehomingAttachments }, ticks: 5_000)

        XCTAssertTrue(fixture.controller.hasAttachmentRehomeFailure)
        let recovered = fixture.controller.pendingAttachments
        XCTAssertEqual(recovered.count, 2)
        XCTAssertTrue(recovered.allSatisfy {
            FileManager.default.fileExists(atPath: $0.stagedURL.path)
        })
        XCTAssertEqual(Set(recovered.map { $0.stagedURL.deletingLastPathComponent() }).count, 1)

        fixture.controller.clearAttachmentIssues()
        await waitUntil({ !fixture.controller.isRehomingAttachments }, ticks: 5_000)
        XCTAssertFalse(fixture.controller.hasAttachmentRehomeFailure)
        XCTAssertEqual(fixture.controller.pendingAttachments, recovered)

        for attachment in recovered {
            fixture.controller.removePendingAttachment(id: attachment.id)
        }
        await waitUntil({
            recovered.allSatisfy {
                !FileManager.default.fileExists(atPath: $0.stagedURL.path)
            }
        }, ticks: 5_000)
        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
    }

    func testTeardownDeletesUnsentPendingAttachments() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        let stagedURL = try XCTUnwrap(fixture.controller.pendingAttachments.first?.stagedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))

        fixture.controller.teardown()
        await waitUntil({
            !FileManager.default.fileExists(atPath: stagedURL.path)
        }, ticks: 5_000)

        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
        XCTAssertFalse(fixture.controller.hasAttachmentRehomeFailure)
    }

    func testTeardownBeforeTurnAdmissionNeverDispatchesThroughClosedProvider() async {
        let provider = MockAgentProvider(kind: .codex)
        let gate = AssistantTurnGate()
        let controller = makeController(
            provider: provider, sink: SpyTranscriptSink(), gate: gate)

        controller.send("summarize")
        let admissionTask = controller.turnTask
        controller.teardown()
        await admissionTask?.value

        XCTAssertTrue(provider.requests.isEmpty)
        let admitted = await gate.tryAcquire(provider: .codex, sessionID: nil)
        XCTAssertTrue(admitted)
    }

    func testDuplicateSourceIsRejectedAndBatchKeepsValidSiblings() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let second = fixture.root.appendingPathComponent("second.txt")
        let unsupported = fixture.root.appendingPathComponent("paper.pdf")
        let duplicateLink = fixture.root.appendingPathComponent("same-notes.md")
        try Data("second".utf8).write(to: second)
        try Data("not a pdf".utf8).write(to: unsupported)
        try FileManager.default.linkItem(at: fixture.source, to: duplicateLink)

        fixture.controller.stageAttachments([fixture.source, duplicateLink, unsupported, second])
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)

        XCTAssertEqual(
            Set(fixture.controller.pendingAttachments.map(\.displayName)),
            Set([fixture.source.lastPathComponent, second.lastPathComponent]))
        XCTAssertEqual(fixture.controller.attachmentIssues.count, 2)
        XCTAssertTrue(fixture.controller.attachmentIssues.contains { $0.displayName == duplicateLink.lastPathComponent })
        XCTAssertTrue(fixture.controller.attachmentIssues.contains { $0.displayName == unsupported.lastPathComponent })
    }

    func testAttachmentCapAdmitsOnlyTenItems() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let sources = try (0..<11).map { index -> URL in
            let url = fixture.root.appendingPathComponent("source-\(index).txt")
            try Data("\(index)".utf8).write(to: url)
            return url
        }

        fixture.controller.stageAttachments(sources)
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)

        XCTAssertEqual(fixture.controller.pendingAttachments.count, 10)
        XCTAssertEqual(fixture.controller.attachmentIssues.count, 1)
        XCTAssertEqual(fixture.controller.attachmentIssues.first?.displayName, "source-10.txt")
    }

    func testNewConversationDropsStaleStagingCompletionAndOutput() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        XCTAssertEqual(fixture.controller.stagingAttachments.count, 1, "staging is published synchronously")
        fixture.controller.newConversation()
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        for _ in 0..<50 { await Task.yield() }

        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
        XCTAssertTrue(fixture.controller.stagingAttachments.isEmpty)
        XCTAssertTrue(managedRegularFiles(in: fixture.store.managedRoot).isEmpty)
    }

    func testRemovingStagingRowCancelsPublicationAndDeletesLateOutput() async throws {
        let fixture = try makeAttachmentController()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        let id = try XCTUnwrap(fixture.controller.stagingAttachments.first?.id)
        fixture.controller.removePendingAttachment(id: id)
        await waitUntil({ !fixture.controller.isStagingAttachments }, ticks: 5_000)
        for _ in 0..<50 { await Task.yield() }

        XCTAssertTrue(fixture.controller.pendingAttachments.isEmpty)
        XCTAssertTrue(managedRegularFiles(in: fixture.store.managedRoot).isEmpty)
    }

    func testProviderSwitchIsIgnoredWhileAttachmentIsStaging() throws {
        let fixture = try makeAttachmentController(withProviderFactory: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        fixture.controller.stageAttachments([fixture.source])
        XCTAssertTrue(fixture.controller.isStagingAttachments)
        fixture.controller.switchProvider(to: .codex)

        XCTAssertEqual(fixture.controller.providerKind, .claude)
    }

    func testCombinedImageByteLimitIncludesExactBoundary() {
        let limit: Int64 = 20 * 1_024 * 1_024
        XCTAssertTrue(ChatSessionController.acceptsImageBytes(existing: limit - 1, adding: 1))
        XCTAssertFalse(ChatSessionController.acceptsImageBytes(existing: limit, adding: 1))
    }

    /// Controller wired with a factory so switchProvider works (mirrors the
    /// existing switch test's shape at line ~392).
    private func makeCodexControllerWithFactory(
        claude: MockAgentProvider
    ) -> (ChatSessionController, MockAgentProvider) {
        let codex = MockAgentProvider(kind: .codex)
        codex.setCatalog(CodexCatalog(
            models: [CodexModelInfo(id: "m", displayName: "M", description: nil,
                                    efforts: [], defaultEffort: nil, isDefault: false, hidden: false)],
            fetchedOK: true))
        let controller = ChatSessionController(
            provider: codex, transcript: SpyTranscriptSink(),
            reference: ChatReference(id: 1, title: "T", authors: ""),
            workspaceURL: URL(fileURLWithPath: "/tmp/ws"), gate: AssistantTurnGate(),
            webAccess: true, modelOverride: nil, effortOverride: "medium",
            autoApprove: false, codexSandbox: .readOnly,
            providerFactory: { kind in kind == .claude ? claude : codex })
        return (controller, codex)
    }
}

// MARK: - Test doubles

private final class ControllerRehomeRecoveryFileManager: FileManager {
    private var armed = false
    private var sourceDirectory: URL?
    private var originalRemovalCalls = 0
    private var didFailOriginalRemoval = false

    func armCleanupAndRestorationFailure() {
        armed = true
    }

    override func removeItem(at url: URL) throws {
        if armed {
            let parent = url.deletingLastPathComponent().standardizedFileURL
            if sourceDirectory == nil {
                sourceDirectory = parent
            }
            if parent == sourceDirectory {
                originalRemovalCalls += 1
                if originalRemovalCalls == 2 {
                    didFailOriginalRemoval = true
                    throw InjectedFailure()
                }
            }
        }
        try super.removeItem(at: url)
    }

    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        if armed, didFailOriginalRemoval {
            throw InjectedFailure()
        }
        try super.copyItem(at: srcURL, to: dstURL)
    }

    private struct InjectedFailure: Error {}
}

/// A provider whose event stream the test drives explicitly. Thread-safe via a lock
/// (`send` is a nonisolated protocol requirement).
final class MockAgentProvider: AgentProvider, @unchecked Sendable {
    let kind: AgentProviderKind
    private let lock = NSLock()
    private var _requests: [AgentTurnRequest] = []
    private var _cancelCount = 0
    private var _streamCancellationCount = 0
    private var _approvals: [(String, ApprovalDecision)] = []
    private var _availability: AgentAvailability
    private var _availabilityCallCount = 0
    private var _availabilityHold = false
    private var _availabilityReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var _availabilityProbeWaiters: [CheckedContinuation<Void, Never>] = []
    private var _continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    private var _streamingWaiters: [CheckedContinuation<Void, Never>] = []
    private var _transcripts: [String: [ChatRenderMessage]] = [:]
    private var _transcriptWasAdmitted = true
    private var _transcriptCallCount = 0
    private var _transcriptHold = false
    private var _transcriptWaiters: [CheckedContinuation<Void, Never>] = []
    private var _searches: [(query: String, limit: Int, referenceID: Int64?)] = []
    private var _searchResults: [AgentSessionSummary] = []
    private var _recentsCalls: [(limit: Int, referenceID: Int64?, deadline: Date?)] = []
    private var _recentResult: AgentSessionQueryResult?
    private var _catalog: CodexCatalog?
    private var _catalogCallCount = 0
    private var _catalogHold = false
    private var _catalogReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var _catalogProbeWaiters: [CheckedContinuation<Void, Never>] = []

    func setCatalog(_ catalog: CodexCatalog?) {
        lock.lock(); defer { lock.unlock() }; _catalog = catalog
    }

    func availableModels() async -> CodexCatalog? {
        lock.withLock { _catalogCallCount += 1 }
        // Park when held so a test can interleave a provider switch before this
        // fetch returns (mirrors the availability-hold pattern below).
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if _catalogHold {
                _catalogReleaseWaiters.append(cont)
                let probeWaiters = _catalogProbeWaiters
                _catalogProbeWaiters = []
                lock.unlock()
                for waiter in probeWaiters { waiter.resume() }
            } else {
                lock.unlock()
                cont.resume()
            }
        }
        lock.lock(); defer { lock.unlock() }; return _catalog
    }

    var catalogCallCount: Int {
        lock.withLock { _catalogCallCount }
    }

    /// Make `availableModels` block until `releaseCatalog()`.
    func holdCatalog() {
        lock.lock(); defer { lock.unlock() }; _catalogHold = true
    }

    func releaseCatalog() {
        lock.lock()
        _catalogHold = false
        let waiters = _catalogReleaseWaiters
        _catalogReleaseWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    /// Await until a held `availableModels()` call has entered and parked.
    func waitUntilCatalogProbing() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !_catalogReleaseWaiters.isEmpty {
                lock.unlock(); c.resume(); return
            }
            _catalogProbeWaiters.append(c); lock.unlock()
        }
    }

    init(kind: AgentProviderKind = .claude,
         availability: AgentAvailability = .installed(version: "test", path: "/fake/claude")) {
        self.kind = kind
        self._availability = availability
    }

    func isAvailable() async -> AgentAvailability {
        lock.withLock { _availabilityCallCount += 1 }
        // Park when held so a test can interleave a switch before this probe returns
        // (mirrors the transcript-hold pattern below).
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if _availabilityHold {
                _availabilityReleaseWaiters.append(cont)
                let probeWaiters = _availabilityProbeWaiters
                _availabilityProbeWaiters = []
                lock.unlock()
                for waiter in probeWaiters { waiter.resume() }
            } else {
                lock.unlock()
                cont.resume()
            }
        }
        lock.lock(); defer { lock.unlock() }; return _availability
    }

    var availabilityCallCount: Int {
        lock.withLock { _availabilityCallCount }
    }

    /// Make `isAvailable` block until `releaseAvailability()`.
    func holdAvailability() {
        lock.lock(); defer { lock.unlock() }; _availabilityHold = true
    }

    func releaseAvailability() {
        lock.lock()
        _availabilityHold = false
        let waiters = _availabilityReleaseWaiters
        _availabilityReleaseWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    /// Await until a held `isAvailable()` call has entered and parked.
    func waitUntilAvailabilityProbing() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !_availabilityReleaseWaiters.isEmpty {
                lock.unlock(); c.resume(); return
            }
            _availabilityProbeWaiters.append(c); lock.unlock()
        }
    }

    func setTranscript(_ rows: [ChatRenderMessage], for sessionID: String) {
        lock.lock(); defer { lock.unlock() }; _transcripts[sessionID] = rows
    }

    func setTranscriptAdmission(_ wasAdmitted: Bool) {
        lock.lock(); defer { lock.unlock() }
        _transcriptWasAdmitted = wasAdmitted
    }

    /// Make `sessionTranscript` block until `releaseTranscripts()` — lets tests
    /// interleave a send with an in-flight resume restore.
    func holdTranscripts() {
        lock.lock(); defer { lock.unlock() }; _transcriptHold = true
    }

    func releaseTranscripts() {
        lock.lock()
        _transcriptHold = false
        let waiters = _transcriptWaiters
        _transcriptWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    var pendingTranscriptReadCount: Int {
        lock.lock(); defer { lock.unlock() }; return _transcriptWaiters.count
    }

    func sessionTranscript(sessionID: String, workspaceURL: URL) async -> [ChatRenderMessage] {
        lock.lock()
        _transcriptCallCount += 1
        lock.unlock()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if _transcriptHold {
                _transcriptWaiters.append(cont)
                lock.unlock()
            } else {
                lock.unlock()
                cont.resume()
            }
        }
        lock.lock(); defer { lock.unlock() }; return _transcripts[sessionID] ?? []
    }

    func sessionTranscriptResult(
        sessionID: String,
        workspaceURL: URL
    ) async -> AgentTranscriptQueryResult {
        let messages = await sessionTranscript(
            sessionID: sessionID,
            workspaceURL: workspaceURL
        )
        let wasAdmitted = lock.withLock { _transcriptWasAdmitted }
        return AgentTranscriptQueryResult(
            messages: messages,
            wasAdmitted: wasAdmitted
        )
    }

    var transcriptCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return _transcriptCallCount
    }

    func setSearchResults(_ results: [AgentSessionSummary]) {
        lock.lock(); defer { lock.unlock() }; _searchResults = results
    }

    func searchSessionsResult(
        query: String, workspaceURL: URL, limit: Int, referenceID: Int64?,
        deadline: Date?
    ) async -> AgentSessionQueryResult {
        lock.lock(); defer { lock.unlock() }
        _searches.append((query, limit, referenceID))
        return .completed(_searchResults)
    }

    var searches: [(query: String, limit: Int, referenceID: Int64?)] {
        lock.lock(); defer { lock.unlock() }; return _searches
    }

    func setRecentResult(_ result: AgentSessionQueryResult) {
        lock.lock(); defer { lock.unlock() }; _recentResult = result
    }

    func recentSessionsResult(
        workspaceURL: URL, limit: Int, referenceID: Int64?, deadline: Date?
    ) async -> AgentSessionQueryResult {
        lock.lock(); defer { lock.unlock() }
        _recentsCalls.append((limit, referenceID, deadline))
        return _recentResult ?? .completed([])
    }

    var recentsCalls: [(limit: Int, referenceID: Int64?, deadline: Date?)] {
        lock.lock(); defer { lock.unlock() }; return _recentsCalls
    }

    func send(turn: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] termination in
                guard case .cancelled = termination else { return }
                self?.recordStreamCancellation()
            }
            lock.lock()
            _requests.append(turn)
            _continuation = continuation
            let waiters = _streamingWaiters
            _streamingWaiters = []
            lock.unlock()
            for waiter in waiters { waiter.resume() }
        }
    }

    func respondToApproval(id: String, _ decision: ApprovalDecision) {
        lock.lock(); _approvals.append((id, decision)); lock.unlock()
    }

    func cancel() {
        lock.lock()
        _cancelCount += 1
        let continuation = _continuation
        _continuation = nil
        lock.unlock()
        continuation?.finish()
    }

    private func recordStreamCancellation() {
        lock.lock()
        _streamCancellationCount += 1
        _continuation = nil
        lock.unlock()
    }

    // Test controls
    func emit(_ event: AgentEvent) {
        lock.lock(); let c = _continuation; lock.unlock(); c?.yield(event)
    }
    func finishStream() {
        lock.lock(); let c = _continuation; _continuation = nil; lock.unlock(); c?.finish()
    }
    func failStream(_ error: Error) {
        lock.lock(); let c = _continuation; _continuation = nil; lock.unlock(); c?.finish(throwing: error)
    }
    func waitUntilStreaming() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if _continuation != nil { lock.unlock(); c.resume(); return }
            _streamingWaiters.append(c); lock.unlock()
        }
    }

    // Observations
    var requests: [AgentTurnRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    var lastRequest: AgentTurnRequest? { requests.last }
    var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return _cancelCount }
    var streamCancellationCount: Int {
        lock.lock(); defer { lock.unlock() }; return _streamCancellationCount
    }
    var approvals: [(String, ApprovalDecision)] { lock.lock(); defer { lock.unlock() }; return _approvals }
}

/// Records every renderer call so tests can assert the event→render mapping.
@MainActor
final class SpyTranscriptSink: ChatTranscriptSink {
    enum Call: Equatable {
        case reset
        case loadTranscript([ChatRenderMessage])
        case prependTranscript([ChatRenderMessage])
        case addUserMessage(String)
        case addUserPayload(ChatUserMessagePayload)
        case appendDelta(String)
        case commitAssistantMessage(String)
        case addToolChip(String, String?, ToolChipStatus)
        case addPaperGroup(ChatPaperGroup)
        case addNotice(String)
        case setTheme(ChatTheme)
    }

    var calls: [Call] = []

    func reset() { calls.append(.reset) }
    func loadTranscript(_ messages: [ChatRenderMessage]) { calls.append(.loadTranscript(messages)) }
    func prependTranscript(_ messages: [ChatRenderMessage]) {
        calls.append(.prependTranscript(messages))
    }
    func addUserMessage(_ markdown: String) { calls.append(.addUserMessage(markdown)) }
    func addUserMessage(_ payload: ChatUserMessagePayload) { calls.append(.addUserPayload(payload)) }
    func appendDelta(_ text: String) { calls.append(.appendDelta(text)) }
    func commitAssistantMessage(_ markdown: String) { calls.append(.commitAssistantMessage(markdown)) }
    func addToolChip(name: String, detail: String?, status: ToolChipStatus) {
        calls.append(.addToolChip(name, detail, status))
    }
    func addPaperGroup(_ group: ChatPaperGroup) { calls.append(.addPaperGroup(group)) }
    func addNotice(_ markdown: String) { calls.append(.addNotice(markdown)) }
    func setTheme(_ mode: ChatTheme) { calls.append(.setTheme(mode)) }

    var notices: [String] { calls.compactMap { if case .addNotice(let m) = $0 { return m }; return nil } }
}

private final class DatabaseWriterBlocker: @unchecked Sendable {
    private let stateLock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var entered = false

    var hasEntered: Bool {
        stateLock.withLock { entered }
    }

    func hold() {
        stateLock.withLock { entered = true }
        releaseSemaphore.wait()
    }

    func release() {
        releaseSemaphore.signal()
    }
}
#endif
