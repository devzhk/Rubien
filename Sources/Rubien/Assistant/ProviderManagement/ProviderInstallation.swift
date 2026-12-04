#if os(macOS)
import Foundation
import Darwin

/// Rubien-managed native installer facts: the vendor's published script, the
/// shell it runs under, the hosts its download may redirect to, and the native
/// install root Rubien verifies afterwards.
struct ProviderNativeInstaller: Equatable, Sendable {
    let url: URL
    /// Absolute shell that runs the downloaded script.
    let shell: String
    /// The shell named in the vendor's published `curl … | <shell>` command.
    let publishedShell: String
    let redirectHosts: [String]
    /// The native install root, relative to the home directory, that a verified
    /// installation must resolve into.
    let verifiedRoot: String
}

/// Shared setup metadata; the terminal command remains the vendor's published command.
/// Every per-provider answer is an exhaustive switch, so no flow can borrow another
/// provider's facts. Antigravity has no sign-in route here yet (nil): its sign-in
/// goes through ACP in a later phase.
extension AgentProviderKind {
    /// The providers whose installations Rubien manages: release checks, Update
    /// now, scheduled update checks, notices, and quit-time cleanup. Antigravity
    /// joins only while its hidden gate is on, so Rubien never checks releases or
    /// shows update notices for a provider the user cannot see.
    static var managedInstallationProviders: [AgentProviderKind] {
        managedInstallationProviders(antigravityEnabled: AgentProviderKind.antigravity.isEnabled)
    }

    static func managedInstallationProviders(antigravityEnabled: Bool) -> [AgentProviderKind] {
        [.codex, .claude] + (antigravityEnabled ? [.antigravity] : [])
    }

    var setupName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }
    var setupBinary: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }
    var nativeInstaller: ProviderNativeInstaller? {
        switch self {
        case .claude:
            ProviderNativeInstaller(url: URL(string: "https://claude.ai/install.sh")!,
                                    shell: "/bin/bash", publishedShell: "bash",
                                    redirectHosts: ["claude.ai", "downloads.claude.ai"],
                                    verifiedRoot: ".local/share/claude/versions")
        case .codex:
            ProviderNativeInstaller(url: URL(string: "https://chatgpt.com/codex/install.sh")!,
                                    shell: "/bin/sh", publishedShell: "sh",
                                    redirectHosts: ["chatgpt.com", "releases.openai.com"],
                                    verifiedRoot: ".codex/packages/standalone")
        case .antigravity:
            // The script is served directly (no redirect) and installs one regular
            // file, `~/.local/bin/agy`. The script's own release download goes to
            // Google's updater service, which Rubien never contacts itself.
            ProviderNativeInstaller(url: URL(string: "https://antigravity.google/cli/install.sh")!,
                                    shell: "/bin/bash", publishedShell: "bash",
                                    redirectHosts: ["antigravity.google"],
                                    verifiedRoot: ".local/bin")
        }
    }
    var installerURL: URL? { nativeInstaller?.url }
    var setupDocumentationURL: URL? {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/overview")!
        case .codex: URL(string: "https://learn.chatgpt.com/docs/codex/cli")!
        case .antigravity: URL(string: "https://antigravity.google/docs/getting-started")!
        }
    }
    var officialInstallCommand: String? {
        nativeInstaller.map { "curl -fsSL \($0.url.absoluteString) | \($0.publishedShell)" }
    }
    var installProcedure: String? {
        ProviderInstallerPlan(provider: self, directory: URL(fileURLWithPath: "/<temporary directory>"))?
            .displayedProcedure
    }

    /// Arguments for the provider's own sign-in command, or nil when it has none.
    /// Antigravity signs in through ACP `authenticate` instead (`AntigravitySignIn`);
    /// its Terminal fallback is plain interactive `agy`.
    var loginArguments: [String]? {
        switch self {
        case .claude: ["auth", "login"]
        case .codex: ["login"]
        case .antigravity: nil
        }
    }
    /// Whether Rubien can run a sign-in for this provider.
    var hasSignInRoute: Bool {
        switch self {
        case .claude, .codex: loginArguments != nil
        case .antigravity: true
        }
    }
    func setupCandidates(home: URL) -> [String] {
        let local = home.appendingPathComponent(".local/bin/\(setupBinary)").path
        let npm = home.appendingPathComponent(".npm-global/bin/\(setupBinary)").path
        let brew = ["/opt/homebrew/bin/\(setupBinary)", "/usr/local/bin/\(setupBinary)"]
        switch self {
        case .claude: return [local] + brew + [npm]
        case .codex: return [npm] + brew + [local]
        case .antigravity: return [local] + brew
        }
    }

    /// Whether a native launcher's resolved target is what the official installer
    /// creates. Claude and Codex link into a versioned tree; Antigravity's installer
    /// writes a single regular file at the launcher path itself.
    func isVerifiedNativeTarget(_ target: String, home: URL) -> Bool {
        guard let installer = nativeInstaller else { return false }
        let root = home.appendingPathComponent(installer.verifiedRoot).path
        switch self {
        case .claude, .codex:
            return target.hasPrefix(root + "/")
        case .antigravity:
            let launcher = root + "/" + setupBinary
            guard target == launcher,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: launcher) else { return false }
            return attributes[.type] as? FileAttributeType == .typeRegular
        }
    }
}

struct ProviderBinaryFingerprint: Equatable, Sendable, Codable {
    let target: String
    let inode: UInt64
    let size: UInt64
    let modified: Date

    static func read(_ path: String) -> Self? {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: target),
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let size = attrs[.size] as? NSNumber,
              let date = attrs[.modificationDate] as? Date else { return nil }
        return Self(target: target, inode: inode.uint64Value, size: size.uint64Value, modified: date)
    }
}

struct ProviderInstallation: Equatable, Sendable {
    enum State: Equatable, Sendable { case missing, selectedPathMissing, found, inaccessible }
    let state: State
    let path: String?
    enum MethodHint: String, Sendable {
        case native = "Likely native"
        case homebrew = "Likely Homebrew"
        case npm = "Likely npm"
        case unknown = "Installation method unknown"
        case selectedPath = "Selected path"
        case notInstalled = "Not installed"
        case inaccessible = "Unknown"
    }
    let hint: MethodHint
    let detail: String?
    var canInstall: Bool { state == .missing }

    static func hint(for path: String) -> MethodHint {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if target.contains("/Cellar/") || target.contains("/Caskroom/") { return .homebrew }
        if target.contains("/node_modules/") { return .npm }
        if target.contains("/.codex/packages/standalone/") || target.contains("/.local/share/claude/versions/")
            || target.hasSuffix("/.local/bin/agy") {
            return .native
        }
        return .unknown
    }
}

enum ProviderInstallationDetector {
    /// Discovery is conservative: even a broken symlink blocks a second native install.
    static func inspect(provider: AgentProviderKind, override: String?, candidates: [String],
                        shellPath: String?, shellSucceeded: Bool) -> ProviderInstallation {
        let selected = override?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasOverride = !(selected?.isEmpty ?? true)
        let paths = hasOverride ? [selected!] : candidates + [shellPath].compactMap { $0 }
        var present: [String] = []
        for path in paths {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: path)
                present.append(path)
            } catch {
                let e = error as NSError
                if e.domain != NSCocoaErrorDomain || ![NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code) {
                    return ProviderInstallation(state: .inaccessible, path: path, hint: .inaccessible,
                                                detail: "Rubien could not inspect this location. Choose an executable or check its permissions.")
                }
            }
        }
        if let path = present.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? present.first {
            return ProviderInstallation(state: .found, path: path, hint: ProviderInstallation.hint(for: path), detail: nil)
        }
        if hasOverride {
            return ProviderInstallation(state: .selectedPathMissing, path: selected, hint: .selectedPath,
                                        detail: "The selected executable cannot be found. Use automatic discovery or choose another file.")
        }
        guard shellSucceeded else {
            return ProviderInstallation(state: .inaccessible, path: nil, hint: .inaccessible,
                                        detail: "Automatic discovery could not finish. Recheck or choose your existing executable before installing.")
        }
        return ProviderInstallation(state: .missing, path: nil, hint: .notInstalled, detail: nil)
    }

    static func discover(provider: AgentProviderKind, override: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                         respectPendingUpdates: Bool = true) async -> ProviderInstallation {
        if respectPendingUpdates, let pending = ProviderUsageCoordinator.pendingPath(provider: provider, override: override, home: home) {
            return ProviderInstallation(state: .found, path: pending, hint: .npm,
                detail: "An update is in progress. The installation will be rechecked when it finishes.")
        }
        let candidates = provider.setupCandidates(home: home)
        if let override, !override.isEmpty {
            return inspect(provider: provider, override: override, candidates: candidates, shellPath: nil, shellSucceeded: true)
        }
        let known = inspect(provider: provider, override: nil, candidates: candidates, shellPath: nil, shellSucceeded: true)
        guard known.canInstall else { return known }
        let lookup = await ProviderShellLookup.discover(binaryName: provider.setupBinary,
            shell: ProviderSetupEnvironment.loginShell(), environment: ProviderSetupEnvironment.make(provider: provider))
        return inspect(provider: provider, override: nil, candidates: candidates,
                       shellPath: lookup.path, shellSucceeded: lookup.completed)
    }
}

/// Frames command output so profile banners, ssh-agent output, and logout hooks
/// cannot be mistaken for an executable path or for a failed lookup.
struct ProviderShellLookup: Sendable {
    let marker: String
    init(marker: String = "RUBIEN_LOOKUP_" + UUID().uuidString) { self.marker = marker }
    struct Result: Equatable, Sendable {
        var path: String?
        var completed: Bool
    }
    func command(binaryName: String) -> String {
        let script = "if rubien_lookup_path=$(command -v " + ProviderInstallerPlan.quote(binaryName) + " 2>/dev/null); then "
        + "printf '\n" + marker + "\n0\n%s\n" + marker + "_END\n' \"$rubien_lookup_path\"; else "
        + "printf '\n" + marker + "\n1\n\n" + marker + "_END\n'; fi"
        // The login shell supplies PATH; sh interprets the framed lookup even
        // when the user's shell does not understand POSIX conditionals.
        return "exec /bin/sh -c " + ProviderInstallerPlan.quote(script)
    }
    func parse(_ output: String) -> Result {
        let lines = output.components(separatedBy: "\n")
        guard let start = lines.firstIndex(of: marker), lines.count > start + 3,
              lines[start + 3] == marker + "_END" else { return Result(completed: false) }
        if lines[start + 1] == "1", lines[start + 2].isEmpty { return Result(completed: true) }
        let path = lines[start + 2]
        guard lines[start + 1] == "0", path.hasPrefix("/"), !path.contains("\r"), !path.contains("\0") else {
            return Result(completed: false)
        }
        return Result(path: path, completed: true)
    }
    static func discover(binaryName: String, shell: String, environment: [String: String], timeout: TimeInterval = 15) async -> Result {
        let lookup = Self()
        // The synchronous probe has a hard pipe deadline even when a profile
        // starts a daemon. Keep that wait off the main and broker actors.
        let result = await Task.detached {
            AgentBinaryProbe.runCommand(executablePath: shell,
                arguments: ["-l", "-c", lookup.command(binaryName: binaryName)],
                environment: environment, timeout: timeout, captureStderr: false)
        }.value
        guard let result, !result.timedOut, result.exitCode == 0 else { return Result(completed: false) }
        return lookup.parse(result.stdout)
    }
}

enum ProviderSetupEnvironment {
    static func loginShell() -> String {
        if let raw = getpwuid(getuid())?.pointee.pw_shell {
            let shell = String(cString: raw)
            if shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) { return shell }
        }
        return "/bin/zsh"
    }

    static func make(provider: AgentProviderKind, host: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY",
                    "https_proxy", "http_proxy", "all_proxy", "no_proxy", "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE"] {
            env[key] = host[key]
        }
        env["HOME"] = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        env["SHELL"] = loginShell()
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        for entry in providerEntries(provider) { env[entry.key] = entry.value }
        return env
    }

    /// Provider-specific entries, also shown in the displayed install procedure.
    /// Antigravity's background updater stays off in every process Rubien starts
    /// (plan, decision 7); the variable does not block an explicit `agy update`.
    static func providerEntries(_ provider: AgentProviderKind) -> [(key: String, value: String)] {
        switch provider {
        case .codex: [("CODEX_NON_INTERACTIVE", "1")]
        case .claude: []
        case .antigravity: [("AGY_CLI_DISABLE_AUTO_UPDATE", "true")]
        }
    }
}
#endif
