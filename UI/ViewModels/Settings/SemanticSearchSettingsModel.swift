import Foundation
import Combine
import Shared
import App

/// What the Semantic Search settings need from the app. `AppCoordinator` is the real one.
protocol SemanticSearchSettingsBackend: AnyObject, Sendable {
    var isSemanticSearchEnabled: Bool { get }
    func setSemanticSearchEnabled(_ enabled: Bool)
    func semanticPreparationDidChange()
    var isSemanticRerankEnabled: Bool { get }
    func setSemanticRerankEnabled(_ enabled: Bool)
    func semanticRerankAvailability() async -> Bool
    var isSemanticImagesEnabled: Bool { get }
    func setSemanticImagesEnabled(_ enabled: Bool)
    /// Whether this build can run the embedding model. May touch the disk, so it is async.
    func semanticSearchAvailabilityInBuild() async -> Bool
    func isSemanticModelDownloaded(_ model: AppCoordinator.SemanticModel) async -> Bool
    func semanticModelSizeMB(_ model: AppCoordinator.SemanticModel) -> Int
    /// Throws `CancellationError` when the calling task is cancelled.
    func downloadSemanticModel(
        _ model: AppCoordinator.SemanticModel,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws
    func hasStoredSemanticIndex() async throws -> Bool
    func semanticSearchStatus(coverage: SemanticCoverage?) async -> SemanticIndexStatus
    func prepareSmarterSearchReranker(progress: @escaping @Sendable (Double) -> Void) async throws
    func smarterSearchStorageEstimate() async throws -> SmarterSearchStorageEstimate
    func smarterSearchStorageDetails() async throws -> SmarterSearchStorageEstimate
    func smarterSearchCoverage() async throws -> SemanticCoverage
    func imageEmbeddingHistory(through minute: Int) async throws -> [Int: Int]
    func recordSmarterSearchAction(_ action: String)
    func removeSmarterSearchData() async throws
    func removeSemanticIndex() async throws
}

extension AppCoordinator: SemanticSearchSettingsBackend {}

extension SemanticSearchSettingsBackend {
    func semanticPreparationDidChange() {}
    func removeSmarterSearchData() async throws { try await removeSemanticIndex() }
    func prepareSmarterSearchReranker(progress: @escaping @Sendable (Double) -> Void) async throws { throw CocoaError(.executableNotLoadable) }
    func smarterSearchStorageEstimate() async throws -> SmarterSearchStorageEstimate {
        SmarterSearchStorageEstimate(coverage: SemanticCoverage(total: 0), missingModelBytes: 0, freeBytes: 0, rerankerReady: false)
    }
    func smarterSearchStorageDetails() async throws -> SmarterSearchStorageEstimate {
        try await smarterSearchStorageEstimate()
    }
    func smarterSearchCoverage() async throws -> SemanticCoverage { SemanticCoverage(total: 0) }
    func recordSmarterSearchAction(_ action: String) {}
}

/// State behind the Semantic Search card: the two switches (search by meaning, and screenshots too), their
/// one-time model downloads, and indexing progress.
///
/// There is one of these per `AppCoordinator`, and it outlives the card. The card comes and goes with the
/// Settings tab, and can be on screen twice (the Advanced tab and settings search); a download and the
/// "turn on when it has finished" that goes with it must not depend on either staying open.
@MainActor
final class SemanticSearchSettingsModel: ObservableObject {
    typealias Model = AppCoordinator.SemanticModel

    // MARK: - Shared instance

    private static var instances: [ObjectIdentifier: SemanticSearchSettingsModel] = [:]

    /// The model every Semantic Search card of `coordinator` observes.
    static func shared(
        for coordinator: AppCoordinator,
        defaults: UserDefaults? = nil
    ) -> SemanticSearchSettingsModel {
        let key = ObjectIdentifier(coordinator)
        if let existing = instances[key] {
            return existing
        }
        // The model keeps its coordinator alive, so the identifier can't be reused for another one
        let model = SemanticSearchSettingsModel(
            backend: coordinator,
            defaults: defaults ?? UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        )
        instances[key] = model
        return model
    }

    // MARK: - State

    /// The first switch as shown: the stored setting, or what was asked for while its model downloads.
    @Published private(set) var isEnabled: Bool
    /// The second switch as shown, likewise.
    @Published private(set) var isRerankEnabled: Bool
    @Published private(set) var isRerankAvailable = false
    @Published private(set) var isImagesEnabled: Bool
    /// Whether this build has the embedding helper. Nil until that has been looked up.
    @Published private(set) var isAvailableInBuild: Bool?
    @Published private(set) var downloading: Model?
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var textModelReady: Bool?
    @Published private(set) var imageModelReady: Bool?
    @Published private(set) var status: SemanticIndexStatus?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isRemovingIndex = false

    let textModelSizeMB: Int
    let imageModelSizeMB: Int

    private let backend: any SemanticSearchSettingsBackend
    private var powerSettingsObservation: AnyCancellable?
    private let defaults: UserDefaults
    @Published var isConfirmingActivation = false
    @Published private(set) var preparingReranker = false
    @Published private(set) var rerankerProgress: Double = 0
    @Published private(set) var estimate: SmarterSearchStorageEstimate?
    @Published private(set) var storageDetails: SmarterSearchStorageEstimate?
    @Published private(set) var storageDetailsError: String?
    @Published private(set) var estimateError: String?
    @Published private(set) var isEstimating = false
    @Published private(set) var coverage: SemanticCoverage?
    @Published private(set) var announcementDismissed: Bool
    @Published private(set) var isPreparationPaused: Bool
    @Published private(set) var completionHistory: [ProcessingDataPoint] = []
    @Published private(set) var imageHistoryUnavailable = false
    var recentCompletions: [Int] { completionHistory.map(\.count) }
    private struct HistoryRate {
        private var samples: [(time: ContinuousClock.Instant, ready: Int)] = []

        private(set) var warmupMessage = "Estimating…"

        mutating func record(_ ready: Int, at now: ContinuousClock.Instant) {
            if let last = samples.last, ready < last.ready || now - last.time > .seconds(120) {
                warmupMessage = ready < last.ready ? "History count changed" : "Updates too far apart to estimate"
                samples.removeAll()
            }
            samples.removeAll { now - $0.time > .seconds(300) }
            samples.append((now, ready))
        }

        var isWarmingUp: Bool {
            guard let first = samples.first, let last = samples.last else { return true }
            return last.time - first.time < .seconds(15)
        }

        var secondsPerEntry: Double? {
            guard !isWarmingUp, let first = samples.first, let last = samples.last,
                  let previous = samples.last(where: { $0.ready < last.ready }),
                  last.time - previous.time <= .seconds(120) else { return nil }
            let duration = (last.time - first.time).components
            let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            return elapsed / Double(last.ready - first.ready)
        }
    }

    private var textRate = HistoryRate()
    private var imageRate = HistoryRate()

    private func resetHistoryRates() {
        textRate = HistoryRate()
        imageRate = HistoryRate()
    }

    private var coverageRefreshGeneration: Int?
    @Published private(set) var textHistoryEstimate = "Estimating…"
    @Published private(set) var imageHistoryEstimate = "Estimating…"

    func openPerformanceSettings() {
        backend.recordSmarterSearchAction("power_settings_opened")
        NotificationCenter.default.post(name: .openSettingsPowerOCRCard, object: nil)
    }

    /// Each bar uses only its own historical coverage, never live-recording writes or the other model's rate.
    private func updateHistoryEstimates(now: ContinuousClock.Instant, coverage: SemanticCoverage, fresh: Bool) {
        let total = coverage.historicalTotal ?? coverage.total
        let text = coverage.historicalText ?? coverage.text
        let images = coverage.historicalImages ?? coverage.images
        // Eligibility changes affect remaining work, not the rate of the other queue.
        if fresh, isEnabled, !isPreparationPaused,
           status?.state == .indexing, coverage.pendingIndexVectors == 0 {
            textRate.record(text, at: now)
            if isImagesEnabled { imageRate.record(images, at: now) }
            else { imageRate = HistoryRate() }
        } else {
            resetHistoryRates()
        }
        textHistoryEstimate = historyEstimate(ready: text, total: total, images: false, fresh: fresh)
        imageHistoryEstimate = historyEstimate(ready: images, total: total, images: true, fresh: fresh)
    }

    private func historyEstimate(ready: Int, total: Int, images: Bool, fresh: Bool) -> String {
        guard total > 0 else { return "No history yet" }
        if ready >= total { return "Complete" }
        if isPreparationPaused || status?.state == .paused { return "Paused" }
        if !isEnabled || (images && !isImagesEnabled) { return "Off" }
        if status?.state == .failed { return "Needs attention" }
        if status?.state == .upToDate { return "Some entries unavailable" }
        guard fresh else { return "Waiting for updated counts" }
        if status?.state != .indexing || (coverage?.pendingIndexVectors ?? 0) > 0 { return preparationTitle }
        let rate = images ? imageRate : textRate
        if rate.isWarmingUp { return rate.warmupMessage }
        guard let secondsPerEntry = rate.secondsPerEntry else {
            if images, textRate.secondsPerEntry != nil, let coverage,
               (coverage.historicalText ?? coverage.text) < total {
                return "Waiting for text history"
            }
            return "No recent progress"
        }
        let seconds = Double(total - ready) * secondsPerEntry
        if seconds < 60 { return "Less than a minute left" }
        if seconds < 3600 { return "About \(Int(ceil(seconds / 60))) min left" }
        if seconds < 86400 { return "About \((seconds / 3600).formatted(.number.precision(.fractionLength(0...1)))) hr left" }
        return "About \((seconds / 86400).formatted(.number.precision(.fractionLength(0...1)))) d left"
    }

    private var lastSampledRefreshGeneration: Int?
    private var lastCoverageTick: ContinuousClock.Instant?
    private var lastMonitorRefresh: ContinuousClock.Instant?
    private var systemMonitorConsumers = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshRequestedAgain = false
    private var storageDetailsTask: Task<Void, Never>?
    private var estimateTask: Task<Void, Never>?
    private var estimateGeneration = 0
    var shouldShowAnnouncement: Bool { !announcementDismissed && !isEnabled }

    enum ModelDownloadState { case checking, waiting, downloading, complete, paused, failed }

    func modelDownloadState(_ model: Model) -> ModelDownloadState {
        let ready = model == .text ? textModelReady : imageModelReady
        if ready == true { return .complete }
        if downloading == model { return .downloading }
        if errorMessage != nil { return .failed }
        if isPreparationPaused || status?.state == .paused { return .paused }
        return ready == nil ? .checking : .waiting
    }

    var rerankerDownloadState: ModelDownloadState {
        if isRerankAvailable { return .complete }
        if preparingReranker { return .downloading }
        if errorMessage != nil { return .failed }
        if isPreparationPaused || status?.state == .paused { return .paused }
        return .waiting
    }

    var shouldShowProgressCard: Bool {
        isEnabled || downloading != nil || preparingReranker || hasIndex
            || defaults.bool(forKey: SmarterSearchSettings.acceptedKey)
    }

    var dashboardPreparationHint: String? {
        guard isEnabled || downloading != nil || preparingReranker
                || defaults.bool(forKey: SmarterSearchSettings.preparingKey) else { return nil }
        if downloading != nil { return "Downloading · \(Int(downloadProgress * 100))%" }
        if preparingReranker { return "Preparing models" }
        if errorMessage != nil || status?.state == .failed { return "Needs attention" }
        if isPreparationPaused || status?.state == .paused { return "Paused" }
        if status?.state == .upToDate { return nil }
        return status?.state == .indexing ? preparationTitle : "Preparing models"
    }

    func openPreparationProgress() {
        backend.recordSmarterSearchAction("progress_opened")
        NotificationCenter.default.post(name: .openSystemMonitor, object: nil,
            userInfo: ["target": "smarter-search-progress"])
    }

    func requestActivation() {
        guard !isRemovingIndex else { return }
        isConfirmingActivation = true
        storageDetailsTask?.cancel(); storageDetailsTask = nil
        storageDetails = nil; storageDetailsError = nil
        estimate = nil; estimateError = nil; isEstimating = true
        estimateGeneration += 1
        let generation = estimateGeneration
        estimateTask?.cancel()
        backend.recordSmarterSearchAction("confirmation_opened")
        estimateTask = Task { [weak self] in
            guard let self else { return }
            do {
                let value = try await backend.smarterSearchStorageEstimate()
                guard !Task.isCancelled, generation == estimateGeneration else { return }
                estimate = value; isEstimating = false
            } catch {
                guard !Task.isCancelled, generation == estimateGeneration else { return }
                estimateError = "Storage could not be checked. Try again when your recording storage is available."
                isEstimating = false
            }
        }
    }

    /// Expanded storage is optional and cannot change the consent capacity gate.
    /// Concurrent views join the same read, and a reopened confirmation rejects old results.
    func loadStorageDetails() async {
        guard isConfirmingActivation, storageDetails == nil else { return }
        if let storageDetailsTask { await storageDetailsTask.value; return }
        let generation = estimateGeneration
        storageDetailsError = nil
        backend.recordSmarterSearchAction("storage_details_opened")
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if generation == estimateGeneration { storageDetailsTask = nil } }
            do {
                let value = try await backend.smarterSearchStorageDetails()
                guard !Task.isCancelled, generation == estimateGeneration else { return }
                storageDetails = value
            } catch {
                guard !Task.isCancelled, generation == estimateGeneration else { return }
                storageDetailsError = "Detailed storage could not be checked. Reopen Storage & memory to retry."
            }
        }
        storageDetailsTask = task
        await task.value
    }

    func closeConfirmation() {
        storageDetailsTask?.cancel(); storageDetailsTask = nil
        estimateTask?.cancel(); estimateGeneration += 1
        isConfirmingActivation = false; isEstimating = false
        backend.recordSmarterSearchAction("confirmation_closed")
    }

    func dismissAnnouncementFromBanner() {
        dismissAnnouncement()
        backend.recordSmarterSearchAction("announcement_dismissed")
    }

    func noteAnnouncementShown() { backend.recordSmarterSearchAction("announcement_shown") }

    func dismissAnnouncement() {
        announcementDismissed = true
        defaults.set(true, forKey: SmarterSearchSettings.announcementKey)
    }

    func confirmActivation() {
        guard estimate?.hasCapacity == true, !isEstimating else { return }
        if defaults.object(forKey: SmarterSearchSettings.historyCutoffKey) == nil {
            defaults.set(Date(), forKey: SmarterSearchSettings.historyCutoffKey)
        }
        defaults.set(true, forKey: SmarterSearchSettings.preparingKey)
        defaults.set(true, forKey: SmarterSearchSettings.acceptedKey)
        storageDetailsTask?.cancel(); storageDetailsTask = nil
        estimateGeneration += 1
        dismissAnnouncement(); isConfirmingActivation = false
        setPreparationPaused(false)
        backend.recordSmarterSearchAction("accepted")
        isImagesEnabled = true
        setEnabled(true)
        if isRerankAvailable { setRerankEnabled(true) }
    }

    func setPreparationPaused(_ paused: Bool) {
        isPreparationPaused = paused
        defaults.set(paused, forKey: SmarterSearchSettings.pausedKey)
        backend.semanticPreparationDidChange()
        backend.recordSmarterSearchAction(paused ? "paused" : "resumed")
        if paused {
            cancelPendingWork()
        } else if defaults.bool(forKey: SmarterSearchSettings.preparingKey) || nextModelToEnable() != nil {
            startPendingWork()
        }
        stateDidChange()
    }

    var preparationTitle: String {
        if isPreparationPaused { return "Paused" }
        if downloading != nil || preparingReranker { return "Preparing models" }
        switch status?.state {
        case .indexing: return (coverage?.pendingIndexVectors ?? 0) > 0 ? "Updating search index" : "Preparing history"
        case .upToDate: return "Up to date"
        case .paused: return "Paused"
        case .failed: return "Needs attention"
        case .modelMissing: return "Waiting for model"
        case .helperMissing: return "Unavailable in this build"
        case .off, .none: return isEnabled ? "Preparing" : "Off"
        }
    }

    func retryPreparation() {
        guard defaults.bool(forKey: SmarterSearchSettings.acceptedKey) else { requestActivation(); return }
        errorMessage = nil
        defaults.set(true, forKey: SmarterSearchSettings.preparingKey)
        isEnabled = true; isImagesEnabled = true
        setPreparationPaused(false)
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// Downloads whatever the switches still need and then turns the settings on. Nil when nothing is pending.
    private var enableTask: Task<Void, Never>?
    /// Goes up whenever pending work is started or dropped: work from an older generation changes nothing.
    private var enableGeneration = 0

    private var visibleCards = 0
    private var pollTask: Task<Void, Never>?
    private var refreshGeneration = 0
    /// Status reads still to be made at the fast pace after something changed (the indexer takes a few
    /// seconds to notice a switch).
    private var settlingReads = 0

    init(backend: any SemanticSearchSettingsBackend,
         defaults: UserDefaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard) {
        self.defaults = defaults
        self.announcementDismissed = defaults.bool(forKey: SmarterSearchSettings.announcementKey)
        self.isPreparationPaused = defaults.bool(forKey: SmarterSearchSettings.pausedKey)
        self.backend = backend
        self.isRerankEnabled = backend.isSemanticRerankEnabled
        self.isEnabled = backend.isSemanticSearchEnabled
        self.isImagesEnabled = backend.isSemanticImagesEnabled
        self.textModelSizeMB = backend.semanticModelSizeMB(.text)
        self.imageModelSizeMB = backend.semanticModelSizeMB(.imageEncoder)
        powerSettingsObservation = NotificationCenter.default.publisher(for: OCRPowerSettingsNotification.didApply)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stateDidChange()
                }
            }
        if defaults.bool(forKey: SmarterSearchSettings.preparingKey) {
            isEnabled = true; isImagesEnabled = true
            if !isPreparationPaused { startPendingWork() }
        }
    }

    func setRerankEnabled(_ enabled: Bool) {
        guard !enabled || !isRemovingIndex else { return }
        guard !enabled || (isEnabled && isRerankAvailable) else { return }
        isRerankEnabled = enabled
        backend.setSemanticRerankEnabled(enabled)
    }

    // MARK: - Switches

    var canChangeSwitches: Bool {
        isAvailableInBuild == true
    }

    /// Turning semantic search on downloads the text model first if it isn't there yet.
    /// Turning it off stops a download that was going to turn something on.
    func setEnabled(_ enabled: Bool) {
        guard !enabled || !isRemovingIndex else { return }
        errorMessage = nil
        if enabled {
            guard isAvailableInBuild != false else { return }
            isEnabled = true
            startPendingWork()
        } else {
            defaults.set(false, forKey: SmarterSearchSettings.preparingKey)
            cancelPendingWork()
            isEnabled = false
            // "Screenshots too" goes back to its stored position: anything that was only pending is dropped
            isImagesEnabled = backend.isSemanticImagesEnabled
            if backend.isSemanticSearchEnabled {
                backend.setSemanticSearchEnabled(false)
            }
        }
        stateDidChange()
    }

    /// Turning screenshots on downloads the image encoder first if it isn't there yet.
    func setImagesEnabled(_ enabled: Bool) {
        guard !enabled || !isRemovingIndex else { return }
        errorMessage = nil
        if enabled {
            guard isAvailableInBuild != false, isEnabled else { return }
            isImagesEnabled = true
            startPendingWork()
        } else {
            isImagesEnabled = false
            if downloading == .imageEncoder {
                cancelPendingWork()
            }
            if backend.isSemanticImagesEnabled {
                backend.setSemanticImagesEnabled(false)
            }
        }
        stateDidChange()
    }

    /// Reset to Defaults: both off. A download still running is stopped and turns nothing on; the models
    /// already downloaded and the index are kept. A setting that was already off is left alone, so nothing is
    /// recorded for it.
    func resetToDefaults() {
        defaults.set(false, forKey: SmarterSearchSettings.preparingKey)
        cancelPendingWork()
        errorMessage = nil
        isEnabled = false
        isImagesEnabled = false
        if backend.isSemanticImagesEnabled {
            backend.setSemanticImagesEnabled(false)
        }
        if backend.isSemanticSearchEnabled {
            backend.setSemanticSearchEnabled(false)
        }
        stateDidChange()
    }

    // MARK: - Download, then turn on

    private func startPendingWork() {
        // Work already running picks up a switch turned on meanwhile when it gets to it
        guard !isPreparationPaused, enableTask == nil else { return }
        enableGeneration += 1
        let generation = enableGeneration
        enableTask = Task { [weak self] in
            await self?.runPendingWork(generation)
        }
    }

    private func cancelPendingWork() {
        enableGeneration += 1
        enableTask?.cancel()
        enableTask = nil
        downloading = nil
        preparingReranker = false
        downloadProgress = 0
    }

    /// The next switch that is on while its setting isn't yet: the text model first, since screenshots are
    /// only indexed with semantic search on.
    private func nextModelToEnable() -> Model? {
        guard isEnabled else { return nil }
        if !backend.isSemanticSearchEnabled {
            return .text
        }
        if isImagesEnabled, !backend.isSemanticImagesEnabled {
            return .imageEncoder
        }
        return nil
    }

    private func isWanted(_ model: Model) -> Bool {
        switch model {
        case .text: return isEnabled
        case .imageEncoder: return isEnabled && isImagesEnabled
        }
    }

    private func isStoredOn(_ model: Model) -> Bool {
        switch model {
        case .text: return backend.isSemanticSearchEnabled
        case .imageEncoder: return backend.isSemanticImagesEnabled
        }
    }

    private func runPendingWork(_ generation: Int) async {
        let available = await resolveAvailability()
        guard generation == enableGeneration else { return }
        defer {
            if generation == enableGeneration {
                enableTask = nil
                downloading = nil
                stateDidChange()
            }
        }
        guard available else {
            errorMessage = "This build does not include the Smarter Search embedding helper."
            isEnabled = backend.isSemanticSearchEnabled
            isImagesEnabled = backend.isSemanticImagesEnabled
            return
        }

        while let model = nextModelToEnable() {
            do {
                let estimate = try await backend.smarterSearchStorageEstimate()
                // A stand-in with no storage estimate uses the legacy switch tests; real activation always checks capacity.
                if defaults.bool(forKey: SmarterSearchSettings.acceptedKey), !estimate.hasCapacity {
                    errorMessage = "Preparation paused because recording storage needs more free space."
                    setPreparationPaused(true)
                    return
                }
            } catch {
                if defaults.bool(forKey: SmarterSearchSettings.acceptedKey) {
                    errorMessage = "Recording storage is unavailable. Try turning on Smarter Search again when it returns."
                    return
                }
            }
            do {
                let isDownloaded = await backend.isSemanticModelDownloaded(model)
                guard generation == enableGeneration else { return }
                if !isDownloaded {
                    guard isWanted(model) else { continue }
                    downloading = model
                    downloadProgress = 0
                    stateDidChange()
                    try await backend.downloadSemanticModel(model) { [weak self] fraction in
                        Task { @MainActor in
                            self?.noteDownloadProgress(fraction, of: model, generation: generation)
                        }
                    }
                    guard generation == enableGeneration else { return }
                    if model == .text { textModelReady = true } else { imageModelReady = true }
                    downloading = nil
                }
                if isDownloaded {
                    if model == .text { textModelReady = true } else { imageModelReady = true }
                }
                // The switch may have been turned off meanwhile: the model is kept, nothing is turned on
                guard isWanted(model) else { continue }
                switch model {
                case .text: backend.setSemanticSearchEnabled(true)
                case .imageEncoder: backend.setSemanticImagesEnabled(true)
                }
                // A setting that didn't take would be tried again for ever
                guard isStoredOn(model) else { return }
            } catch {
                guard generation == enableGeneration else { return }
                downloading = nil
                switch model {
                case .text:
                    isEnabled = false
                    isImagesEnabled = backend.isSemanticImagesEnabled
                case .imageEncoder:
                    isImagesEnabled = false
                }
                // Stopping a download is something the user did, not something that went wrong
                if !(error is CancellationError) {
                    errorMessage = "The model download didn't finish. \(error.localizedDescription)"
                }
            }
        }
        if defaults.bool(forKey: SmarterSearchSettings.acceptedKey), isEnabled, isImagesEnabled {
            preparingReranker = true
            defer { preparingReranker = false }
            do {
                try await backend.prepareSmarterSearchReranker { [weak self] value in
                    Task { @MainActor in
                        guard let self, generation == self.enableGeneration else { return }
                        self.rerankerProgress = value
                    }
                }
                guard generation == enableGeneration else { return }
                isRerankAvailable = await backend.semanticRerankAvailability()
                setRerankEnabled(true)
                defaults.set(false, forKey: SmarterSearchSettings.preparingKey)
                backend.recordSmarterSearchAction("ready")
            } catch {
                guard generation == enableGeneration else { return }
                errorMessage = "Embedding search is ready. The local reranker could not be prepared: \(error.localizedDescription)"
            }
        } else if defaults.bool(forKey: SmarterSearchSettings.acceptedKey), isEnabled {
            isRerankAvailable = await backend.semanticRerankAvailability()
            if isRerankAvailable {
                setRerankEnabled(true)
                defaults.set(false, forKey: SmarterSearchSettings.preparingKey)
            }
        }
    }

    private func noteDownloadProgress(_ fraction: Double, of model: Model, generation: Int) {
        guard generation == enableGeneration, downloading == model else { return }
        // Reports hop here one by one and may arrive out of order
        downloadProgress = max(downloadProgress, min(1, fraction))
    }

    private func resolveAvailability() async -> Bool {
        if let isAvailableInBuild {
            return isAvailableInBuild
        }
        let available = await backend.semanticSearchAvailabilityInBuild()
        isAvailableInBuild = available
        return available
    }

    // MARK: - Status

    /// A card came on screen. Status is kept current only while at least one is showing.
    func cardDidAppear() {
        visibleCards += 1
        if visibleCards == 1 {
            restartPolling()
        }
    }

    func cardDidDisappear() {
        visibleCards = max(0, visibleCards - 1)
        if visibleCards == 0 {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    /// Visible System Monitors share their existing clock instead of starting another poller.
    func systemMonitorDidAppear() {
        systemMonitorConsumers += 1
        pollTask?.cancel()
        pollTask = nil
        if systemMonitorConsumers == 1 {
            resetHistoryRates()
            textHistoryEstimate = "Estimating…"
            imageHistoryEstimate = "Estimating…"
            lastSampledRefreshGeneration = nil
            lastMonitorRefresh = nil
            lastCoverageTick = nil
            completionHistory = []
            imageHistoryUnavailable = false
        }
    }

    func systemMonitorDidDisappear() {
        systemMonitorConsumers = max(0, systemMonitorConsumers - 1)
        if systemMonitorConsumers == 0, visibleCards > 0 { restartPolling() }
    }

    func refreshMonitorActivity(now suppliedTime: ContinuousClock.Instant? = nil, date: Date = Date()) async {
        // Multiple monitor windows still produce one read/sample per shared interval.
        let now = suppliedTime ?? .now
        if let lastMonitorRefresh, now - lastMonitorRefresh < SystemMonitorViewModel.refreshInterval { return }
        lastMonitorRefresh = now
        // Read the save ledger even when preparation is paused or coverage is cached.
        let minute = Int(date.timeIntervalSince1970 / 60)
        do {
            let counts = try await backend.imageEmbeddingHistory(through: minute)
            guard !Task.isCancelled, systemMonitorConsumers > 0, lastMonitorRefresh == now else { return }
            let values = (0..<30).reversed().map { counts[minute - $0] ?? 0 }
            if values != recentCompletions || completionHistory.last?.minute != Date(timeIntervalSince1970: Double(minute * 60)) {
                completionHistory = values.enumerated().map { index, count in
                    ProcessingDataPoint(minute: Date(timeIntervalSince1970: Double((minute - 29 + index) * 60)), count: count)
                }
            }
            if imageHistoryUnavailable { imageHistoryUnavailable = false }
        } catch {
            guard !Task.isCancelled, systemMonitorConsumers > 0, lastMonitorRefresh == now else { return }
            imageHistoryUnavailable = true
        }
    }

    func refreshMonitorCoverage(now suppliedTime: ContinuousClock.Instant? = nil) async {
        let now = suppliedTime ?? .now
        if let lastCoverageTick, now - lastCoverageTick < SystemMonitorViewModel.refreshInterval { return }
        lastCoverageTick = now
        await refresh()
        guard !Task.isCancelled, systemMonitorConsumers > 0,
              lastSampledRefreshGeneration != refreshGeneration, let coverage else { return }
        lastSampledRefreshGeneration = refreshGeneration
        // A large coverage query may take much longer than the polling interval.
        updateHistoryEstimates(now: suppliedTime ?? .now, coverage: coverage,
                               fresh: coverageRefreshGeneration == refreshGeneration)
    }

    /// How long to wait before reading status again: often while a download runs or frames are being indexed
    /// (the numbers on screen are moving), seldom otherwise.
    var pollInterval: Duration {
        if downloading != nil || settlingReads > 0 {
            return .seconds(2)
        }
        if isEnabled, status?.state == .indexing {
            return .seconds(2)
        }
        return .seconds(15)
    }

    /// Reading status counts frames in the database. With semantic search off and nothing indexed, nothing
    /// there can change, so once that is known the counts aren't read again until something is switched.
    var needsStatusRead: Bool {
        guard status != nil else { return true }
        if settlingReads > 0 || backend.isSemanticSearchEnabled {
            return true
        }
        return hasIndex
    }

    /// A switch, a download or the index changed: read status again now and for the next few seconds.
    private func stateDidChange() {
        resetHistoryRates()
        if let coverage { updateHistoryEstimates(now: .now, coverage: coverage, fresh: false) }
        refreshRequestedAgain = true
        refreshGeneration += 1
        settlingReads = 4
        if systemMonitorConsumers > 0 {
            Task { [weak self] in await self?.refresh() }
        } else if visibleCards > 0 {
            restartPolling()
        }
    }

    private func restartPolling() {
        pollTask?.cancel()
        pollTask = nil
        guard systemMonitorConsumers == 0 else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let interval: Duration
                do {
                    guard let self else { return }
                    await self.refresh()
                    interval = self.pollInterval
                }
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
    }

    /// Reads what the card shows that can change behind its back: whether the build has the helper (once),
    /// indexing progress, and the stored switch positions.
    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.refreshRequestedAgain = false
                await self.readSnapshot()
            } while self.refreshRequestedAgain
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func readSnapshot() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        _ = await resolveAvailability()

        let rerankAvailable = await backend.semanticRerankAvailability()
        let textReady = await backend.isSemanticModelDownloaded(.text)
        let imageReady = await backend.isSemanticModelDownloaded(.imageEncoder)
        let readsStatus = needsStatusRead
        settlingReads = max(0, settlingReads - 1)
        let newCoverage = readsStatus ? try? await backend.smarterSearchCoverage() : nil
        let newStatus = readsStatus ? await backend.semanticSearchStatus(coverage: newCoverage ?? coverage) : nil
        var retained = false
        if let newStatus, newStatus.embeddedFrames + newStatus.embeddedImages == 0 {
            retained = (try? await backend.hasStoredSemanticIndex()) ?? hasIndex
        }
        // A newer refresh has started since: its answer is the one to show
        guard generation == refreshGeneration else { return }

        isRerankAvailable = rerankAvailable
        // A status read started before a download completed must not erase that completion.
        textModelReady = textReady || (textModelReady == true && enableTask != nil)
        imageModelReady = imageReady || (imageModelReady == true && enableTask != nil)
        if readsStatus, newCoverage == nil {
            resetHistoryRates()
            textHistoryEstimate = "Estimating…"
            imageHistoryEstimate = "Estimating…"
        }
        coverageRefreshGeneration = newCoverage == nil ? nil : generation
        if let newCoverage { coverage = newCoverage }
        isRerankEnabled = backend.isSemanticRerankEnabled
        if readsStatus, retained != hasRetainedIndex { hasRetainedIndex = retained }
        if let newStatus, newStatus != status {
            status = newStatus
        }
        // The switches follow the stored settings, except while a download is on its way to turning one on
        if enableTask == nil && !defaults.bool(forKey: SmarterSearchSettings.preparingKey) {
            let storedEnabled = backend.isSemanticSearchEnabled
            let storedImagesEnabled = backend.isSemanticImagesEnabled
            if isEnabled != storedEnabled {
                isEnabled = storedEnabled
            }
            if isImagesEnabled != storedImagesEnabled {
                isImagesEnabled = storedImagesEnabled
            }
        }
    }

    // MARK: - Index

    @Published private var hasRetainedIndex = false

    var hasIndex: Bool {
        hasRetainedIndex || ((status?.embeddedFrames ?? 0) + (status?.embeddedImages ?? 0)) > 0
    }

    /// What "Remove Index" is about to do, for its confirmation.
    var removeIndexConfirmation: String {
        let frames = status?.embeddedFrames ?? 0
        let images = status?.embeddedImages ?? 0
        var text = "This deletes the stored vectors for \(frames.formatted()) \(frames == 1 ? "frame" : "frames")"
        if images > 0 {
            text += " and \(images.formatted()) \(images == 1 ? "screenshot" : "screenshots")"
        }
        if hasRetainedIndex {
            text = "This deletes all stored search vectors, including those for hidden recordings"
        } else {
            text += ", plus any vectors for hidden recordings"
        }
        text += ". Your recordings and keyword search are not affected. "
        text += isEnabled
            ? "Semantic search is on, so indexing will start again from the beginning."
            : "Indexing will start again if you turn semantic search back on."
        return text
    }

    func removeDownloadedData() {
        guard !isRemovingIndex else { return }
        setEnabled(false); setImagesEnabled(false); setRerankEnabled(false)
        isRemovingIndex = true
        Task { [weak self, backend] in
            do { try await backend.removeSmarterSearchData() }
            catch { self?.errorMessage = "Downloaded search data could not be completely removed. \(error.localizedDescription)" }
            self?.isRemovingIndex = false
            self?.status = nil; self?.coverage = nil; self?.hasRetainedIndex = false
            self?.stateDidChange()
        }
    }

    func removeIndex() {
        guard !isRemovingIndex else { return }
        errorMessage = nil
        isRemovingIndex = true
        Task { [weak self, backend] in
            var failure: String?
            do {
                try await backend.removeSemanticIndex()
            } catch {
                failure = "Couldn't remove the index: \(error.localizedDescription)"
            }
            guard let self else { return }
            self.isRemovingIndex = false
            self.errorMessage = failure
            // The counts on screen are no longer true, whether or not a card is showing right now
            self.status = nil
            self.stateDidChange()
        }
    }

    // MARK: - Text

    /// One line under the switches saying what is happening, or nil when there is nothing to say.
    var statusText: String? {
        guard let isAvailableInBuild else { return nil }
        guard isAvailableInBuild else { return "Not available in this build." }
        if let downloading {
            let size = downloading == .text ? textModelSizeMB : imageModelSizeMB
            let name = downloading == .text ? "model" : "image encoder"
            return "Downloading the \(name): \(Int(downloadProgress * 100))% of \(size) MB"
        }
        guard let status else { return nil }
        guard isEnabled else {
            return status.embeddedFrames > 0
                ? "Off. \(status.embeddedFrames.formatted()) frames are indexed and kept."
                : nil
        }
        let progress = Self.progressText(status)
        switch status.state {
        case .off:
            // The indexer looks at the switch every few seconds
            return "Starting…"
        case .modelMissing:
            return "The model file is missing. Turn the switch off and on again to download it."
        case .helperMissing:
            return "Not available in this build."
        case .indexing:
            return "Indexing: \(progress)"
        case .upToDate:
            return "Up to date: \(progress)"
        case .paused:
            return "\(status.detail ?? "Paused"). \(progress)"
        case .failed:
            return "Indexing stopped and will retry: \(status.detail ?? "unknown error")"
        }
    }

    /// "12,340 of 24,944 frames by text, 1,200 by screenshot"
    static func progressText(_ status: SemanticIndexStatus) -> String {
        let total = status.indexedFrames.formatted()
        var text = "\(status.embeddedFrames.formatted()) of \(total) frames by text"
        if status.imagesEnabled || status.embeddedImages > 0 {
            text += ", \(status.embeddedImages.formatted()) by screenshot"
        }
        return text
    }
}
