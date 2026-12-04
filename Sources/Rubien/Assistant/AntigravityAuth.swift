#if os(macOS)
import Darwin
import Foundation
import RubienCore

// MARK: - Antigravity sign-in state and in-app sign-in
//
// Plan: Docs/plans/2026-12-03-antigravity-provider.md (Phase 0 item 8, Phase 3
// item 3). Rubien never reads Antigravity credentials, and it has no probe that
// tells signed-in from signed-out without spending quota or persisting an empty
// conversation. Signed-out is therefore learned only from a turn that fails with
// ACP `-32000`, and kept here so the chat engine and the setup card agree.

/// Whether Rubien last learned that Antigravity is signed out, shared in memory by
/// every engine and the setup model that use the same Rubien Antigravity home.
///
/// - Set by a turn that fails with ACP `-32000` (authentication required).
/// - Cleared by a turn that opens or reattaches a session, by an in-app sign-in
///   that succeeds, and by the user's explicit Recheck (the Terminal fallback:
///   run `agy`, sign in, then Recheck). The next turn re-detects a sign-out.
///
/// Keyed by home so each test's scratch home is independent; the app uses one.
final class AntigravityAuthState: @unchecked Sendable {
    static let didChangeNotification = Notification.Name("Rubien.AntigravityAuthStateDidChange")
    static let signedOutReason =
        "Antigravity is installed but not signed in. Sign in, or run agy in Terminal, choose Sign in with Google, then recheck."

    private static let registryLock = NSLock()
    private static var registry: [String: AntigravityAuthState] = [:]

    static func forHome(_ home: URL) -> AntigravityAuthState {
        let key = home.standardizedFileURL.path
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = registry[key] { return existing }
        let state = AntigravityAuthState()
        registry[key] = state
        return state
    }

    /// The state for Rubien's own Antigravity home.
    static var standard: AntigravityAuthState { forHome(AntigravityHome.defaultURL) }

    private let lock = NSLock()
    private var signedOut = false

    var isSignedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signedOut
    }

    func markSignedOut() { set(true) }
    func markSignedIn() { set(false) }

    /// Posts `didChangeNotification` only on a real change, so availability
    /// surfaces can recheck without a probe loop.
    private func set(_ value: Bool) {
        lock.lock()
        let changed = signedOut != value
        signedOut = value
        lock.unlock()
        if changed { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }
}

/// One in-app sign-in: `agy acp --gemini-dir <home>` with the engine's
/// environment, `initialize`, then ACP `authenticate` with Google
/// (`oauth-personal`). Antigravity opens the browser itself and answers once
/// its loopback callback completes (PKCE).
struct AntigravitySignInRequest: Sendable {
    var executablePath: String
    /// Rubien's Antigravity home (`--gemini-dir`), also the process's cwd.
    var home: URL
    var initializeTimeout: TimeInterval = 30
    /// Same bound as the Claude and Codex logins.
    var authenticateTimeout: TimeInterval = 10 * 60
    /// Test seam: the spawned process id.
    var onSpawn: (@Sendable (pid_t) -> Void)?
}

enum AntigravitySignInError: LocalizedError, Equatable {
    /// `initialize` did not advertise `oauth-personal`.
    case googleSignInUnavailable
    /// `authenticate` returned an error.
    case rejected(String)
    case timedOut
    /// The process exited or did not answer `initialize`.
    case stopped(String?)

    /// The Terminal route, for when the in-app sign-in cannot finish.
    static let terminalFallback = "run agy in Terminal, choose Sign in with Google, then recheck."

    var errorDescription: String? {
        switch self {
        case .googleSignInUnavailable:
            "This version of Antigravity doesn’t offer Google sign-in to Rubien. To sign in, \(Self.terminalFallback)"
        case .rejected(let message):
            "Antigravity sign-in failed: \(message). Try again, or \(Self.terminalFallback)"
        case .timedOut:
            "Sign-in timed out. Try again, or \(Self.terminalFallback)"
        case .stopped(let notice):
            "Antigravity stopped before sign-in finished." + (notice.map { " \($0)" } ?? "")
                + " Try again, or \(Self.terminalFallback)"
        }
    }
}

enum AntigravitySignIn {
    static let googleMethodID = "oauth-personal"

    /// Returns once Antigravity reports the sign-in complete. Throws
    /// `CancellationError` when the task is cancelled: the cancel handler kills
    /// the process group synchronously, during the `cancel()` call itself, so a
    /// quitting app leaves no `agy` waiting on the browser. The process is closed
    /// and reaped on every path before this returns.
    static func run(_ request: AntigravitySignInRequest) async throws {
        try Task.checkCancellation()
        do {
            try AntigravityHome.prepare(request.home)
        } catch {
            throw AgentProviderError.providerUnavailable(
                "Rubien couldn’t create Antigravity’s folder at \(request.home.path).")
        }
        let box = ACPConnectionBox()
        let connection = try ACPConnection.spawn(
            executablePath: request.executablePath,
            arguments: AntigravityInvocation.arguments(home: request.home),
            environment: AntigravityInvocation.environment(
                binaryDirectory: (request.executablePath as NSString).deletingLastPathComponent),
            workingDirectory: request.home.path,
            handlers: ACPConnectionHandlers(
                notification: { _, _ in },
                // Nothing is expected while signing in; answer rather than leave
                // the agent waiting.
                request: { id, _, _ in
                    await box.connection?.respondError(
                        id: id, code: ACPRemoteError.methodNotFound, message: "Method not found")
                }))
        box.connection = connection
        request.onSpawn?(connection.pid)
        let process = connection.process
        do {
            try await withTaskCancellationHandler {
                await connection.start()
                try await authenticate(connection, request)
            } onCancel: {
                process.closeStdin()
                process.signalGroup(SIGKILL)
            }
        } catch {
            await connection.close()
            if Task.isCancelled { throw CancellationError() }
            throw mapped(error)
        }
        // Signed in. A cancel that lands now is too late to undo it.
        await connection.close()
    }

    private static func authenticate(_ connection: ACPConnection, _ request: AntigravitySignInRequest) async throws {
        let initialize = try await connection.request(
            "initialize",
            params: ACPProtocol.initializeParams(
                clientVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"),
            timeout: request.initializeTimeout)
        guard ACPInitializeResult(initialize.value).authMethodIDs.contains(googleMethodID) else {
            throw AntigravitySignInError.googleSignInUnavailable
        }
        _ = try await connection.request(
            "authenticate",
            params: ["methodId": googleMethodID],
            timeout: request.authenticateTimeout)
    }

    private static func mapped(_ error: Error) -> Error {
        switch error {
        case ACPConnectionError.timedOut(let method):
            return method == "authenticate"
                ? AntigravitySignInError.timedOut
                : AntigravitySignInError.stopped("It didn’t answer \(method).")
        case ACPConnectionError.remote(let remote):
            return AntigravitySignInError.rejected(remote.message)
        case ACPConnectionError.closed(let notice):
            return AntigravitySignInError.stopped(notice)
        default:
            return error
        }
    }
}

/// Lets the inbound-request handler answer through a connection created after it.
private final class ACPConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var stored: ACPConnection?

    var connection: ACPConnection? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
#endif
