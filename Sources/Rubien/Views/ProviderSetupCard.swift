#if os(macOS)
import SwiftUI
import AppKit

struct ProviderSetupCard: View {
    @ObservedObject var model: ProviderSetupModel
    var onChecked: ((AgentAvailability?) -> Void)?
    @State private var showingProcedure = false
    @State private var showingOutput = false
    @State private var selectedOverride = ""
    @ObservedObject private var updateAction: ProviderUpdateActionModel

    init(model: ProviderSetupModel, onChecked: ((AgentAvailability?) -> Void)? = nil) {
        self.model = model
        self.onChecked = onChecked
        self.updateAction = .shared(model.provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.provider.setupName).font(.headline)
                Spacer()
                if model.activity != nil { ProgressView().controlSize(.small) }
            }
            Text(status).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let found = model.installation {
                if let path = found.path {
                    Text(path).font(.caption.monospaced()).textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle)
                    Text(found.hint.rawValue).font(.caption).foregroundStyle(.secondary)
                }
                if let detail = found.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            if let message = model.message {
                Text(message).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if model.installation?.canInstall == true,
               let installCommand = model.provider.officialInstallCommand,
               let procedure = model.provider.installProcedure {
                Text("Installs the official CLI for your macOS account, shared with Terminal and other apps. Sign-in is a separate step.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Official terminal command").font(.caption.weight(.medium))
                Text(installCommand).font(.caption.monospaced())
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Install") { model.install() }.buttonStyle(.borderedProminent).disabled(!model.canInstall)
                    Button("Copy command") { copy(installCommand) }
                    if let documentation = model.provider.setupDocumentationURL {
                        Link("Official instructions", destination: documentation)
                    }
                }
                DisclosureGroup("What Rubien will run", isExpanded: $showingProcedure) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Rubien downloads the complete script, validates it, then runs it without a terminal. The temporary folder is created when you click Install.")
                        Text(procedure).font(.caption.monospaced()).textSelection(.enabled)
                    }.font(.caption).padding(.top, 4)
                }
            }
            if model.canSignIn || model.activity == .signingIn, let loginCommand = model.loginCommand {
                Text(loginCommand).font(.caption.monospaced()).textSelection(.enabled)
                HStack {
                    Button("Sign in") { model.signIn() }.buttonStyle(.borderedProminent).disabled(!model.canSignIn)
                    Button("Copy sign-in command") { copy(loginCommand) }
                }
                Text(signInHint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Recheck") { Task { await model.recheck() } }.disabled(model.activity != nil || updateAction.isRunning)
                Button("Choose executable…") { chooseExecutable() }.disabled(model.activity != nil || updateAction.isRunning)
                if model.canCancel { Button("Cancel") { model.cancel() } }
            }
            if !selectedOverride.isEmpty {
                Button("Use automatic discovery") { setOverride(nil) }.disabled(model.activity != nil || updateAction.isRunning)
            }
            if model.installation?.state == .found {
                Divider().padding(.vertical, 4)
                ProviderUpdatesView(model: .shared(model.provider))
                    .onChange(of: model.completedChecks) { _, _ in
                        Task { await ProviderUpdateModel.shared(model.provider).check() }
                    }
            }
            if let procedure = model.concreteProcedure {
                DisclosureGroup("Operation details") {
                    Text(procedure).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !model.diagnostics.isEmpty {
                DisclosureGroup("Installer output", isExpanded: $showingOutput) {
                    ScrollView { Text(model.diagnostics).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 160)
                }
            }
        }
        .buttonStyle(SettingsActionButtonStyle())
        .padding(.vertical, 6)
        .task {
            selectedOverride = model.override ?? ""
            let checks = model.completedChecks
            await model.refresh(force: false)
            if model.completedChecks == checks { onChecked?(model.availability) }
        }
        .onChange(of: model.completedChecks) { _, _ in onChecked?(model.availability) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh(force: false) }
        }
        // A chat turn that finds Antigravity signed out (or a session that finds it
        // signed in again) changes what this card should offer.
        .onReceive(NotificationCenter.default.publisher(for: AntigravityAuthState.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            if model.provider == .antigravity { Task { await model.refresh() } }
        }
    }

    private var signInHint: String {
        switch model.provider {
        case .claude, .codex:
            "Uses your existing account. If a browser doesn’t open, cancel and run this command in Terminal, then recheck."
        case .antigravity:
            "Signs in with Google in your browser. If a browser doesn’t open, cancel, run this command in Terminal, choose Sign in with Google, then recheck."
        }
    }

    private var status: String {
        if let activity = model.activity { return activity.title }
        guard let found = model.installation else { return "Not checked yet" }
        if found.canInstall { return "Not installed" }
        guard found.state == .found else { return "Needs attention" }
        guard let availability = model.availability, availability.isInstalled else {
            return model.availability?.unavailableReason ?? "Found an executable, but it could not be verified."
        }
        if availability.isReady { return "Ready" + (availability.version.map { " · \($0)" } ?? "") }
        return availability.unavailableReason ?? "Installed · Sign in to continue"
    }
    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private func setOverride(_ path: String?) {
        model.provider.binaryPathOverride = path
        selectedOverride = path ?? ""
        updateAction.invalidateSelection()
        ProviderUpdateModel.shared(model.provider).invalidateSelection()
        Task { await model.refresh() }
    }
    private func chooseExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setOverride(url.path)
    }
}

struct AssistantSetupView: View {
    @Environment(\.dismiss) private var dismiss
    /// Observed so the hidden gate shows or hides Antigravity's card at once.
    @AppStorage(RubienPreferences.assistantAntigravityEnabledKey) private var antigravityEnabled = false

    private var providers: [AgentProviderKind] {
        AgentProviderKind.managedInstallationProviders(antigravityEnabled: antigravityEnabled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set up your assistant").font(.title2.bold())
            Text(antigravityEnabled
                 ? "Choose Codex, Claude Code, or Antigravity. You can keep using your library without setting up an assistant."
                 : "Choose Codex or Claude Code. You can keep using your library without setting up an assistant.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                        if index > 0 { Divider() }
                        ProviderSetupCard(model: .shared(provider))
                    }
                }
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 580, height: 600)
    }
}
#endif
