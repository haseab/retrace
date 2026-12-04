import XCTest
@testable import Capture

final class BrowserURLAppleScriptCoordinatorTests: XCTestCase {
    func testMissingAutomationTargetIsRejectedWithoutRequestingPermission() {
        XCTAssertFalse(BrowserURLExtractor.hasAutomationAuthorization(bundleID: "io.retrace.tests.nonexistent-browser"))
    }

    @MainActor
    func testStrictAppleScriptWindowSelectionUsesUniqueMatchingTab() throws {
        let cases = [
            (#"return selectWindowURL({"News", "Weekly sync"}, {"https://example.com", "https://meet.google.com/abc-defg-hij"}, "Weekly sync")"#, "https://meet.google.com/abc-defg-hij"),
            (#"return selectWindowURL({"Weekly sync", "Weekly sync"}, {"https://one.example", "https://two.example"}, "Weekly sync")"#, "__STRICT_TITLE_MISMATCH__"),
            (#"return selectWindowURL({"Weekly sync", "Weekly sync"}, {"", "https://other.example"}, "Weekly sync")"#, "__STRICT_TITLE_MISMATCH__"),
            (#"return selectWindowURL({"News"}, {"https://example.com"}, "Weekly sync")"#, "__STRICT_TITLE_MISMATCH__"),
            (#"return selectWindowURL({missing value, "Weekly sync"}, {missing value, "https://meet.google.com/abc-defg-hij"}, "weekly sync")"#, "https://meet.google.com/abc-defg-hij")
        ]
        for (invocation, expected) in cases {
            let script = try XCTUnwrap(NSAppleScript(source: BrowserURLExtractor.strictWindowURLSelectionHandler + "\n" + invocation))
            var error: NSDictionary?
            let result = script.executeAndReturnError(&error)
            XCTAssertNil(error)
            XCTAssertEqual(result.stringValue, expected)
        }
    }

    func testStrictWindowSelectionRejectsMissingAndAmbiguousTitles() {
        XCTAssertEqual(BrowserURLExtractor.matchingWindowIndex(
            titles: ["News", "Meet - abc-defg-hij"], requestedTitle: "Meet - abc-defg-hij"
        ), 1)
        XCTAssertNil(BrowserURLExtractor.matchingWindowIndex(titles: ["News"], requestedTitle: "Weekly sync"))
        XCTAssertNil(BrowserURLExtractor.matchingWindowIndex(titles: ["Meet", "Meet"], requestedTitle: "Meet"))
        XCTAssertNil(BrowserURLExtractor.matchingWindowIndex(titles: ["News"], requestedTitle: nil))
        XCTAssertEqual(BrowserURLExtractor.matchingWindowIndex(titles: ["Weekly sync - Safari"], requestedTitle: "Weekly sync"), 0)
        XCTAssertNil(BrowserURLExtractor.matchingWindowIndex(titles: ["Weekly sync", "Weekly sync - Safari"], requestedTitle: "Weekly sync"))
    }

    actor RunnerProbe {
        private var callCount = 0
        private var observedTimeouts: [TimeInterval] = []
        private var observedBootstrapFlags: [Bool] = []

        private var shouldBlock = false
        private var isReleased = false
        private var blockContinuation: CheckedContinuation<Void, Never>?

        func enableBlocking() {
            shouldBlock = true
            isReleased = false
            blockContinuation = nil
        }

        func releaseBlocking() {
            isReleased = true
            blockContinuation?.resume()
            blockContinuation = nil
        }

        func recordCall(timeoutSeconds: TimeInterval, isBootstrapTimeout: Bool) {
            callCount += 1
            observedTimeouts.append(timeoutSeconds)
            observedBootstrapFlags.append(isBootstrapTimeout)
        }

        func waitIfBlockingEnabled() async {
            guard shouldBlock, !isReleased else { return }
            await withCheckedContinuation { continuation in
                blockContinuation = continuation
            }
        }

        func waitForCallCount(atLeast minimum: Int) async {
            while callCount < minimum {
                try? await Task.sleep(for: .milliseconds(5), clock: .continuous)
            }
        }

        func snapshot() -> (callCount: Int, timeouts: [TimeInterval], bootstrapFlags: [Bool]) {
            return (callCount, observedTimeouts, observedBootstrapFlags)
        }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now = Date()

        func read() -> Date { lock.withLock { now } }
        func advance(by seconds: TimeInterval) {
            lock.withLock { now = now.addingTimeInterval(seconds) }
        }
    }

    @MainActor
    private static func runSelectionScript(_ source: String) -> BrowserURLAppleScriptResult {
        let script = NSAppleScript(source: source)!
        var error: NSDictionary?
        let output = script.executeAndReturnError(&error).stringValue
        XCTAssertNil(error)
        return BrowserURLAppleScriptResult(output: output, completedWithoutTimeout: true)
    }

    func testUnresolvedWindowLookupSkipsRepeatedAppleScriptLaunches() async {
        let scripts = [
            #"return """#,
            #"return "   ""#,
            BrowserURLExtractor.strictWindowURLSelectionHandler + "\n" +
                #"return selectWindowURL({"New Tab", "New Tab"}, {"https://one.example", "https://two.example"}, "New Tab")"#
        ]
        for source in scripts {
            let coordinator = BrowserURLAppleScriptCoordinator(runner: { source, _, _, _, _, _ in
                await Self.runSelectionScript(source)
            })
            let first = await coordinator.execute(
                source: source, browserBundleID: "com.google.Chrome", pid: 123,
                windowCacheKey: "New Tab",
                outputValidator: { $0.hasPrefix("https://") }
            )
            XCTAssertFalse(first.skippedByCooldown)
            for _ in 0..<5 {
                let retry = await coordinator.execute(
                    source: source, browserBundleID: "com.google.Chrome", pid: 123,
                    windowCacheKey: "  NEW TAB  ",
                    outputValidator: { $0.hasPrefix("https://") }
                )
                XCTAssertTrue(retry.skippedByCooldown)
                XCTAssertNil(retry.output)
            }
            let stats = await coordinator.benchmarkSnapshot()
            XCTAssertEqual(stats.subprocessLaunches, 1)
            XCTAssertEqual(stats.cooldownSkips, 5)
        }
    }

    func testUnresolvedLookupDoesNotSuppressChangedWindowOrOtherFallback() async {
        let coordinator = BrowserURLAppleScriptCoordinator(runner: { source, _, _, _, _, _ in
            await Self.runSelectionScript(source)
        })
        _ = await coordinator.execute(
            source: #"return """#, browserBundleID: "com.google.Chrome", pid: 123,
            windowCacheKey: "Window A", scriptLabel: "first-method"
        )
        let lookups: [(String, pid_t, String, String)] = [
            ("com.google.Chrome", 123, "Window B", "first-method"),
            ("com.google.Chrome", 456, "Window A", "first-method"),
            ("com.brave.Browser", 123, "Window A", "first-method"),
            ("com.google.Chrome", 123, "Window A", "second-method")
        ]
        for (bundleID, pid, title, method) in lookups {
            let result = await coordinator.execute(
                source: #"return "https://example.com/recovered""#,
                browserBundleID: bundleID, pid: pid,
                windowCacheKey: title, scriptLabel: method
            )
            XCTAssertFalse(result.skippedByCooldown)
            XCTAssertFalse(result.returnedFromCache)
            XCTAssertEqual(result.output, "https://example.com/recovered")
        }
        let stats = await coordinator.benchmarkSnapshot()
        XCTAssertEqual(stats.subprocessLaunches, 5)
    }

    func testUnresolvedLookupRetriesAfterCooldownAndCachesRecoveredURL() async {
        let clock = TestClock()
        let coordinator = BrowserURLAppleScriptCoordinator(
            benchmarkLogIntervalSeconds: 3600,
            clock: { clock.read() },
            runner: { source, _, _, _, _, _ in
                let result = await Self.runSelectionScript(source)
                if result.output?.isEmpty == true {
                    clock.advance(by: 45)
                }
                return result
            }
        )
        _ = await coordinator.execute(
            source: #"return """#, browserBundleID: "com.google.Chrome", pid: 123,
            windowCacheKey: "Window A"
        )
        let skipped = await coordinator.execute(
            source: #"return "https://example.com/recovered""#,
            browserBundleID: "com.google.Chrome", pid: 123, windowCacheKey: "Window A"
        )
        XCTAssertTrue(skipped.skippedByCooldown)
        clock.advance(by: 31)
        let recovered = await coordinator.execute(
            source: #"return "https://example.com/recovered""#,
            browserBundleID: "com.google.Chrome", pid: 123, windowCacheKey: "Window A"
        )
        XCTAssertEqual(recovered.output, "https://example.com/recovered")
        XCTAssertFalse(recovered.skippedByCooldown)
        let cached = await coordinator.execute(
            source: #"return "https://example.com/recovered""#,
            browserBundleID: "com.google.Chrome", pid: 123, windowCacheKey: "Window A"
        )
        XCTAssertTrue(cached.returnedFromCache)
        XCTAssertEqual(cached.output, recovered.output)
        let stats = await coordinator.benchmarkSnapshot()
        XCTAssertEqual(stats.subprocessLaunches, 2)
    }

    func testTimeoutEntersCooldownAndSkipsImmediateRelaunch() async {
        let probe = RunnerProbe()
        let coordinator = BrowserURLAppleScriptCoordinator(
            timeoutBaseBackoffSeconds: 5.0,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(didTimeOut: true)
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 123
        )
        XCTAssertTrue(first.didTimeOut)

        let second = await coordinator.execute(
            source: "tell application \"Arc\" to return \"\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 123
        )
        XCTAssertTrue(second.skippedByCooldown)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 1)
    }

    func testPermissionDeniedEntersCooldownAndSkipsImmediateRelaunch() async {
        let probe = RunnerProbe()
        let coordinator = BrowserURLAppleScriptCoordinator(
            deniedBaseBackoffSeconds: 20.0,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(
                    permissionDenied: true,
                    completedWithoutTimeout: true
                )
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 321
        )
        XCTAssertTrue(first.permissionDenied)

        let second = await coordinator.execute(
            source: "tell application \"Arc\" to return \"\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 321
        )
        XCTAssertTrue(second.skippedByCooldown)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 1)
    }

    func testBootstrapTimeoutTransitionsToNormalAfterNonTimeoutCompletion() async {
        let probe = RunnerProbe()
        let coordinator = BrowserURLAppleScriptCoordinator(
            bootstrapTimeoutSeconds: 11.0,
            normalTimeoutSeconds: 3.0,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(completedWithoutTimeout: true)
            }
        )

        _ = await coordinator.execute(
            source: "tell application \"Arc\" to return \"\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 555,
            windowCacheKey: "Window A"
        )
        _ = await coordinator.execute(
            source: "tell application \"Arc\" to return \"\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 555,
            windowCacheKey: "Window B"
        )

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 2)
        XCTAssertEqual(snapshot.bootstrapFlags, [true, false])
        XCTAssertEqual(snapshot.timeouts.count, 2)
        XCTAssertEqual(snapshot.timeouts[0], 11.0, accuracy: 0.0001)
        XCTAssertEqual(snapshot.timeouts[1], 3.0, accuracy: 0.0001)
    }

    func testInFlightCallsJoinSingleRunnerTask() async {
        let probe = RunnerProbe()
        await probe.enableBlocking()

        let coordinator = BrowserURLAppleScriptCoordinator(
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                await probe.waitIfBlockingEnabled()
                return BrowserURLAppleScriptResult(
                    output: "https://example.com",
                    completedWithoutTimeout: true
                )
            }
        )

        async let first = coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 777
        )

        await probe.waitForCallCount(atLeast: 1)

        async let second = coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 777
        )

        await probe.releaseBlocking()

        let firstResult = await first
        let secondResult = await second

        XCTAssertEqual(firstResult.output, "https://example.com")
        XCTAssertEqual(secondResult.output, "https://example.com")

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 1)
    }

    func testSyntaxErrorEntersCooldownAndSkipsImmediateRelaunch() async {
        let probe = RunnerProbe()
        let coordinator = BrowserURLAppleScriptCoordinator(
            syntaxBaseBackoffSeconds: 20.0,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(
                    completedWithoutTimeout: true,
                    scriptSyntaxError: true,
                    failureCode: -2741
                )
            }
        )

        let first = await coordinator.execute(
            source: "tell application id \"com.google.Chrome.app.fake\" to return \"\"",
            browserBundleID: "com.google.Chrome.app.fake",
            pid: 888,
            scriptLabel: "syntax-test-1"
        )
        XCTAssertTrue(first.scriptSyntaxError)
        XCTAssertEqual(first.failureCode, -2741)

        let second = await coordinator.execute(
            source: "tell application id \"com.google.Chrome.app.fake\" to return \"\"",
            browserBundleID: "com.google.Chrome.app.fake",
            pid: 888,
            scriptLabel: "syntax-test-2"
        )
        XCTAssertTrue(second.skippedByCooldown)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 1)
    }

    func testCacheTTLOverrideKeepsCachedResultBeyondDefaultTTL() async {
        let probe = RunnerProbe()
        let clock = TestClock()
        let coordinator = BrowserURLAppleScriptCoordinator(
            cacheTTLSeconds: 0.02,
            clock: { clock.read() },
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(
                    output: "https://example.com/ttl-test",
                    completedWithoutTimeout: true
                )
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/ttl-test\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 990,
            scriptLabel: "ttl-override-1",
            cacheTTLOverrideSeconds: 0.2
        )
        XCTAssertEqual(first.output, "https://example.com/ttl-test")
        XCTAssertFalse(first.returnedFromCache)

        clock.advance(by: 0.08)

        let second = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/ttl-test\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 990,
            scriptLabel: "ttl-override-2",
            cacheTTLOverrideSeconds: 0.2
        )
        XCTAssertEqual(second.output, "https://example.com/ttl-test")
        XCTAssertTrue(second.returnedFromCache)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 1)
    }

    func testCacheTTLOverrideSurvivesCleanupBeyondDefaultTTL() async {
        let probe = RunnerProbe()
        let clock = TestClock()
        let coordinator = BrowserURLAppleScriptCoordinator(
            cacheTTLSeconds: 0.02,
            clock: { clock.read() },
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(
                    output: "https://example.com/ttl-prune-test",
                    completedWithoutTimeout: true
                )
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/ttl-prune-test\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 1990,
            scriptLabel: "ttl-prune-1",
            cacheTTLOverrideSeconds: 0.2
        )
        XCTAssertEqual(first.output, "https://example.com/ttl-prune-test")
        XCTAssertFalse(first.returnedFromCache)

        clock.advance(by: 0.08)

        let second = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/ttl-prune-test\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 1990,
            scriptLabel: "ttl-prune-2",
            cacheTTLOverrideSeconds: 0.2
        )
        XCTAssertEqual(second.output, "https://example.com/ttl-prune-test")
        XCTAssertTrue(second.returnedFromCache)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 1)
    }

    func testWindowCacheKeySeparatesCacheEntriesForSameBundleAndPID() async {
        let probe = RunnerProbe()
        let coordinator = BrowserURLAppleScriptCoordinator(
            cacheTTLSeconds: 60.0,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(
                    output: "https://example.com/window-sensitive",
                    completedWithoutTimeout: true
                )
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/window-sensitive\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 991,
            windowCacheKey: "Window A",
            scriptLabel: "window-key-a"
        )
        XCTAssertEqual(first.output, "https://example.com/window-sensitive")
        XCTAssertFalse(first.returnedFromCache)

        let second = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/window-sensitive\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 991,
            windowCacheKey: "Window B",
            scriptLabel: "window-key-b"
        )
        XCTAssertEqual(second.output, "https://example.com/window-sensitive")
        XCTAssertFalse(second.returnedFromCache)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 2)
    }

    func testExpiredCacheEntryRerunsAfterTTL() async {
        let probe = RunnerProbe()
        let coordinator = BrowserURLAppleScriptCoordinator(
            cacheTTLSeconds: 0.02,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return BrowserURLAppleScriptResult(
                    output: "https://example.com/ttl-expiry",
                    completedWithoutTimeout: true
                )
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/ttl-expiry\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 1001
        )
        XCTAssertFalse(first.returnedFromCache)

        try? await Task.sleep(for: .milliseconds(40), clock: .continuous)

        let second = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/ttl-expiry\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 1001
        )
        XCTAssertFalse(second.returnedFromCache)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 2)
    }

    func testExpiredCooldownAllowsRetry() async {
        let probe = RunnerProbe()
        actor TimeoutState {
            private var attempt = 0

            func nextResult() -> BrowserURLAppleScriptResult {
                attempt += 1
                if attempt == 1 {
                    return BrowserURLAppleScriptResult(didTimeOut: true)
                }
                return BrowserURLAppleScriptResult(
                    output: "https://example.com/retry",
                    completedWithoutTimeout: true
                )
            }
        }
        let state = TimeoutState()
        let coordinator = BrowserURLAppleScriptCoordinator(
            timeoutBaseBackoffSeconds: 0.02,
            runner: { _, _, _, timeoutSeconds, isBootstrapTimeout, _ in
                await probe.recordCall(timeoutSeconds: timeoutSeconds, isBootstrapTimeout: isBootstrapTimeout)
                return await state.nextResult()
            }
        )

        let first = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/retry\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 2001
        )
        XCTAssertTrue(first.didTimeOut)

        let immediateRetry = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/retry\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 2001
        )
        XCTAssertTrue(immediateRetry.skippedByCooldown)

        try? await Task.sleep(for: .milliseconds(40), clock: .continuous)

        let retried = await coordinator.execute(
            source: "tell application \"Arc\" to return \"https://example.com/retry\"",
            browserBundleID: "company.thebrowser.Browser",
            pid: 2001
        )
        XCTAssertEqual(retried.output, "https://example.com/retry")
        XCTAssertFalse(retried.skippedByCooldown)

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.callCount, 2)
    }

    func testIsBrowserRecognizesChromiumAppShims() {
        XCTAssertTrue(BrowserURLExtractor.isBrowser("com.google.Chrome.app.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("com.microsoft.edgemac.app.bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("com.brave.Browser.app.cccccccccccccccccccccccccccccccc"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("org.chromium.Chromium.app.dddddddddddddddddddddddddddddddd"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("ai.perplexity.comet.app.eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("company.thebrowser.dia.app.ffffffffffffffffffffffffffffffff"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("com.sigmaos.sigmaos.macos.app.gggggggggggggggggggggggggggggggg"))
    }

    func testIsBrowserRecognizesDiaBundleIDs() {
        XCTAssertTrue(BrowserURLExtractor.isBrowser("company.thebrowser.dia"))
    }

    func testIsBrowserRecognizesInstalledCometSigmaOSAndFirefoxBundleIDs() {
        XCTAssertTrue(BrowserURLExtractor.isBrowser("ai.perplexity.comet"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("com.sigmaos.sigmaos.macos"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("org.mozilla.firefox"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("org.mozilla.firefoxbeta"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("org.mozilla.firefoxdeveloperedition"))
        XCTAssertTrue(BrowserURLExtractor.isBrowser("org.mozilla.nightly"))
    }

    func testGetURLReturnsNilForFirefoxFamily() async {
        let firefoxBundleIDs = [
            "org.mozilla.firefox",
            "org.mozilla.firefoxbeta",
            "org.mozilla.firefoxdeveloperedition",
            "org.mozilla.nightly",
        ]

        for bundleID in firefoxBundleIDs {
            let url = await BrowserURLExtractor.getURL(bundleID: bundleID, pid: 0, windowCacheKey: "Firefox")
            XCTAssertNil(url, "Expected URL extraction to be disabled for \(bundleID)")
        }
    }

    func testIsBrowserRejectsSafariWebApps() {
        XCTAssertFalse(BrowserURLExtractor.isBrowser("com.apple.Safari.WebApp.0E0342B7-F35F-420B-951B-F2CDB1400D12"))
    }

    func testIsBrowserRejectsNonBrowserBundleID() {
        XCTAssertFalse(BrowserURLExtractor.isBrowser("com.example.notabrowser"))
        XCTAssertFalse(BrowserURLExtractor.isBrowser("com.google.Chromeapp.fake"))
    }

    func testNormalizedAXURLValueAcceptsStringAndURLInstances() {
        XCTAssertEqual(
            BrowserURLExtractor.normalizedAXURLValue(from: "  https://example.com/string  "),
            "https://example.com/string"
        )
        XCTAssertEqual(
            BrowserURLExtractor.normalizedAXURLValue(from: URL(string: "https://example.com/url")!),
            "https://example.com/url"
        )
        XCTAssertEqual(
            BrowserURLExtractor.normalizedAXURLValue(from: NSURL(string: "https://example.com/nsurl")!),
            "https://example.com/nsurl"
        )
    }

    func testNormalizedAXURLValueRejectsEmptyAndUnsupportedValues() {
        XCTAssertNil(BrowserURLExtractor.normalizedAXURLValue(from: "   "))
        XCTAssertNil(BrowserURLExtractor.normalizedAXURLValue(from: 42))
    }

    func testSanitizedBrowserURLCandidateRejectsChromiumInternalPages() {
        XCTAssertNil(
            BrowserURLExtractor.sanitizedBrowserURLCandidate(
                "chrome-extension://mpognobbkildjkofajifpdfhcoklimli/window.html",
                for: "com.vivaldi.Vivaldi"
            )
        )
        XCTAssertNil(
            BrowserURLExtractor.sanitizedBrowserURLCandidate(
                "chrome://settings",
                for: "com.google.Chrome"
            )
        )
        XCTAssertNil(
            BrowserURLExtractor.sanitizedBrowserURLCandidate(
                "vivaldi://settings",
                for: "com.vivaldi.Vivaldi"
            )
        )
        XCTAssertEqual(
            BrowserURLExtractor.sanitizedBrowserURLCandidate(
                "https://www.youtube.com/watch?v=abc123",
                for: "com.vivaldi.Vivaldi"
            ),
            "https://www.youtube.com/watch?v=abc123"
        )
    }

    func testNormalizedWindowTitleForWindowMatchCollapsesWhitespace() {
        XCTAssertEqual(
            BrowserURLExtractor.normalizedWindowTitleForWindowMatch("  Meet   -   abc-defg-hij \n "),
            "Meet - abc-defg-hij"
        )
        XCTAssertNil(BrowserURLExtractor.normalizedWindowTitleForWindowMatch("   "))
    }

    func testChromiumWindowTitleMatchesRequestedWindowAllowsBrowserSuffixForm() {
        XCTAssertTrue(
            BrowserURLExtractor.chromiumWindowTitleMatchesRequestedWindow(
                windowTitle: "Daily Standup",
                requestedWindowCacheKey: "Google Meet - Daily Standup"
            )
        )
        XCTAssertTrue(
            BrowserURLExtractor.chromiumWindowTitleMatchesRequestedWindow(
                windowTitle: "Meet - abc-defg-hij",
                requestedWindowCacheKey: "Meet - abc-defg-hij"
            )
        )
        XCTAssertFalse(
            BrowserURLExtractor.chromiumWindowTitleMatchesRequestedWindow(
                windowTitle: "Meet - abc-defg-hij",
                requestedWindowCacheKey: "Meet - xyz-qrst-uvw"
            )
        )
    }
}
