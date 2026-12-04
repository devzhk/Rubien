#if os(macOS)
import XCTest
@testable import Rubien

final class ProviderUpdateTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider-update-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testSemVerPrecedenceAndBuildMetadata() throws {
        let values = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta",
                      "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "1.0.9", "1.0.10", "2.0.0"]
        let versions = try values.map { try XCTUnwrap(ProviderReleaseVersion($0)) }
        XCTAssertEqual(versions.sorted(), versions)
        for pair in zip(versions, versions.dropFirst()) { XCTAssertLessThan(pair.0, pair.1) }
        XCTAssertEqual(ProviderReleaseVersion("1.0.0+build.5"), ProviderReleaseVersion("1.0.0+build.8"))
        XCTAssertLessThan(try XCTUnwrap(ProviderReleaseVersion("1.0.0-99999999999999999999")),
                          try XCTUnwrap(ProviderReleaseVersion("1.0.0-100000000000000000000")))
    }

    func testRejectsUnknownAndMalformedVersions() {
        for value in ["latest", "1.2", "v1.2.3", "01.2.3", "1.2.3-01", "1.2.3-", "1.2.3+a..b",
                      "1.2.3\n", "1.2.3-beta\n", "codex-cli 1.2.3", "1.2.3.4", "9999999999999999999999999.2.3"] {
            XCTAssertNil(ProviderReleaseVersion(value), value)
        }
    }

    func testDecodesVerifiedDistributionShapesAndRejectsOtherPackages() throws {
        let fixtures: [(ProviderReleaseSource, String, String)] = [
            (.codexNative, #"{"tag_name":"rust-v0.160.0","assets":[]}"#, "0.160.0"),
            (.claudeNative, "2.1.288\n", "2.1.288"),
            (.codexNPM, #"{"name":"@openai/codex","version":"0.160.0"}"#, "0.160.0"),
            (.claudeNPM, #"{"name":"@anthropic-ai/claude-code","version":"2.1.288"}"#, "2.1.288"),
            (.codexHomebrew, #"{"token":"codex","tap":"homebrew/cask","version":"0.160.0"}"#, "0.160.0"),
            (.claudeHomebrew, #"{"token":"claude-code","tap":"homebrew/cask","version":"2.1.285"}"#, "2.1.285")
        ]
        for (source, fixture, version) in fixtures { XCTAssertEqual(try source.decode(Data(fixture.utf8)).rawValue, version) }
        for value in [#"{"name":"other","version":"1.2.3"}"#, #"{"name":"@openai/codex","version":"1.2.3-beta.1"}"#,
                      #"{"name":"@openai/codex","version":123}"#, "<html>Error</html>"] {
            XCTAssertThrowsError(try ProviderReleaseSource.codexNPM.decode(Data(value.utf8)))
        }
        XCTAssertThrowsError(try ProviderReleaseSource.codexHomebrew.decode(Data(#"{"token":"codex","tap":"third-party/cask","version":"1.2.3"}"#.utf8)))
        XCTAssertThrowsError(try ProviderReleaseSource.codexNative.decode(Data(#"{"tag_name":"rust-v1.2.3","draft":true}"#.utf8)))
        XCTAssertThrowsError(try ProviderReleaseSource.claudeNative.decode(Data(repeating: 65, count: ProviderReleaseClient.maximumBytes + 1)))
    }

    func testResponseValidationAndRetryAfter() throws {
        let source = ProviderReleaseSource.codexNPM
        let now = Date(timeIntervalSince1970: 0)
        func response(_ code: Int, _ headers: [String: String] = [:], url: URL? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: url ?? source.url, statusCode: code, httpVersion: nil, headerFields: headers)!
        }
        XCTAssertNoThrow(try ProviderReleaseClient.validateResponse(response(200), source: source, now: now))
        for code in [301, 302, 403, 404, 500] {
            XCTAssertThrowsError(try ProviderReleaseClient.validateResponse(response(code), source: source, now: now))
        }
        XCTAssertThrowsError(try ProviderReleaseClient.validateResponse(response(200, url: URL(string: "https://example.com/latest")!), source: source, now: now))
        XCTAssertThrowsError(try ProviderReleaseClient.validateResponse(response(200, ["Content-Length": "9999999"]), source: source, now: now))
        XCTAssertThrowsError(try ProviderReleaseClient.validateResponse(response(429, ["Retry-After": "600"]), source: source, now: now)) { error in
            guard case ProviderReleaseError.rateLimited(let date) = error else { return XCTFail("Missing rate limit") }
            XCTAssertEqual(date, now.addingTimeInterval(600))
        }
        XCTAssertEqual(ProviderReleaseClient.retryDate("Thu, 01 Jan 1970 01:00:00 GMT", now: now), now.addingTimeInterval(3600))
        XCTAssertNil(ProviderReleaseClient.retryDate("nan", now: now))
    }

    func testAntigravityReleaseSourceParsesBareGitHubTag() throws {
        let source = ProviderReleaseSource.antigravityNative
        XCTAssertEqual(source.url.absoluteString, "https://api.github.com/repos/google-antigravity/antigravity-cli/releases/latest")
        XCTAssertEqual(source.accept, "application/vnd.github+json")
        XCTAssertNil(ProviderReleaseSource.codexNative.accept)
        XCTAssertEqual(source.updateCommand, "agy update")
        let release = #"{"tag_name":"1.5.24","name":"1.5.24","draft":false,"prerelease":false,"assets":[]}"#
        XCTAssertEqual(try source.decode(Data(release.utf8)).rawValue, "1.5.24")
        XCTAssertEqual(try source.decode(Data(#"{"tag_name":"1.5.23"}"#.utf8)).rawValue, "1.5.23")
        for malformed in [#"{"tag_name":"v1.5.24"}"#, #"{"tag_name":"1.5"}"#, #"{"tag_name":"1.5.24-rc.1"}"#,
                          #"{"tag_name":"1.5.24","prerelease":true}"#, #"{"tag_name":"1.5.24","draft":true}"#,
                          #"{"tag_name":1524}"#, #"{"name":"1.5.24"}"#, #"["1.5.24"]"#,
                          #"{"message":"Not Found","documentation_url":"https://docs.github.com"}"#,
                          "<html>Error</html>", ""] {
            XCTAssertThrowsError(try source.decode(Data(malformed.utf8)), malformed) { error in
                guard case ProviderReleaseError.invalidMetadata = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testAntigravityResponseValidationReadsGitHubRateLimits() throws {
        let source = ProviderReleaseSource.antigravityNative
        let now = Date(timeIntervalSince1970: 1_000)
        func response(_ code: Int, _ headers: [String: String] = [:], url: URL? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: url ?? source.url, statusCode: code, httpVersion: nil, headerFields: headers)!
        }
        func limit(_ response: HTTPURLResponse) -> Date? {
            do {
                try ProviderReleaseClient.validateResponse(response, source: source, now: now)
            } catch ProviderReleaseError.rateLimited(let date) {
                return date
            } catch {}
            return nil
        }
        XCTAssertNoThrow(try ProviderReleaseClient.validateResponse(response(200), source: source, now: now))
        // Primary limit: an exhausted count with the reset time in epoch seconds.
        XCTAssertEqual(limit(response(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "4600"])),
                       Date(timeIntervalSince1970: 4600))
        XCTAssertEqual(limit(response(429, ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "2000"])),
                       Date(timeIntervalSince1970: 2000))
        XCTAssertEqual(limit(response(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "10"])), now,
                       "A reset in the past waits no longer than now")
        XCTAssertEqual(limit(response(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "99999999999"])),
                       now.addingTimeInterval(7 * 86400))
        // Secondary limits send Retry-After.
        XCTAssertEqual(limit(response(403, ["Retry-After": "120"])), now.addingTimeInterval(120))
        XCTAssertEqual(limit(response(429)), now.addingTimeInterval(60))
        // A 403 that is not a rate limit, a redirect, or another URL is an ordinary failure.
        for rejected in [response(403), response(403, ["X-RateLimit-Remaining": "12", "X-RateLimit-Reset": "4600"]),
                         response(301, ["Location": "https://api.github.com/repositories/1/releases/latest"]), response(404),
                         response(200, url: URL(string: "https://api.github.com/repos/other/antigravity-cli/releases/latest")!)] {
            XCTAssertNil(limit(rejected))
            XCTAssertThrowsError(try ProviderReleaseClient.validateResponse(rejected, source: source, now: now)) { error in
                guard case ProviderReleaseError.unexpectedResponse = error else { return XCTFail("\(error)") }
            }
        }
        // Other sources keep their behavior: a GitHub-style 403 is not a rate limit there.
        XCTAssertThrowsError(try ProviderReleaseClient.validateResponse(
            HTTPURLResponse(url: ProviderReleaseSource.codexNPM.url, statusCode: 403, httpVersion: nil,
                            headerFields: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "4600"])!,
            source: .codexNPM, now: now)) { error in
            guard case ProviderReleaseError.unexpectedResponse = error else { return XCTFail("\(error)") }
        }
    }

    func testScheduleBackoffManualRetryAndOptOut() {
        let now = Date()
        var record = ProviderUpdateRecord()
        XCTAssertTrue(record.shouldCheck(manual: false, now: now))
        record.failed(message: "Offline", now: now, retryAfter: nil)
        XCTAssertEqual(record.nextCheckAt, now.addingTimeInterval(3600))
        XCTAssertFalse(record.shouldCheck(manual: false, now: now))
        XCTAssertTrue(record.shouldCheck(manual: true, now: now))
        record.failed(message: "Offline", now: now, retryAfter: nil)
        XCTAssertEqual(record.nextCheckAt, now.addingTimeInterval(21600))
        record.failed(message: "Limited", now: now, retryAfter: now.addingTimeInterval(100))
        XCTAssertFalse(record.shouldCheck(manual: true, now: now))
        XCTAssertEqual(record.nextCheckAt, now.addingTimeInterval(86400))
        record.automaticChecks = false
        XCTAssertFalse(record.shouldCheck(manual: false, now: now.addingTimeInterval(90000)))
        XCTAssertTrue(record.shouldCheck(manual: true, now: now.addingTimeInterval(90000)))
    }

    @MainActor
    func testNewReleaseIsShownAndDailyChecksAreMemoized() async throws {
        let counter = ReleaseTestCounter()
        let clock = ProviderSetupTestClock()
        let model = try model(counter: counter, clock: clock)
        await model.check()
        XCTAssertEqual(model.record.snapshot?.availableVersion, "0.160.0")
        XCTAssertNotNil(model.notice)
        XCTAssertEqual(model.record.nextCheckAt, clock.now().addingTimeInterval(86400))
        await model.check()
        var calls = await counter.count
        XCTAssertEqual(calls, 1)
        clock.advance(86401)
        await model.check()
        calls = await counter.count
        XCTAssertEqual(calls, 2)
        await model.check(manual: true)
        calls = await counter.count
        XCTAssertEqual(calls, 3)
    }

    @MainActor
    func testOptOutIsSharedAndManualCheckDoesNotNotify() async throws {
        let counter = ReleaseTestCounter()
        let first = try model(counter: counter)
        await first.check()
        first.setAutomaticChecks(false)
        XCTAssertNil(first.notice)
        let second = try model(counter: counter, createExecutable: false)
        await second.check()
        XCTAssertFalse(second.record.automaticChecks)
        var calls = await counter.count
        XCTAssertEqual(calls, 1)
        await second.check(manual: true)
        calls = await counter.count
        XCTAssertEqual(calls, 2)
        XCTAssertNil(second.notice)
        XCTAssertEqual(second.record.snapshot?.availableVersion, "0.160.0")
    }

    @MainActor
    func testLaterPersistsForSevenDaysAndNewVersionCanNotify() async throws {
        let clock = ProviderSetupTestClock()
        let counter = ReleaseTestCounter()
        let first = try model(counter: counter, clock: clock)
        await first.check()
        first.later()
        XCTAssertNil(first.notice)
        let second = try model(counter: counter, clock: clock, createExecutable: false)
        await second.check(manual: true)
        XCTAssertNil(second.notice)
        await counter.setVersion("0.161.0")
        await second.check(manual: true)
        XCTAssertEqual(second.notice?.availableVersion, "0.161.0")
        second.later()
        clock.advance(7 * 86400 + 1)
        let third = try model(counter: counter, clock: clock, createExecutable: false)
        await third.check()
        XCTAssertNotNil(third.notice)
        third.dismissNotice()
        await third.check(manual: true)
        XCTAssertNil(third.notice, "One notice per installation/version in this process")
    }

    @MainActor
    func testFailurePreservesTimestampButSuppressesStaleNotice() async throws {
        let counter = ReleaseTestCounter()
        let model = try model(counter: counter)
        await model.check()
        let successful = model.record.snapshot
        await counter.setFailure(true)
        await model.check(manual: true)
        XCTAssertEqual(model.record.snapshot, successful)
        XCTAssertNotNil(model.record.lastError)
        XCTAssertNil(model.notice)
        await model.check()
        let calls = await counter.count
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testNativeReleaseNoticesUseCachedResultsAndRespectLaterAndOptOut() async throws {
        for provider in AgentProviderKind.allCases {
            let counter = ReleaseTestCounter()
            let (installed, available, next, source): (String, String, String, ProviderReleaseSource) = switch provider {
            case .claude: ("2.1.288", "2.1.289", "2.1.290", .claudeNative)
            case .codex: ("0.159.0", "0.160.0", "0.161.0", .codexNative)
            case .antigravity: ("1.5.23", "1.5.24", "1.5.25", .antigravityNative)
            }
            await counter.setVersion(available)
            let first = try model(counter: counter, hint: .native, installed: installed, provider: provider)
            await first.check()
            XCTAssertEqual(first.notice?.availableVersion, available)
            XCTAssertEqual(first.notice?.source, source)

            let reopened = try model(counter: counter, hint: .native, installed: installed,
                                     createExecutable: false, provider: provider)
            await reopened.check()
            XCTAssertEqual(reopened.notice?.availableVersion, available)
            let calls = await counter.count
            XCTAssertEqual(calls, 1, "A cached native update must appear before the next daily check")
            reopened.later()

            let deferred = try model(counter: counter, hint: .native, installed: installed,
                                    createExecutable: false, provider: provider)
            await deferred.check(manual: true)
            XCTAssertNil(deferred.notice)
            deferred.setAutomaticChecks(false)
            await counter.setVersion(next)
            await deferred.check(manual: true)
            XCTAssertTrue(deferred.record.snapshot?.hasNewerRelease == true)
            XCTAssertNil(deferred.notice)
        }
    }

    @MainActor
    func testNewerInstalledVersionNeverNotifies() async throws {
        let counter = ReleaseTestCounter()
        let newer = try model(counter: counter, installed: "0.170.0")
        await newer.check(manual: true)
        XCTAssertFalse(newer.record.snapshot?.hasNewerRelease == true)
        XCTAssertNil(newer.notice)
    }

    @MainActor
    func testPrereleaseUnknownAndMissingInstallationsNeverFetch() async throws {
        let counter = ReleaseTestCounter()
        let prerelease = try model(counter: counter, installed: "0.170.0-alpha.1")
        await prerelease.check()
        XCTAssertNil(prerelease.record.snapshot)
        XCTAssertNotNil(prerelease.detail)
        let unknown = try model(counter: counter, hint: .unknown, createExecutable: false)
        await unknown.check()
        XCTAssertNotNil(unknown.detail)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("codex"))
        await unknown.check()
        XCTAssertNil(unknown.record.snapshot)
        XCTAssertNil(unknown.notice)
        let calls = await counter.count
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testBinaryReplacementInvalidatesCachedResultBeforeNextDailyCheck() async throws {
        let counter = ReleaseTestCounter()
        let model = try model(counter: counter)
        await model.check()
        let before = model.record.snapshot?.fingerprint
        try Data("replacement".utf8).write(to: directory.appendingPathComponent("codex"), options: .atomic)
        await model.check()
        XCTAssertNotEqual(model.record.snapshot?.fingerprint, before)
        let calls = await counter.count
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testInFlightCheckDeduplicatesAndDiscardsReplacedExecutable() async throws {
        let started = expectation(description: "fetch started")
        let gate = ReleaseTestGate()
        let path = directory.appendingPathComponent("codex")
        try Data("initial".utf8).write(to: path)
        let store = ProviderUpdateStore(root: directory.appendingPathComponent("state"))
        let found = ProviderInstallation(state: .found, path: path.path, hint: .npm, detail: nil)
        let model = ProviderUpdateModel(provider: .codex, store: store, override: { nil },
            discover: { _, _ in found }, version: { _, _ in "0.153.4" }, fetch: { _ in
                started.fulfill()
                await gate.wait()
                return ProviderReleaseVersion("0.160.0")!
            })
        let task = Task { await model.check() }
        await fulfillment(of: [started], timeout: 2)
        await model.check(manual: true)
        XCTAssertTrue(model.isChecking)
        let second = ProviderUpdateModel(provider: .codex, store: store, override: { nil },
            discover: { _, _ in found }, version: { _, _ in XCTFail("Lock must prevent second probe"); return nil },
            fetch: { _ in XCTFail("Lock must prevent second request"); return ProviderReleaseVersion("1.0.0")! })
        await second.check(manual: true)
        XCTAssertNotNil(second.detail)
        try Data("changed while fetching".utf8).write(to: path, options: .atomic)
        await gate.release()
        await task.value
        XCTAssertNil(model.record.snapshot)
        XCTAssertNil(model.notice)
        XCTAssertNil(store.read(ProviderUpdateStore.key(provider: .codex, path: path.path)).snapshot)
    }

    @MainActor
    func testChangingSelectedPathDiscardsOldResponseAndChecksNewSelection() async throws {
        let started = expectation(description: "first request started")
        let gate = ReleaseTestGate()
        let first = directory.appendingPathComponent("first")
        let second = directory.appendingPathComponent("second")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        var selected = first.path
        let store = ProviderUpdateStore(root: directory.appendingPathComponent("state"))
        let counter = ReleaseTestCounter()
        let model = ProviderUpdateModel(provider: .codex, store: store, override: { selected },
            discover: { _, path in .init(state: .found, path: path, hint: .npm, detail: nil) },
            version: { _, path in path == first.path ? "0.153.4" : "0.160.0" }, fetch: { _ in
                let result = try await counter.fetch()
                if await counter.count == 1 {
                    started.fulfill()
                    await gate.wait()
                }
                return result
            })
        let oldCheck = Task { await model.check() }
        await fulfillment(of: [started], timeout: 2)
        selected = second.path
        await gate.release()
        await oldCheck.value
        XCTAssertNil(model.record.snapshot)
        XCTAssertNil(store.read(ProviderUpdateStore.key(provider: .codex, path: first.path)).snapshot)
        await model.check()
        XCTAssertEqual(model.record.snapshot?.installedVersion, "0.160.0")
        XCTAssertFalse(model.record.snapshot?.hasNewerRelease == true)
        XCTAssertNil(model.notice)
    }

    @MainActor
    func testOptOutDuringFetchSurvivesResultPersistence() async throws {
        let started = expectation(description: "request started")
        let gate = ReleaseTestGate()
        let path = directory.appendingPathComponent("codex")
        try Data("fixture".utf8).write(to: path)
        let model = ProviderUpdateModel(provider: .codex,
            store: ProviderUpdateStore(root: directory.appendingPathComponent("state")), override: { nil },
            discover: { _, _ in .init(state: .found, path: path.path, hint: .npm, detail: nil) },
            version: { _, _ in "0.153.4" }, fetch: { _ in
                started.fulfill()
                await gate.wait()
                return ProviderReleaseVersion("0.160.0")!
            })
        let check = Task { await model.check() }
        await fulfillment(of: [started], timeout: 2)
        model.setAutomaticChecks(false)
        await gate.release()
        await check.value
        XCTAssertFalse(model.record.automaticChecks)
        XCTAssertNotNil(model.record.snapshot)
        XCTAssertNil(model.notice)
    }

    func testEveryProviderHasABundledMarkIcon() {
        for provider in AgentProviderKind.allCases {
            let image = ProviderMarkIcon.image(for: provider)
            XCTAssertNotNil(image, "missing \(ProviderMarkIcon.resourceName(for: provider)).png")
            XCTAssertEqual(image?.size.width, image?.size.height, "\(provider) mark should be square")
        }
    }

    // MARK: Antigravity setup, release, and gating facts

    func testReleaseSourcesArePerProviderAndAntigravityIsNativeOnly() {
        let hints: [ProviderInstallation.MethodHint] = [.native, .homebrew, .npm, .unknown, .selectedPath, .notInstalled, .inaccessible]
        XCTAssertEqual(hints.map { ProviderReleaseSource.source(provider: .codex, hint: $0) },
                       [.codexNative, .codexHomebrew, .codexNPM, nil, nil, nil, nil])
        XCTAssertEqual(hints.map { ProviderReleaseSource.source(provider: .claude, hint: $0) },
                       [.claudeNative, .claudeHomebrew, .claudeNPM, nil, nil, nil, nil])
        XCTAssertEqual(hints.map { ProviderReleaseSource.source(provider: .antigravity, hint: $0) },
                       [.antigravityNative, nil, nil, nil, nil, nil, nil])
    }

    func testAntigravitySetupFacts() throws {
        let agy = AgentProviderKind.antigravity
        XCTAssertEqual(agy.setupName, "Antigravity")
        XCTAssertEqual(agy.setupBinary, "agy")
        let installer = try XCTUnwrap(agy.nativeInstaller)
        XCTAssertEqual(installer.url.absoluteString, "https://antigravity.google/cli/install.sh")
        XCTAssertEqual(installer.shell, "/bin/bash")
        XCTAssertEqual(installer.publishedShell, "bash")
        XCTAssertEqual(installer.redirectHosts, ["antigravity.google"])
        XCTAssertEqual(installer.verifiedRoot, ".local/bin")
        XCTAssertEqual(agy.installerURL, installer.url)
        XCTAssertEqual(agy.officialInstallCommand, "curl -fsSL https://antigravity.google/cli/install.sh | bash")
        XCTAssertEqual(agy.setupDocumentationURL?.absoluteString, "https://antigravity.google/docs/getting-started")
        XCTAssertNil(agy.loginArguments, "Sign-in goes through ACP in a later phase")
        XCTAssertEqual(agy.setupCandidates(home: directory),
                       [directory.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"])
        let plan = try XCTUnwrap(ProviderInstallerPlan(provider: .antigravity, directory: directory))
        XCTAssertTrue(plan.displayedProcedure.hasSuffix("AGY_CLI_DISABLE_AUTO_UPDATE=true /bin/bash " + ProviderInstallerPlan.quote(plan.script.path)),
                      plan.displayedProcedure)
        XCTAssertTrue(plan.downloadArguments.contains("--proto-redir"))
        XCTAssertEqual(plan.downloadArguments.last, "https://antigravity.google/cli/install.sh")
        XCTAssertFalse(try XCTUnwrap(agy.installProcedure).contains("CODEX_NON_INTERACTIVE"))

        // Rubien's own agy processes keep the background updater off; others are untouched.
        XCTAssertEqual(ProviderSetupEnvironment.make(provider: .antigravity, host: [:])["AGY_CLI_DISABLE_AUTO_UPDATE"], "true")
        XCTAssertNil(ProviderSetupEnvironment.make(provider: .antigravity, host: [:])["CODEX_NON_INTERACTIVE"])
        for other: AgentProviderKind in [.claude, .codex] {
            XCTAssertNil(ProviderSetupEnvironment.make(provider: other, host: [:])["AGY_CLI_DISABLE_AUTO_UPDATE"])
        }

        // The official location reads as native; other locations do not.
        XCTAssertEqual(ProviderInstallation.hint(for: directory.appendingPathComponent(".local/bin/agy").path), .native)
        XCTAssertEqual(ProviderInstallation.hint(for: "/opt/homebrew/bin/agy"), .unknown)
        XCTAssertEqual(ProviderInstallation.hint(for: directory.appendingPathComponent(".local/bin/agy-old").path), .unknown)

        // Claude and Codex keep their published facts.
        XCTAssertEqual(AgentProviderKind.claude.officialInstallCommand, "curl -fsSL https://claude.ai/install.sh | bash")
        XCTAssertEqual(AgentProviderKind.codex.officialInstallCommand, "curl -fsSL https://chatgpt.com/codex/install.sh | sh")
        XCTAssertEqual(AgentProviderKind.claude.loginArguments, ["auth", "login"])
        XCTAssertEqual(AgentProviderKind.codex.loginArguments, ["login"])
        XCTAssertEqual(AgentProviderKind.claude.nativeInstaller?.shell, "/bin/bash")
        XCTAssertEqual(AgentProviderKind.codex.nativeInstaller?.shell, "/bin/sh")
        XCTAssertEqual(AgentProviderKind.claude.nativeInstaller?.redirectHosts, ["claude.ai", "downloads.claude.ai"])
        XCTAssertEqual(AgentProviderKind.codex.nativeInstaller?.redirectHosts, ["chatgpt.com", "releases.openai.com"])
        XCTAssertEqual(AgentProviderKind.claude.nativeInstaller?.verifiedRoot, ".local/share/claude/versions")
        XCTAssertEqual(AgentProviderKind.codex.nativeInstaller?.verifiedRoot, ".codex/packages/standalone")
        XCTAssertEqual(AgentProviderKind.claude.setupCandidates(home: directory).first,
                       directory.appendingPathComponent(".local/bin/claude").path)
        XCTAssertEqual(AgentProviderKind.codex.setupCandidates(home: directory).first,
                       directory.appendingPathComponent(".npm-global/bin/codex").path)
        let procedure = try XCTUnwrap(AgentProviderKind.codex.installProcedure)
        XCTAssertTrue(procedure.contains("CODEX_NON_INTERACTIVE=1 /bin/sh"))
        let claudeProcedure = try XCTUnwrap(AgentProviderKind.claude.installProcedure)
        XCTAssertTrue(claudeProcedure.contains("\n/bin/bash "), "Claude's script runs with no added environment")
    }

    /// Release checks, Update now, scheduled checks, notices, and quit-time cleanup
    /// all iterate `managedInstallationProviders`: Antigravity is in it only while
    /// its hidden gate is on.
    @MainActor
    func testAntigravityIsManagedOnlyWhileItsGateIsOn() {
        XCTAssertEqual(AgentProviderKind.managedInstallationProviders(antigravityEnabled: false), [.codex, .claude])
        XCTAssertEqual(AgentProviderKind.managedInstallationProviders(antigravityEnabled: true), [.codex, .claude, .antigravity])
        let defaults = UserDefaults.standard
        let key = RubienPreferences.assistantAntigravityEnabledKey
        let saved = defaults.object(forKey: key)
        defer { if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) } }
        defaults.removeObject(forKey: key)
        XCTAssertEqual(AgentProviderKind.managedInstallationProviders, [.codex, .claude], "Default off: nothing is managed")
        defaults.set(false, forKey: key)
        XCTAssertFalse(AgentProviderKind.managedInstallationProviders.contains(.antigravity))
        defaults.set(true, forKey: key)
        XCTAssertEqual(AgentProviderKind.managedInstallationProviders, [.codex, .claude, .antigravity])
    }

    @MainActor
    func testSharedModelsArePerProvider() {
        for kind in AgentProviderKind.allCases {
            XCTAssertEqual(ProviderUpdateModel.shared(kind).provider, kind)
            XCTAssertEqual(ProviderUpdateActionModel.shared(kind).provider, kind)
            XCTAssertEqual(ProviderSetupModel.shared(kind).provider, kind)
        }
        XCTAssertFalse(ProviderUpdateModel.shared(.antigravity) === ProviderUpdateModel.claude)
        XCTAssertFalse(ProviderUpdateActionModel.shared(.antigravity) === ProviderUpdateActionModel.claude)
        XCTAssertFalse(ProviderSetupModel.shared(.antigravity) === ProviderSetupModel.claude)
    }

    @MainActor
    func testAntigravityReleaseCheckReadsGitHubOnlyForNativeInstall() async throws {
        let counter = ReleaseTestCounter()
        await counter.setVersion("1.5.24")
        let native = try model(counter: counter, hint: .native, installed: "1.5.23", provider: .antigravity)
        await native.check(manual: true)
        XCTAssertEqual(native.record.snapshot?.source, .antigravityNative)
        XCTAssertEqual(native.record.snapshot?.installedVersion, "1.5.23")
        XCTAssertEqual(native.record.snapshot?.availableVersion, "1.5.24")
        XCTAssertTrue(native.record.snapshot?.hasNewerRelease == true)
        var calls = await counter.count
        XCTAssertEqual(calls, 1)
        for hint: ProviderInstallation.MethodHint in [.npm, .homebrew, .unknown] {
            let model = try model(counter: counter, hint: hint, installed: "1.5.23", provider: .antigravity)
            await model.check(manual: true)
            XCTAssertNil(model.record.snapshot)
            XCTAssertNil(model.notice)
            XCTAssertEqual(model.detail, "Release checks are unavailable for this installation. See the provider’s official instructions.")
        }
        calls = await counter.count
        XCTAssertEqual(calls, 1, "Only the official native install has a verified release source")
    }

    @MainActor
    func testAntigravitySetupOffersInstallAndSignInThroughACP() async throws {
        let store = ProviderSetupStore(root: directory.appendingPathComponent("setup"))
        let missing = ProviderSetupModel(provider: .antigravity, store: store, home: directory,
            run: { _ in
                XCTFail("Checking setup runs no command")
                return ProviderCommandResult(exitCode: 1, timedOut: false, output: "", truncated: false)
            },
            discover: { _, _ in .init(state: .missing, path: nil, hint: .notInstalled, detail: nil) },
            probe: { _, _ in XCTFail("A missing installation is not probed"); return .notFound(reason: "") })
        await missing.refresh()
        XCTAssertEqual(missing.installation?.canInstall, true)
        XCTAssertTrue(missing.canInstall)
        XCTAssertFalse(missing.canSignIn)
        XCTAssertEqual(missing.loginCommand, "'agy'", "The Terminal fallback is interactive agy")

        // Signing in runs ACP `authenticate` (never the login runner) in Rubien's home.
        let antigravityHome = directory.appendingPathComponent("antigravity home")
        let requests = LockedBox<[AntigravitySignInRequest]>([])
        let signedOut = ProviderSetupModel(provider: .antigravity, store: store, home: directory,
            run: { _ in
                XCTFail("Antigravity has no login command to run")
                return ProviderCommandResult(exitCode: 1, timedOut: false, output: "", truncated: false)
            },
            discover: { _, _ in .init(state: .found, path: "/fake/agy", hint: .unknown, detail: nil) },
            probe: { _, _ in .installedButUnauthenticated(version: "1.5.23", path: "/fake/agy", reason: "Sign in") },
            antigravityHome: antigravityHome,
            antigravitySignIn: { request in requests.set(requests.get() + [request]) })
        await signedOut.refresh()
        XCTAssertTrue(signedOut.canSignIn)
        XCTAssertEqual(signedOut.loginCommand, "'/fake/agy'")
        signedOut.signIn()
        XCTAssertEqual(signedOut.activity, .signingIn)
        for _ in 0..<500 where signedOut.activity != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(signedOut.activity)
        XCTAssertEqual(requests.get().map(\.executablePath), ["/fake/agy"])
        XCTAssertEqual(requests.get().map(\.home), [antigravityHome])
        XCTAssertEqual(store.read(provider: .antigravity, action: .login)?.succeeded, true)
    }

    /// The factory never hands Antigravity another backend's runtime: it gets a
    /// stand-in that reports itself unavailable and fails any turn.
    func testFactoryGivesAntigravityAnUnavailableProvider() async throws {
        let provider = AssistantProviderFactory.make(.antigravity, contentChannel: nil)
        XCTAssertEqual(provider.kind, .antigravity)
        XCTAssertTrue(provider is UnavailableAgentProvider)
        let availability = await provider.isAvailable()
        XCTAssertFalse(availability.isInstalled)
        XCTAssertFalse(availability.isReady)
        XCTAssertEqual(availability.unavailableReason, AssistantProviderFactory.antigravityUnavailableReason)
        var events = 0
        do {
            for try await _ in provider.send(turn: AgentTurnRequest(workspaceURL: directory, prompt: "hi")) { events += 1 }
            XCTFail("An unavailable provider must not complete a turn")
        } catch {
            XCTAssertEqual(error as? AgentProviderError,
                           .providerUnavailable(AssistantProviderFactory.antigravityUnavailableReason))
        }
        XCTAssertEqual(events, 0)
        let catalog = await provider.availableModels()
        XCTAssertNil(catalog)
    }

    @MainActor
    private func model(counter: ReleaseTestCounter, clock: ProviderSetupTestClock = .init(),
                       hint: ProviderInstallation.MethodHint = .npm, installed: String = "0.153.4",
                       createExecutable: Bool = true, provider: AgentProviderKind = .codex) throws -> ProviderUpdateModel {
        let path = directory.appendingPathComponent(provider.rawValue)
        if createExecutable { try Data("fixture".utf8).write(to: path) }
        let found = ProviderInstallation(state: .found, path: path.path, hint: hint, detail: nil)
        return ProviderUpdateModel(provider: provider, store: ProviderUpdateStore(root: directory.appendingPathComponent("state")),
            override: { nil }, now: { clock.now() }, jitter: { 0 }, discover: { _, _ in found },
            version: { _, _ in installed }, fetch: { _ in try await counter.fetch() })
    }

    func testLiveMetadataContractsWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["RUBIEN_PROVIDER_UPDATE_LIVE"] == "1" else {
            throw XCTSkip("Opt in to read-only public release metadata checks")
        }
        for source in [ProviderReleaseSource.codexNative, .claudeNative, .codexNPM, .claudeNPM, .codexHomebrew, .claudeHomebrew,
                       .antigravityNative] {
            let version = try await ProviderReleaseClient.fetch(source)
            print("Live release metadata \(source.rawValue): \(version.rawValue)")
        }
    }
}

private actor ReleaseTestCounter {
    var count = 0
    var version = "0.160.0"
    var failure = false
    func setVersion(_ value: String) { version = value }
    func setFailure(_ value: Bool) { failure = value }
    func fetch() throws -> ProviderReleaseVersion {
        count += 1
        if failure { throw URLError(.notConnectedToInternet) }
        return ProviderReleaseVersion(version)!
    }
}

private actor ReleaseTestGate {
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
#endif
