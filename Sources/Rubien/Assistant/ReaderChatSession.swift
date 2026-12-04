#if os(macOS)
import Foundation
import RubienCore

enum AssistantProviderFactory {
    static let antigravityUnavailableReason =
        "Antigravity is not available in this version of Rubien."

    static func make(
        _ kind: AgentProviderKind,
        contentChannel: MCPContentChannel?,
        shareCodexAppServer: Bool = false
    ) -> any AgentProvider {
        switch kind {
        case .claude:
            ClaudeCodeProvider(
                executableOverride: kind.binaryPathOverride,
                contentChannel: contentChannel
            )
        case .codex:
            CodexProvider(
                executableOverride: kind.binaryPathOverride,
                contentChannel: contentChannel,
                shareAppServer: shareCodexAppServer
            )
        case .antigravity:
            if kind.isEnabled {
                AntigravityProvider(
                    executableOverride: kind.binaryPathOverride,
                    contentChannel: contentChannel
                )
            } else {
                // Hidden behind its preference gate until setup and update support
                // land (Phase 3). A stand-in that reports itself unavailable keeps
                // every path (switch, History adoption, scheduled runs) on the
                // normal "provider unavailable" route, never on another backend.
                UnavailableAgentProvider(kind: kind, reason: antigravityUnavailableReason)
            }
        }
    }
}

/// A backend this build cannot run. It reports `notFound` availability (so the
/// conversation shows its unavailable state and send stays gated) and fails any
/// turn that still reaches it with `AgentProviderError.providerUnavailable`.
final class UnavailableAgentProvider: AgentProvider {
    let kind: AgentProviderKind
    let reason: String

    init(kind: AgentProviderKind, reason: String) {
        self.kind = kind
        self.reason = reason
    }

    func isAvailable() async -> AgentAvailability { .notFound(reason: reason) }

    func send(turn: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        let error = AgentProviderError.providerUnavailable(reason)
        return AsyncThrowingStream { $0.finish(throwing: error) }
    }

    func respondToApproval(id: String, _ decision: ApprovalDecision) {}
    func cancel() {}
}

// MARK: - Production reader-session factory (Phase 2c)
//
// The one place a reader window builds its live assistant session from the current
// Assistant settings (Phase 2c-5). Both readers go through here — the web reader
// today, the PDF reader in Phase 3 — so the production wiring (Claude + the bundled
// approval-gated MCP library channel + the binary-path override + working folder + the
// model/effort/web/approval defaults) lives in exactly one spot and can't drift.
//
// Tests and the DEBUG harness deliberately DON'T use this: they construct
// `ChatSessionController` directly with a mock provider. This factory is the
// production composition root only.

enum ReaderChatSession {
    /// Build a fully-configured session for a reader window from the user's Assistant
    /// settings. `transcript` is the reader's own renderer (also held as a separate
    /// `@StateObject`), so it's injected rather than created here.
    @MainActor
    static func make(
        reference: Reference,
        transcript: ChatTranscriptController,
        database: AppDatabase = .shared
    ) -> ChatSessionController {
        make(
            context: .reference(ChatReference(
                id: reference.id ?? 0,
                title: reference.title,
                authors: reference.authors.displayString)),
            transcript: transcript,
            database: database)
    }

    @MainActor
    static func makeAttachment(
        document: AttachmentReaderDocument,
        transcript: ChatTranscriptController
    ) -> ChatSessionController {
        make(context: .attachment(ChatReaderAttachment(
            syncId: document.attachment.syncId, title: document.attachment.displayName)),
            transcript: transcript, database: document.store.database,
            libraryRoot: document.store.libraryRoot)
    }

    /// Main-window Home uses the same provider/content-channel composition as
    /// reader assistants, differing only in its library-wide seed and history scope.
    @MainActor
    static func makeLibrary(
        transcript: ChatTranscriptController,
        database: AppDatabase = .shared
    ) -> ChatSessionController {
        make(context: .library, transcript: transcript, database: database)
    }

    @MainActor
    private static func make(
        context: AssistantConversationContext,
        transcript: ChatTranscriptController,
        database: AppDatabase,
        libraryRoot: URL = AppDatabase.libraryRootURL
    ) -> ChatSessionController {
        // The MCP library channel is shared by both backends, so whichever runtime is
        // active reads and, with approval, updates the live Rubien library.
        let contentChannel = MCPContentChannel.resolveBundled(libraryRoot: libraryRoot)

        // Builds a fresh provider for a backend kind — used at construction and by
        // the composer's provider picker (`switchProvider`). Each provider takes its
        // OWN binary-path override (the `claude` vs `codex` executables differ).
        let providerFactory: (AgentProviderKind) -> any AgentProvider = { kind in
            AssistantProviderFactory.make(
                kind,
                contentChannel: contentChannel,
                // Home, every reader, and scheduled work use the same Codex runtime.
                // A second app-server can otherwise wedge in shared ~/.codex
                // initialization while the first surface's server remains alive.
                shareCodexAppServer: true)
        }

        // The live pref snapshot for a backend, re-read on every fresh conversation so
        // a changed default is adopted on "New conversation"/provider switch without
        // reopening the window. Model/effort/sandbox are backend-specific; web,
        // approvals, the user-tool posture, and surface-specific prompt overrides
        // are shared across backends.
        let defaultsProvider: (AgentProviderKind, AssistantConversationContext) -> AssistantConversationDefaults = { kind, promptContext in
            let webAccess = RubienPreferences.assistantWebAccess
            let autoApprove = RubienPreferences.assistantAutoApprove
            let loadUserTools = RubienPreferences.assistantLoadUserTools
            let promptOverride: String?
            switch promptContext {
            case .library, .unclassifiedResume:
                promptOverride = RubienPreferences.assistantLibraryPromptOverride
            case .reference, .attachment:
                promptOverride = RubienPreferences.assistantReaderPromptOverride
            }
            switch kind {
            case .claude:
                return AssistantConversationDefaults(
                    model: RubienPreferences.assistantModel,
                    effort: RubienPreferences.assistantEffort,
                    webAccess: webAccess,
                    autoApprove: autoApprove,
                    loadUserTools: loadUserTools,
                    promptOverride: promptOverride)
            case .codex:
                return AssistantConversationDefaults(
                    model: RubienPreferences.assistantCodexModel,
                    effort: RubienPreferences.assistantCodexEffort,
                    webAccess: webAccess,
                    autoApprove: autoApprove,
                    loadUserTools: loadUserTools,
                    codexSandbox: RubienPreferences.assistantCodexSandbox,
                    promptOverride: promptOverride)
            case .antigravity:
                // Web is always on and the user's own tools are never loaded
                // for this backend (descriptor capabilities), whatever the
                // shared defaults say.
                return AssistantConversationDefaults(
                    model: RubienPreferences.assistantAntigravityModel,
                    effort: RubienPreferences.assistantAntigravityEffort,
                    webAccess: true,
                    autoApprove: autoApprove,
                    loadUserTools: false,
                    promptOverride: promptOverride)
            }
        }

        let initialKind = RubienPreferences.assistantProvider
        let initial = defaultsProvider(initialKind, context)
        return ChatSessionController(
            provider: providerFactory(initialKind),
            transcript: transcript,
            conversationContext: context,
            readerDocumentContextProvider: { context, workspace in
                try await AttachmentChatContext.prepare(context: context, workspace: workspace,
                    store: ReferenceAttachmentStore(database: database, libraryRoot: libraryRoot,
                                                    validatePDF: { _ in }))
            },
            readerDocumentContinuation: AttachmentChatContext.continuation,
            workspaceURL: AssistantContext.ensureWorkspace(RubienPreferences.assistantWorkspaceURL),
            webAccess: initial.webAccess,
            loadUserTools: initial.loadUserTools,
            promptOverride: initial.promptOverride,
            modelOverride: initial.model,
            effortOverride: initial.effort,
            autoApprove: initial.autoApprove,
            codexSandbox: initial.codexSandbox,
            providerFactory: providerFactory,
            defaultsProvider: defaultsProvider,
            mentionSearch: { query, limit in
                let candidates = (try? await database.searchReferenceMentions(
                    query: query,
                    limit: limit
                )) ?? []
                return candidates.map {
                    ChatReference(
                        id: $0.id,
                        title: $0.title,
                        authors: $0.authors.displayString,
                        referenceType: $0.referenceType.rawValue,
                        doi: $0.doi
                    )
                }
            },
            activityDatabase: database,
            attributionStore: .shared,
            conversationDatabase: database,
            executionOwnership: .shared)
    }
}
#endif
