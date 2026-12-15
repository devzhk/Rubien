#if os(macOS)
import AppKit
import Combine
import SwiftUI
import RubienCore
import RubienSync
@preconcurrency import UserNotifications

@main
@MainActor
enum RubienLauncher {
    static func main() {
        while true {
            do {
                try AppDatabase.openShared()
                break
            } catch {
                let app = NSApplication.shared
                app.setActivationPolicy(.regular)
                app.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Rubien could not open your library"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "Retry")
                alert.addButton(withTitle: "Quit")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
        }
        RubienApp.main()
    }
}

struct RubienApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var syncCoordinator = SyncCoordinator(appDatabase: AppDatabase.shared)
    @StateObject private var pdfDownloadCoordinator = PDFDownloadCoordinator()
    @StateObject private var scheduledJobCoordinator = ScheduledJobCoordinator()
    @StateObject private var providerUpdateScheduler = ProviderUpdateScheduler()
    #if canImport(Sparkle)
    @State private var updateController = UpdateController()
    #endif
    @State private var addinToast: AddinToastPayload?
    private static let defaultWindowSize = preferredDefaultWindowSize()

    static let libraryWindowID = "library"

    var body: some Scene {
        WindowGroup(id: Self.libraryWindowID) {
            // `.environmentObject(…)` is outermost so it's visible to the
            // `.syncStatusBannerFromCoordinator()` modifier wrapping
            // ContentView — not just to ContentView's children. Reordering
            // crashes with "No ObservableObject of type SyncCoordinator
            // found" during state restoration.
            ContentView()
                .environmentObject(pdfDownloadCoordinator)
                .environmentObject(scheduledJobCoordinator)
                .environment(\.syncCoordinator, syncCoordinator)
                #if canImport(Sparkle)
                .environment(updateController)
                .focusedSceneValue(\.updateController, updateController)
                #endif
                .overlay(alignment: .top) {
                    if let toast = addinToast {
                        AddinToast(message: toast.message, tone: toast.tone)
                            .padding(.top, 10)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .syncStatusBannerFromCoordinator()
                .overlay(alignment: .top) { ProviderUpdateNotices() }
                .task { providerUpdateScheduler.start() }
                .task {
                    await syncCoordinator.startIfEnabled()
                }
                .task {
                    scheduledJobCoordinator.start()
                }
                #if canImport(Sparkle)
                .task {
                    // Force one silent background check at launch so the gentle
                    // update reminder (toolbar icon) can surface without waiting
                    // for Sparkle's 24h scheduler to happen to fire while the app
                    // is open — which on a frequently-relaunched build it rarely
                    // does. Idempotent + preference-gated inside the controller.
                    updateController.kickLaunchBackgroundCheck()
                }
                #endif
                .onReceive(NotificationCenter.default.publisher(for: .rubienClipImported)) { note in
                    let title = (note.userInfo?[RubienClipImportedKeys.title] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let fallback = String(localized: "Saved web clip", bundle: .module)
                    let fmt = String(localized: "Saved web clip: %@", bundle: .module)
                    let message = title.flatMap { !$0.isEmpty ? String(format: fmt, $0) : nil } ?? fallback
                    showToast(message, tone: .success)
                }
                .environmentObject(syncCoordinator)
                .rubienAccent()
                .background { LibraryWindowOpenerRegistration() }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: Self.defaultWindowSize.width, height: Self.defaultWindowSize.height)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            ReferenceExportMenuCommands()
        }
        .commands {
            AssistantTextSizeCommands()
        }
        #if canImport(Sparkle)
        .commands {
            UpdateMenuCommands()
        }
        #endif
        #if DEBUG
        // Debug-only renderer + full-sidebar harnesses for exercising the transcript,
        // composer, and approval card without spawning an agent.
        .commands {
            AssistantHarnessMenuCommands()
        }
        #endif
        Settings {
            // Same outermost-environmentObject ordering as the WindowGroup.
            RubienSettingsView()
                .environment(\.syncCoordinator, syncCoordinator)
                #if canImport(Sparkle)
                .environment(updateController)
                #endif
                .environmentObject(syncCoordinator)
                .rubienAccent()
        }
    }

    private func showToast(_ message: String, tone: AddinToastTone, hideAfter delay: TimeInterval = 3) {
        let toast = AddinToastPayload(message: message, tone: tone)
        withAnimation(.easeInOut(duration: 0.3)) {
            addinToast = toast
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            withAnimation(.easeInOut(duration: 0.3)) {
                if addinToast?.id == toast.id { addinToast = nil }
            }
        }
    }

    private static func preferredDefaultWindowSize() -> CGSize {
        let fallback = CGSize(width: 1440, height: 920)
        guard let visibleFrame = NSScreen.main?.visibleFrame else { return fallback }

        let width = min(visibleFrame.width - 80, max(1280, visibleFrame.width * 0.9))
        let height = min(visibleFrame.height - 80, max(820, visibleFrame.height * 0.9))
        return CGSize(width: width, height: height)
    }
}

/// Hands SwiftUI's `openWindow` for the library scene to
/// `ContentWindowNotificationRouter`, for the readers' Library button, a Dock
/// click and notifications that need a library window.
private struct LibraryWindowOpenerRegistration: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear {
            let openWindow = openWindow
            ContentWindowNotificationRouter.openLibraryScene = {
                openWindow(id: RubienApp.libraryWindowID)
            }
        }
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var activationCancellables = Set<AnyCancellable>()
    private var assistantTextSizeKeyMonitor: Any?
    @MainActor private lazy var providerTermination = ProviderUpdateTermination()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Apply the saved appearance before activation so the first window
        // paints in the chosen theme (no system→chosen flash on relaunch).
        RubienPreferences.applyColorScheme()

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        assistantTextSizeKeyMonitor = AssistantTextSizeCommands.installCommandEqualsMonitor()

        // Show `.help(…)` tooltips a bit sooner than AppKit's slow default.
        // Registration domain only: volatile, not written to the user's prefs,
        // and an explicit user setting still overrides it. Value is in ms.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 1500])

        // Configure API contact email for CrossRef/OpenAlex polite pool
        MetadataFetcher.contactEmail = RubienPreferences.apiContactEmail

        // Chrome Native Messaging requires an absolute helper path plus an
        // exact extension origin. Re-register on every packaged-app launch so
        // moving or updating Rubien repairs the per-user manifest naturally.
        BrowserExtensionHostInstaller.registerBundledHostIfAvailable()

        if ScheduledJobNotifications.isAvailable {
            UNUserNotificationCenter.current().delegate = self
        }

        #if DEBUG
        DictationSelfTest.runIfRequested()
        #endif

        // Belt-and-suspenders for the cross-process observation bridge: if a
        // CLI write happened while the app was in the background and the
        // Darwin notification didn't reach us (e.g. the broadcaster wasn't
        // alive yet), refresh on every focus-gain.
        NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { _ in LibraryChangeBroadcaster.shared.triggerLocalRefresh() }
            .store(in: &activationCancellables)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Close the microphone and keep the dictated text before providers and
        // readers shut down.
        DictationController.shared.freezeAll()
        return providerTermination.request(
            actions: AgentProviderKind.managedInstallationProviders.map(ProviderUpdateActionModel.shared)
        ) {
            sender.reply(toApplicationShouldTerminate: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ContentWindowNotificationRouter.shared.reopenLibraryIfClosed()
    }

    func applicationWillTerminate(_ notification: Notification) {
        ProviderSetupModel.endSignInsForTermination()
        ReaderWindowManager.shared.closeAll()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let runID = response.notification.request.content.userInfo[
            ScheduledJobNotifications.runIDKey
        ] as? String
        DispatchQueue.main.async {
            guard let runID else { return }
            ContentWindowNotificationRouter.shared.openScheduledRun(runID: runID)
        }
        completionHandler()
    }
}

@MainActor
final class ContentWindowNotificationRouter {
    static let shared = ContentWindowNotificationRouter()

    /// SwiftUI's `openWindow` for the library scene, handed over by the
    /// library window's root view. File ▸ New Window runs a SwiftUI closure,
    /// not an AppKit action, so code outside SwiftUI has no other way to open
    /// a library window once every one is closed.
    static var openLibraryScene: (@MainActor () -> Void)?

    private struct PendingNotification {
        let name: Notification.Name
        let userInfo: [AnyHashable: Any]
    }

    private var pendingNotifications: [PendingNotification] = []
    /// Open library windows, minimized ones included; closed ones leave.
    private let contentWindows = NSHashTable<NSWindow>.weakObjects()
    private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]
    private let activateApplication: @MainActor () -> Void
    private let openContentWindow: @MainActor () -> Void
    private let activateWindow: @MainActor (NSWindow) -> Void

    init(
        activateApplication: @escaping @MainActor () -> Void = {
            NSApp.activate(ignoringOtherApps: true)
        },
        openContentWindow: @escaping @MainActor () -> Void = {
            ContentWindowNotificationRouter.openLibraryScene?()
        },
        activateWindow: @escaping @MainActor (NSWindow) -> Void = {
            if $0.isMiniaturized { $0.deminiaturize(nil) }
            $0.makeKeyAndOrderFront(nil)
        }
    ) {
        self.activateApplication = activateApplication
        self.openContentWindow = openContentWindow
        self.activateWindow = activateWindow
    }

    func openScheduledRun(runID: String) {
        post(
            name: .rubienOpenScheduledJobRun,
            userInfo: [ScheduledJobNotifications.runIDKey: runID])
    }

    func post(name: Notification.Name, userInfo: [AnyHashable: Any]) {
        // A newer request of the same kind supersedes one that is still waiting
        // for a content window (matching the old scheduled-run router behavior).
        let wasWaitingForContentWindow = !pendingNotifications.isEmpty
        pendingNotifications.removeAll { $0.name == name }
        pendingNotifications.append(PendingNotification(name: name, userInfo: userInfo))
        activateApplication()
        let candidates = contentWindows.allObjects.filter { $0.isVisible && $0.canBecomeKey }
        if let target = candidates.first(where: { $0 === NSApp.keyWindow })
            ?? candidates.first {
            deliverPending(to: target)
        } else if !wasWaitingForContentWindow {
            openContentWindow()
        }
    }

    /// The reader toolbar's Library button: brings a library window to the
    /// front, restoring it if it was minimized, and opens a new one if every
    /// library window was closed.
    func showLibraryWindow() {
        activateApplication()
        let open = contentWindows.allObjects
        if let window = open.first(where: { $0.isVisible && $0.canBecomeKey }) ?? open.first {
            activateWindow(window)
        } else {
            openContentWindow()
        }
    }

    /// For a Dock click. Reader windows are AppKit windows outside the
    /// SwiftUI scene, so with only readers open AppKit sees visible windows
    /// and would just raise a reader, leaving no way back to a closed library.
    /// Returns whether AppKit should still do its usual reopen handling.
    func reopenLibraryIfClosed() -> Bool {
        guard contentWindows.allObjects.isEmpty else { return true }
        showLibraryWindow()
        return false
    }

    func windowAvailable(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        if closeObservers[id] == nil {
            closeObservers[id] = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: nil
            ) { [weak self] note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.windowWillClose(window) }
            }
        }
        contentWindows.add(window)
        guard !pendingNotifications.isEmpty else { return }
        deliverPending(to: window)
    }

    private func windowWillClose(_ window: NSWindow) {
        contentWindows.remove(window)
        if let observer = closeObservers.removeValue(forKey: ObjectIdentifier(window)) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func deliverPending(to window: NSWindow) {
        let notifications = pendingNotifications
        pendingNotifications.removeAll(keepingCapacity: true)
        activateWindow(window)
        for notification in notifications {
            NotificationCenter.default.post(
                name: notification.name,
                object: window,
                userInfo: notification.userInfo)
        }
    }
}

// MARK: - Toast

private struct AddinToastPayload: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let tone: AddinToastTone
}

private enum AddinToastTone: Equatable {
    case success, error, info

    var color: Color {
        switch self {
        case .success: return .green
        case .error: return .red
        case .info: return .secondary
        }
    }
}

private struct AddinToast: View {
    let message: String
    let tone: AddinToastTone

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                toastContent
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: Capsule())
            } else {
                toastContent
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
            }
        }
        .padding(.horizontal, 16)
        .lineLimit(3)
        .allowsHitTesting(false)
    }

    private var toastContent: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(tone.color)
                .frame(width: 10, height: 10)
            Text(message)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
        }
    }
}
#endif
