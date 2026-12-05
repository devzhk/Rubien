#if os(macOS)
import SwiftUI
import AppKit

/// What the assistant setup sheet shows for one provider: a title, an optional
/// one-line message, and the install and sign-in steps. It is derived from the
/// setup model's published state so tests can walk every state without the UI.
/// Paths, Terminal commands, the installer script, and installer output stay in
/// Settings → Assistant; the sheet keeps only what finishes setup.
struct AssistantSetupPresentation: Equatable {
    enum StepStatus: Equatable { case waiting, actionable, running, done, attention }
    /// `findAgain` forgets a chosen executable that no longer exists and looks in
    /// the usual places, which leads to either "Installed" or the Install button.
    enum StepAction: Equatable { case install, signIn, cancel, findAgain }

    struct Step: Equatable {
        var status: StepStatus
        var title: String
        var caption: String?
        var action: StepAction?
    }

    var title: String
    var subtitle: String?
    var install: Step
    var signIn: Step
    var notice: String?
    var isReady: Bool

    init(provider: AgentProviderKind,
         installation: ProviderInstallation?,
         availability: AgentAvailability?,
         activity: ProviderSetupModel.Activity?,
         message: String?) {
        let name = provider.setupName
        let found = installation?.state == .found
        let installed = found && availability?.isInstalled == true
        let signedIn = installed && availability?.isAuthenticated == true
        isReady = found && availability?.isReady == true
        title = isReady ? "\(name) is ready" : "Set up \(name)"
        if isReady || activity == .signingIn {
            subtitle = nil
        } else {
            subtitle = installed ? "Sign in to finish setup" : "Finish setup in two steps"
        }

        // Step 1: install.
        switch activity {
        case .downloading, .installing, .verifying:
            install = Step(status: .running, title: activity?.title ?? "Installing…",
                           action: activity == .downloading ? .cancel : nil)
        case .observing(let stage) where !installed:
            install = Step(status: .running, title: "Setting up in another window…", caption: stage)
        default:
            if installed {
                install = Step(status: .done, title: "Installed",
                               caption: availability?.version.map { "Version \($0)" })
            } else {
                switch installation?.state {
                case nil:
                    install = Step(status: activity == .checking ? .running : .waiting,
                                   title: activity == .checking ? "Checking…" : "Install \(name)")
                case .missing:
                    install = Step(status: .actionable, title: "Install \(name)",
                                   caption: provider.installerURL?.host.map { "Official installer from \($0)" },
                                   action: provider.nativeInstaller == nil ? nil : .install)
                case .selectedPathMissing:
                    // Installing can't help while Settings points at the missing
                    // file, so the way forward is to stop pointing at it.
                    install = Step(status: .actionable, title: "\(name) is missing",
                                   caption: "The copy you chose is gone.",
                                   action: .findAgain)
                case .inaccessible:
                    install = Step(status: .attention, title: "Couldn’t check for \(name)",
                                   caption: "Use Check again to retry.")
                case .found:
                    install = availability == nil
                        ? Step(status: .running, title: "Checking…")
                        : Step(status: .attention, title: "\(name) didn’t respond",
                               caption: "Reinstall it, or choose another copy in Settings → Assistant.")
                }
            }
        }

        // Step 2: sign in.
        let signInTitle = provider == .antigravity ? "Sign in with Google" : "Sign in"
        if activity == .signingIn {
            signIn = Step(status: .running, title: "Signing in…", caption: "Waiting for your browser",
                          action: .cancel)
        } else if case .observing(let stage) = activity, installed {
            signIn = Step(status: .running, title: "Signing in from another window…", caption: stage)
        } else if signedIn {
            signIn = Step(status: .done, title: "Signed in")
        } else if installed {
            signIn = Step(status: .actionable, title: signInTitle, caption: "Opens your browser",
                          action: provider.hasSignInRoute ? .signIn : nil)
        } else {
            signIn = Step(status: .waiting, title: signInTitle)
        }

        // Another setup action (an update, or setup in a second window) holds the
        // provider; the steps can all be done while it runs.
        if let message, !message.isEmpty {
            notice = message
        } else if availability?.setupInProgress == true {
            notice = availability?.unavailableReason ?? "Another setup action is running."
        } else {
            notice = nil
        }
    }

    /// The Assistant's one-line notice when the composer's provider is not ready
    /// (nil when it is). Details and the way forward live in the setup sheet.
    static func sidebarNotice(provider: AgentProviderKind, availability: AgentAvailability) -> String? {
        guard !availability.isReady else { return nil }
        let name = provider.setupName
        if availability.setupInProgress { return "\(name) setup is in progress" }
        if !availability.isInstalled { return "Set up \(name) to start chatting" }
        return "Sign in to \(name) to start chatting"
    }
}

/// The sheet behind "Set up …" in the Assistant: one provider (the one chosen in
/// the composer), its install and sign-in steps, and nothing else.
struct AssistantSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: ProviderSetupModel

    init(provider: AgentProviderKind) {
        model = .shared(provider)
    }

    private var presentation: AssistantSetupPresentation {
        AssistantSetupPresentation(provider: model.provider, installation: model.installation,
                                   availability: model.availability, activity: model.activity,
                                   message: model.message)
    }

    var body: some View {
        let shown = presentation
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ProviderMarkIcon(provider: model.provider, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(shown.title).font(.title3.weight(.semibold))
                    if let subtitle = shown.subtitle {
                        Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.bottom, 16)

            Divider()
            stepRow(1, shown.install)
            Divider()
            stepRow(2, shown.signIn)
            Divider()

            if let notice = shown.notice {
                Label {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 12)
            }

            HStack {
                if !shown.isReady {
                    Button("Check again") { Task { await model.recheck() } }
                        .disabled(model.activity != nil)
                }
                Spacer()
                if shown.isReady {
                    Button("Start chatting") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.top, 20)
        }
        .padding(24)
        .frame(width: 420)
        .task { await model.refresh(force: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh(force: false) }
        }
        // A chat turn that finds Antigravity signed out (or a sign-in elsewhere)
        // changes which step is next.
        .onReceive(NotificationCenter.default.publisher(for: AntigravityAuthState.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            if model.provider == .antigravity { Task { await model.refresh() } }
        }
    }

    private func stepRow(_ number: Int, _ step: AssistantSetupPresentation.Step) -> some View {
        HStack(spacing: 12) {
            stepBadge(number, step.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(step.status == .waiting ? .secondary : .primary)
                if let caption = step.caption {
                    Text(caption).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let action = step.action { actionButton(action) }
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func stepBadge(_ number: Int, _ status: AssistantSetupPresentation.StepStatus) -> some View {
        Group {
            switch status {
            case .done:
                Image(systemName: "checkmark.circle.fill").resizable().foregroundStyle(.green)
            case .attention:
                Image(systemName: "exclamationmark.circle.fill").resizable().foregroundStyle(.orange)
            case .running:
                ProgressView().controlSize(.small)
            case .actionable, .waiting:
                Circle()
                    .strokeBorder(status == .waiting ? Color.secondary.opacity(0.4) : Color.secondary, lineWidth: 1)
                    .overlay(
                        Text("\(number)").font(.caption.weight(.medium))
                            .foregroundStyle(status == .waiting ? .tertiary : .secondary)
                    )
            }
        }
        .frame(width: 20, height: 20)
    }

    @ViewBuilder
    private func actionButton(_ action: AssistantSetupPresentation.StepAction) -> some View {
        switch action {
        case .install:
            Button("Install") { model.install() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canInstall)
        case .signIn:
            Button("Sign in") { model.signIn() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSignIn)
        case .cancel:
            Button("Cancel") { model.cancel() }
                .disabled(!model.canCancel)
        case .findAgain:
            Button("Find again") { findAgain() }
                .buttonStyle(.borderedProminent)
                .disabled(model.activity != nil)
        }
    }

    /// Forgets the chosen executable (as Settings' "Use automatic discovery" does)
    /// and checks the usual places again.
    private func findAgain() {
        model.provider.binaryPathOverride = nil
        ProviderUpdateActionModel.shared(model.provider).invalidateSelection()
        ProviderUpdateModel.shared(model.provider).invalidateSelection()
        Task { await model.refresh() }
    }
}
#endif
