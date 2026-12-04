#if os(macOS)
import Darwin
import Foundation
import RubienCore

// MARK: - AntigravityProvider (Phase 2)
//
// Drives Google Antigravity CLI through its Agent Client Protocol server
// (`agy acp`, JSON-RPC 2.0 over stdio). Plan: Docs/plans/2026-12-03-antigravity-provider.md.
//
//   • Process (decision 8): one `agy acp` per provider instance (one per chat
//     controller), spawned lazily on the first turn, reaped after an idle interval
//     and on `shutdown()`. Rubien never prewarms: `session/new` persists a
//     conversation.
//   • Home (decision 1): every process gets `--gemini-dir <Rubien Application
//     Support>/ProviderData/antigravity`, so Rubien conversations, MCP config, and
//     settings stay out of the user's own `~/.gemini`; sign-in is shared through
//     the keyring.
//   • Session ownership (decision 5): a session is attached to at most one live
//     process. `AntigravitySessionRegistry` makes another provider instance reap
//     its process before this one reattaches the same session.
//   • Tools (decision 2): the turn ends on the first tool outside
//     `ACPToolPolicy`; Rubien's tools arrive normalized as `rubien/<tool>` so the
//     controller's approval policy applies unchanged (decision 4).

private struct AntigravityProviderEvent: Sendable {
    let event: AgentEvent
    let providerItemID: String?
}

/// Rubien's own Antigravity home. Per machine, outside the (possibly synced)
/// library root, beside Rubien's provider-management state.
enum AntigravityHome {
    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/Rubien/ProviderData/antigravity",
                isDirectory: true)
    }

    /// Where the discovered model catalog is cached (beside, not inside, the home
    /// Antigravity populates).
    static var defaultCatalogURL: URL {
        defaultURL.deletingLastPathComponent()
            .appendingPathComponent("antigravity-model-catalog.json")
    }

    static func prepare(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }
}

/// The exact `agy` argv and child environment, verifiable without spawning.
enum AntigravityInvocation {
    static let binaryName = "agy"

    static func arguments(home: URL) -> [String] {
        ["acp", "--gemini-dir", home.path]
    }

    /// The shared minimal allowlisted environment (`HOME` keeps the keyring
    /// sign-in reachable) plus the updater opt-out (decision 7). Rubien adds no
    /// telemetry or log flags for Claude or Codex, so none are added here.
    static func environment(binaryDirectory: String) -> [String: String] {
        var environment = SpawnedAgentProcess.minimalEnvironment(binaryDirectory: binaryDirectory)
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        return environment
    }

    static func resolveExecutable(override: String?) -> String? {
        AgentBinaryProbe.resolveExecutable(
            override: override,
            candidates: AgentProviderKind.antigravity.setupCandidates(
                home: FileManager.default.homeDirectoryForCurrentUser),
            binaryName: binaryName)
    }
}

final class AntigravityProvider: AgentProvider {
    let kind: AgentProviderKind = .antigravity

    private let engine: AntigravityEngine
    private let tokens = AntigravityTurnTokens()

    init(
        executableOverride: String? = nil,
        contentChannel: MCPContentChannel? = nil,
        home: URL = AntigravityHome.defaultURL,
        idleTimeout: Duration = AntigravityEngine.defaultIdleTimeout,
        requestTimeout: TimeInterval = 30,
        cancelSettleTimeout: TimeInterval = AntigravityEngine.defaultCancelSettleTimeout,
        sessionRegistry: AntigravitySessionRegistry = .shared,
        modelCatalog: AntigravityModelCatalog = .shared,
        maintenanceStore: ProviderSetupStore = .standard
    ) {
        engine = AntigravityEngine(
            executableOverride: executableOverride,
            contentChannel: contentChannel,
            home: home,
            idleTimeout: idleTimeout,
            requestTimeout: requestTimeout,
            cancelSettleTimeout: cancelSettleTimeout,
            registry: sessionRegistry,
            catalog: modelCatalog,
            maintenanceStore: maintenanceStore)
    }

    func isAvailable() async -> AgentAvailability {
        await engine.isAvailable()
    }

    func send(turn: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        forwardingAgentStream(
            providerEvents(turn: turn, token: UUID(), identityObserver: nil)
        ) { $0.event }
    }

    func sendEnvelopes(
        turn: AgentTurnRequest,
        attempt: AssistantAttemptIdentity,
        identityObserver: AgentIdentityObserver?
    ) -> AsyncThrowingStream<AgentEventEnvelope, Error> {
        forwardingAgentStream(
            providerEvents(turn: turn, token: attempt.workID, identityObserver: identityObserver)
        ) { event in
            AgentEventEnvelope(attempt: attempt, providerItemID: event.providerItemID, event: event.event)
        }
    }

    private func providerEvents(
        turn: AgentTurnRequest,
        token: UUID,
        identityObserver: AgentIdentityObserver?
    ) -> AsyncThrowingStream<AntigravityProviderEvent, Error> {
        guard tokens.beginSend(token) else {
            Task { await identityObserver?.close() }
            return AsyncThrowingStream { $0.finish() }
        }
        let engine = self.engine
        let tokens = self.tokens
        return AsyncThrowingStream { continuation in
            // Dropping the stream ends THE TURN (`session/cancel`); the process
            // lives on for the next turn until the idle reap.
            continuation.onTermination = { termination in
                tokens.clear(ifCurrent: token)
                guard case .cancelled = termination else { return }
                Task { await engine.cancel(token: token) }
            }
            Task {
                await engine.startTurn(
                    token: token, request: turn,
                    continuation: continuation, identityObserver: identityObserver)
            }
        }
    }

    func respondToApproval(id: String, _ decision: ApprovalDecision) {
        let engine = self.engine
        Task { await engine.respond(id: id, decision: decision) }
    }

    func cancel() {
        guard let token = tokens.current else { return }
        let engine = self.engine
        Task { await engine.cancel(token: token) }
    }

    /// Window close: cancel the live turn, answer any pending permission as
    /// cancelled, close stdin, then a bounded terminate.
    func shutdown() {
        tokens.close()
        let engine = self.engine
        Task { await engine.shutdown() }
    }

    /// Deterministic test seam: shutdown that returns once the process is gone.
    func shutdownAndWait() async {
        tokens.close()
        await engine.shutdown()
    }

    /// Models discovered from this binary version's sessions (decision 10). `agy
    /// models` cannot be used: it has no `--gemini-dir` and writes into
    /// `~/.gemini`. Never spends a model call or creates a session.
    func availableModels() async -> AgentModelCatalog? {
        await engine.availableModels()
    }

    /// Test seam: the live process id, if any.
    func processIDForTesting() async -> pid_t? {
        await engine.processIDForTesting()
    }
}

/// Token ownership for the synchronous `cancel()` (same shape as Codex's).
private final class AntigravityTurnTokens: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UUID?
    private var isClosed = false

    var current: UUID? {
        lock.lock(); defer { lock.unlock() }
        return token
    }

    func beginSend(_ token: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed else { return false }
        self.token = token
        return true
    }

    func clear(ifCurrent candidate: UUID) {
        lock.lock()
        if token == candidate { token = nil }
        lock.unlock()
    }

    func close() {
        lock.lock()
        isClosed = true
        token = nil
        lock.unlock()
    }
}

// MARK: - Session ownership (decision 5)

/// Process-wide owner table: an Antigravity session is attached to at most one
/// live `agy acp`. Two processes attached to one session both succeed and the
/// last writer silently drops the other's turn (Phase 0), so a provider that
/// wants a session another instance holds asks that instance to release it — it
/// reaps its process — before attaching. A busy owner refuses.
actor AntigravitySessionRegistry {
    static let shared = AntigravitySessionRegistry()

    typealias Release = @Sendable (_ sessionID: String) async -> Bool

    private struct Owner {
        let id: UUID
        let release: Release
    }

    private var owners: [String: Owner] = [:]

    init() {}

    /// Claim `sessionID` for `ownerID`. Returns false when the current owner is
    /// busy with a turn on it.
    func claim(_ sessionID: String, ownerID: UUID, release: @escaping Release) async -> Bool {
        if let existing = owners[sessionID], existing.id != ownerID {
            guard await existing.release(sessionID) else { return false }
            // The release ran outside this actor; someone else may have claimed.
            if let current = owners[sessionID], current.id != existing.id, current.id != ownerID {
                return false
            }
        }
        owners[sessionID] = Owner(id: ownerID, release: release)
        return true
    }

    func relinquish(_ sessionID: String, ownerID: UUID) {
        if owners[sessionID]?.id == ownerID { owners[sessionID] = nil }
    }

    func owner(of sessionID: String) -> UUID? { owners[sessionID]?.id }
}

// MARK: - Model catalog cache (decision 10)

/// The catalog Antigravity reports in a session's `configOptions`, cached per
/// binary version in memory and on disk, so the picker works before the first
/// turn after a relaunch. A new `agy` version starts empty until its first
/// session reports its models. Antigravity's own default model (the current value
/// a brand-new session reports; Rubien's home carries no model setting) is listed
/// first and marked `isDefault`, so the controller's "seed the first model" rule
/// lands on it.
actor AntigravityModelCatalog {
    static let shared = AntigravityModelCatalog(storeURL: AntigravityHome.defaultCatalogURL)

    private struct Stored: Codable {
        struct Choice: Codable {
            let value: String
            let name: String
        }
        let version: String
        let defaultModel: String?
        let models: [Choice]
        let efforts: [Choice]
    }

    private let storeURL: URL?
    private var byVersion: [String: AgentModelCatalog] = [:]
    private var loadedStore = false

    init(storeURL: URL?) {
        self.storeURL = storeURL
    }

    /// Record a discovered catalog. `defaultModel` is known only from
    /// `session/new`; otherwise the previously recorded default is kept.
    func record(_ discovered: AgentModelCatalog, version: String, defaultModel: String?) {
        guard discovered.fetchedOK, !discovered.models.isEmpty else { return }
        loadStoreIfNeeded()
        let fallbackDefault = byVersion[version]?.models.first(where: \.isDefault)?.id
        let catalog = Self.ordered(discovered, defaultModel: defaultModel ?? fallbackDefault)
        guard byVersion[version] != catalog else { return }
        byVersion[version] = catalog
        guard let storeURL else { return }
        let stored = Stored(
            version: version,
            defaultModel: catalog.models.first(where: \.isDefault)?.id,
            models: catalog.models.map { .init(value: $0.id, name: $0.displayName) },
            efforts: (catalog.models.first?.efforts ?? []).map { .init(value: $0.value, name: $0.label) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(stored) else { return }
        try? FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: storeURL, options: .atomic)
    }

    func catalog(version: String) -> AgentModelCatalog? {
        loadStoreIfNeeded()
        return byVersion[version]
    }

    private static func ordered(_ catalog: AgentModelCatalog, defaultModel: String?) -> AgentModelCatalog {
        guard let defaultModel, let index = catalog.models.firstIndex(where: { $0.id == defaultModel })
        else { return catalog }
        var models = catalog.models
        let model = models.remove(at: index)
        models.insert(
            AgentModelInfo(
                id: model.id, displayName: model.displayName, description: model.description,
                efforts: model.efforts, defaultEffort: model.defaultEffort,
                isDefault: true, hidden: model.hidden),
            at: 0)
        return AgentModelCatalog(models: models, fetchedOK: catalog.fetchedOK)
    }

    private func loadStoreIfNeeded() {
        guard !loadedStore else { return }
        loadedStore = true
        guard let storeURL,
              let data = try? Data(contentsOf: storeURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              byVersion[stored.version] == nil
        else { return }
        let efforts = stored.efforts.map { AgentEffortInfo(value: $0.value, label: $0.name, description: nil) }
        let catalog = AgentModelCatalog(
            models: stored.models.map {
                AgentModelInfo(
                    id: $0.value, displayName: $0.name, description: nil,
                    efforts: efforts, defaultEffort: nil, isDefault: false, hidden: false)
            },
            fetchedOK: true)
        byVersion[stored.version] = Self.ordered(catalog, defaultModel: stored.defaultModel)
    }
}

// MARK: - Engine (all mutable state is actor-isolated)

private enum AntigravityTurnFailure: Error {
    case busyElsewhere
    case malformed(String)
}

actor AntigravityEngine {
    /// Idle reap. A process costs ~190 MB (agy plus its `rubien-cli mcp` child);
    /// reattaching costs about a second (`session/resume`) plus config re-apply.
    /// Five minutes keeps a conversation in active use warm across reading pauses
    /// while bounding what an idle reader window holds. Reaping also ends any
    /// background task that slipped past the tool allowlist.
    static let defaultIdleTimeout: Duration = .seconds(300)
    /// After `session/cancel`, how long the prompt may take to return `cancelled`
    /// before the process is reaped instead (Phase 0: cancel is prompt).
    static let defaultCancelSettleTimeout: TimeInterval = 5
    /// `session/load` replays the whole conversation; give it more room.
    static let loadTimeoutMultiplier: Double = 3

    private final class Runtime {
        let generation: Int
        let connection: ACPConnection
        let executablePath: String
        var info: ACPInitializeResult?
        var attachedSessionID: String?
        var appliedModel: String?
        var appliedEffort: String?

        init(generation: Int, connection: ACPConnection, executablePath: String) {
            self.generation = generation
            self.connection = connection
            self.executablePath = executablePath
        }
    }

    private final class Turn {
        struct Permission {
            let rpcID: ACPMessageID
            let request: ACPPermissionRequest
        }

        let token: UUID
        let request: AgentTurnRequest
        let continuation: AsyncThrowingStream<AntigravityProviderEvent, Error>.Continuation
        let identityObserver: AgentIdentityObserver?
        var mapper: ACPTurnMapper
        var runtimeGeneration: Int?
        var sessionID: String?
        var promptInFlight = false
        var cancelled = false
        var policyStopped = false
        var retired = false
        var permissions: [String: Permission] = [:]
        var settleTask: Task<Void, Never>?

        init(
            token: UUID,
            request: AgentTurnRequest,
            continuation: AsyncThrowingStream<AntigravityProviderEvent, Error>.Continuation,
            identityObserver: AgentIdentityObserver?
        ) {
            self.token = token
            self.request = request
            self.continuation = continuation
            self.identityObserver = identityObserver
            self.mapper = ACPTurnMapper(textIDPrefix: "agy:\(token.uuidString.lowercased())")
        }
    }

    private let executableOverride: String?
    private let contentChannel: MCPContentChannel?
    private let home: URL
    private let idleTimeout: Duration
    private let requestTimeout: TimeInterval
    private let cancelSettleTimeout: TimeInterval
    private let registry: AntigravitySessionRegistry
    private let catalog: AntigravityModelCatalog
    private let maintenanceStore: ProviderSetupStore
    private let ownerID = UUID()
    private let logger = RubienLogger(subsystem: "com.rubien.assistant", category: "AntigravityProvider")

    private var runtime: Runtime?
    private var nextGeneration = 1
    private var closingTask: Task<Void, Never>?
    private var turn: Turn?
    private var cancelledTokens: Set<UUID> = []
    private var slotBusy = false
    private var slotWaiters: [CheckedContinuation<Void, Never>] = []
    private var isShutDown = false
    private var idleTask: Task<Void, Never>?
    /// Shared with the setup model (`AntigravityAuthState`): set on `-32000`,
    /// cleared when a session opens, a sign-in succeeds, or the user rechecks.
    private var authState: AntigravityAuthState { .forHome(home) }
    private var resolution: (path: String, version: String, fingerprint: ProviderBinaryFingerprint?)?

    init(
        executableOverride: String?,
        contentChannel: MCPContentChannel?,
        home: URL,
        idleTimeout: Duration,
        requestTimeout: TimeInterval,
        cancelSettleTimeout: TimeInterval,
        registry: AntigravitySessionRegistry,
        catalog: AntigravityModelCatalog,
        maintenanceStore: ProviderSetupStore
    ) {
        self.executableOverride = executableOverride
        self.contentChannel = contentChannel
        self.home = home
        self.idleTimeout = idleTimeout
        self.requestTimeout = requestTimeout
        self.cancelSettleTimeout = cancelSettleTimeout
        self.registry = registry
        self.catalog = catalog
        self.maintenanceStore = maintenanceStore
    }

    // MARK: Turn lifecycle

    fileprivate func startTurn(
        token: UUID,
        request: AgentTurnRequest,
        continuation: AsyncThrowingStream<AntigravityProviderEvent, Error>.Continuation,
        identityObserver: AgentIdentityObserver?
    ) async {
        guard !isShutDown, cancelledTokens.remove(token) == nil else {
            continuation.finish()
            await identityObserver?.close()
            return
        }
        // One prompt at a time per process: a turn queued behind a cancelled one
        // waits until that prompt settles (bounded by the cancel settle timeout).
        await acquireSlot()
        guard !isShutDown, cancelledTokens.remove(token) == nil else {
            releaseSlot()
            continuation.finish()
            await identityObserver?.close()
            return
        }
        let turn = Turn(
            token: token, request: request,
            continuation: continuation, identityObserver: identityObserver)
        self.turn = turn
        idleTask?.cancel()
        idleTask = nil
        await run(turn)
    }

    private func run(_ turn: Turn) async {
        do {
            let attachments = try Self.attachmentBlocks(turn.request.attachments)
            let runtime = try await ensureRuntime(workspace: turn.request.workspaceURL)
            turn.runtimeGeneration = runtime.generation
            guard try await proceed(turn) else { return }

            let session = try await ensureSession(turn, runtime: runtime)
            authState.markSignedIn()
            turn.sessionID = session.id
            await turn.identityObserver?.sessionStarted(session.id, runtimeGeneration: nil)
            emit(turn, .sessionStarted(sessionID: session.id))
            if let notice = session.notice { emit(turn, .providerNotice(notice)) }
            try await applyConfiguration(turn, runtime: runtime, sessionID: session.id, attachedNow: session.attachedNow)
            guard try await proceed(turn) else { return }

            var blocks = attachments
            if session.fresh, runtime.info?.supportsSystemPromptAppend != true {
                blocks.insert(.text(AntigravitySeed.contextBlock(seed: turn.request.seed)), at: 0)
            }
            blocks.append(.text(turn.request.prompt))
            turn.promptInFlight = true
            let token = turn.token
            let result = try await runtime.connection.request(
                "session/prompt",
                params: ACPProtocol.promptParams(sessionID: session.id, blocks: blocks),
                timeout: nil,
                onResponse: { [weak self] in await self?.promptReturned(token: token) })
            // Every update that preceded the result has been mapped, and none that
            // followed it was (ordered reader + `promptReturned`).
            turn.promptInFlight = false
            for mapped in turn.mapper.finish(ACPPromptResult(result.value)) {
                emit(turn, mapped.event, itemID: mapped.providerItemID)
            }
            await retire(turn)
        } catch {
            turn.promptInFlight = false
            await fail(turn, error)
        }
    }

    /// Runs in frame order as the prompt's result arrives: later updates (work
    /// that outlived the prompt) are not this turn's.
    private func promptReturned(token: UUID) {
        if let turn, turn.token == token { turn.promptInFlight = false }
    }

    /// Between setup steps: a cancelled turn ends interrupted before prompting.
    private func proceed(_ turn: Turn) async throws -> Bool {
        guard !turn.cancelled, !isShutDown else {
            emit(turn, .turnCompleted(outcome: .interrupted, usage: nil))
            await retire(turn)
            return false
        }
        return true
    }

    private func fail(_ turn: Turn, _ error: Error) async {
        guard !turn.retired else { return }
        switch error {
        case let error as AgentProviderError:
            turn.continuation.finish(throwing: error)
        case ACPConnectionError.remote(let remote) where remote.isAuthenticationRequired:
            authState.markSignedOut()
            emit(turn, .providerNotice(
                "Antigravity isn’t signed in. Sign in from Settings → Assistant, or run `agy` in Terminal, choose Sign in with Google, then recheck."))
            emit(turn, .turnCompleted(outcome: .failed, usage: nil))
        case ACPConnectionError.remote(let remote):
            emit(turn, .providerNotice("Antigravity reported an error: \(remote.message)"))
            emit(turn, .turnCompleted(outcome: .failed, usage: nil))
        case ACPConnectionError.closed(let notice):
            if turn.cancelled || isShutDown {
                emit(turn, .turnCompleted(outcome: .interrupted, usage: nil))
            } else {
                emit(turn, .providerNotice(notice ?? "Antigravity stopped before the turn finished."))
                emit(turn, .turnCompleted(outcome: .failed, usage: nil))
            }
        case ACPConnectionError.timedOut(let method):
            emit(turn, .providerNotice("Antigravity didn’t respond to \(method). Try again."))
            emit(turn, .turnCompleted(outcome: .failed, usage: nil))
            // A wedged process is not reused.
            await teardownRuntime()
        case AntigravityTurnFailure.busyElsewhere:
            emit(turn, .providerNotice("This conversation is busy in another window. Try again in a moment."))
            emit(turn, .turnCompleted(outcome: .failed, usage: nil))
        case AntigravityTurnFailure.malformed(let what):
            emit(turn, .providerNotice("Antigravity sent an unexpected reply (\(what))."))
            emit(turn, .turnCompleted(outcome: .failed, usage: nil))
        default:
            emit(turn, .providerNotice("Antigravity failed: \(error.localizedDescription)"))
            emit(turn, .turnCompleted(outcome: .failed, usage: nil))
        }
        await retire(turn)
    }

    private func retire(_ turn: Turn) async {
        guard !turn.retired else { return }
        turn.retired = true
        turn.settleTask?.cancel()
        turn.continuation.finish()
        await answerPermissionsCancelled(turn)
        cancelledTokens.remove(turn.token)
        if self.turn === turn { self.turn = nil }
        await turn.identityObserver?.close()
        releaseSlot()
        scheduleIdleReap()
    }

    private func emit(_ turn: Turn, _ event: AgentEvent, itemID: String? = nil) {
        guard !turn.retired else { return }
        turn.continuation.yield(AntigravityProviderEvent(event: event, providerItemID: itemID))
    }

    // MARK: Slot

    private func acquireSlot() async {
        guard slotBusy else {
            slotBusy = true
            return
        }
        await withCheckedContinuation { slotWaiters.append($0) }
    }

    private func releaseSlot() {
        if slotWaiters.isEmpty {
            slotBusy = false
        } else {
            slotWaiters.removeFirst().resume()
        }
    }

    // MARK: Runtime

    private func ensureRuntime(workspace: URL) async throws -> Runtime {
        if let closingTask { await closingTask.value }
        if let runtime, await !runtime.connection.isClosed { return runtime }
        runtime = nil
        guard let path = AntigravityInvocation.resolveExecutable(override: executableOverride) else {
            throw AgentProviderError.executableNotFound(executableOverride ?? AntigravityInvocation.binaryName)
        }
        do {
            try AntigravityHome.prepare(home)
        } catch {
            throw AgentProviderError.providerUnavailable(
                "Rubien couldn’t create Antigravity’s folder at \(home.path).")
        }
        let generation = nextGeneration
        nextGeneration += 1
        let handlers = ACPConnectionHandlers(
            notification: { [weak self] method, params in
                await self?.handleNotification(generation: generation, method: method, params: params)
            },
            request: { [weak self] id, method, params in
                await self?.handleRequest(generation: generation, id: id, method: method, params: params)
            })
        let connection: ACPConnection
        do {
            connection = try ACPConnection.spawn(
                executablePath: path,
                arguments: AntigravityInvocation.arguments(home: home),
                environment: AntigravityInvocation.environment(
                    binaryDirectory: (path as NSString).deletingLastPathComponent),
                workingDirectory: workspace.path,
                handlers: handlers)
        } catch let error as AgentProviderError {
            throw error
        } catch {
            throw AgentProviderError.spawnFailed(code: -1)
        }
        let runtime = Runtime(generation: generation, connection: connection, executablePath: path)
        self.runtime = runtime
        await connection.start()
        logger.info("agy acp spawned pid=\(connection.pid) generation=\(generation)")
        do {
            let result = try await connection.request(
                "initialize",
                params: ACPProtocol.initializeParams(
                    clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"),
                timeout: requestTimeout)
            runtime.info = ACPInitializeResult(result.value)
            if runtime.info?.supportsSystemPromptAppend != true {
                logger.notice("agy acp does not advertise systemPrompt.append; using a first-turn context block")
            }
        } catch {
            await teardownRuntime()
            throw error
        }
        return runtime
    }

    /// Close the live process (stdin EOF, then bounded terminate) and release its
    /// session. A replacement process waits for this to finish.
    private func teardownRuntime() async {
        guard let runtime else {
            if let closingTask { await closingTask.value }
            return
        }
        self.runtime = nil
        let registry = self.registry
        let ownerID = self.ownerID
        let sessionID = runtime.attachedSessionID
        let task = Task {
            await runtime.connection.close()
            if let sessionID { await registry.relinquish(sessionID, ownerID: ownerID) }
        }
        closingTask = task
        await task.value
        if closingTask == task { closingTask = nil }
    }

    private func scheduleIdleReap() {
        idleTask?.cancel()
        guard let generation = runtime?.generation, !isShutDown else { return }
        let timeout = idleTimeout
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.idleExpired(generation: generation)
        }
    }

    private func idleExpired(generation: Int) async {
        guard turn == nil, let runtime, runtime.generation == generation else { return }
        logger.info("reaping idle agy acp generation=\(generation)")
        await teardownRuntime()
    }

    // MARK: Sessions

    private struct AttachedSession {
        let id: String
        /// Created or (re)attached during this turn: configuration is re-applied.
        let attachedNow: Bool
        /// A brand-new conversation (the seed fallback applies).
        let fresh: Bool
        let notice: String?
    }

    private func ensureSession(_ turn: Turn, runtime: Runtime) async throws -> AttachedSession {
        let desired = turn.request.resumeSessionID.flatMap { $0.isEmpty ? nil : $0 }
        if let attached = runtime.attachedSessionID, desired == attached {
            return AttachedSession(id: attached, attachedNow: false, fresh: false, notice: nil)
        }
        if let previous = runtime.attachedSessionID {
            await detach(previous, runtime: runtime)
        }
        let cwd = turn.request.workspaceURL.path
        let servers = contentChannel.map {
            [$0.acpServerEntry(readOnly: turn.request.executionMode == .scheduled)]
        } ?? []
        var notice: String?

        if let desired {
            let claimed = await registry.claim(desired, ownerID: ownerID) { [weak self] sessionID in
                await self?.releaseForAnotherOwner(sessionID) ?? true
            }
            guard claimed else { throw AntigravityTurnFailure.busyElsewhere }
            let params = ACPProtocol.sessionAttachParams(sessionID: desired, cwd: cwd, mcpServers: servers)
            // Resume first: fast, no replay, seed and context kept (decision 5).
            do {
                let result = try await runtime.connection.request(
                    "session/resume", params: params, timeout: requestTimeout)
                await attached(desired, setup: ACPSessionSetup(result.value), isNew: false, runtime: runtime)
                return AttachedSession(id: desired, attachedNow: true, fresh: false, notice: nil)
            } catch ACPConnectionError.remote(let error) where !error.isAuthenticationRequired {
                logger.info("session/resume failed (\(error.code)); falling back to session/load")
            }
            // Load replays history as updates; no prompt is in flight, so the
            // notification handler drops every one of them.
            do {
                let result = try await runtime.connection.request(
                    "session/load", params: params,
                    timeout: requestTimeout * Self.loadTimeoutMultiplier)
                await attached(desired, setup: ACPSessionSetup(result.value), isNew: false, runtime: runtime)
                return AttachedSession(id: desired, attachedNow: true, fresh: false, notice: nil)
            } catch ACPConnectionError.remote(let error) where error.code == ACPRemoteError.sessionNotFound {
                await registry.relinquish(desired, ownerID: ownerID)
                notice = "Antigravity couldn’t find the earlier conversation, so this message starts a new one."
            }
        }

        let append = runtime.info?.supportsSystemPromptAppend == true
            ? AntigravitySeed.instructions(seed: turn.request.seed) : nil
        let result = try await runtime.connection.request(
            "session/new",
            params: ACPProtocol.sessionNewParams(cwd: cwd, mcpServers: servers, systemPromptAppend: append),
            timeout: requestTimeout)
        let setup = ACPSessionSetup(result.value)
        guard let sessionID = setup.sessionID, !sessionID.isEmpty else {
            throw AntigravityTurnFailure.malformed("session/new without a session id")
        }
        _ = await registry.claim(sessionID, ownerID: ownerID) { [weak self] sessionID in
            await self?.releaseForAnotherOwner(sessionID) ?? true
        }
        await attached(sessionID, setup: setup, isNew: true, runtime: runtime)
        return AttachedSession(id: sessionID, attachedNow: true, fresh: true, notice: notice)
    }

    private func attached(
        _ sessionID: String, setup: ACPSessionSetup, isNew: Bool, runtime: Runtime
    ) async {
        runtime.attachedSessionID = sessionID
        runtime.appliedModel = setup.model
        runtime.appliedEffort = setup.thoughtLevel
        // A brand-new session reports Antigravity's own default model.
        await recordCatalog(setup.configOptions, defaultModel: isNew ? setup.model : nil, runtime: runtime)
    }

    /// Leave the attached session before this process attaches another, so a
    /// process never holds more than the one session it is using.
    private func detach(_ sessionID: String, runtime: Runtime) async {
        runtime.attachedSessionID = nil
        runtime.appliedModel = nil
        runtime.appliedEffort = nil
        if runtime.info?.supportsClose == true {
            _ = try? await runtime.connection.request(
                "session/close", params: ACPProtocol.sessionParams(sessionID: sessionID),
                timeout: min(requestTimeout, 5))
        }
        await registry.relinquish(sessionID, ownerID: ownerID)
    }

    /// Another provider instance wants `sessionID`. Reap this process (the only
    /// way to guarantee it no longer writes to the session) unless a turn is
    /// using it.
    private func releaseForAnotherOwner(_ sessionID: String) async -> Bool {
        guard let runtime, runtime.attachedSessionID == sessionID else { return true }
        if let turn, !turn.retired { return false }
        idleTask?.cancel()
        await teardownRuntime()
        return true
    }

    // MARK: Configuration (decision 10)

    /// `session/set_config_option` for model and thinking level on every new or
    /// reattached session (both reset to the user's Antigravity defaults) and
    /// whenever the conversation's choice changed. Applied values are read from
    /// each reply, never from a later `config_option_update`.
    private func applyConfiguration(
        _ turn: Turn, runtime: Runtime, sessionID: String, attachedNow: Bool
    ) async throws {
        let model = turn.request.modelOverride.flatMap { $0.isEmpty ? nil : $0 }
        let effort = turn.request.effortOverride.flatMap { $0.isEmpty ? nil : $0 }
        var changedModel = attachedNow
        for (configID, value) in [(ACPConfigOption.modelID, model), (ACPConfigOption.thoughtLevelID, effort)] {
            guard let value else { continue }
            let applied = configID == ACPConfigOption.modelID ? runtime.appliedModel : runtime.appliedEffort
            guard attachedNow || applied != value else { continue }
            do {
                let result = try await runtime.connection.request(
                    "session/set_config_option",
                    params: ACPProtocol.setConfigOptionParams(
                        sessionID: sessionID, configID: configID, value: value),
                    timeout: requestTimeout)
                let setup = ACPSessionSetup(result.value)
                if let current = setup.model { runtime.appliedModel = current }
                if let current = setup.thoughtLevel { runtime.appliedEffort = current }
                await recordCatalog(setup.configOptions, defaultModel: nil, runtime: runtime)
                if configID == ACPConfigOption.modelID { changedModel = true }
            } catch ACPConnectionError.remote(let error) where !error.isAuthenticationRequired {
                let what = configID == ACPConfigOption.modelID ? "model" : "thinking level"
                emit(turn, .providerNotice(
                    "Antigravity didn’t accept the \(what) “\(value)” (\(error.message)); it uses its own default."))
            }
        }
        if changedModel, let current = runtime.appliedModel {
            emit(turn, .modelResolved(model: current))
        }
    }

    /// Awaited, so the catalog is current before `.modelResolved` reaches the
    /// controller (which then re-reads it).
    private func recordCatalog(
        _ options: [ACPConfigOption], defaultModel: String?, runtime: Runtime
    ) async {
        guard let discovered = ACPProtocol.modelCatalog(from: options),
              let version = await catalogVersion(runtime: runtime)
        else { return }
        await catalog.record(discovered, version: version, defaultModel: defaultModel)
    }

    /// The catalog is keyed by the `--version` string, the one `availableModels`
    /// can know without starting a process.
    private func catalogVersion(runtime: Runtime) async -> String? {
        if let resolution, resolution.path == runtime.executablePath { return resolution.version }
        return await resolveVersion()?.version ?? runtime.info?.agentVersion
    }

    // MARK: Inbound

    private func handleNotification(generation: Int, method: String, params: ACPJSONObject) async {
        guard runtime?.generation == generation, method == "session/update",
              let (sessionID, update) = ACPSessionUpdate.decode(params.value)
        else { return }
        guard let turn, turn.promptInFlight, !turn.retired,
              sessionID == nil || sessionID == turn.sessionID
        else {
            // Setup chatter (`config_option_update`, a load replay) or work that
            // outlived its prompt (a background task): never shown.
            switch update {
            case .agentMessageChunk, .toolCall:
                logger.info("ignored agent output with no prompt in flight (session \(sessionID ?? "?"))")
            default:
                break
            }
            return
        }
        let wasForbidden = turn.mapper.forbiddenTool != nil
        for mapped in turn.mapper.map(update) {
            emit(turn, mapped.event, itemID: mapped.providerItemID)
        }
        if !wasForbidden, let tool = turn.mapper.forbiddenTool {
            await stopForPolicy(turn, tool: tool)
        }
    }

    private func handleRequest(generation: Int, id: ACPMessageID, method: String, params: ACPJSONObject) async {
        guard let runtime, runtime.generation == generation else { return }
        guard method == "session/request_permission" else {
            await runtime.connection.respondError(
                id: id, code: ACPRemoteError.methodNotFound,
                message: "Rubien does not support \(method).")
            return
        }
        guard let request = ACPPermissionRequest(params: params.value),
              let turn, turn.promptInFlight, !turn.retired, !turn.cancelled, !turn.policyStopped,
              request.sessionID == nil || request.sessionID == turn.sessionID
        else {
            await runtime.connection.respond(id: id, result: ACPProtocol.permissionOutcome(selectedOptionID: nil))
            return
        }
        for mapped in turn.mapper.start(request.toolCall) {
            emit(turn, mapped.event, itemID: mapped.providerItemID)
        }
        if let tool = turn.mapper.forbiddenTool {
            await runtime.connection.respond(id: id, result: ACPProtocol.permissionOutcome(selectedOptionID: nil))
            await stopForPolicy(turn, tool: tool)
            return
        }
        guard let name = turn.mapper.normalizedName(for: request.toolCall) else {
            await runtime.connection.respond(id: id, result: ACPProtocol.permissionOutcome(selectedOptionID: nil))
            return
        }
        let uiID = id.uiString
        turn.permissions[uiID] = Turn.Permission(rpcID: id, request: request)
        emit(
            turn,
            .approvalRequested(
                id: uiID, toolName: name,
                summary: ACPTurnMapper.approvalSummary(for: request.toolCall, name: name)),
            itemID: request.toolCall.toolCallID)
    }

    /// Decision 2: the first tool outside the allowlist cancels the prompt at once
    /// (the `tool_call` arrives before the tool runs). The turn ends interrupted.
    private func stopForPolicy(_ turn: Turn, tool: String) async {
        guard !turn.policyStopped else { return }
        turn.policyStopped = true
        logger.notice("cancelling Antigravity turn: tool \(tool) is not allowed")
        await sendCancel(turn)
        emit(turn, .providerNotice(
            "Antigravity tried to use `\(tool)`, which Rubien doesn’t allow, so this turn was stopped."))
    }

    // MARK: External controls

    func respond(id: String, decision: ApprovalDecision) async {
        guard let turn, !turn.retired, let permission = turn.permissions.removeValue(forKey: id),
              let runtime, runtime.generation == turn.runtimeGeneration
        else { return }
        let option = permission.request.optionID(allow: decision.isAllow)
        await runtime.connection.respond(
            id: permission.rpcID, result: ACPProtocol.permissionOutcome(selectedOptionID: option))
    }

    func cancel(token: UUID) async {
        guard let turn, turn.token == token, !turn.retired else {
            // A cancel that beat its turn's start: the start sees it and ends early.
            if !isShutDown { cancelledTokens.insert(token) }
            return
        }
        guard !turn.cancelled else { return }
        turn.cancelled = true
        await sendCancel(turn)
    }

    /// `session/cancel` (a notification), cancelled answers for pending
    /// permissions, and a bounded wait for the prompt to return.
    private func sendCancel(_ turn: Turn) async {
        await answerPermissionsCancelled(turn)
        guard turn.promptInFlight, let sessionID = turn.sessionID,
              let runtime, runtime.generation == turn.runtimeGeneration
        else { return }
        await runtime.connection.notify("session/cancel", params: ACPProtocol.sessionParams(sessionID: sessionID))
        guard turn.settleTask == nil else { return }
        let token = turn.token
        let timeout = cancelSettleTimeout
        turn.settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.settleExpired(token: token)
        }
    }

    private func settleExpired(token: UUID) async {
        guard let turn, turn.token == token, !turn.retired else { return }
        logger.error("agy acp did not settle a cancelled prompt; reaping the process")
        await teardownRuntime()
    }

    private func answerPermissionsCancelled(_ turn: Turn) async {
        guard !turn.permissions.isEmpty else { return }
        let permissions = turn.permissions.values
        turn.permissions.removeAll()
        guard let runtime, runtime.generation == turn.runtimeGeneration else { return }
        for permission in permissions {
            await runtime.connection.respond(
                id: permission.rpcID, result: ACPProtocol.permissionOutcome(selectedOptionID: nil))
        }
    }

    func shutdown() async {
        guard !isShutDown else {
            if let closingTask { await closingTask.value }
            return
        }
        isShutDown = true
        idleTask?.cancel()
        idleTask = nil
        if let turn, !turn.retired {
            turn.cancelled = true
            await answerPermissionsCancelled(turn)
            turn.continuation.finish()
        }
        let waiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await teardownRuntime()
    }

    // MARK: Availability and models

    func isAvailable() async -> AgentAvailability {
        if let maintenance = maintenanceStore.maintenanceAvailability(provider: .antigravity) {
            return maintenance
        }
        guard let resolved = await resolveVersion() else {
            if let path = AntigravityInvocation.resolveExecutable(override: executableOverride) {
                return .notFound(reason: "Found agy at \(path) but it did not respond to --version.")
            }
            return .notFound(reason:
                "Antigravity CLI wasn’t found. Install Antigravity or set the binary path in Settings → Assistant, then recheck.")
        }
        // Authenticated until a turn reports -32000 (there is no probe that
        // neither spends quota nor persists a conversation).
        if authState.isSignedOut {
            return .installedButUnauthenticated(
                version: resolved.version, path: resolved.path,
                reason: AntigravityAuthState.signedOutReason)
        }
        return .installed(version: resolved.version, path: resolved.path)
    }

    func availableModels() async -> AgentModelCatalog? {
        guard let resolved = await resolveVersion() else { return .unavailable }
        return await catalog.catalog(version: resolved.version) ?? .unavailable
    }

    /// Resolve the binary and its `--version` once per binary fingerprint.
    private func resolveVersion() async -> (path: String, version: String)? {
        let override = executableOverride
        guard let path = await Task.detached(operation: {
            AntigravityInvocation.resolveExecutable(override: override)
        }).value else { return nil }
        let fingerprint = ProviderBinaryFingerprint.read(path)
        if let cached = resolution, cached.path == path, cached.fingerprint == fingerprint {
            return (cached.path, cached.version)
        }
        guard let version = await AgentBinaryProbe.probeVersion(
            executablePath: path,
            environment: AntigravityInvocation.environment(
                binaryDirectory: (path as NSString).deletingLastPathComponent))
        else { return nil }
        resolution = (path, version, fingerprint)
        return (path, version)
    }

    func processIDForTesting() async -> pid_t? {
        runtime?.connection.pid
    }

    // MARK: Prompt blocks

    /// Images as `image` blocks and markdown/plain-text files as embedded
    /// `resource` blocks, read before any process work so an unreadable file
    /// fails the turn without side effects.
    static func attachmentBlocks(_ attachments: [ChatAttachment]) throws -> [ACPPromptBlock] {
        try attachments.map { attachment in
            switch attachment.kind {
            case .image:
                guard AssistantAttachmentPolicy.imageMediaTypes.contains(attachment.mediaType),
                      let data = try? Data(contentsOf: attachment.stagedURL)
                else { throw AgentProviderError.attachmentUnreadable(attachment.displayName) }
                return .image(mimeType: attachment.mediaType, base64Data: data.base64EncodedString())
            case .text:
                guard let data = try? Data(contentsOf: attachment.stagedURL),
                      let text = String(data: data, encoding: .utf8)
                else { throw AgentProviderError.attachmentUnreadable(attachment.displayName) }
                let mediaType = AssistantAttachmentPolicy.textMediaTypes.contains(attachment.mediaType)
                    ? attachment.mediaType : "text/plain"
                return .resource(
                    uri: attachment.stagedURL.standardizedFileURL.absoluteString,
                    mimeType: mediaType, text: text)
            }
        }
    }
}
#endif
