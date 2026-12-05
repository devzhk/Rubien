#if os(macOS)
import XCTest
@testable import Rubien

@MainActor
final class AssistantSetupPresentationTests: XCTestCase {
    private let missing = ProviderInstallation(state: .missing, path: nil, hint: .notInstalled, detail: nil)
    private let found = ProviderInstallation(state: .found, path: "/usr/local/bin/claude", hint: .native, detail: nil)

    private func shown(_ provider: AgentProviderKind = .claude,
                       installation: ProviderInstallation?,
                       availability: AgentAvailability? = nil,
                       activity: ProviderSetupModel.Activity? = nil,
                       message: String? = nil) -> AssistantSetupPresentation {
        AssistantSetupPresentation(provider: provider, installation: installation, availability: availability,
                                   activity: activity, message: message)
    }

    func testNothingInstalledOffersInstallFromTheOfficialHostAndTwoSteps() {
        let setup = shown(installation: missing)
        XCTAssertEqual(setup.title, "Set up Claude Code")
        XCTAssertEqual(setup.subtitle, "Finish setup in two steps")
        XCTAssertEqual(setup.install, .init(status: .actionable, title: "Install Claude Code",
                                            caption: "Official installer from claude.ai", action: .install))
        XCTAssertEqual(setup.signIn, .init(status: .waiting, title: "Sign in"))
        XCTAssertNil(setup.notice)
        XCTAssertFalse(setup.isReady)
    }

    func testEachProviderNamesItsOwnInstallerHost() {
        XCTAssertEqual(shown(.codex, installation: missing).install.caption, "Official installer from chatgpt.com")
        XCTAssertEqual(shown(.antigravity, installation: missing).install.caption,
                       "Official installer from antigravity.google")
    }

    func testInstalledButSignedOutLeavesOnlySignIn() {
        let setup = shown(installation: found, availability: .installedButUnauthenticated(
            version: "2.1.3", path: "/usr/local/bin/claude", reason: "not signed in"))
        XCTAssertEqual(setup.subtitle, "Sign in to finish setup")
        XCTAssertEqual(setup.install, .init(status: .done, title: "Installed", caption: "Version 2.1.3"))
        XCTAssertEqual(setup.signIn, .init(status: .actionable, title: "Sign in",
                                           caption: "Opens your browser", action: .signIn))
        XCTAssertFalse(setup.isReady)
    }

    func testAntigravitySignsInWithGoogle() {
        let agy = ProviderInstallation(state: .found, path: "/Users/u/.local/bin/agy", hint: .native, detail: nil)
        let setup = shown(.antigravity, installation: agy, availability: .installedButUnauthenticated(
            version: "1.5.23", path: "/Users/u/.local/bin/agy", reason: "not signed in"))
        XCTAssertEqual(setup.title, "Set up Antigravity")
        XCTAssertEqual(setup.signIn.title, "Sign in with Google")
        XCTAssertEqual(setup.signIn.action, .signIn)
    }

    func testSigningInDropsTheSubtitleAndOffersCancel() {
        let setup = shown(installation: found, availability: .installedButUnauthenticated(
            version: "2.1.3", path: "/usr/local/bin/claude", reason: "not signed in"), activity: .signingIn)
        XCTAssertNil(setup.subtitle)
        XCTAssertEqual(setup.signIn, .init(status: .running, title: "Signing in…",
                                           caption: "Waiting for your browser", action: .cancel))
    }

    func testReadyShowsBothStepsDoneWithNoSubtitle() {
        let setup = shown(installation: found, availability: .installed(version: "2.1.3", path: "/usr/local/bin/claude"))
        XCTAssertTrue(setup.isReady)
        XCTAssertEqual(setup.title, "Claude Code is ready")
        XCTAssertNil(setup.subtitle)
        XCTAssertEqual(setup.install.status, .done)
        XCTAssertEqual(setup.signIn, .init(status: .done, title: "Signed in"))
    }

    func testDownloadIsCancellableButLaterInstallStagesAreNot() {
        let downloading = shown(installation: missing, activity: .downloading)
        XCTAssertEqual(downloading.install.status, .running)
        XCTAssertEqual(downloading.install.title, ProviderSetupModel.Activity.downloading.title)
        XCTAssertEqual(downloading.install.action, .cancel)
        XCTAssertNil(shown(installation: missing, activity: .installing).install.action)
        XCTAssertNil(shown(installation: missing, activity: .verifying).install.action)
    }

    func testFirstCheckAndUnverifiedExecutables() {
        XCTAssertEqual(shown(installation: nil, activity: .checking).install,
                       .init(status: .running, title: "Checking…"))
        XCTAssertEqual(shown(installation: found).install, .init(status: .running, title: "Checking…"))
        let unverified = shown(installation: found, availability: .notFound(reason: "no version"))
        XCTAssertEqual(unverified.install, .init(status: .attention, title: "Claude Code didn’t respond",
            caption: "Reinstall it, or choose another copy in Settings → Assistant."))
        XCTAssertEqual(unverified.signIn.status, .waiting)
        let unchecked = ProviderInstallation(state: .inaccessible, path: nil, hint: .inaccessible, detail: nil)
        XCTAssertEqual(shown(installation: unchecked).install,
                       .init(status: .attention, title: "Couldn’t check for Claude Code", caption: "Use Check again to retry."))
    }

    func testAMissingChosenCopyOffersFindAgainRatherThanInstall() {
        let selected = ProviderInstallation(state: .selectedPathMissing, path: "/gone", hint: .selectedPath, detail: nil)
        let setup = shown(installation: selected)
        XCTAssertEqual(setup.install, .init(status: .actionable, title: "Claude Code is missing",
            caption: "The copy you chose is gone.", action: .findAgain),
            "Installing would not fix a chosen path, so the step offers to look again")
        XCTAssertEqual(setup.subtitle, "Finish setup in two steps")
        XCTAssertEqual(setup.signIn.status, .waiting)
    }

    func testSetupInAnotherWindowRunsOnTheUnfinishedStep() {
        let installing = shown(installation: missing, activity: .observing("Installing"))
        XCTAssertEqual(installing.install.status, .running)
        XCTAssertEqual(installing.install.caption, "Installing")
        XCTAssertEqual(installing.signIn.status, .waiting)
        let signingIn = shown(installation: found, availability: .installedButUnauthenticated(
            version: "2.1.3", path: "/usr/local/bin/claude", reason: "not signed in"), activity: .observing("Signing in"))
        XCTAssertEqual(signingIn.install.status, .done)
        XCTAssertEqual(signingIn.signIn.status, .running)
    }

    func testSetupMessagesAndRunningMaintenanceBecomeTheNotice() {
        XCTAssertEqual(shown(installation: missing, message: "Download cancelled.").notice, "Download cancelled.")
        var busy = AgentAvailability.installed(version: "2.1.3", path: "/usr/local/bin/claude")
        busy.setupInProgress = true
        busy.unavailableReason = "Claude Code is updating."
        let setup = shown(installation: found, availability: busy)
        XCTAssertFalse(setup.isReady)
        XCTAssertEqual(setup.notice, "Claude Code is updating.")
    }

    func testSidebarNoticeIsOneLinePerState() {
        let path = "/usr/local/bin/codex"
        XCTAssertNil(AssistantSetupPresentation.sidebarNotice(
            provider: .codex, availability: .installed(version: "0.128.0", path: path)))
        XCTAssertEqual(AssistantSetupPresentation.sidebarNotice(
            provider: .codex, availability: .notFound(reason: "missing")), "Set up Codex to start chatting")
        XCTAssertEqual(AssistantSetupPresentation.sidebarNotice(
            provider: .antigravity, availability: .installedButUnauthenticated(version: "1.5.23", path: path, reason: "x")),
            "Sign in to Antigravity to start chatting")
        var busy = AgentAvailability.installed(version: "2.1.3", path: path)
        busy.setupInProgress = true
        XCTAssertEqual(AssistantSetupPresentation.sidebarNotice(provider: .claude, availability: busy),
                       "Claude Code setup is in progress")
    }
}
#endif
