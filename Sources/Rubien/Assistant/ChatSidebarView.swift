#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers
import RubienCore

private enum ChatSurfaceTypography {
    /// Secondary interface text stays one step below 14-point conversation text.
    static let controlFontSize: CGFloat = 13
}

// MARK: - Chat sidebar (Phase 2c)
//
// The per-reader-window Assistant sidebar: header (provider + Web toggle + session
// controls), the Phase-1 transcript renderer, a NATIVE approval card (outside the
// sanitized-HTML trust zone, §5.3), and the composer. Driven by `ChatSessionController`
// (state + actions); the concrete `ChatTranscriptController` is passed in for the
// `ChatTranscriptView`.
//
// Design language matches the annotation popovers (AnnotationPopovers.swift): 13 pt
// semibold icons at `primary.opacity(0.80)` in 28 pt hover buttons, 0.5 pt hairline
// separators, accent-filled continuous capsules/circles with white glyphs for primary
// actions — but theme-adaptive (`Color.primary`-based tints, no forced light mode),
// since this is a persistent pane, not a floating light-glass popover.

/// The reader-facing wrapper owns its draft locally. The underlying surface is also
/// used by Agent Home with an external draft binding, so leaving Home for Library and
/// returning does not discard work in progress.
struct ChatSidebarView: View {
    @ObservedObject var session: ChatSessionController
    let renderer: ChatTranscriptController
    var onClose: (() -> Void)? = nil

    @State private var draft = ""
    @State private var selectedMentions: [PaperMentionSelection] = []

    var body: some View {
        ChatSurfaceView(
            session: session,
            renderer: renderer,
            draft: $draft,
            selectedMentions: $selectedMentions,
            configuration: .reader(
                onClose: onClose,
                onOpenReference: ReaderChatPaperActions.openReference,
                onOpenPaperSource: ReaderChatPaperActions.openSource,
                onAddPaperSource: ReaderChatPaperActions.addSource))
    }
}

/// Configuration for the shared, full-fidelity chat surface. Both placements use
/// the same composer implementation (attachments, paste/drop, @paper mentions,
/// provider/model/effort, web and approvals); only their empty state, history scope,
/// and suggested-document presentation differ.
struct ChatSurfaceConfiguration {
    enum Placement: Equatable {
        case reader
        case home
    }

    let placement: Placement
    var onClose: (() -> Void)?
    let onOpenReference: (Int64) -> Void
    let onOpenPaperSource: (String) -> Void
    let onAddPaperSource: (String) -> Void
    var libraryIsEmpty: Bool
    var onAddPapers: (() -> Void)?
    var onImportPDFs: (() -> Void)?
    var scheduledJobs: ScheduledJobCoordinator?
    var onOpenScheduledRun: ((ScheduledJobRun) -> Void)?
    var scheduledJobsPresentation: Binding<ScheduledJobsPresentation?>?

    static func reader(
        onClose: (() -> Void)?,
        onOpenReference: @escaping (Int64) -> Void,
        onOpenPaperSource: @escaping (String) -> Void,
        onAddPaperSource: @escaping (String) -> Void
    ) -> Self {
        Self(
            placement: .reader,
            onClose: onClose,
            onOpenReference: onOpenReference,
            onOpenPaperSource: onOpenPaperSource,
            onAddPaperSource: onAddPaperSource,
            libraryIsEmpty: false,
            onAddPapers: nil,
            onImportPDFs: nil,
            scheduledJobs: nil,
            onOpenScheduledRun: nil,
            scheduledJobsPresentation: nil)
    }

    static func home(
        onOpenReference: @escaping (Int64) -> Void,
        onOpenPaperSource: @escaping (String) -> Void,
        onAddPaperSource: @escaping (String) -> Void,
        libraryIsEmpty: Bool,
        onAddPapers: @escaping () -> Void,
        onImportPDFs: @escaping () -> Void,
        scheduledJobs: ScheduledJobCoordinator,
        onOpenScheduledRun: @escaping (ScheduledJobRun) -> Void,
        scheduledJobsPresentation: Binding<ScheduledJobsPresentation?>
    ) -> Self {
        Self(
            placement: .home,
            onClose: nil,
            onOpenReference: onOpenReference,
            onOpenPaperSource: onOpenPaperSource,
            onAddPaperSource: onAddPaperSource,
            libraryIsEmpty: libraryIsEmpty,
            onAddPapers: onAddPapers,
            onImportPDFs: onImportPDFs,
            scheduledJobs: scheduledJobs,
            onOpenScheduledRun: onOpenScheduledRun,
            scheduledJobsPresentation: scheduledJobsPresentation)
    }

    var isHome: Bool { placement == .home }
}

struct ChatSurfaceView: View {
    private static let homeContentMaxWidth: CGFloat = 700
    private static let homeApprovalMaxWidth: CGFloat = 520
    private static let queuedMessageRowHeight: CGFloat = 54

    @ObservedObject var session: ChatSessionController
    let renderer: ChatTranscriptController
    @Binding var draft: String
    @Binding var selectedMentions: [PaperMentionSelection]
    var isActive = true
    let configuration: ChatSurfaceConfiguration

    @State private var showingProviderSetup = false
    @State private var showingHistory = false
    @State private var showingScheduledJobs = false
    @State private var scheduledJobToEdit: ScheduledJob?
    @State private var scheduledJobsInitialErrorMessage: String?
    @State private var modelMenuHovered = false
    @State private var providerMenuHovered = false
    @State private var plusMenuHovered = false
    @State private var approvalMenuHovered = false
    @State private var isDropTargeted = false
    /// Bumped to move first-responder status into the composer editor (see
    /// `ComposerTextView.focusRequestCount`); a `@FocusState` can't reach into
    /// the AppKit-backed editor. Distinct from `session.composerFocusRequest`,
    /// the controller-level signal that feeds this via `focusComposerSoon`.
    @State private var editorFocusRequests = 0
    /// Character offsets supplied by the AppKit-backed composer. Offsets remain
    /// safe to validate while the text and selection bindings coalesce.
    @State private var draftSelection: Range<Int>?
    @State private var activeMentionQuery: PaperMentionQuery?
    @State private var mentionResults: [ChatReference] = []
    @State private var selectedMentionIndex = 0
    /// Exact draft already reconciled by a programmatic completion. Its next
    /// `onChange` must not apply the same edit a second time.
    @State private var reconciledDraft: String?
    /// The exact draft `selectedMentions` were last reconciled against. `onChange`
    /// runs a render later than the edit, so send and mention completion bring
    /// the mentions up to date from here first (see `bringMentionsUpToDate`).
    @State private var mentionsReconciledDraft: String?
    @ObservedObject private var dictation = DictationController.shared
    @State private var dictationOwner = DictationController.Owner()
    @State private var dictationBridge = ComposerDictationBridge()
    @State private var dictationLanguages = DictationLanguageLists()
    /// Draft and selection are separate SwiftUI bindings and can publish in
    /// either order. Coalesce them before converting offsets to String.Index.
    @State private var mentionRefreshTask: Task<Void, Never>?
    @State private var mentionSearchTask: Task<Void, Never>?
    @State private var mentionSearchInProgress = false
    /// A Home History pick starts docking immediately while the asynchronous
    /// attribution lookup loads its transcript. `hasMessages` becomes authoritative
    /// as soon as the resume is adopted.
    @State private var homeResumeRequested = false
    /// Fresh Home sends retain their draft until the global turn gate actually
    /// admits the turn. This snapshot lets the commit observer clear only the exact
    /// draft that was submitted; a refused turn therefore remains fully retryable.
    @State private var pendingFreshHomeDraft: String?
    /// The open "Add ‹card›" attach-or-add chooser, if any.
    @State private var supplementAttach: SupplementAttachPresentation?
    @State private var editingQueuedMessageID: UUID?
    @State private var queuedMessageEditDraft = ""
    /// Settings → Assistant → Text size; the composer types at this size.
    @AppStorage(RubienPreferences.assistantChatTextSizeKey)
    private var chatTextSize = AssistantChatTextSize.defaultPointSize
    /// Observed so the backend picker follows Antigravity's hidden gate at once.
    @AppStorage(RubienPreferences.assistantAntigravityEnabledKey)
    private var antigravityEnabled = false
    @Environment(\.colorScheme) private var colorScheme

    // The surface's modifiers are split across `layout`, `sessionObservingLayout`
    // and `body`. As one chain they were more than the Swift compiler on CI
    // (macos-26) could type-check as a single expression; each property is
    // checked by itself. Keep new modifiers out of the longest of the three.
    var body: some View {
        sessionObservingLayout
            .onChange(of: draft) { old, new in
                draftChanged(from: old, to: new)
            }
            .onChange(of: draftSelection) { _, _ in
                scheduleMentionRefresh()
            }
            .onChange(of: isDictating) { _, dictating in
                // Dictated text is not a typed `@` query.
                guard dictating else { return }
                dismissMentionPopover()
            }
            .onChange(of: isActive) { _, active in
                guard !active else { return }
                dictation.freeze(owner: dictationOwner)
            }
            .onChange(of: session.queuedMessages) { _, messages in
                guard let editingQueuedMessageID,
                      !messages.contains(where: { $0.id == editingQueuedMessageID })
                else { return }
                cancelQueuedMessageEdit()
            }
            .onExitCommand {
                if editingQueuedMessageID != nil {
                    cancelQueuedMessageEdit()
                    return
                }
                // The composer consumes Escape first when its mention popover is open.
                // Otherwise make interrupt-and-send work from the transcript and other
                // controls too, not only while the text editor owns focus.
                guard activeMentionQuery == nil else { return }
                _ = interruptAndSendQueuedIfPossible()
            }
            .onDisappear {
                dictation.freeze(owner: dictationOwner)
                cancelQueuedMessageEdit()
                mentionSearchTask?.cancel()
                mentionRefreshTask?.cancel()
            }
    }

    private var layout: some View {
        VStack(spacing: 0) {
            header
            if !configuration.isHome {
                hairline
            }
            content
        }
        .frame(minWidth: AssistantSidebarMetrics.minimumWidth)
        .task { await session.recheckAvailability() }
        .sheet(isPresented: $showingProviderSetup, onDismiss: {
            Task { await session.recheckAvailability() }
        }) { AssistantSetupView() }
        // Antigravity's signed-out state is learned from turns and sign-ins
        // (`AntigravityAuthState`); recheck so the setup block follows it.
        .onReceive(NotificationCenter.default.publisher(for: AntigravityAuthState.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            if session.providerKind == .antigravity { Task { await session.recheckAvailability() } }
        }
    }

    /// The document-card chooser sheet, kept in its own small property so the
    /// surface's longer modifier chains stay within CI's type-checker budget.
    private var supplementAttachLayout: some View {
        layout
            .sheet(item: $supplementAttach) { presentation in
                SupplementAttachSheet(
                    model: presentation.model,
                    onContinueToNewReference: { url in
                        supplementAttach = nil
                        configuration.onAddPaperSource(url)
                    },
                    onDismiss: { supplementAttach = nil })
            }
    }

    private var sessionObservingLayout: some View {
        supplementAttachLayout
        .onAppear {
            mentionsReconciledDraft = draft
            renderer.setTheme(colorScheme == .dark ? .dark : .light)
            // Re-mounting the pane created a fresh (empty) WebView — restore the
            // conversation from the controller's in-memory render log.
            session.replayTranscript()
            // Opened via Selection→Ask (a selection was staged before the pane
            // mounted): drop the caret into the composer so the user can type.
            if session.stagedSelection != nil { focusComposerSoon() }
            presentRequestedScheduledJobs(
                configuration.scheduledJobsPresentation?.wrappedValue
            )
        }
        .onChange(of: configuration.scheduledJobsPresentation?.wrappedValue) { _, request in
            presentRequestedScheduledJobs(request)
        }
        .onChange(of: colorScheme) { _, new in renderer.setTheme(new == .dark ? .dark : .light) }
        .onChange(of: session.hasMessages) { _, hasMessages in
            guard configuration.isHome else { return }
            if hasMessages {
                homeResumeRequested = false
                if let submitted = pendingFreshHomeDraft {
                    // Preserve edits made during the very short gate-acquisition
                    // window; clear only the exact draft that was committed.
                    let shown = composerText
                    if shown == submitted || shown.isEmpty { resetDraft() }
                    pendingFreshHomeDraft = nil
                }
            } else {
                homeResumeRequested = false
                pendingFreshHomeDraft = nil
            }
        }
        // Selection→Ask while the pane is already open — each Ask bumps the token
        // (even re-Asking the same passage), which focuses the composer (§5.4).
        .onChange(of: session.composerFocusRequest) { _, _ in focusComposerSoon() }
    }

    /// Routes a card's **Add to Rubien…**: attachable files open the chooser
    /// sheet in this window; paper and web candidates (and surfaces without a
    /// library database) keep today's add-source route unchanged.
    private func addPaperSource(_ request: ChatPaperAddRequest) {
        guard ChatPaperAddRoute.route(request) == .chooser,
              let database = session.libraryDatabase
        else {
            configuration.onAddPaperSource(request.url)
            return
        }
        let context = session.currentConversationContext
        Task { @MainActor in
            let resolution = await Task.detached(priority: .userInitiated) {
                ChatPaperAttachTarget.resolve(
                    request: request,
                    context: context,
                    lookup: .live(database: database))
            }.value
            supplementAttach = SupplementAttachPresentation(
                model: SupplementAttachChoiceModel.live(
                    request: request,
                    resolution: resolution,
                    database: database,
                    session: session))
        }
    }

    private func draftChanged(from old: String, to new: String) {
        if reconciledDraft != new {
            selectedMentions = PaperMentions.updating(
                selectedMentions,
                reconciledAgainst: mentionsReconciledDraft ?? old,
                to: new
            )
        }
        reconciledDraft = nil
        mentionsReconciledDraft = new
        scheduleMentionRefresh()
    }

    // MARK: Header (popover-toolbar idiom)

    private var header: some View {
        HStack(spacing: 2) {
            if !configuration.isHome {
                HStack(spacing: 5) {
                    // Same glyph as the reader's Assistant toolbar button.
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.80))
                    Text("Assistant")
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.leading, 4)
            }
            Spacer()
            let newConversation = {
                dictation.freeze(owner: dictationOwner)
                session.newConversation()
                resetDraft()
                homeResumeRequested = false
                pendingFreshHomeDraft = nil
            }
            if configuration.isHome {
                labeledHeaderButton(
                    "square.and.pencil",
                    title: "New",
                    help: "New conversation",
                    action: newConversation)
            } else {
                iconButton(
                    "square.and.pencil",
                    help: "New conversation",
                    action: newConversation)
            }
            if configuration.isHome {
                labeledHeaderButton(
                    "clock.arrow.circlepath",
                    title: "History",
                    help: "Home conversation history") {
                    showingHistory = true
                }
                .popover(isPresented: $showingHistory, arrowEdge: .bottom) {
                    ChatHistoryPopover(session: session, surface: .home) {
                        showingHistory = false
                        dictation.freeze(owner: dictationOwner)
                        resetDraft()
                        pendingFreshHomeDraft = nil
                        homeResumeRequested = true
                    }
                }
                if let scheduledJobs = configuration.scheduledJobs {
                    labeledHeaderButton(
                        "alarm",
                        title: "Scheduled",
                        help: "Scheduled jobs and recent runs"
                    ) {
                        scheduledJobToEdit = nil
                        scheduledJobsInitialErrorMessage = nil
                        showingScheduledJobs = true
                    }
                    .overlay(alignment: .topTrailing) {
                        if scheduledJobs.unreadRunCount > 0 {
                            Text(scheduledJobs.unreadRunCount > 9 ? "9+" : "\(scheduledJobs.unreadRunCount)")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 3)
                                .frame(minWidth: 13, minHeight: 13)
                                .background(Color.accentColor, in: Capsule())
                                .offset(x: 3, y: -2)
                        }
                    }
                    .popover(isPresented: $showingScheduledJobs, arrowEdge: .bottom) {
                        ScheduledJobsPopover(
                            coordinator: scheduledJobs,
                            onOpenRun: { run in
                                showingScheduledJobs = false
                                // Every run opens in place of this composer.
                                dictation.freeze(owner: dictationOwner)
                                if run.status == .succeeded {
                                    resetDraft()
                                    pendingFreshHomeDraft = nil
                                    homeResumeRequested = true
                                }
                                configuration.onOpenScheduledRun?(run)
                            },
                            initialEditorJob: scheduledJobToEdit,
                            initialErrorMessage: scheduledJobsInitialErrorMessage
                        )
                    }
                }
            } else {
                iconButton("clock.arrow.circlepath", help: "History — resume a past conversation") {
                    showingHistory = true
                }
                .popover(isPresented: $showingHistory, arrowEdge: .bottom) {
                    ChatHistoryPopover(session: session, surface: .reader) {
                        showingHistory = false
                        dictation.freeze(owner: dictationOwner)
                        resetDraft()
                    }
                }
            }
            if let onClose = configuration.onClose {
                iconButton("xmark", help: "Close the assistant sidebar") { onClose() }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .focusEffectDisabled()  // no focus ring/boundary on the toolbar-style controls
    }

    /// The composer's "+" tools menu (Claude-style): future attachment features up
    /// top, then the Web-search toggle with a checkmark reflecting `webAccess`.
    private var plusMenu: some View {
        Menu {
            Button(action: chooseAttachments) {
                Label {
                    Text("Add files or photos")
                } icon: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 14, weight: .regular))
                }
            }
            .disabled(
                session.isResponding
                    || session.isRehomingAttachments
                    || session.hasAttachmentRehomeFailure)
            // A backend whose web access cannot be turned off (Antigravity) has
            // no toggle: web search is always on there.
            if session.providerKind.descriptor.supportsWebToggle {
                Divider()
                Toggle(isOn: $session.webAccess) {
                    Label {
                        Text("Web search")
                    } icon: {
                        // The clean thin wireframe globe (Claude's style) — pin the
                        // regular weight so the menu doesn't render it heavier.
                        Image(systemName: "globe")
                            .font(.system(size: 14, weight: .regular))
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.70))
                .frame(width: 27, height: 27)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(plusMenuHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { plusMenuHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: plusMenuHovered)
        .help(session.providerKind.descriptor.supportsWebToggle
              ? "Tools — web search" + (session.webAccess ? " (on)" : " (off)")
              : "Add files or photos — web search is always on for \(session.providerKind.displayName)")
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.70))
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(HeaderControlButtonStyle())
        .help(help)
    }

    private func labeledHeaderButton(
        _ systemName: String,
        title: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemName)
                .font(.system(size: ChatSurfaceTypography.controlFontSize, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.72))
                .padding(.horizontal, 7)
                .frame(height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(HeaderControlButtonStyle())
        .help(help)
    }

    /// 0.5 pt hairline rule, the popovers' separator idiom (theme-adaptive tint).
    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 0.5)
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if configuration.isHome {
            if homeConversationIsDocked {
                transcriptHistoryPager
                ChatTranscriptView(
                    controller: renderer,
                    onOpenReference: configuration.onOpenReference,
                    onOpenPaperSource: configuration.onOpenPaperSource,
                    onAddPaperSource: configuration.onAddPaperSource,
                    onAddPaperSourceRequest: addPaperSource)
                if let approval = session.pendingApproval {
                    approvalCard(approval)
                }
                if let setup = assistantSetupCopy {
                    assistantSetupBlock(setup)
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                }
                homeComposer
                    .padding(.horizontal, 24)
            } else {
                homeStartPage
            }
        } else {
            ZStack {
                // Kept in the hierarchy while covered so the WebView is loaded
                // and ready the moment the first turn starts streaming.
                VStack(spacing: 0) {
                    transcriptHistoryPager
                    ChatTranscriptView(
                        controller: renderer,
                        onOpenReference: configuration.onOpenReference,
                        onOpenPaperSource: configuration.onOpenPaperSource,
                        onAddPaperSource: configuration.onAddPaperSource,
                        onAddPaperSourceRequest: addPaperSource)
                }
                if !session.hasMessages {
                    startPage
                }
            }
            if let approval = session.pendingApproval {
                approvalCard(approval)
            }
            if let selection = session.stagedSelection {
                selectionChip(selection)
            }
            // A known-not-ready backend while a conversation is showing — the start page
            // (the setup card's only other home) is hidden once hasMessages is true, so
            // surface the reason + Recheck above the composer. Covers a signed-out user
            // resuming a History conversation, or the CLI signing out mid-session.
            if session.hasMessages, let setup = assistantSetupCopy {
                assistantSetupBlock(setup)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
            }
            composer
        }
    }

    private var homeConversationIsDocked: Bool {
        session.hasMessages || homeResumeRequested
    }

    @ViewBuilder private var transcriptHistoryPager: some View {
        if session.canLoadOlderTranscript || session.isLoadingOlderTranscript {
            TranscriptHistoryPager(
                isLoading: session.isLoadingOlderTranscript,
                action: session.loadOlderTranscript
            )
        }
    }

    /// Home keeps one composer footprint across the empty and transcript
    /// layouts; sending changes only its vertical position.
    private var homeComposer: some View {
        composer
            .frame(maxWidth: Self.homeContentMaxWidth)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    /// A fresh Home keeps the complete composer near the visual center while its
    /// three quieter quick starts sit immediately above it.
    private var homeStartPage: some View {
        GeometryReader { geometry in
            ScrollView(.vertical) {
                VStack(spacing: 8) {
                    if let scheduledJobs = configuration.scheduledJobs,
                       !scheduledJobs.upcomingJobs.isEmpty {
                        Button {
                            scheduledJobToEdit = nil
                            scheduledJobsInitialErrorMessage = nil
                            showingScheduledJobs = true
                        } label: {
                            HStack(spacing: 4) {
                                homeSectionTitle("Upcoming jobs")
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 25)
                        .frame(maxWidth: Self.homeContentMaxWidth, alignment: .leading)
                        VStack(spacing: 2) {
                            ForEach(scheduledJobs.upcomingJobs) { job in
                                Button {
                                    scheduledJobToEdit = job
                                    scheduledJobsInitialErrorMessage = nil
                                    showingScheduledJobs = true
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "alarm")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(job.name)
                                            .lineLimit(1)
                                        Spacer()
                                        if let next = job.nextRunAt {
                                            Text(next.formatted(date: .abbreviated, time: .shortened))
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .font(.system(size: ChatSurfaceTypography.controlFontSize))
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 25)
                                    .padding(.trailing, 10)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: Self.homeContentMaxWidth)
                        .padding(.bottom, 21)
                    }
                    if let setup = assistantSetupCopy {
                        assistantSetupBlock(setup)
                            .frame(maxWidth: 680)
                    } else {
                        if configuration.scheduledJobs?.upcomingJobs.isEmpty == false {
                            homeSectionTitle("Suggestions")
                                .padding(.leading, 25)
                                .frame(maxWidth: Self.homeContentMaxWidth, alignment: .leading)
                        }
                        VStack(spacing: 4) {
                            if configuration.libraryIsEmpty {
                                homeNativeAction(
                                    "Add papers", action: configuration.onAddPapers)
                                homeNativeAction(
                                    "Import PDFs", action: configuration.onImportPDFs)
                                homeSuggestion("Help me choose a field to explore")
                            } else {
                                homeSuggestion("What should I read next?")
                                homeSuggestion("Find recent papers in my field")
                                homeSuggestion("Summarize what we’ve been reading this week")
                            }
                        }
                        // Match the composer width. Section headings land on the
                        // editor caret; quick starts keep a 15-point subordinate
                        // indent beneath them.
                        .frame(maxWidth: Self.homeContentMaxWidth)
                        .padding(.bottom, 16)
                    }
                    homeComposer
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, 24)
                .padding(.top, homeStartTopPadding(for: geometry.size.height))
                .padding(.bottom, 24)
            }
            .scrollIndicators(.automatic)
        }
    }

    private func presentRequestedScheduledJobs(_ request: ScheduledJobsPresentation?) {
        guard let request else { return }
        homeResumeRequested = false
        scheduledJobToEdit = nil
        scheduledJobsInitialErrorMessage = request.message
        showingScheduledJobs = true
        configuration.scheduledJobsPresentation?.wrappedValue = nil
    }

    /// The starts occupy roughly 14% of an ordinary canvas, so placing the cluster
    /// around 24% keeps the composer's top edge near its former ~38% position. The
    /// surrounding ScrollView is the backstop for attachments and short windows.
    private func homeStartTopPadding(for availableHeight: CGFloat) -> CGFloat {
        let preferred = availableHeight * 0.24
        let roomAwareMaximum = max(24, availableHeight - 260)
        return max(24, min(preferred, roomAwareMaximum))
    }

    private func homeSuggestion(_ prompt: String) -> some View {
        PlainQuickStartText(text: prompt) { session.send(prompt) }
    }

    private func homeSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.tertiary)
            .textCase(.uppercase)
            .tracking(0.5)
    }

    private func homeNativeAction(
        _ title: String,
        action: (() -> Void)?
    ) -> some View {
        PlainQuickStartText(text: title) { action?() }
    }

    // MARK: Quick-start page (fresh conversation)

    /// The Rubien icon, from the module bundle (`NSApp.applicationIconImage` is the
    /// generic AppKit icon in a `swift run` dev build — no Info.plist icon there).
    private static let startPageIcon: NSImage? = Bundle.module.image(forResource: "AssistantIcon")

    private var startPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(nsImage: Self.startPageIcon ?? NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: 40, height: 40)
                .padding(.bottom, 12)
            Text("Chat about this document")
                .font(.system(size: 16, weight: .bold))
                .padding(.bottom, 6)
            // Only the two facts a new user can't guess: the Selection→Ask
            // affordance and the web toggle. (That the assistant reads THIS
            // document is already the headline's promise — don't re-explain it.)
            Text(session.providerKind.descriptor.supportsWebToggle
                 ? "Select text and click \(Image(systemName: "bubble.left.and.text.bubble.right")) to quote it here. Toggle web search in the + menu."
                 : "Select text and click \(Image(systemName: "bubble.left.and.text.bubble.right")) to quote it here.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 16)
            if let setup = assistantSetupCopy {
                assistantSetupBlock(setup)
            } else {
                VStack(spacing: 8) {
                    suggestionRow("text.alignleft", "Summarize this document")
                    suggestionRow("highlighter", "Recap my highlights and notes")
                    suggestionRow("books.vertical", "Find related papers in my library")
                }
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func suggestionRow(_ icon: String, _ prompt: String) -> some View {
        QuickStartRow(icon: icon, text: prompt) { session.send(prompt) }
    }

    // MARK: Setup state (§4.5)

    private struct AssistantSetupCopy {
        var title: String
        var detail: String
    }

    private var assistantSetupCopy: AssistantSetupCopy? {
        // Probe still in flight (`nil`): send is allowed optimistically, so show the
        // normal quick-start suggestions rather than a "checking" gate. Only a KNOWN
        // not-ready state surfaces the setup card below.
        guard let availability = session.availability, !availability.isReady else { return nil }
        if availability.setupInProgress {
            return AssistantSetupCopy(title: "Assistant setup is running.",
                detail: availability.unavailableReason ?? "Open assistant setup to view progress.")
        }
        switch (session.providerKind, availability.isInstalled, availability.isAuthenticated) {
        case (.claude, false, _):
            return AssistantSetupCopy(
                title: "Claude Code CLI wasn’t found.",
                detail: "Install Claude Code or set the binary path in Settings → Assistant, then recheck.")
        case (.claude, true, false):
            return AssistantSetupCopy(
                title: "Claude Code is installed but not signed in.",
                detail: "Sign in from assistant setup, or run claude auth login in Terminal and recheck.")
        case (.codex, false, _):
            return AssistantSetupCopy(
                title: "Codex CLI wasn’t found.",
                detail: "Install Codex or set the binary path in Settings → Assistant, then recheck.")
        case (.codex, true, false):
            return AssistantSetupCopy(
                title: "Codex is installed but not signed in.",
                detail: "Sign in from assistant setup, or run codex login in Terminal and recheck.")
        case (.antigravity, false, _):
            return AssistantSetupCopy(
                title: "Antigravity CLI wasn’t found.",
                detail: "Install Antigravity from assistant setup or set the binary path in Settings → Assistant, then recheck.")
        case (.antigravity, true, false):
            return AssistantSetupCopy(
                title: "Antigravity is installed but not signed in.",
                detail: "Sign in from assistant setup, or run agy in Terminal, choose Sign in with Google, then recheck.")
        default:
            return AssistantSetupCopy(
                title: "\(session.providerKind.displayName) is unavailable.",
                detail: availability.unavailableReason ?? "Check Settings → Assistant, then recheck.")
        }
    }

    private func assistantSetupBlock(_ copy: AssistantSetupCopy) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(copy.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.85))
            }
            Text(copy.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // Setup is the way forward (install, sign in, pick a provider), so it
            // carries the accent; Recheck is the secondary path after Terminal work.
            HStack(spacing: 6) {
                Button { showingProviderSetup = true } label: {
                    Text("Set up assistant…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule(style: .continuous).fill(Color.accentColor))
                }
                .buttonStyle(.plain)
                Button("Recheck") {
                    // An explicit Recheck after signing in through Terminal: Antigravity
                    // learns sign-outs only from turns, so clear that state first.
                    if session.providerKind == .antigravity { AntigravityAuthState.standard.markSignedIn() }
                    Task { await session.recheckAvailability() }
                }
                .buttonStyle(SettingsActionButtonStyle())
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    // MARK: Approval card (§5.3 — native, not sanitized HTML)

    private func approvalCard(_ approval: ChatSessionController.PendingApproval) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.80))
                (Text("Allow ") + Text(approval.toolName).bold() + Text("?"))
                    .font(.system(size: 12))
                Spacer()
                // Parallel tool calls queue (one card at a time); show the depth.
                if session.pendingApprovals.count > 1 {
                    Text("+\(session.pendingApprovals.count - 1) more")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            if !approval.summary.isEmpty {
                Text(approval.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }
            VStack(alignment: .trailing, spacing: 4) {
                // Compact, neutral primary actions — the normal highlight is enough;
                // no accent/red tint. Enter still triggers Allow.
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button("Allow") { session.respond(to: approval, .allowOnce) }
                        .buttonStyle(ApprovalChoiceButtonStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(!isActive)
                    Button("Deny") { session.respond(to: approval, .deny) }
                        .buttonStyle(ApprovalChoiceButtonStyle())
                }
                // The "for the whole conversation" variant, de-emphasized below.
                Button {
                    session.respond(to: approval, .allowForConversation)
                } label: {
                    Text("Allow for the rest of this conversation")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                }
                .buttonStyle(HeaderControlButtonStyle())
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .frame(maxWidth: configuration.isHome ? Self.homeApprovalMaxWidth : .infinity)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, configuration.isHome ? 24 : 0)
    }

    private func selectionChip(_ selection: ChatSessionController.StagedSelection) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "quote.opening")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(selection.text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let page = selection.pageNumber {
                Text("p. \(page)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .layoutPriority(1)
            }
            Spacer()
            Button {
                session.stagedSelection = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HeaderControlButtonStyle())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 4) {
            if session.hasQueuedMessages {
                queuedMessageTray
            }
            composerBox
            statusLine
        }
        .padding(.horizontal, configuration.isHome
            ? 10
            : AssistantSidebarMetrics.composerHorizontalInset)
        .padding(.vertical, 10)
        // The AppKit-backed editor has no useful intrinsic height of its own.
        // Size from the SwiftUI text sizer in `composerEditor` in both placements
        // so the reader composer stays as compact as Agent Home.
        .fixedSize(horizontal: false, vertical: true)
    }

    private var queuedMessageTray: some View {
        let messages = session.queuedMessages
        let visibleRows = min(messages.count, 3)
        let viewportHeight = CGFloat(visibleRows) * Self.queuedMessageRowHeight
            + CGFloat(max(0, visibleRows - 1)) * 5
        return ScrollView(.vertical) {
            LazyVStack(spacing: 5) {
                ForEach(messages) { message in
                    queuedMessageRow(message)
                }
            }
        }
        .scrollIndicators(.automatic)
        .frame(height: viewportHeight)
        .accessibilityLabel("Queued messages")
    }

    @ViewBuilder
    private func queuedMessageRow(
        _ message: ChatSessionController.QueuedMessagePreview
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)

            if editingQueuedMessageID == message.id {
                TextField("Edit queued message", text: $queuedMessageEditDraft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...2)
                    .onChange(of: queuedMessageEditDraft) { _, text in
                        guard editingQueuedMessageID == message.id else { return }
                        _ = session.updateQueuedMessageEdit(id: message.id, text: text)
                    }

                Button(action: saveQueuedMessageEdit) {
                    Image(systemName: "checkmark")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HeaderControlButtonStyle())
                .disabled(queuedMessageEditDraft.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty
                    || session.isAwaitingTurnAdmission)
                .help("Save queued message")

                Button(action: cancelQueuedMessageEdit) {
                    Image(systemName: "xmark")
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HeaderControlButtonStyle())
                .help("Cancel editing")
            } else {
                Text(message.text)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                if session.isResponding {
                    Button {
                        session.interruptAndSendQueued()
                    } label: {
                        Label("Steer", systemImage: "arrow.turn.down.right")
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(.secondary)
                            .frame(height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HeaderControlButtonStyle())
                    .disabled(session.isAwaitingTurnAdmission
                        || editingQueuedMessageID != nil)
                    .help("Interrupt the response and send all queued messages")
                }

                Button {
                    guard let rawText = session.beginQueuedMessageEdit(id: message.id)
                    else { return }
                    editingQueuedMessageID = message.id
                    queuedMessageEditDraft = rawText
                } label: {
                    Label("Edit", systemImage: "pencil")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HeaderControlButtonStyle())
                .disabled(session.isAwaitingTurnAdmission
                    || editingQueuedMessageID != nil)
                .help("Edit queued message")

                Button {
                    session.removeQueuedMessage(id: message.id)
                } label: {
                    Label("Delete", systemImage: "trash")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HeaderControlButtonStyle())
                .disabled(session.isAwaitingTurnAdmission)
                .help("Delete queued message")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: Self.queuedMessageRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 0.8)
        )
    }

    private func saveQueuedMessageEdit() {
        guard let id = editingQueuedMessageID,
              session.updateQueuedMessageEdit(id: id, text: queuedMessageEditDraft),
              session.commitQueuedMessageEdit(id: id)
        else { return }
        editingQueuedMessageID = nil
        queuedMessageEditDraft = ""
    }

    private func cancelQueuedMessageEdit() {
        if let id = editingQueuedMessageID {
            session.cancelQueuedMessageEdit(id: id)
        }
        editingQueuedMessageID = nil
        queuedMessageEditDraft = ""
    }

    /// The message box, Claude-chat style: the editor on top, then a bottom control
    /// row INSIDE the box (model · effort selector + the accent-circle send/stop) —
    /// soft continuous corners, hairline border (the popovers' clean idiom).
    private var composerBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !session.stagingAttachments.isEmpty
                || !session.pendingAttachments.isEmpty
                || !session.attachmentIssues.isEmpty
            {
                pendingAttachmentTray
            }
            composerEditor
            HStack(spacing: 8) {
                plusMenu
                // The menus' labels shorten as the row narrows: the first layout
                // whose labels fit is used (see `ControlRowDensity`). The buttons
                // never change, so they stay outside and exist once.
                ViewThatFits(in: .horizontal) {
                    controlRowMenus(.full)
                    controlRowMenus(.modelWithoutEffort)
                    controlRowMenus(.approvalIconOnly)
                    controlRowMenus(.withoutChevrons)
                }
                dictationControls
                composerButton
            }
            .task {
                guard DictationEngines.isSupported, !dictationLanguages.isLoaded else { return }
                dictationLanguages = await DictationLanguageLists.load()
            }
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
                // A neutral lift plus a very restrained accent halo gives the
                // composer a luminous edge without turning it into a heavy card.
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.24 : 0.09),
                    radius: 9,
                    y: 4)
                .shadow(
                    color: Color.accentColor.opacity(
                        isDropTargeted ? 0.24 : (configuration.isHome ? 0.09 : 0.055)),
                    radius: isDropTargeted ? 13 : 11)
        }
        .overlay {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            if isDropTargeted {
                shape.stroke(Color.accentColor, lineWidth: 1.5)
            } else {
                shape.stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.10 : 0.62),
                            Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.10),
                            Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.09),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    lineWidth: 0.8)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isDropTargeted)
        // Catches drops on the box outside the editor (tray, control row, padding);
        // drops on the editor itself are routed by `ComposerNSTextView`, which sits
        // in front of this destination in AppKit's hit-testing.
        .dropDestination(for: URL.self) { urls, _ in
            session.stageAttachments(urls)
            return !urls.isEmpty
        } isTargeted: { isDropTargeted = $0 }
    }

    // MARK: Attachments

    private var pendingAttachmentTray: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !session.stagingAttachments.isEmpty || !session.pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(session.stagingAttachments) { attachment in
                            stagingAttachmentRow(attachment)
                        }
                        ForEach(session.pendingAttachments) { attachment in
                            readyAttachmentRow(attachment)
                        }
                    }
                }
            }
            ForEach(session.attachmentIssues) { issue in
                attachmentIssueRow(issue)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stagingAttachmentRow(_ attachment: StagingChatAttachment) -> some View {
        HStack(spacing: 8) {
            attachmentIcon(for: attachment.displayName)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Preparing \(attachment.displayName)")
                    Text("Preparing…")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            removeAttachmentButton(id: attachment.id, displayName: attachment.displayName)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(width: 190, alignment: .leading)
        .background(attachmentRowBackground)
    }

    private func readyAttachmentRow(_ attachment: ChatAttachment) -> some View {
        HStack(spacing: 8) {
            attachmentPreview(attachment)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(ByteCountFormatter.string(
                    fromByteCount: attachment.byteCount,
                    countStyle: .file))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            removeAttachmentButton(id: attachment.id, displayName: attachment.displayName)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(width: 190, alignment: .leading)
        .background(attachmentRowBackground)
    }

    private func attachmentIssueRow(_ issue: ChatAttachmentIssue) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .padding(.top, 1)
            Text(issue.presentedMessage)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: session.clearAttachmentIssues) {
                Image(systemName: session.hasAttachmentRehomeFailure ? "arrow.clockwise" : "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                session.hasAttachmentRehomeFailure
                    ? "Retry moving attachments"
                    : "Dismiss attachment issues")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
    }

    private var attachmentRowBackground: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.primary.opacity(0.045))
    }

    @ViewBuilder private func attachmentPreview(_ attachment: ChatAttachment) -> some View {
        if let image = thumbnailImage(from: attachment.thumbnailDataURL) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .accessibilityHidden(true)
        } else {
            attachmentIcon(for: attachment.displayName, kind: attachment.kind)
        }
    }

    private func attachmentIcon(
        for displayName: String,
        kind: ChatAttachmentKind? = nil
    ) -> some View {
        let isImage = kind == .image || ["png", "jpg", "jpeg", "gif", "heic", "webp", "tif", "tiff"]
            .contains((displayName as NSString).pathExtension.lowercased())
        return Image(systemName: isImage ? "photo" : "doc.text")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.65))
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.05)))
            .accessibilityHidden(true)
    }

    private func removeAttachmentButton(id: UUID, displayName: String) -> some View {
        Button {
            session.removePendingAttachment(id: id)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(displayName)")
    }

    private func thumbnailImage(from dataURL: String?) -> NSImage? {
        guard
            let dataURL,
            let comma = dataURL.firstIndex(of: ","),
            let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...]))
        else { return nil }
        return NSImage(data: data)
    }

    private func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image] + ["md", "markdown", "txt"].compactMap {
            UTType(filenameExtension: $0)
        }
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK else { return }
        session.stageAttachments(panel.urls)
    }

    // MARK: Control row layouts

    /// How much of the control row's menu labels is shown, most complete first.
    /// Each step keeps every earlier step's shortening. Only labels change; every
    /// menu and its contents stay. At the sidebar's minimum width the worst case
    /// (Codex, a long model name, Agent approvals, responding) needs the last one.
    /// The Stop button and its gap to Send, which appear only while responding.
    private static let stopButtonFootprint: CGFloat = 27 + 5

    private enum ControlRowDensity: Int, Comparable {
        case full
        /// The model picker drops its effort word.
        case modelWithoutEffort
        /// The approval picker drops its word ("Ask", "Auto", "Agent").
        case approvalIconOnly
        /// The approval, provider, and model pickers drop their chevrons.
        case withoutChevrons

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// The control row between "+" and the microphone, at one density.
    private func controlRowMenus(_ density: ControlRowDensity) -> some View {
        HStack(spacing: 8) {
            approvalPicker(density)
            // Otherwise no minimum, so a tight row spends this gap before
            // shortening labels. While idle the gap keeps room for the Stop
            // button, so the labels chosen do not change each time a response
            // starts and ends.
            Spacer(minLength: session.isResponding ? 0 : Self.stopButtonFootprint)
            providerPicker(density)
            modelPicker(density)
        }
    }

    /// The microphone and its language share one tile, apart from the plain-text
    /// pickers, so the language reads as the voice's and not as the model's or
    /// the reply's.
    @ViewBuilder private var dictationControls: some View {
        if DictationEngines.isSupported {
            HStack(spacing: 0) {
                ComposerDictationButton(
                    controller: dictation,
                    owner: dictationOwner,
                    bridge: dictationBridge,
                    toggle: { _ = toggleDictation() })
                ComposerDictationLanguageMenu(
                    controller: dictation,
                    owner: dictationOwner,
                    languages: dictationLanguages,
                    fontSize: ChatSurfaceTypography.controlFontSize)
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05)))
        }
    }

    /// The small gray chevron after a picker's label, or nothing at `density`.
    private func pickerChevron(_ density: ControlRowDensity) -> Text {
        guard density < .withoutChevrons else { return Text(verbatim: "") }
        return Text(" ")
            + Text(Image(systemName: "chevron.down"))
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
    }

    // MARK: Approval mode switch (Ask ⟷ Auto)

    /// Whether approval requests become native cards or run automatically. In the
    /// isolated posture this is Ask vs Auto; with the full user environment, the
    /// agent's own permissions apply first and Rubien can card only requests the
    /// provider actually emits. Reads/search are silent either way.
    private func approvalPicker(_ density: ControlRowDensity) -> some View {
        Menu {
            Picker("Approvals", selection: $session.autoApprove) {
                if session.loadUserTools {
                    Label("Use agent permissions", systemImage: "hand.raised").tag(false)
                } else {
                    Label("Ask for approval", systemImage: "hand.raised").tag(false)
                }
                Label("Auto-accept actions", systemImage: "bolt").tag(true)
            }
            .pickerStyle(.inline)
        } label: {
            approvalPickerText(density)
                .padding(.horizontal, 6)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(approvalMenuHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { approvalMenuHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: approvalMenuHovered)
        .help(session.loadUserTools
              ? "Approvals — existing agent permissions apply; Rubien shows a card when the agent asks"
              : "Approvals — Ask shows a card before writes/shell; Auto runs them automatically")
    }

    private func approvalPickerText(_ density: ControlRowDensity) -> Text {
        let icon = session.autoApprove ? "bolt.fill" : "hand.raised"
        let word = session.autoApprove ? "Auto" : (session.loadUserTools ? "Agent" : "Ask")
        let tint: Color = session.autoApprove ? .orange : Color.primary.opacity(0.80)
        var text = Text(Image(systemName: icon))
        if density < .approvalIconOnly {
            text = text + Text(" \(word)")
        }
        return (text.foregroundStyle(tint) + pickerChevron(density))
            .font(.system(size: ChatSurfaceTypography.controlFontSize))
    }

    // MARK: Provider (backend) selector

    /// The runtime backend for this conversation. Switching is a hard cut — it tears
    /// down the current runtime and starts a fresh conversation on the other (model /
    /// effort / sandbox are backend-specific, so they re-seed). Disabled mid-turn so a
    /// switch can't yank a streaming response.
    private func providerPicker(_ density: ControlRowDensity) -> some View {
        Menu {
            Picker("Backend", selection: Binding(
                get: { session.providerKind },
                set: { session.switchProvider(to: $0) })) {
                ForEach(providerChoices, id: \.self) { kind in
                    Text(kind.setupName).tag(kind)
                }
            }
            .pickerStyle(.inline)
        } label: {
            providerPickerText(density)
                .padding(.horizontal, 6)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(
            session.isResponding
                || session.isStagingAttachments
                || session.hasAttachmentRehomeFailure)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(providerMenuHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { providerMenuHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: providerMenuHovered)
        .help("Backend for this conversation — switching starts a new conversation on the other runtime")
    }

    /// The enabled backends (a gated one is absent), plus the conversation's own
    /// backend if it is hidden, so the picker always has a matching selection.
    private var providerChoices: [AgentProviderKind] {
        AgentProviderKind.pickerChoices(antigravityEnabled: antigravityEnabled, keeping: session.providerKind)
    }

    private func providerPickerText(_ density: ControlRowDensity) -> Text {
        (Text(session.providerKind.displayName)
            .foregroundStyle(Color.primary.opacity(0.80))
            + pickerChevron(density))
            .font(.system(size: ChatSurfaceTypography.controlFontSize))
    }

    // MARK: Model + effort selector (maps to `--model` / `--effort`)

    // Claude: the static descriptor lists (verified CLI aliases — spec §2.4).
    // Codex: DISCOVERED rows — the installed codex's own models (concrete slugs
    // only; a fresh conversation seeds one), with any unknown pin kept visible
    // (spec §4.6). Tags are `String?` only to share the ForEach type with Claude.
    private var modelChoices: [(label: String, value: String?)] {
        switch session.providerKind {
        case .claude:
            return AssistantModelOptions.models(for: .claude)
                .map { (label: $0.label, value: Optional($0.value)) }
        case .codex:
            return AssistantModelOptions.codexModelRows(
                models: session.codexModels,
                pinned: session.modelOverride)
        case .antigravity:
            // Learned from this agy version's sessions (empty before the first one).
            return AssistantModelOptions.discoveredModelRows(
                models: session.codexModels,
                pinned: session.modelOverride,
                runtimeName: "Antigravity")
        }
    }
    private var effortChoices: [(label: String, value: String?)] {
        switch session.providerKind {
        case .claude:
            return AssistantModelOptions.efforts(for: .claude)
                .map { (label: $0.label, value: Optional($0.value)) }
        case .codex:
            return AssistantModelOptions.codexEffortRows(
                governing: session.governingCodexModel,
                includingCurrent: session.effortOverride)
                .map { (label: $0.label, value: Optional($0.value)) }
        case .antigravity:
            // The governing model's discovered thinking levels, else the
            // descriptor's four, keeping an unlisted current value visible.
            return AssistantModelOptions.discoveredEffortRows(
                kind: .antigravity,
                governing: session.governingCodexModel,
                includingCurrent: session.effortOverride)
                .map { (label: $0.label, value: Optional($0.value)) }
        }
    }

    private func modelPicker(_ density: ControlRowDensity) -> some View {
        Menu {
            if session.providerKind.descriptor.discoversModels, session.codexModels.isEmpty {
                if session.isLoadingCodexModels {
                    Text("Loading models…")
                } else if session.providerKind.descriptor.learnsModelsFromConversations {
                    Text("Models appear after your first message")
                } else {
                    Text("Model list unavailable")
                }
            }
            Picker("Model", selection: Binding(
                get: { session.modelOverride },
                set: { session.selectModel($0) })) {
                ForEach(modelChoices, id: \.value) { choice in
                    Text(choice.label).tag(choice.value)
                }
            }
            .pickerStyle(.inline)
            Picker("Effort", selection: Binding(
                get: { session.effortOverride },
                set: { session.selectEffort($0) })) {
                ForEach(effortChoices, id: \.value) { choice in
                    Text(choice.label).tag(choice.value)
                }
            }
            .pickerStyle(.inline)
        } label: {
            // ONE concatenated Text: a Menu label made of an HStack of Texts does
            // not render reliably under .borderlessButton on macOS — segments get
            // stacked/dropped. Concatenation guarantees a single side-by-side line
            // and gives the reference's two-tone look (bold model, gray effort).
            modelPickerText(density)
                .padding(.horizontal, 6)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        // Menus don't take a ButtonStyle — paint the same hover highlight the
        // header controls get (HeaderControlButtonStyle) by hand.
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(modelMenuHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHover { modelMenuHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: modelMenuHovered)
        .help("Model and reasoning effort for this conversation — on Codex, changing the model starts a new conversation")
    }

    private var modelLabel: String {
        if session.providerKind.descriptor.discoversModels {
            // The current model's display name (from the catalog), else its raw
            // slug, else (Antigravity) the model the live session reported, else a
            // neutral placeholder for the window before discovery seeds a model.
            let descriptor = session.providerKind.descriptor
            let reported = descriptor.learnsModelsFromConversations ? session.resolvedModel : nil
            guard let current = session.modelOverride ?? reported else {
                return descriptor.displayName
            }
            return session.codexModels.first { $0.id == current }?.displayName ?? current
        }
        return AssistantModelOptions.modelLabel(for: session.modelOverride, kind: session.providerKind)
    }

    /// The gray effort word beside the model ("**Opus** High").
    private var effortLabel: String? {
        AssistantModelOptions.effortLabel(for: session.effortOverride, kind: session.providerKind)
    }

    /// "Opus High ˅" as one concatenated Text (dark model · gray effort · chevron),
    /// regular weight — the reference's two-tone look. A narrow row drops the
    /// effort word, then the chevron.
    private func modelPickerText(_ density: ControlRowDensity) -> Text {
        var text = Text(modelLabel)
            .foregroundStyle(Color.primary.opacity(0.80))
        if density < .modelWithoutEffort, let effortLabel {
            text = text + Text(" \(effortLabel)").foregroundStyle(.secondary)
        }
        text = text + pickerChevron(density)
        return text.font(.system(size: ChatSurfaceTypography.controlFontSize))
    }

    /// One compact empty-state block inside the editor. Keeping the heading and
    /// affordances together avoids the visual gap created when they were separate
    /// siblings in the composer box.
    private static let composerHintKeyWidth: CGFloat = 30
    private static let composerHintColumnSpacing: CGFloat = 8
    private static let composerHintGridSpacing: CGFloat = 12

    private var composerEmptyGuidance: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(configuration.isHome ? "Ask Rubien:" : "Chat about document:")
                .font(.system(size: ChatSurfaceTypography.controlFontSize * textScale, weight: .medium))
            HStack(alignment: .top, spacing: Self.composerHintGridSpacing) {
                VStack(alignment: .leading, spacing: 3) {
                    composerHint("⌘↩", "Send")
                    composerHint("⌘V", "Paste an image")
                    if DictationEngines.isSupported {
                        composerHint("⌘D", "Dictate")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 3) {
                    composerHint("@", "Mention a paper", keyAlignment: .center)
                    composerHint("+", "Add files", keyAlignment: .center)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 5)
        .foregroundStyle(.tertiary)
        .allowsHitTesting(false)
    }

    private func composerHint(
        _ key: String,
        _ label: String,
        keyAlignment: Alignment = .leading
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Self.composerHintColumnSpacing) {
            Text(key)
                .lineLimit(1)
                .frame(width: Self.composerHintKeyWidth * textScale, alignment: keyAlignment)
            Text(label)
        }
        .font(.system(size: ChatSurfaceTypography.controlFontSize * textScale))
    }

    private var composerFontSize: CGFloat {
        CGFloat(AssistantChatTextSize.pointSize(forStored: chatTextSize))
    }

    /// The Settings text size relative to the default; the empty-composer hints
    /// and the editor's height cap follow it along with the typed text.
    private var textScale: CGFloat {
        CGFloat(AssistantChatTextSize.scale(forStored: chatTextSize))
    }

    private var composerEditor: some View {
        ZStack(alignment: .topLeading) {
            // Invisible sizer: the ZStack takes THIS text's height, so the editor
            // hugs its content (one line when empty) instead of greedily expanding
            // to the max — a bare TextEditor fills any height it is offered. The
            // trailing space makes a trailing newline count as a line.
            Text(draft.isEmpty ? " " : draft + " ")
                .font(.system(size: composerFontSize))
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(0)
                .allowsHitTesting(false)
            if draft.isEmpty {
                composerEmptyGuidance
            }
            // AppKit-backed editor (not a `TextEditor`): it routes pasted/dropped
            // images and files into the attachment pipeline — a TextEditor's text
            // view swallows those (image ⌘V no-ops, file drops paste the path) —
            // owns ⌘↩-sends-exactly, and reports selection/key events for mentions.
            ComposerTextView(
                text: $draft,
                selection: $draftSelection,
                focusRequestCount: editorFocusRequests,
                onCommandReturn: sendDraft,
                onNavigationKey: handleComposerNavigationKey,
                onAttachFiles: { session.stageAttachments($0) },
                onAttachImageData: { session.stagePastedImage($0, suggestedName: $1) },
                onDragTargeted: { isDropTargeted = $0 },
                dictationBridge: dictationBridge,
                onToggleDictation: toggleDictation,
                fontSize: composerFontSize
            )
                .popover(
                    isPresented: mentionPopoverPresented,
                    attachmentAnchor: .rect(.bounds),
                    arrowEdge: .top
                ) {
                    mentionSearchPopover
                }
        }
        // Grow with content up to ~6 lines, then the editor scrolls internally.
        .frame(maxHeight: 120 * textScale)
        // Inner margin so the cursor/text never hugs the border.
        .padding(.vertical, 2)
    }

    /// Compact interrupt + send controls. During a response the arrow remains active
    /// so messages can queue; Stop ends the response and the queued batch starts next.
    private static let sendButtonShape = RoundedRectangle(cornerRadius: 8, style: .continuous)

    private var composerButton: some View {
        HStack(spacing: 5) {
            if session.isResponding {
                Button {
                    session.stop()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.72))
                        .frame(width: 27, height: 27)
                        .background(Self.sendButtonShape.fill(Color.primary.opacity(0.07)))
                        .contentShape(Self.sendButtonShape)
                }
                .buttonStyle(.plain)
                .disabled(session.isAwaitingTurnAdmission)
                .help(session.hasActiveQueuedMessageEdit
                    ? "Stop response; finish editing to send queued messages"
                    : session.hasQueuedMessages
                        ? "Interrupt and send queued messages (Esc)"
                        : "Stop response")
            }

            sendButton
        }
    }

    private var sendButton: some View {
        let canSend = session.canSend(draft: draft)
        return Button {
            sendDraft()
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 27, height: 27)
                .background(Self.sendButtonShape.fill(
                    canSend ? Color.accentColor : Color.accentColor.opacity(0.5)))
                .contentShape(Self.sendButtonShape)
        }
        .buttonStyle(.plain)
        // No .keyboardShortcut here — ComposerNSTextView.performKeyEquivalent
        // owns ⌘↩ (a key equivalent on the button is the loose-matching pass
        // that made ⇧↩ send by accident).
        .disabled(!canSend)
        .help(sendButtonHelp(canSend: canSend))
    }

    private func sendButtonHelp(canSend: Bool) -> String {
        if session.hasActiveQueuedMessageEdit {
            return "Save or cancel the queued edit"
        }
        guard canSend else { return "Enter a message or add an attachment" }
        if session.isResponding {
            return "Queue message (⌘↩)"
        }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           session.hasQueuedMessages {
            return "Send queued messages"
        }
        return "Send (⌘↩)"
    }

    @ViewBuilder private var statusLine: some View {
        if session.isResuming {
            statusText("Loading conversation…", systemImage: "clock.arrow.circlepath")
        } else if session.busyElsewhere {
            statusText("Busy in another window", systemImage: "exclamationmark.triangle")
        } else if session.isResponding, session.queuedMessageCount > 0 {
            statusText(
                "Responding… · \(session.queuedMessageCount) \(session.queuedMessageCount == 1 ? "message" : "messages") queued",
                systemImage: "text.badge.plus")
        } else if session.hasActiveQueuedMessageEdit {
            statusText(
                "Finish editing to send queued messages",
                systemImage: "pencil")
        } else if session.queuedMessageCount > 0 {
            statusText(
                "\(session.queuedMessageCount) \(session.queuedMessageCount == 1 ? "message" : "messages") queued — press Send to retry",
                systemImage: "text.badge.plus")
        } else if let status = session.statusText {
            statusText(status, systemImage: "ellipsis")
        }
    }

    private func statusText(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            Text(text)
            Spacer()
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private func sendDraft() {
        // Send exactly the visible text, with mentions that match it.
        let text = composerText
        guard session.canSend(draft: text) else {
            editorFocusRequests += 1
            return
        }
        dictation.freeze(owner: dictationOwner)
        bringMentionsUpToDate(with: text)
        let mentions = selectedMentions
        if configuration.isHome, !session.hasMessages {
            // The controller publishes `hasMessages` only after the global gate
            // admits and commits the user turn. Until then, retain the exact draft,
            // attachments, and mention state so a gate refusal is retryable.
            pendingFreshHomeDraft = text
            // The Binding belongs to ContentView, not this transient Home subtree.
            // If the user switches to Library during gate acquisition, this still
            // clears the committed text while preserving any later edit. A
            // queued send commits before returning, while the binding may still
            // lag the editor, so the editor is asked first while it is attached.
            // With the Home subtree gone the bridge has no editor, and the next
            // editor starts from the cleared binding.
            let externalDraft = $draft
            let bridge = dictationBridge
            session.send(text, mentionedReferences: mentions) {
                if (bridge.editorText ?? externalDraft.wrappedValue) == text {
                    externalDraft.wrappedValue = ""
                    bridge.replaceEditorText("")
                }
            }
        } else {
            resetDraft()
            session.send(text, mentionedReferences: mentions)
        }
        editorFocusRequests += 1
    }

    // MARK: Paper mentions

    private var mentionPopoverPresented: Binding<Bool> {
        Binding(
            get: { activeMentionQuery != nil },
            set: { if !$0 { dismissMentionPopover() } }
        )
    }

    private var mentionSearchPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "books.vertical")
                    .foregroundStyle(.secondary)
                Text(activeMentionQuery?.text.trimmingCharacters(in: .whitespaces).isEmpty == false
                    ? "Search library"
                    : "Mention a paper")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if mentionSearchInProgress {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if mentionResults.isEmpty, !mentionSearchInProgress {
                Text("No matching papers")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(mentionResults.enumerated()), id: \.element.id) { index, reference in
                                Button {
                                    completeMention(reference)
                                } label: {
                                    mentionResultRow(
                                        reference,
                                        selected: index == selectedMentionIndex
                                    )
                                }
                                .buttonStyle(.plain)
                                .id(reference.id)
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: selectedMentionIndex) { _, index in
                        guard mentionResults.indices.contains(index) else { return }
                        proxy.scrollTo(mentionResults[index].id, anchor: .center)
                    }
                }
                // A ScrollView has no intrinsic height. A bare maxHeight lets the
                // popover stay at the tiny size it had while search was loading,
                // leaving only a sliver of the results visible.
                .frame(height: min(
                    CGFloat(mentionResults.count) * Self.mentionResultRowHeight + 8,
                    280
                ))
            }
        }
        .frame(width: 330)
    }

    private static let mentionResultRowHeight: CGFloat = 58

    private func mentionResultRow(_ reference: ChatReference, selected: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 12))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
                .frame(width: 18, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(reference.title.isEmpty ? "Untitled" : reference.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !reference.authors.isEmpty {
                    Text(reference.authors)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(height: Self.mentionResultRowHeight)
        .padding(.horizontal, 7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.11) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func refreshActiveMention() {
        guard !isDictating,
              let selection = draftSelection,
              selection.isEmpty,
              selection.lowerBound >= 0,
              let caret = draft.index(
                draft.startIndex,
                offsetBy: selection.lowerBound,
                limitedBy: draft.endIndex
              )
        else {
            dismissMentionPopover()
            return
        }

        let next = PaperMentions.activeQuery(
            in: draft,
            caret: caret,
            completed: selectedMentions
        )
        guard next != activeMentionQuery else { return }
        activeMentionQuery = next
        selectedMentionIndex = 0
        mentionSearchTask?.cancel()
        mentionResults = []

        guard let next else {
            mentionSearchInProgress = false
            return
        }
        mentionSearchInProgress = true
        mentionSearchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            let results = await session.searchMentionableReferences(next.text)
            guard !Task.isCancelled, activeMentionQuery == next else { return }
            mentionResults = results
            selectedMentionIndex = 0
            mentionSearchInProgress = false
        }
    }

    private func scheduleMentionRefresh() {
        mentionRefreshTask?.cancel()
        mentionRefreshTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            refreshActiveMention()
        }
    }

    private func completeMention(_ reference: ChatReference) {
        guard let query = activeMentionQuery else { return }
        bringMentionsUpToDate(with: draft)
        let completed = PaperMentions.completing(query, with: reference, in: draft)
        var mentions = PaperMentions.reconciling(
            selectedMentions,
            from: draft,
            to: completed.text
        )
        guard mentions.count < PaperMentions.maximumMentionsPerTurn else {
            dismissMentionPopover()
            return
        }
        mentions.append(PaperMentionSelection(
            reference: reference,
            range: completed.mentionRange
        ))
        selectedMentions = mentions
        activeMentionQuery = nil
        mentionSearchTask?.cancel()
        mentionSearchInProgress = false
        draftSelection = nil
        reconciledDraft = completed.text
        mentionsReconciledDraft = completed.text
        draft = completed.text
        dictationBridge.replaceEditorText(completed.text)
        // Set after the replacement, which can publish the editor's own
        // selection. The next render converts this caret against the editor's
        // text.
        draftSelection = completed.caretOffset..<completed.caretOffset
        editorFocusRequests += 1
    }

    private func handleComposerNavigationKey(_ key: ComposerNavigationKey) -> Bool {
        switch key {
        case .returnKey:
            guard activeMentionQuery != nil,
                  mentionResults.indices.contains(selectedMentionIndex)
            else { return false }
            completeMention(mentionResults[selectedMentionIndex])
        case .downArrow:
            guard activeMentionQuery != nil, !mentionResults.isEmpty else { return false }
            moveMentionSelection(by: 1)
        case .upArrow:
            guard activeMentionQuery != nil, !mentionResults.isEmpty else { return false }
            moveMentionSelection(by: -1)
        case .escape:
            if activeMentionQuery != nil {
                dismissMentionPopover()
            } else {
                return interruptAndSendQueuedIfPossible()
            }
        }
        return true
    }

    private func interruptAndSendQueuedIfPossible() -> Bool {
        session.interruptAndSendQueued()
    }

    private func moveMentionSelection(by delta: Int) {
        guard !mentionResults.isEmpty else { return }
        selectedMentionIndex = (selectedMentionIndex + delta + mentionResults.count)
            % mentionResults.count
    }

    private func dismissMentionPopover() {
        activeMentionQuery = nil
        mentionResults = []
        mentionSearchTask?.cancel()
        mentionSearchInProgress = false
    }

    /// Every write of the draft from here also replaces the editor's text: the
    /// editor owns its text and never takes it from a render.
    private func resetDraft() {
        dictationBridge.replaceEditorText("")
        draftSelection = nil
        draft = ""
        selectedMentions = []
        reconciledDraft = nil
        mentionsReconciledDraft = ""
        dismissMentionPopover()
    }

    /// Applies an edit `onChange(of: draft)` has not handled yet, so the mentions
    /// match `text`. `onChange` then finds nothing left to apply.
    private func bringMentionsUpToDate(with text: String) {
        guard let reconciled = mentionsReconciledDraft, reconciled != text else { return }
        selectedMentions = PaperMentions.updating(
            selectedMentions, reconciledAgainst: reconciled, to: text)
        mentionsReconciledDraft = text
    }

    /// The text the composer shows. The draft binding can lag the editor by an
    /// edit in Agent Home, whose draft is owned several views up.
    private var composerText: String {
        dictationBridge.editorText ?? draft
    }

    /// The dictation button's action and the ⌘D shortcut's. Returns false, so
    /// the key falls through, when this composer is not the one on screen
    /// (Agent Home stays mounted behind the library).
    private func toggleDictation() -> Bool {
        guard DictationEngines.isSupported, isActive else { return false }
        let started = dictation.toggle(
            owner: dictationOwner,
            bridge: dictationBridge,
            locale: DictationLanguage.startLocale(),
            separatingFromPrecedingText: {
                let text = composerText
                bringMentionsUpToDate(with: text)
                return PaperMentions.caretEndsMention(
                    draftSelection, in: text, mentions: selectedMentions)
            })
        if started { editorFocusRequests += 1 }
        return true
    }

    private var isDictating: Bool {
        dictation.state(for: dictationOwner) != .idle
    }

    /// Move keyboard focus into the composer shortly after a selection is staged
    /// (Selection→Ask, §5.4). A focus request in the same runloop as a fresh pane
    /// mount doesn't take — the editor isn't in a window yet — so hop a runloop
    /// before requesting focus.
    private func focusComposerSoon() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            editorFocusRequests += 1
        }
    }
}

// MARK: - Floating card (Phase 3a)

enum AssistantSidebarMetrics {
    /// Keeps the reader composer's 11-point glow inside the clipped panel edge.
    /// Agent Home is not clipped to the floating-card shape and retains its
    /// existing 10-point inset.
    static let composerHorizontalInset: CGFloat = 12
    /// The composer's 13-point single-line control row is the limiting intrinsic
    /// width. This floor keeps the default Agent / provider / model / effort
    /// labels and send control from crowding or forcing the panel wider than its
    /// resize binding reports.
    static let minimumWidth: CGFloat = 420
    /// The width a reader opens the panel at. Where dictation is available the
    /// control row also carries the language menu and the microphone, and needs
    /// this much to show every label in full while a response is streaming.
    /// Narrower than this, down to the minimum, the row shortens its labels.
    static var defaultWidth: CGFloat { DictationEngines.isSupported ? 460 : minimumWidth }
    /// The most of a reader window the panel may take. A share rather than a
    /// fixed width, so the limit grows and shrinks with the window.
    static let maximumWindowShare: CGFloat = 0.65

    /// The panel's range in a reader window `windowWidth` wide whose own content
    /// needs `reservedWidth`: up to 65% of the window, less where the content needs
    /// the room. The minimum still wins on a window too narrow for both. Before
    /// the reader has measured its window (`nil`), only the minimum applies.
    static func widthRange(windowWidth: CGFloat?, reservedWidth: CGFloat) -> ClosedRange<CGFloat> {
        guard let windowWidth else { return minimumWidth...CGFloat.greatestFiniteMagnitude }
        let limit = min(windowWidth * maximumWindowShare, windowWidth - reservedWidth)
        return minimumWidth...max(minimumWidth, limit)
    }
}

/// A reader window's measured width. The reader writes it on every frame of a live
/// resize but never reads it in its own `body`: only the assistant card and the
/// room the reader leaves for it do, so a resize re-runs those small views rather
/// than the whole reader.
@Observable
final class ReaderWindowWidth {
    var value: CGFloat?
}

/// How wide a reader's assistant card may be right now: `AssistantSidebarMetrics.widthRange`
/// for the measured window, given what the reader's own content needs beside the card.
struct AssistantPanelLimits {
    let window: ReaderWindowWidth
    let reservedWidth: CGFloat

    var range: ClosedRange<CGFloat> {
        AssistantSidebarMetrics.widthRange(windowWidth: window.value, reservedWidth: reservedWidth)
    }

    /// The width the card shows for the user's chosen `width`. A narrower window
    /// shows less without forgetting the choice.
    func visibleWidth(for width: CGFloat) -> CGFloat {
        FloatingPanelMetrics.clamped(width, to: range)
    }
}

extension View {
    /// Insets reader content on the trailing edge by the assistant card's visible
    /// width plus `spacing`, so the content reflows beside the card instead of
    /// under it. Tracks committed widths: during a card-resize drag the content
    /// reflows on release, not per frame.
    func assistantPanelInset(
        isShown: Bool, width: CGFloat, limits: AssistantPanelLimits, spacing: CGFloat
    ) -> some View {
        AssistantPanelInset(isShown: isShown, width: width, limits: limits, spacing: spacing, content: self)
    }
}

/// A view of its own so that reading the measured window width re-runs only this,
/// not the reader that builds `content`.
private struct AssistantPanelInset<Content: View>: View {
    let isShown: Bool
    let width: CGFloat
    let limits: AssistantPanelLimits
    let spacing: CGFloat
    let content: Content

    var body: some View {
        content.padding(.trailing, isShown ? limits.visibleWidth(for: width) + spacing : 0)
    }
}

/// The assistant as a floating card over the reader's content — the details-panel
/// idiom (`FloatingPanel`), not a docked split pane: solid surface, rounded,
/// hairline-bordered, shadowed, resizable from its leading edge. Readers overlay
/// it with `.overlay(alignment: .trailing)`; the trailing inset and the show/hide
/// `.animation` stay at the call site (they differ per reader), the rest of the
/// presentation lives here. (A Liquid Glass variant was tried and rolled back —
/// the user prefers the solid surface for chat legibility.)
struct FloatingChatPanel: View {
    let session: ChatSessionController
    let renderer: ChatTranscriptController
    @Binding var width: CGFloat
    let limits: AssistantPanelLimits
    let onClose: () -> Void

    var body: some View {
        FloatingPanel(width: $width, range: limits.range) {
            ChatSidebarView(session: session, renderer: renderer, onClose: onClose)
                .background(Color.chatSurface)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.18), radius: 10, x: 0, y: 3)
        }
        .padding(.vertical, 8)
        .transition(.move(edge: .trailing).combined(with: .opacity))
    }
}

extension Color {
    /// The surface behind the whole chat card. The transcript WebView paints NO
    /// page background (chat.css: `background: transparent`), so this native
    /// color is the single owner of the chat surface — header, transcript, and
    /// composer can't seam. Appearance-dynamic; no colorScheme plumbing needed.
    static let chatSurface = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(red: 28 / 255, green: 28 / 255, blue: 30 / 255, alpha: 1)
            : .white
    })
}

// MARK: - History popover (2c-6)

/// Browses Rubien-owned local conversations for this working folder. The separately
/// labeled Provider History surface performs compatibility reads from the provider
/// store. Recents load lazily; typing switches to local FTS content search.
private enum ChatHistorySurface {
    case home
    case reader
}

private struct ChatHistoryPopover: View {
    let session: ChatSessionController
    let surface: ChatHistorySurface
    /// Called after a pick is resumed (the sidebar dismisses + clears the draft).
    var onResumed: () -> Void

    /// Which sessions the popover lists: only those attributed to the open document
    /// (the default — attribution is the session's rubien tool calls), or every
    /// session in the working folder.
    private enum HistoryScope: Hashable {
        case home, thisDocument, allDocuments
    }

    private struct RecentLoadID: Hashable {
        let scope: HistoryScope
        let generation: Int
        let enabled: Bool
    }

    @State private var scope: HistoryScope
    @State private var sessions: AgentSessionQueryResult?
    @State private var reloadGeneration = 0
    @State private var query = ""
    /// nil while a search is in flight (spinner); results otherwise. Ignored when
    /// the query is empty (recents show).
    @State private var searchResults: AgentSessionQueryResult?
    @State private var searchTask: Task<Void, Never>?
    @State private var showingProviderHistory = false
    @State private var pendingDeletion: AgentSessionSummary?
    @State private var deletionError: String?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(
        session: ChatSessionController,
        surface: ChatHistorySurface,
        onResumed: @escaping () -> Void
    ) {
        self.session = session
        self.surface = surface
        self.onResumed = onResumed
        _scope = State(initialValue: surface == .home ? .home : .thisDocument)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(surface == .home ? "Home conversations" : "Conversations")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            if surface == .reader {
                scopePicker
            }
            HistorySearchField(
                placeholder: surface == .home
                    ? "Search Home conversations"
                    : "Search past conversations",
                query: $query
            )
            Divider()
            content
            Divider()
            HStack {
                Text(footerText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Provider History…") { showingProviderHistory = true }
                    .font(.system(size: 10, weight: .medium))
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(width: 320)
        // `task(id:)` (re)loads recents on open AND whenever the scope flips,
        // cancelling the superseded load (a scoped listing scans session bodies).
        .task(id: RecentLoadID(
            scope: scope,
            generation: reloadGeneration,
            enabled: trimmedQuery.isEmpty
        )) {
            guard trimmedQuery.isEmpty else { return }
            sessions = nil
            let loaded = await session.loadRecentSessions(
                limit: 25,
                scopedToReference: scope == .thisDocument
            )
            // Cancellation is cooperative: a superseded (cancelled) load can still
            // return, and without this guard its stale scope's rows would overwrite
            // the fresh flip's — exactly when the old scoped scan is the slow one.
            guard !Task.isCancelled else { return }
            sessions = loaded
        }
        .onChange(of: query) { _, _ in scheduleSearch() }
        // Re-run an active search under the new scope (the debounce task captures
        // the scope at schedule time). Empty-query handling is scheduleSearch's own.
        .onChange(of: scope) { _, _ in scheduleSearch() }
        .onDisappear { searchTask?.cancel() }
        .onReceive(NotificationCenter.default.publisher(
            for: .rubienAssistantConversationsDidChange
        )) { _ in
            reload()
        }
        .confirmationDialog(
            "Delete Conversation?",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pendingDeletion {
                Button("Delete Conversation", role: .destructive) {
                    delete(pendingDeletion)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the local transcript and its managed attachments. Provider History is not changed.")
        }
        .alert(
            "Couldn’t Delete Conversation",
            isPresented: Binding(
                get: { deletionError != nil },
                set: { if !$0 { deletionError = nil } }
            )
        ) {
            Button("OK") { deletionError = nil }
        } message: {
            Text(deletionError ?? "")
        }
        .sheet(isPresented: $showingProviderHistory) {
            ProviderHistoryImportView(
                session: session,
                scopedToReference: scope == .thisDocument,
                onImported: onResumed
            )
        }
    }

    /// The reader sidebars' own tab control (hover highlight + sliding indicator)
    /// rather than a native segmented picker, which has no hover feedback on macOS.
    private var scopePicker: some View {
        DraggableSegmentedControl(selection: $scope, items: [
            (label: "This document", value: HistoryScope.thisDocument),
            (label: "All documents", value: HistoryScope.allDocuments),
        ])
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    /// Debounced content search: typing cancels the previous probe; the query
    /// must be stable for a beat before files are scanned. An empty query just
    /// switches the list back to recents. Honors the scope toggle.
    private func scheduleSearch(debounce: Bool = true) {
        searchTask?.cancel()
        let trimmed = trimmedQuery
        guard !trimmed.isEmpty else {
            searchResults = nil
            return
        }
        searchResults = nil  // spinner while (re)searching
        let scoped = scope == .thisDocument
        searchTask = Task {
            if debounce {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled else { return }
            let hits = await session.loadSearchSessions(
                trimmed,
                limit: 25,
                scopedToReference: scoped
            )
            guard !Task.isCancelled else { return }
            searchResults = hits
        }
    }

    /// Recents and search results share one shape: nil → spinner, empty → label,
    /// rows → list. Only the source array, empty-text, and highlight differ.
    @ViewBuilder private var content: some View {
        let highlight = trimmedQuery.isEmpty ? nil : trimmedQuery
        let result = highlight == nil ? sessions : searchResults
        if let result {
            VStack(alignment: .leading, spacing: 0) {
                if result.didTimeOut || result.failureMessage != nil {
                    HistoryTimeoutNotice(
                        hasPartialResults: !result.sessions.isEmpty,
                        failureMessage: result.failureMessage,
                        retry: reload)
                }
                if result.sessions.isEmpty,
                   !result.didTimeOut,
                   result.failureMessage == nil {
                    emptyLabel(emptyText(searching: highlight != nil))
                } else if !result.sessions.isEmpty {
                    rowList(result.sessions, highlight: highlight)
                }
            }
        } else {
            loadingSpinner
        }
    }

    private func rowList(_ items: [AgentSessionSummary], highlight: String? = nil) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(items) { summary in
                    HistoryRow(
                        summary: summary,
                        highlightQuery: highlight,
                        deleteAction: { pendingDeletion = summary }
                    ) {
                        session.resume(summary)
                        onResumed()
                    }
                }
            }
        }
        // A ScrollView has no intrinsic height, and the popover was sized around
        // the loading spinner before the async rows landed — a bare `maxHeight`
        // left it collapsed to ~one visible row. Fixed-height rows make the
        // content height deterministic.
        .frame(height: min(CGFloat(items.count) * HistoryRow.height, 340))
    }

    /// The empty-state line, scope- and mode-aware: a scoped miss points at the
    /// "All documents" toggle so a session filed under another paper isn't read
    /// as data loss.
    private func emptyText(searching: Bool) -> String {
        switch (searching, scope) {
        case (false, .home):
            return "No Rubien Home conversations yet."
        case (true, .home):
            return "No Home conversations match “\(trimmedQuery)”."
        case (false, .thisDocument):
            return "No conversations for this document yet. “All documents” shows every conversation in this folder."
        case (false, .allDocuments):
            return "No past conversations in this folder yet."
        case (true, .thisDocument):
            return "No conversations for this document match “\(trimmedQuery)”."
        case (true, .allDocuments):
            return "No conversations match “\(trimmedQuery)”."
        }
    }

    private var footerText: String {
        switch scope {
        case .home:
            "Only conversations saved by Rubien are shown."
        case .thisDocument:
            "Conversations saved for this document."
        case .allDocuments:
            "Conversations saved by Rubien in this folder."
        }
    }

    private func emptyLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 14)
    }

    private var loadingSpinner: some View {
        HStack {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        }
        .padding(.vertical, 16)
    }

    private func reload() {
        if trimmedQuery.isEmpty {
            reloadGeneration += 1
        } else {
            scheduleSearch(debounce: false)
        }
    }

    private func delete(_ summary: AgentSessionSummary) {
        pendingDeletion = nil
        Task {
            deletionError = await session.deleteLocalConversation(id: summary.id)
        }
    }
}

/// Explicit compatibility importer for conversations that predate Rubien-owned
/// transcripts or were created outside Rubien. It is intentionally separate from
/// normal History so provider metadata never runs on popover mount.
private struct ProviderHistoryImportView: View {
    let session: ChatSessionController
    let scopedToReference: Bool
    let onImported: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var result: AgentSessionQueryResult?
    @State private var searchTask: Task<Void, Never>?
    @State private var importingID: String?
    @State private var errorMessage: String?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Provider History")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Choose a conversation to import into Rubien.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(12)

            HistorySearchField(
                placeholder: "Search provider conversations",
                query: $query
            )
            Divider()

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            content
        }
        .frame(width: 360, height: 440)
        .task { await reload() }
        .onChange(of: query) { _, _ in scheduleSearch() }
        .onDisappear { searchTask?.cancel() }
        .interactiveDismissDisabled(importingID != nil)
    }

    @ViewBuilder private var content: some View {
        if let result {
            if result.sessions.isEmpty,
               !result.didTimeOut,
               result.failureMessage == nil {
                Text(trimmedQuery.isEmpty
                    ? "No provider conversations were found."
                    : "No provider conversations match “\(trimmedQuery)”.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            } else {
                VStack(spacing: 0) {
                    if result.didTimeOut || result.failureMessage != nil {
                        HistoryTimeoutNotice(
                            hasPartialResults: !result.sessions.isEmpty,
                            failureMessage: result.failureMessage,
                            retry: { Task { await reload() } }
                        )
                    }
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(result.sessions) { summary in
                                ZStack(alignment: .trailing) {
                                    HistoryRow(
                                        summary: summary,
                                        highlightQuery: trimmedQuery.isEmpty
                                            ? nil : trimmedQuery
                                    ) {
                                        importSession(summary)
                                    }
                                    if importingID == summary.id {
                                        ProgressView().controlSize(.mini).padding(.trailing, 10)
                                    }
                                }
                                .disabled(importingID != nil)
                            }
                        }
                    }
                }
            }
        } else {
            HStack {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
            .padding(.vertical, 18)
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        result = nil
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await reload()
        }
    }

    private func reload() async {
        errorMessage = nil
        let loaded: AgentSessionQueryResult
        if trimmedQuery.isEmpty {
            loaded = await session.loadProviderRecentSessions(
                limit: 25,
                scopedToReference: scopedToReference
            )
        } else {
            loaded = await session.loadProviderSearchSessions(
                trimmedQuery,
                limit: 25,
                scopedToReference: scopedToReference
            )
        }
        guard !Task.isCancelled else { return }
        result = loaded
    }

    private func importSession(_ summary: AgentSessionSummary) {
        guard importingID == nil else { return }
        importingID = summary.id
        errorMessage = nil
        Task {
            let imported = await session.importProviderSession(summary)
            importingID = nil
            switch imported {
            case .opened:
                dismiss()
                onImported()
            case .unavailable:
                errorMessage = "That conversation could not be imported. Try again."
            case .superseded:
                break
            }
        }
    }
}

/// A timeout is a retryable provider-contention state, not an empty History.
/// Partial rows remain usable below this compact notice.
private struct HistoryTimeoutNotice: View {
    let hasPartialResults: Bool
    var failureMessage: String? = nil
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(failureMessage.map { _ in "History couldn’t be loaded." }
                ?? (hasPartialResults
                    ? "Some conversations couldn’t be loaded."
                    : "History is temporarily unavailable."))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("Retry", action: retry)
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

/// Shared provider-history search field. Focus at popover mount does not take,
/// so it hops the run loop before claiming focus.
private struct HistorySearchField: View {
    let placeholder: LocalizedStringKey
    @Binding var query: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Clear search", bundle: .module))
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                focused = true
            }
        }
    }
}

/// One selectable past conversation: first-message preview + date (or, for a
/// search hit, the matched snippet with the query bolded), with a hover fill.
private struct HistoryRow: View {
    /// Fixed row height so the popover list's total height is deterministic
    /// (both lines are single-line for the same reason).
    static let height: CGFloat = 44

    let summary: AgentSessionSummary
    var highlightQuery: String? = nil
    var deleteAction: (() -> Void)? = nil
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.preview)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.primary.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    secondLine
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 12)
                .padding(.trailing, deleteAction == nil ? 12 : 4)
                .frame(height: Self.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let deleteAction {
                Button(role: .destructive, action: deleteAction) {
                    Image(systemName: "trash")
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 28, height: Self.height)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Delete Conversation…")
                .opacity(hovered ? 1 : 0)
                .allowsHitTesting(hovered)
            }
        }
        .background(hovered ? Color.primary.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            if let deleteAction {
                Button("Delete Conversation…", role: .destructive, action: deleteAction)
            }
        }
    }

    /// The matched snippet (query bolded) for a search hit; the date otherwise.
    @ViewBuilder private var secondLine: some View {
        if let snippet = summary.matchSnippet {
            Text(Self.highlighted(snippet, query: highlightQuery))
        } else {
            Text(summary.date.formatted(date: .abbreviated, time: .shortened))
        }
    }

    private static func highlighted(_ snippet: String, query: String?) -> AttributedString {
        var attributed = AttributedString(snippet)
        // Re-find with the store's own match options — sound by construction (the
        // snippet window opens ≤ context before the file's FIRST match, so its
        // first occurrence is that match).
        if let query, !query.isEmpty,
           let range = attributed.range(of: query, options: ClaudeSessionStore.matchOptions) {
            attributed[range].font = .system(size: 10, weight: .bold)
        }
        return attributed
    }
}

// MARK: - Quick-start suggestions

/// Home keeps the composer as the only card-like object. Suggestions are plain
/// text affordances with no icon, bezel, fill, or resting boundary. Hover uses
/// the same quiet neutral-gray background as Rubien's other borderless buttons.
private struct PlainQuickStartText: View {
    let text: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: ChatSurfaceTypography.controlFontSize))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 40)
                .padding(.trailing, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? Color.primary.opacity(0.06) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.14), value: hovered)
    }
}

/// One tappable suggestion on the fresh-conversation start page: icon + prompt in
/// a hairline-bordered rounded row with a hover highlight.
private struct QuickStartRow: View {
    let icon: String
    let text: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.primary.opacity(0.85))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hovered ? Color.primary.opacity(0.04) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

// MARK: - Header control button style

/// The popovers' `NotionToolbarButtonStyle`, made theme-adaptive for a persistent
/// pane: clear at rest (no bezel/boundary), a subtle `Color.primary` highlight on
/// hover/press (the popovers use black tints because they force light mode).
private struct HeaderControlButtonStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(configuration.isPressed
                          ? Color.primary.opacity(0.10)
                          : (isHovered ? Color.primary.opacity(0.06) : Color.clear))
            )
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// A compact, neutral approval action (Allow / Deny). A soft filled + hairline pill
/// that deepens on hover/press — the normal highlight, no accent or red tint.
private struct ApprovalChoiceButtonStyle: ButtonStyle {
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.85))
            .frame(minWidth: 58)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(configuration.isPressed
                          ? Color.primary.opacity(0.14)
                          : (isHovered ? Color.primary.opacity(0.09) : Color.primary.opacity(0.05)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.primary.opacity(0.10), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .onHover { isHovered = $0 }
    }
}
#endif
