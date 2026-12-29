import XCTest
import SwiftUI
import App
import Shared
@testable import Retrace

/// The Semantic Search settings model, driven the way the card and Reset to Defaults drive it, against a
/// stand-in for the app whose downloads finish, fail or get cancelled when the test says so.
@MainActor
final class SemanticSearchSettingsModelTests: XCTestCase {
    private typealias Model = AppCoordinator.SemanticModel

    func testRerankerToggleRequiresSemanticSearchAndPreparedRuntime() async {
        let backend = StubBackend(enabled: true)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.setRerankEnabled(true)
        XCTAssertFalse(backend.isSemanticRerankEnabled)
        backend.hasReranker = true
        await model.refresh()
        model.setRerankEnabled(true)
        XCTAssertTrue(model.isRerankEnabled)
        XCTAssertTrue(backend.isSemanticRerankEnabled)
        model.setRerankEnabled(false)
        XCTAssertFalse(backend.isSemanticRerankEnabled)
    }

    func testSmarterSearchRequiresConfirmationBeforeDownloading() async throws {
        let backend = StubBackend()
        let suite = "test.smarter-search.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.requestActivation()
        XCTAssertTrue(model.isConfirmingActivation)
        XCTAssertFalse(model.isEnabled)
        XCTAssertTrue(backend.downloadsStarted.isEmpty)
        model.closeConfirmation()
        XCTAssertFalse(model.isConfirmingActivation)
        XCTAssertTrue(model.shouldShowAnnouncement, "Closing the sheet must leave the banner visible")
        XCTAssertTrue(backend.downloadsStarted.isEmpty)
        let restored = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        XCTAssertTrue(restored.shouldShowAnnouncement, "Closing the sheet must not persist a banner dismissal")
        restored.requestActivation()
        XCTAssertTrue(restored.isConfirmingActivation, "Settings can always offer activation again")
        restored.closeConfirmation()
        restored.dismissAnnouncementFromBanner()
        XCTAssertFalse(restored.shouldShowAnnouncement, "Only the banner’s own X dismisses the announcement")
        let dismissed = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        XCTAssertFalse(dismissed.shouldShowAnnouncement)
    }

    func testDetailedStorageIsLazyAndCannotReplaceActivationCapacity() async throws {
        let backend = StubBackend()
        let suite = "test.storage-details.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.requestActivation()
        try await waitUntil { model.estimate != nil }
        XCTAssertEqual(backend.storageDetailReads, 0)
        let activationEstimate = model.estimate
        backend.freeBytes = 0
        await model.loadStorageDetails()
        XCTAssertEqual(backend.storageDetailReads, 1)
        XCTAssertEqual(model.estimate, activationEstimate)
        XCTAssertNotNil(model.storageDetails)
        XCTAssertTrue(model.estimate?.hasCapacity == true)
        XCTAssertFalse(model.storageDetails?.hasCapacity == true)
        await model.loadStorageDetails()
        XCTAssertEqual(backend.storageDetailReads, 1, "Reopening details reuses the result")
        model.closeConfirmation()
        model.requestActivation()
        XCTAssertNil(model.storageDetails, "A new confirmation must not reuse old details")
        model.closeConfirmation()
    }

    func testStorageDetailsFailureDoesNotDisableActivation() async throws {
        let backend = StubBackend()
        backend.failStorageDetails = true
        let suite = "test.storage-details-failure.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.requestActivation()
        try await waitUntil { model.estimate != nil }
        await model.loadStorageDetails()
        XCTAssertNotNil(model.storageDetailsError)
        XCTAssertNil(model.estimateError)
        XCTAssertFalse(model.isEstimating)
        XCTAssertTrue(model.estimate?.hasCapacity == true)
        backend.failStorageDetails = false
        await model.loadStorageDetails()
        XCTAssertNil(model.storageDetailsError)
        XCTAssertNotNil(model.storageDetails)
        model.closeConfirmation()
    }

    func testSmarterSearchPauseDoesNotDisableSearch() {
        let backend = StubBackend(enabled: true)
        let suite = "test.smarter-search.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.setPreparationPaused(true)
        XCTAssertTrue(backend.isSemanticSearchEnabled)
        XCTAssertTrue(defaults.bool(forKey: SmarterSearchSettings.pausedKey))
        model.setPreparationPaused(false)
        XCTAssertFalse(defaults.bool(forKey: SmarterSearchSettings.pausedKey))
    }

    func testActivationPreparesBothEmbeddingsAndEnablesAvailableReranker() async throws {
        let backend = StubBackend()
        backend.hasReranker = true
        let suite = "test.smarter-activation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.requestActivation()
        try await waitUntil { model.estimate != nil }
        model.confirmActivation()
        try await waitUntil { model.downloading == .text }
        backend.finishDownload(of: .text)
        try await waitUntil { model.downloading == .imageEncoder }
        XCTAssertEqual(model.modelDownloadState(.text), .complete, "Verified text download must remain complete while the next model downloads")
        XCTAssertEqual(model.modelDownloadState(.imageEncoder), .downloading)
        backend.finishDownload(of: .imageEncoder)
        try await waitUntil { model.isRerankEnabled }
        XCTAssertTrue(backend.isSemanticSearchEnabled)
        XCTAssertTrue(backend.isSemanticImagesEnabled)
        XCTAssertFalse(model.shouldShowAnnouncement)
        XCTAssertFalse(defaults.bool(forKey: SmarterSearchSettings.preparingKey))
    }

    func testVerifiedModelCompletionSurvivesPowerPauseAndModelReload() async {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.status = SemanticIndexStatus(state: .paused, embeddedFrames: 0, indexedFrames: 100)
        let suite = "test.smarter-progress.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        await model.refresh()
        XCTAssertEqual(model.modelDownloadState(.text), .complete)
        XCTAssertEqual(model.modelDownloadState(.imageEncoder), .paused)
        XCTAssertEqual(model.dashboardPreparationHint, "Paused")
        XCTAssertTrue(model.shouldShowProgressCard)
        let reopened = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        await reopened.refresh()
        XCTAssertEqual(reopened.modelDownloadState(.text), .complete)
        XCTAssertEqual(reopened.modelDownloadState(.imageEncoder), .paused)
    }

    func testAppliedPowerSettingsRefreshPausedMonitorImmediately() async throws {
        let backend = StubBackend(enabled: true, downloaded: [.text, .imageEncoder])
        backend.status = SemanticIndexStatus(state: .paused, embeddedFrames: 0, indexedFrames: 100)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.cardDidAppear()
        defer { model.cardDidDisappear() }
        try await waitUntil { model.status?.state == .paused }
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 1, indexedFrames: 100)
        NotificationCenter.default.post(name: OCRPowerSettingsNotification.didApply, object: nil)
        try await waitUntil { model.status?.embeddedFrames == 1 }
        XCTAssertEqual(model.dashboardPreparationHint, "Preparing history")
    }

    func testDashboardHintTracksIndexingAndClearsWhenReady() async {
        let backend = StubBackend(enabled: true, downloaded: [.text, .imageEncoder])
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 10, indexedFrames: 100)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        await model.refresh()
        XCTAssertEqual(model.dashboardPreparationHint, "Preparing history")
        backend.status = SemanticIndexStatus(state: .upToDate, embeddedFrames: 100, indexedFrames: 100)
        await model.refresh()
        XCTAssertNil(model.dashboardPreparationHint)
        XCTAssertTrue(model.shouldShowProgressCard, "Completed model steps remain available in System Monitor")
    }

    func testInsufficientStorageCannotStartActivation() async throws {
        let backend = StubBackend()
        backend.freeBytes = 0
        let suite = "test.smarter-capacity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.requestActivation()
        try await waitUntil { model.estimate != nil }
        model.confirmActivation()
        XCTAssertTrue(model.isConfirmingActivation)
        XCTAssertFalse(model.isEnabled)
        XCTAssertTrue(backend.downloadsStarted.isEmpty)
    }

    func testPausedUpgradeSurvivesRelaunchWithoutRestartingDownloads() async throws {
        let backend = StubBackend(enabled: true, downloaded: [.text, .imageEncoder])
        let suite = "test.upgrade.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SmarterSearchSettings.pausedKey)
        backend.status = SemanticIndexStatus(state: .paused, embeddedFrames: 12, indexedFrames: 12)
        let restored = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        await restored.refresh()
        XCTAssertEqual(restored.preparationTitle, "Paused")
        XCTAssertNil(restored.downloading)
        XCTAssertTrue(backend.isSemanticSearchEnabled)
        restored.setPreparationPaused(false)
        backend.status = SemanticIndexStatus(state: .upToDate, embeddedFrames: 12, indexedFrames: 12)
        await restored.refresh()
        XCTAssertEqual(restored.preparationTitle, "Up to date")
        XCTAssertNil(restored.downloading)
        XCTAssertFalse(defaults.bool(forKey: SmarterSearchSettings.preparingKey))
    }

    func testPausedSetupRetainsItsRequestedStateAcrossRefreshAndResume() async throws {
        let backend = StubBackend()
        backend.hasReranker = true
        let suite = "test.smarter-pause.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SmarterSearchSettings.acceptedKey)
        defaults.set(true, forKey: SmarterSearchSettings.preparingKey)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        try await waitUntil { model.downloading == .text }
        model.setPreparationPaused(true)
        await model.refresh()
        XCTAssertTrue(model.isEnabled, "Paused setup keeps the requested setting visible")
        XCTAssertFalse(backend.isSemanticSearchEnabled, "Effective search waits for verified models")
        model.setPreparationPaused(false)
        try await waitUntil { model.downloading == .text }
        backend.finishDownload(of: .text)
        try await waitUntil { model.downloading == .imageEncoder }
        backend.finishDownload(of: .imageEncoder)
        try await waitUntil { model.isRerankEnabled }
    }

    /// Opt-in native component preview. Never initializes production services or records the screen.
    func testInteractiveSmarterSearchPreview() async throws {
        guard ProcessInfo.processInfo.environment["RETRACE_SMARTER_SEARCH_VISUAL"] == "1",
              let marker = ProcessInfo.processInfo.environment["RETRACE_SMARTER_SEARCH_VISUAL_DONE"] else {
            throw XCTSkip("Opt-in native preview")
        }
        let backend = StubBackend(downloaded: [.text, .imageEncoder])
        backend.hasReranker = true
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 640, images: 240)
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 640, embeddedImages: 240, indexedFrames: 1000,
            imagesEnabled: true)
        let defaults = UserDefaults(suiteName: "test.smarter-preview.\(UUID().uuidString)")!
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 850, height: 760),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Retrace Smarter Search Preview"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView:
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Isolated component preview · sample history").font(.caption)
                    if model.shouldShowAnnouncement { SmarterSearchAnnouncement(model: model) }
                    SemanticSearchSettingsCard(model: model)
                    SmarterSearchMonitorCard(model: model)
                }.padding(24)
            }.frame(minWidth: 650, minHeight: 600).background(Color.retraceBackground))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let deadline = Date().addingTimeInterval(600)
        while !FileManager.default.fileExists(atPath: marker), Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker), "Native preview must be acknowledged after verification")
    }

    // MARK: - A download outlives the card

    func testADownloadStartedFromACardThatIsGoneStillTurnsTheSettingOn() async throws {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.cardDidAppear()

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        XCTAssertTrue(model.isEnabled, "the switch shows what was asked for while the model downloads")
        XCTAssertFalse(backend.isSemanticSearchEnabled, "nothing is turned on before the model is there")

        // The Settings tab is switched: the card is gone
        model.cardDidDisappear()
        backend.reportProgress(0.5, of: .text)
        try await waitUntil { model.downloadProgress == 0.5 }
        backend.finishDownload(of: .text)
        try await waitUntil { backend.isSemanticSearchEnabled }

        try await waitUntil { model.downloading == nil }
        XCTAssertTrue(model.isEnabled)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(backend.recordedToggles, ["on"])
    }

    func testEveryCardOfACoordinatorObservesTheSameModel() {
        let coordinator = AppCoordinator()
        let other = AppCoordinator()

        let advancedTabCard = SemanticSearchSettingsModel.shared(for: coordinator, defaults: isolatedDefaults)
        let settingsSearchCard = SemanticSearchSettingsModel.shared(for: coordinator)

        XCTAssertTrue(advancedTabCard === settingsSearchCard)
        XCTAssertFalse(advancedTabCard === SemanticSearchSettingsModel.shared(for: other, defaults: isolatedDefaults))
    }

    func testFlippingTheSwitchAgainWhileDownloadingDoesNotStartASecondDownload() async throws {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        // The same switch in the other card
        model.setEnabled(true)
        backend.finishDownload(of: .text)
        try await waitUntil { backend.isSemanticSearchEnabled }

        XCTAssertEqual(backend.downloadsStarted, [.text])
        XCTAssertEqual(backend.recordedToggles, ["on"])
    }

    func testAModelAlreadyOnDiskTurnsTheSettingOnWithoutADownload() async throws {
        let backend = StubBackend(downloaded: [.text])
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { backend.isSemanticSearchEnabled }

        XCTAssertEqual(backend.downloadsStarted, [])
        XCTAssertNil(model.downloading)
    }

    func testScreenshotsSwitchedOnDuringTheTextDownloadWaitsItsTurn() async throws {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        model.setImagesEnabled(true)
        XCTAssertTrue(model.isImagesEnabled)
        XCTAssertNil(model.errorMessage)

        backend.finishDownload(of: .text)
        try await waitUntil { model.downloading == .imageEncoder }
        XCTAssertTrue(backend.isSemanticSearchEnabled)
        XCTAssertFalse(backend.isSemanticImagesEnabled)

        backend.finishDownload(of: .imageEncoder)
        try await waitUntil { backend.isSemanticImagesEnabled }

        XCTAssertEqual(backend.downloadsStarted, [.text, .imageEncoder])
        XCTAssertEqual(backend.recordedToggles, ["on", "images_on"])
    }

    // MARK: - Stopping

    func testSwitchingOffWhileDownloadingStopsTheDownloadAndIsNotAnError() async throws {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        model.setEnabled(false)

        XCTAssertFalse(model.isEnabled)
        XCTAssertNil(model.downloading)
        try await waitUntil { backend.downloadsCancelled == [.text] }
        try await settle()

        XCTAssertNil(model.errorMessage, "stopping a download is not a failure")
        XCTAssertFalse(model.isEnabled)
        XCTAssertFalse(backend.isSemanticSearchEnabled)
        XCTAssertEqual(backend.recordedToggles, [], "it was never on, so nothing was turned off")
    }

    func testSwitchingBackOnRightAfterStoppingDownloadsAgain() async throws {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        model.setEnabled(false)
        model.setEnabled(true)
        try await waitUntil { backend.downloadsStarted == [.text, .text] && model.downloading == .text }
        backend.finishDownload(of: .text)
        try await waitUntil { backend.isSemanticSearchEnabled }

        XCTAssertTrue(model.isEnabled)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(backend.downloadsCancelled, [.text])
    }

    func testResetWhileDownloadingTurnsNothingOnEvenIfTheDownloadFinishes() async throws {
        // A download that can't be stopped any more and completes after the reset
        let backend = StubBackend(downloadsStopWhenCancelled: false)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        model.setImagesEnabled(true)
        model.resetToDefaults()
        backend.finishDownload(of: .text)
        try await waitUntil { backend.downloadsRunning == 0 }
        try await settle()

        XCTAssertFalse(model.isEnabled)
        XCTAssertFalse(model.isImagesEnabled)
        XCTAssertNil(model.downloading)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(backend.isSemanticSearchEnabled)
        XCTAssertFalse(backend.isSemanticImagesEnabled)
        XCTAssertEqual(backend.downloadsStarted, [.text], "the image encoder that was waiting is not fetched")
        XCTAssertEqual(backend.recordedToggles, [])
    }

    func testResetTurnsOffOnlyWhatWasOn() {
        let neverOn = StubBackend()
        SemanticSearchSettingsModel(backend: neverOn, defaults: isolatedDefaults).resetToDefaults()
        XCTAssertEqual(neverOn.recordedToggles, [])

        let textOnly = StubBackend(enabled: true)
        let textOnlyModel = SemanticSearchSettingsModel(backend: textOnly, defaults: isolatedDefaults)
        textOnlyModel.resetToDefaults()
        XCTAssertEqual(textOnly.recordedToggles, ["off"])
        XCTAssertFalse(textOnlyModel.isEnabled)

        let both = StubBackend(enabled: true, imagesEnabled: true)
        let bothModel = SemanticSearchSettingsModel(backend: both, defaults: isolatedDefaults)
        bothModel.resetToDefaults()
        XCTAssertEqual(both.recordedToggles, ["images_off", "off"])
        XCTAssertFalse(bothModel.isImagesEnabled)
    }

    func testAFailedDownloadPutsTheSwitchBackAndSaysWhy() async throws {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        model.setEnabled(true)
        try await waitUntil { model.downloading == .text }
        backend.failDownload(of: .text, with: URLError(.notConnectedToInternet))
        try await waitUntil { model.errorMessage != nil }

        XCTAssertFalse(model.isEnabled)
        XCTAssertNil(model.downloading)
        XCTAssertFalse(backend.isSemanticSearchEnabled)
        XCTAssertEqual(backend.recordedToggles, [])
    }

    // MARK: - A build without the helper

    func testWithoutTheHelperNothingCanBeTurnedOnAndTheCardSaysSoPlainly() async throws {
        let backend = StubBackend(hasHelper: false)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        XCTAssertFalse(model.canChangeSwitches, "the switches wait until the build has been checked")

        await model.refresh()

        XCTAssertFalse(model.canChangeSwitches)
        XCTAssertEqual(model.statusText, "Not available in this build.")

        model.setEnabled(true)
        try await settle()
        XCTAssertFalse(model.isEnabled)
        XCTAssertEqual(backend.downloadsStarted, [])
    }

    func testConcurrentRefreshesShareOneBackendRead() async {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.statusReadDelay = .milliseconds(50)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        async let first: Void = model.refresh()
        async let second: Void = model.refresh()
        _ = await (first, second)
        XCTAssertEqual(backend.statusReads, 1)
    }

    func testSettingsChangeDuringSharedReadGetsAFreshSnapshot() async throws {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.statusReadDelay = .milliseconds(50)
        backend.status = SemanticIndexStatus(state: .paused, embeddedFrames: 0, indexedFrames: 100)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        let read = Task { await model.refresh() }
        try await waitUntil { backend.statusReads == 1 }
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 64, indexedFrames: 100)
        NotificationCenter.default.post(name: OCRPowerSettingsNotification.didApply, object: nil)
        await read.value
        XCTAssertEqual(model.status?.state, .indexing)
        XCTAssertEqual(backend.statusReads, 2, "A settings change must not be lost by joining an older read")
    }

    func testPausedMonitorLoadsSavedImagesOnEveryOpen() async {
        let backend = StubBackend(enabled: true, downloaded: [.text, .imageEncoder])
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 500, images: 120)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.setPreparationPaused(true)
        let minute = Date(timeIntervalSince1970: 6000)
        backend.savedImages = [70: 20, 71: 8, 99: 3, 100: 2]
        model.systemMonitorDidAppear()
        await model.refreshForSystemMonitor(date: minute)
        XCTAssertEqual(model.recentCompletions.first, 8)
        XCTAssertEqual(model.recentCompletions.reduce(0, +), 13)
        model.systemMonitorDidDisappear()
        backend.savedImages[100] = 9
        model.systemMonitorDidAppear()
        await model.refreshForSystemMonitor(date: minute.addingTimeInterval(60))
        XCTAssertEqual(Array(model.recentCompletions.suffix(3)), [3, 9, 0])
        XCTAssertEqual(model.recentCompletions.reduce(0, +), 12)
        model.systemMonitorDidDisappear()
    }

    func testActivityAdvancesDuringSlowCoverageRead() async throws {
        let backend = StubBackend(enabled: true, downloaded: [.text, .imageEncoder])
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.systemMonitorDidAppear()
        defer { model.systemMonitorDidDisappear() }
        let entered = expectation(description: "coverage read started")
        let gate = AsyncStream<Void>.makeStream()
        backend.coverageDelay = {
            entered.fulfill()
            for await _ in gate.stream { break }
        }
        let coverage = Task { await model.refreshMonitorCoverage() }
        await fulfillment(of: [entered], timeout: 2)
        let minute = Date(timeIntervalSince1970: 6000)
        let now = ContinuousClock.now
        backend.savedImages = [100: 8]
        await model.refreshMonitorActivity(now: now, date: minute)
        backend.savedImages = [100: 16]
        await model.refreshMonitorActivity(now: now + .seconds(1), date: minute)
        XCTAssertEqual(model.recentCompletions.last, 16)
        XCTAssertNil(model.coverage)
        gate.continuation.finish()
        await coverage.value
        XCTAssertNotNil(model.coverage)
    }

    func testMonitorDrivesPollingAndSamplesOnlyItsOwnTicks() async throws {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.previewCoverage = SemanticCoverage(total: 100)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.systemMonitorDidAppear()
        model.cardDidAppear()
        defer {
            model.cardDidDisappear()
            model.systemMonitorDidDisappear()
        }
        try await settle()
        XCTAssertEqual(backend.statusReads, 0, "No second polling loop while System Monitor drives refresh")
        let now = ContinuousClock.now
        await model.refreshForSystemMonitor(now: now)
        await model.refreshForSystemMonitor(now: now + .milliseconds(100))
        XCTAssertEqual(backend.statusReads, 1, "Monitor windows share one refresh interval")
        backend.previewCoverage = SemanticCoverage(total: 100, text: 64)
        await model.refresh()
        XCTAssertEqual(model.recentCompletions.reduce(0, +), 0, "An incidental UI refresh must not add completions")
        let date = Date(timeIntervalSince1970: 6000)
        await model.refreshForSystemMonitor(now: now + .seconds(1), date: date)
        XCTAssertEqual(model.recentCompletions.last, 0, "Text saves must not count as image activity")
        backend.savedImages = [100: 8]
        await model.refreshForSystemMonitor(now: now + .seconds(2), date: date)
        XCTAssertEqual(model.recentCompletions.last, 8)
    }

    func testMonitorAccumulatesMinuteBucketsAndRollsHistory() async {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.previewCoverage = SemanticCoverage(total: 1000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.systemMonitorDidAppear()
        defer { model.systemMonitorDidDisappear() }
        let clock = ContinuousClock.now
        let minute = Date(timeIntervalSince1970: 6000)
        await model.refreshForSystemMonitor(now: clock, date: minute)
        backend.savedImages = [100: 64]
        await model.refreshForSystemMonitor(now: clock + .seconds(1), date: minute.addingTimeInterval(1))
        backend.savedImages = [100: 128]
        await model.refreshForSystemMonitor(now: clock + .seconds(2), date: minute.addingTimeInterval(59))
        XCTAssertEqual(model.recentCompletions.count, 30)
        XCTAssertEqual(model.completionHistory.map(\.count), model.recentCompletions)
        XCTAssertEqual(model.completionHistory.last?.minute, minute)
        XCTAssertEqual(model.recentCompletions.last, 128, "Updates accumulate in the current minute")
        backend.savedImages = [100: 128, 101: 64]
        await model.refreshForSystemMonitor(now: clock + .seconds(3), date: minute.addingTimeInterval(60))
        XCTAssertEqual(Array(model.recentCompletions.suffix(2)), [128, 64])
        XCTAssertEqual(model.completionHistory.last?.minute, minute.addingTimeInterval(60))
        await model.refreshForSystemMonitor(now: clock + .seconds(4), date: minute.addingTimeInterval(180))
        XCTAssertEqual(Array(model.recentCompletions.suffix(4)), [128, 64, 0, 0])
        await model.refreshForSystemMonitor(now: clock + .seconds(5), date: minute.addingTimeInterval(31 * 60))
        XCTAssertEqual(model.recentCompletions, Array(repeating: 0, count: 30))
    }

    func testHistoryEstimatesUseIndependentHistoricalRatesAndResetAfterPause() async {
        let backend = StubBackend(enabled: true, imagesEnabled: true, downloaded: [.text, .imageEncoder])
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 0, indexedFrames: 1000)
        backend.previewCoverage = SemanticCoverage(total: 2000, historicalTotal: 1000, historicalText: 0, historicalImages: 0)
        let defaults = isolatedDefaults
        defaults.set(false, forKey: "ocrEnabled")
        let model = SemanticSearchSettingsModel(backend: backend, defaults: defaults)
        model.systemMonitorDidAppear()
        defer { model.systemMonitorDidDisappear() }
        let clock = ContinuousClock.now
        await model.refreshForSystemMonitor(now: clock)
        XCTAssertEqual(model.textHistoryEstimate, "Estimating…")
        XCTAssertEqual(model.imageHistoryEstimate, "Estimating…")
        backend.previewCoverage = SemanticCoverage(total: 2000, text: 900, images: 500,
            historicalTotal: 1000, historicalText: 100, historicalImages: 50)
        await model.refreshForSystemMonitor(now: clock + .seconds(60))
        XCTAssertEqual(model.textHistoryEstimate, "About 9 min left")
        XCTAssertEqual(model.imageHistoryEstimate, "About 19 min left")
        backend.status = SemanticIndexStatus(state: .paused, embeddedFrames: 900, indexedFrames: 2000)
        await model.refreshForSystemMonitor(now: clock + .seconds(61))
        XCTAssertEqual(model.textHistoryEstimate, "Paused")
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 900, indexedFrames: 2000)
        await model.refreshForSystemMonitor(now: clock + .seconds(62))
        XCTAssertEqual(model.textHistoryEstimate, "Estimating…")
    }

    func testHistoryEstimatesSurviveChangingTotalsAndIndependentCountResets() async {
        let backend = StubBackend(enabled: true, imagesEnabled: true, downloaded: [.text, .imageEncoder])
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 0, indexedFrames: 1000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.systemMonitorDidAppear()
        defer { model.systemMonitorDidDisappear() }
        let clock = ContinuousClock.now
        for step in 0...6 {
            backend.previewCoverage = SemanticCoverage(total: 2000, historicalTotal: 994 + step,
                historicalText: 950 - step, historicalImages: step * 10)
            await model.refreshForSystemMonitor(now: clock + .seconds(step * 10))
        }
        XCTAssertEqual(model.imageHistoryEstimate, "About 16 min left")
        backend.previewCoverage = SemanticCoverage(total: 2000, historicalTotal: 1000,
            historicalText: 944, historicalImages: 60)
        await model.refreshForSystemMonitor(now: clock + .seconds(120))
        XCTAssertEqual(model.textHistoryEstimate, "No recent progress")
        await model.refreshForSystemMonitor(now: clock + .seconds(181))
        XCTAssertEqual(model.imageHistoryEstimate, "No recent progress")
    }

    func testHistoryEstimatesDropStalledResetAndUnavailableRates() async {
        let backend = StubBackend(enabled: true, imagesEnabled: true, downloaded: [.text])
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 0, indexedFrames: 1000)
        backend.previewCoverage = SemanticCoverage(total: 1000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.systemMonitorDidAppear()
        defer { model.systemMonitorDidDisappear() }
        let clock = ContinuousClock.now
        await model.refreshForSystemMonitor(now: clock)
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 100)
        await model.refreshForSystemMonitor(now: clock + .seconds(60))
        XCTAssertEqual(model.textHistoryEstimate, "About 9 min left")
        XCTAssertEqual(model.imageHistoryEstimate, "Waiting for text history")
        await model.refreshForSystemMonitor(now: clock + .seconds(181))
        XCTAssertEqual(model.textHistoryEstimate, "Updates too far apart to estimate")
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 10)
        await model.refreshForSystemMonitor(now: clock + .seconds(182))
        XCTAssertEqual(model.textHistoryEstimate, "History count changed")
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 1000, images: 1000)
        await model.refreshForSystemMonitor(now: clock + .seconds(183))
        XCTAssertEqual(model.textHistoryEstimate, "Complete")
        backend.previewCoverage = SemanticCoverage(total: 0)
        await model.refreshForSystemMonitor(now: clock + .seconds(184))
        XCTAssertEqual(model.textHistoryEstimate, "No history yet")
    }

    func testFailedCoverageReadCannotTimestampOldCountsAsFreshProgress() async {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 0, indexedFrames: 1000)
        backend.previewCoverage = SemanticCoverage(total: 1000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.systemMonitorDidAppear()
        defer { model.systemMonitorDidDisappear() }
        let clock = ContinuousClock.now
        await model.refreshForSystemMonitor(now: clock)
        backend.failCoverageRead = true
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 100)
        await model.refreshForSystemMonitor(now: clock + .seconds(60))
        XCTAssertEqual(model.textHistoryEstimate, "Waiting for updated counts")
        backend.failCoverageRead = false
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 110)
        await model.refreshForSystemMonitor(now: clock + .seconds(61))
        XCTAssertEqual(model.textHistoryEstimate, "Estimating…")
        backend.previewCoverage = SemanticCoverage(total: 1000, text: 120)
        await model.refreshForSystemMonitor(now: clock + .seconds(76))
        XCTAssertEqual(model.textHistoryEstimate, "About 22 min left", "Only progress observed after recovery contributes to the rate")
    }

    // MARK: - How often status is read

    func testFramesAreNotCountedAgainWhileOffWithNothingIndexed() async {
        let backend = StubBackend()
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        await model.refresh()
        XCTAssertEqual(backend.statusReads, 1, "the first look has to count")
        await model.refresh()
        await model.refresh()

        XCTAssertEqual(backend.statusReads, 1)
        XCTAssertEqual(model.pollInterval, .seconds(15))
    }

    func testAnIndexKeptWhileOffIsStillCountedButSeldom() async {
        let backend = StubBackend()
        backend.status = SemanticIndexStatus(state: .off, embeddedFrames: 1_200, indexedFrames: 5_000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        await model.refresh()
        await model.refresh()

        XCTAssertEqual(backend.statusReads, 2)
        XCTAssertEqual(model.pollInterval, .seconds(15))
        XCTAssertEqual(model.statusText, "Off. \(1_200.formatted()) frames are indexed and kept.")
    }

    func testStatusIsReadOftenOnlyWhileIndexingOrDownloading() async throws {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.status = SemanticIndexStatus(state: .indexing, embeddedFrames: 10, indexedFrames: 5_000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)

        await model.refresh()
        XCTAssertEqual(model.pollInterval, .seconds(2))

        backend.status = SemanticIndexStatus(state: .upToDate, embeddedFrames: 5_000, indexedFrames: 5_000)
        await model.refresh()
        XCTAssertEqual(model.pollInterval, .seconds(15))

        model.setImagesEnabled(true)
        try await waitUntil { model.downloading == .imageEncoder }
        XCTAssertEqual(model.pollInterval, .seconds(2))
        model.setImagesEnabled(false)
    }

    // MARK: - Removing the index

    func testHiddenOnlyIndexCanStillBeRemoved() async {
        let backend = StubBackend()
        backend.retainedIndex = true
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        await model.refresh()
        XCTAssertTrue(model.hasIndex)
        XCTAssertTrue(model.removeIndexConfirmation.contains("hidden"))
        backend.retainedIndex = false
        await model.refresh()
        XCTAssertFalse(model.hasIndex)
    }

    func testTheRemovalConfirmationSaysWhatGoesAndThatIndexingStartsOver() async {
        let backend = StubBackend(enabled: true, downloaded: [.text])
        backend.status = SemanticIndexStatus(
            state: .upToDate,
            embeddedFrames: 12_340,
            embeddedImages: 1_200,
            indexedFrames: 12_340,
            imagesEnabled: true
        )
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        await model.refresh()

        let whileOn = model.removeIndexConfirmation
        XCTAssertTrue(whileOn.contains("\(12_340.formatted()) frames"), whileOn)
        XCTAssertTrue(whileOn.contains("\(1_200.formatted()) screenshots"), whileOn)
        XCTAssertTrue(whileOn.contains("indexing will start again from the beginning"), whileOn)

        model.setEnabled(false)
        let whileOff = model.removeIndexConfirmation
        XCTAssertTrue(whileOff.contains("\(12_340.formatted()) frames"), whileOff)
        XCTAssertTrue(whileOff.contains("if you turn semantic search back on"), whileOff)
    }

    func testRemovingTheIndexReadsTheCountsAgain() async throws {
        let backend = StubBackend()
        backend.status = SemanticIndexStatus(state: .off, embeddedFrames: 800, indexedFrames: 5_000)
        let model = SemanticSearchSettingsModel(backend: backend, defaults: isolatedDefaults)
        model.cardDidAppear()
        try await waitUntil { model.hasIndex }

        model.removeIndex()
        model.removeIndex()
        try await waitUntil { !model.isRemovingIndex && model.status?.embeddedFrames == 0 }

        XCTAssertEqual(backend.indexRemovals, 1, "a second click while removing does nothing")
        XCTAssertFalse(model.hasIndex)
        XCTAssertNil(model.errorMessage)
        model.cardDidDisappear()
    }

    // MARK: - Helpers

    private var isolatedDefaults: UserDefaults {
        let suite = "test.semantic-settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func waitUntil(
        timeout: Duration = .seconds(10),
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("timed out waiting", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Gives work that was already under way time to finish, before asserting that something did not happen.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

// MARK: - Stand-in for the app

/// Settings held in memory, model files as a set, and downloads that end when the test says so.
/// `recordedToggles` is what the real setters would record as `semantic_search_toggled` events.
private final class StubBackend: SemanticSearchSettingsBackend, @unchecked Sendable {
    var isSemanticRerankEnabled = false
    var hasReranker = false
    func prepareSmarterSearchReranker(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard hasReranker else { throw CocoaError(.executableNotLoadable) }
        progress(1)
    }
    var freeBytes: Int64 = 10_000_000_000
    var previewCoverage: SemanticCoverage?
    var savedImages: [Int: Int] = [:]
    func imageEmbeddingHistory(through minute: Int) async throws -> [Int: Int] {
        savedImages.filter { $0.key <= minute && $0.key > minute - 30 }
    }
    var coverageDelay: (@Sendable () async -> Void)?
    var retainedIndex = false
    func hasStoredSemanticIndex() async throws -> Bool { retainedIndex }
    var failCoverageRead = false
    var storageDetailReads = 0
    var failStorageDetails = false
    func smarterSearchStorageDetails() async throws -> SmarterSearchStorageEstimate {
        storageDetailReads += 1
        if failStorageDetails { throw CocoaError(.fileReadUnknown) }
        return try await smarterSearchStorageEstimate()
    }
    func smarterSearchCoverage() async throws -> SemanticCoverage {
        await coverageDelay?()
        if failCoverageRead { throw CocoaError(.fileReadUnknown) }
        return previewCoverage ?? SemanticCoverage(total: 0)
    }
    func smarterSearchStorageEstimate() async throws -> SmarterSearchStorageEstimate {
        SmarterSearchStorageEstimate(coverage: previewCoverage ?? SemanticCoverage(total: 0),
            missingModelBytes: 0, freeBytes: freeBytes, rerankerReady: hasReranker)
    }
    func setSemanticRerankEnabled(_ enabled: Bool) { isSemanticRerankEnabled = enabled }
    func semanticRerankAvailability() async -> Bool { hasReranker }
    typealias Model = AppCoordinator.SemanticModel

    private let lock = NSLock()
    private let hasHelper: Bool
    private let downloadsStopWhenCancelled: Bool
    private var enabled: Bool
    private var imagesEnabled: Bool
    private var downloaded: Set<Model>
    private var toggles: [String] = []
    private var started: [Model] = []
    private var cancelled: [Model] = []
    private var running = 0
    var statusReadDelay: Duration = .zero
    private var statusReadCount = 0
    private var removals = 0
    private var currentStatus = SemanticIndexStatus(state: .off, embeddedFrames: 0, indexedFrames: 0)
    private var pending: [Model: PendingDownload] = [:]
    private var cancelledBeforeStarting: Set<UUID> = []

    private struct PendingDownload {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        let progress: @Sendable (Double) -> Void
    }

    init(
        enabled: Bool = false,
        imagesEnabled: Bool = false,
        downloaded: Set<Model> = [],
        hasHelper: Bool = true,
        downloadsStopWhenCancelled: Bool = true
    ) {
        self.enabled = enabled
        self.imagesEnabled = imagesEnabled
        self.downloaded = downloaded
        self.hasHelper = hasHelper
        self.downloadsStopWhenCancelled = downloadsStopWhenCancelled
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // What the test looks at

    var recordedToggles: [String] { locked { toggles } }
    var downloadsStarted: [Model] { locked { started } }
    var downloadsCancelled: [Model] { locked { cancelled } }
    var downloadsRunning: Int { locked { running } }
    var statusReads: Int { locked { statusReadCount } }
    var indexRemovals: Int { locked { removals } }

    var status: SemanticIndexStatus {
        get { locked { currentStatus } }
        set { locked { currentStatus = newValue } }
    }

    // What the test does

    func reportProgress(_ fraction: Double, of model: Model) {
        locked { pending[model]?.progress }?(fraction)
    }

    func finishDownload(of model: Model) {
        let download = locked { () -> PendingDownload? in
            downloaded.insert(model)
            return pending.removeValue(forKey: model)
        }
        download?.continuation.resume()
    }

    func failDownload(of model: Model, with error: Error) {
        locked { pending.removeValue(forKey: model) }?.continuation.resume(throwing: error)
    }

    // SemanticSearchSettingsBackend

    var isSemanticSearchEnabled: Bool { locked { enabled } }

    func setSemanticSearchEnabled(_ enabled: Bool) {
        locked {
            self.enabled = enabled
            toggles.append(enabled ? "on" : "off")
        }
    }

    var isSemanticImagesEnabled: Bool { locked { imagesEnabled } }

    func setSemanticImagesEnabled(_ enabled: Bool) {
        locked {
            imagesEnabled = enabled
            toggles.append(enabled ? "images_on" : "images_off")
        }
    }

    func semanticSearchAvailabilityInBuild() async -> Bool {
        hasHelper
    }

    func isSemanticModelDownloaded(_ model: Model) async -> Bool {
        locked { downloaded.contains(model) }
    }

    func semanticModelSizeMB(_ model: Model) -> Int {
        model == .text ? 310 : 555
    }

    func downloadSemanticModel(_ model: Model, progress: @escaping @Sendable (Double) -> Void) async throws {
        let id = UUID()
        locked {
            started.append(model)
            running += 1
        }
        defer { locked { running -= 1 } }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyCancelled = locked { () -> Bool in
                    if cancelledBeforeStarting.contains(id) {
                        return true
                    }
                    pending[model] = PendingDownload(id: id, continuation: continuation, progress: progress)
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            guard downloadsStopWhenCancelled else { return }
            let download = locked { () -> PendingDownload? in
                cancelled.append(model)
                guard pending[model]?.id == id else {
                    cancelledBeforeStarting.insert(id)
                    return nil
                }
                return pending.removeValue(forKey: model)
            }
            download?.continuation.resume(throwing: CancellationError())
        }
    }

    func semanticSearchStatus(coverage: SemanticCoverage?) async -> SemanticIndexStatus {
        let result = locked { () -> SemanticIndexStatus in
            statusReadCount += 1
            return currentStatus
        }
        try? await Task.sleep(for: statusReadDelay)
        return result
    }

    func removeSemanticIndex() async throws {
        locked {
            removals += 1
            currentStatus = SemanticIndexStatus(
                state: currentStatus.state,
                embeddedFrames: 0,
                indexedFrames: currentStatus.indexedFrames
            )
        }
    }
}

private extension SemanticSearchSettingsModel {
    func refreshForSystemMonitor(now: ContinuousClock.Instant? = nil, date: Date = Date()) async {
        await refreshMonitorActivity(now: now, date: date)
        await refreshMonitorCoverage(now: now)
    }
}
