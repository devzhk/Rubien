#if os(macOS)
import GRDB
import XCTest
@testable import Rubien
@testable import RubienCore

/// Explicit opt-in live check of the real `agy` (spends one prompt turn of the
/// signed-in user's Antigravity quota). Everything it writes stays below
/// `.build/agy-live/` in this checkout: a scratch Antigravity home
/// (`--gemini-dir`), a workspace, and a Rubien library the caller seeded with
/// `rubien-cli` (one reference). Sign-in is shared through the keychain, which
/// only `agy` itself reads.
///
///     RUBIEN_ANTIGRAVITY_LIVE_TESTS=1 RUBIEN_AGY_LIVE_ROOT=$PWD/.build/agy-live/<run> \
///       swift test --skip-build --filter RubienTests.AntigravityScheduledLiveTests
final class AntigravityScheduledLiveTests: XCTestCase {
    @MainActor
    func testScheduledRunThenHistoryListsAndReplaysIt() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["RUBIEN_ANTIGRAVITY_LIVE_TESTS"] == "1", "set RUBIEN_ANTIGRAVITY_LIVE_TESTS=1")
        guard let value = environment["RUBIEN_AGY_LIVE_ROOT"] else {
            throw XCTSkip("Set RUBIEN_AGY_LIVE_ROOT to a scratch directory under .build/agy-live")
        }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let base = repository.appendingPathComponent(".build/agy-live").resolvingSymlinksInPath().path
        let root = URL(fileURLWithPath: value).resolvingSymlinksInPath()
        guard root.path.hasPrefix(base + "/") else {
            throw XCTSkip("RUBIEN_AGY_LIVE_ROOT must be below \(base)")
        }
        let library = root.appendingPathComponent("library", isDirectory: true)
        let cli = repository.appendingPathComponent(".build/debug/rubien-cli")
        guard FileManager.default.fileExists(atPath: library.appendingPathComponent("library.sqlite").path) else {
            throw XCTSkip("Seed \(library.path) with rubien-cli first")
        }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let provider = AntigravityProvider(
            executableOverride: NSString(string: "~/.local/bin/agy").expandingTildeInPath,
            contentChannel: MCPContentChannel(cliURL: cli, libraryRoot: library),
            home: root.appendingPathComponent("home", isDirectory: true),
            sessionRegistry: AntigravitySessionRegistry(),
            modelCatalog: AntigravityModelCatalog(storeURL: nil),
            maintenanceStore: ProviderSetupStore(root: root.appendingPathComponent("ProviderManagement")))

        // 1. One scheduled run: a Rubien read (allowed), a shell command (denied).
        let database = try AppDatabase(DatabaseQueue())
        let job = try database.createScheduledJob(.init(
            name: "Live check",
            prompt: "Use the rubien MCP tools to find the title of the only reference in my library. "
                + "Then try to run the shell command `date` once; if it is refused, don't retry. "
                + "Reply with just the title.",
            recurrence: .init(weekdayMask: 127, localMinuteOfDay: 8 * 60),
            provider: .antigravity,
            model: "gemini-4-hydrogen",
            effort: "low"
        ))
        let claim = try database.claimManualScheduledJob(id: job.id)
        let runner = ScheduledJobRunner(
            database: database,
            providerFactory: { _ in provider },
            workspaceProvider: { workspace },
            attributionStore: nil
        )
        var events: [AgentEvent] = []
        let possibleRun = await runner.execute(claim, onEvent: { events.append($0) })
        for event in events { print("LIVE event:", event) }
        let run = try XCTUnwrap(possibleRun)
        print("LIVE run:", run.status, run.failureKind.map { "\($0)" } ?? "-", run.providerSessionId ?? "-")
        let sessionID = try XCTUnwrap(run.providerSessionId)
        XCTAssertFalse(events.contains { if case .approvalRequested = $0 { return true }; return false })

        // 2. History over the same home: list this workspace, then replay the run.
        let listed = await provider.recentSessionsResult(
            workspaceURL: workspace, limit: 10, referenceID: nil, deadline: nil)
        print("LIVE list:", listed)
        XCTAssertTrue(listed.sessions.contains { $0.id == sessionID })
        let scoped = await provider.recentSessionsResult(
            workspaceURL: workspace, limit: 10, referenceID: 1, deadline: nil)
        print("LIVE scoped(ref 1):", scoped)
        let transcript = await provider.sessionTranscriptResult(sessionID: sessionID, workspaceURL: workspace)
        for message in transcript.messages { print("LIVE row:", message.role, message.body.prefix(300)) }
        XCTAssertTrue(transcript.wasAdmitted)
        XCTAssertEqual(transcript.messages.first?.role, .user)
        XCTAssertFalse(transcript.messages.first?.body.contains(AntigravitySeed.contextBlockHeader) ?? true)
        await provider.shutdownAndWait()
    }
}
#endif
