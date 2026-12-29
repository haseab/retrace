import Foundation
import CoreGraphics
import AppKit
import CoreImage
import AVFoundation
import Shared

private enum CaptureScreenResidualMemoryLedger {
    private static let tracker = Tracker()
    private static let concurrentResidualTag = "concurrent.captureProcessing.observedResidual"
    private static let concurrentResidualFunction = "concurrent.capture_processing"
    private static let processingOwnedResidualFunctions: Set<String> = [
        "processing.extract_text.residual",
        "processing.extract_text.ocr_call",
        "processing.extract_text.handoff",
        "processing.extract_text.ocr_tail",
        "processing.ocr.region_reocr",
        "processing.ocr.full_frame",
        "processing.ocr.stage"
    ]

    static func emitObservedResidual(
        reason: String,
        residualEpoch: MemoryLedger.ResidualEpoch
    ) async {
        let snapshot = await MemoryLedger.snapshot(waitForPendingUpdates: true)
        let activeProcessingResidualBytes = snapshot.functions
            .filter { processingOwnedResidualFunctions.contains($0.function) }
            .reduce(into: Int64(0)) { runningTotal, summary in
                if runningTotal > Int64.max - summary.trackedBytes {
                    runningTotal = Int64.max
                } else {
                    runningTotal += max(0, summary.trackedBytes)
                }
            }
        let requestedBytes = max(
            0,
            Int64(min(snapshot.unattributedBytes, UInt64(Int64.max))) - activeProcessingResidualBytes
        )
        await MemoryLedger.flushPendingUpdates()
        let claim = await MemoryLedger.claimCurrentUnattributed(
            epoch: residualEpoch,
            requestedBytes: requestedBytes
        )

        let tag: String
        let function: String
        let kind: String
        let note: String

        switch claim.target {
        case .owner:
            tag = "capture.screenCapture.observedResidual"
            function = "capture.screen_capture"
            kind = "screen-capture-residual"
            note = "epoch-arbited-current-unattributed"
        case .concurrent:
            tag = concurrentResidualTag
            function = concurrentResidualFunction
            kind = "concurrent-capture-processing-residual"
            note = "epoch-arbited-current-unattributed"
        case .none:
            return
        }

        tracker.setRetained(
            tag: tag,
            function: function,
            kind: kind,
            note: note,
            unit: "samples",
            bytes: claim.bytes,
            reason: reason,
            delay: 0
        )
    }

    private final class Tracker: @unchecked Sendable {
        private struct Entry {
            var bytes: Int64
            var count: Int
            var function: String
            var kind: String
            var note: String?
            var unit: String
        }

        private let lock = NSLock()
        private var entriesByTag: [String: Entry] = [:]
        private var retainedGenerationByTag: [String: UInt64] = [:]

        func setRetained(
            tag: String,
            function: String,
            kind: String,
            note: String?,
            unit: String,
            bytes: Int64,
            reason: String,
            delay: TimeInterval
        ) {
            let generation: UInt64

            lock.lock()
            var entry = entriesByTag[tag] ?? Entry(
                bytes: 0,
                count: 0,
                function: function,
                kind: kind,
                note: note,
                unit: unit
            )
            entry.bytes = max(0, bytes)
            entry.count = entry.bytes > 0 ? 1 : 0
            entry.function = function
            entry.kind = kind
            entry.note = note
            entry.unit = unit
            entriesByTag[tag] = entry
            generation = (retainedGenerationByTag[tag] ?? 0) + 1
            retainedGenerationByTag[tag] = generation
            lock.unlock()

            publish(tag: tag, entry: entry)
            MemoryLedger.emitSummary(
                reason: reason,
                category: .capture,
                minIntervalSeconds: 1,
                force: true
            )

            let boundedDelay = max(0, delay)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + boundedDelay) { [self] in
                clearRetainedIfCurrent(tag: tag, generation: generation, reason: reason)
            }
        }

        private func clearRetainedIfCurrent(tag: String, generation: UInt64, reason: String) {
            lock.lock()
            guard retainedGenerationByTag[tag] == generation else {
                lock.unlock()
                return
            }

            var entry = entriesByTag[tag] ?? Entry(
                bytes: 0,
                count: 0,
                function: "capture.screen_capture",
                kind: "screen-capture-residual",
                note: "observed-unattributed",
                unit: "samples"
            )
            entry.bytes = 0
            entry.count = 0
            entriesByTag[tag] = entry
            lock.unlock()

            publish(tag: tag, entry: entry)
            MemoryLedger.emitSummary(
                reason: reason,
                category: .capture,
                minIntervalSeconds: 1
            )
        }

        private func publish(tag: String, entry: Entry) {
            MemoryLedger.set(
                tag: tag,
                bytes: entry.bytes,
                count: entry.count,
                unit: entry.unit,
                function: entry.function,
                kind: entry.kind,
                note: entry.note,
                category: .inferred
            )
        }
    }
}

/// Service that uses legacy CGWindowList API for screen capture
/// Unlike ScreenCaptureKit, this approach:
/// - Does NOT show the purple privacy indicator
/// - Uses polling driven by CaptureManager
/// - Works on older macOS versions
/// - Filters excluded apps and private windows on EVERY capture
public actor CGWindowListCapture {
    private static let memoryLedgerDisplaySurfaceTag = "capture.screenCapture.displaySurface"
    private static let memoryLedgerIOSurfacePoolTag = "capture.screenCapture.ioSurfacePool"
    private static let memoryLedgerCompositorBackingTag = "capture.screenCapture.compositorBacking"
    private static let memoryLedgerRedactionSurfaceTag = "capture.screenCapture.redactionSurface"
    private static let memoryLedgerSummaryIntervalSeconds: TimeInterval = 5

    // MARK: - Properties

    nonisolated(unsafe) private var currentDisplayID: CGWindowID?
    private var isActive = false
    private var currentConfig: CaptureConfig?
    private let screenLockStateMonitor = ScreenLockStateMonitor()
    private var lastCaptureBlockReason: String?

    /// Track if array-based capture has been tested and found broken
    /// Once we know it's broken, skip directly to fallback masking
    private var arrayCaptureBroken = false

    private struct RedactionWindowContext: Sendable {
        let reason: String
        let appBundleID: String?
        let appName: String?
    }

    enum ConferenceROIPlanner {
        struct WindowVisibilityCandidate: Equatable {
            let windowID: CGWindowID
            let windowBounds: CGRect?
            let occludesBackgroundWindows: Bool

            init(
                windowID: CGWindowID,
                windowBounds: CGRect?,
                occludesBackgroundWindows: Bool = true
            ) {
                self.windowID = windowID
                self.windowBounds = windowBounds
                self.occludesBackgroundWindows = occludesBackgroundWindows
            }
        }

        static func normalizedVisionRegionOfInterest(
            windowBounds: CGRect?,
            displayBounds: CGRect
        ) -> CGRect? {
            guard let windowBounds else {
                return nil
            }

            guard displayBounds.width > 1, displayBounds.height > 1 else {
                return nil
            }

            let intersection = windowBounds.intersection(displayBounds)
            guard !intersection.isNull, intersection.width > 1, intersection.height > 1 else {
                return nil
            }

            let normalizedMinX = (intersection.minX - displayBounds.minX) / displayBounds.width
            let normalizedMaxX = (intersection.maxX - displayBounds.minX) / displayBounds.width
            let normalizedTopY = (intersection.minY - displayBounds.minY) / displayBounds.height
            let normalizedBottomY = (intersection.maxY - displayBounds.minY) / displayBounds.height

            let minX = max(0, min(1, normalizedMinX))
            let maxX = max(minX, min(1, normalizedMaxX))
            // Vision normalized coordinates use a lower-left origin.
            let minY = max(0, min(1, 1 - normalizedBottomY))
            let maxY = max(minY, min(1, 1 - normalizedTopY))
            let roi = CGRect(
                x: minX,
                y: minY,
                width: maxX - minX,
                height: maxY - minY
            )

            guard roi.width > 0.001, roi.height > 0.001 else {
                return nil
            }

            return roi
        }

        static func visibleWindowIDs(
            from orderedWindows: [WindowVisibilityCandidate],
            displayBounds: CGRect
        ) -> Set<CGWindowID> {
            guard !orderedWindows.isEmpty,
                  displayBounds.width > 1,
                  displayBounds.height > 1 else {
                return []
            }

            var visibleWindowIDs = Set<CGWindowID>()

            for (index, window) in orderedWindows.enumerated() {
                guard let windowBounds = window.windowBounds else {
                    continue
                }

                let clampedWindowBounds = windowBounds.intersection(displayBounds)
                guard !clampedWindowBounds.isNull,
                      clampedWindowBounds.width > 1,
                      clampedWindowBounds.height > 1 else {
                    continue
                }

                var visibleRegions = [clampedWindowBounds]
                for frontIndex in 0..<index {
                    let frontWindow = orderedWindows[frontIndex]
                    guard frontWindow.occludesBackgroundWindows,
                          let frontWindowBounds = frontWindow.windowBounds else {
                        continue
                    }

                    let clampedFrontWindowBounds = frontWindowBounds.intersection(displayBounds)
                    guard !clampedFrontWindowBounds.isNull,
                          clampedFrontWindowBounds.width > 1,
                          clampedFrontWindowBounds.height > 1 else {
                        continue
                    }

                    visibleRegions = subtractRect(
                        clampedFrontWindowBounds,
                        from: visibleRegions
                    )
                    if visibleRegions.isEmpty {
                        break
                    }
                }

                if visibleRegions.contains(where: { $0.width > 1 && $0.height > 1 }) {
                    visibleWindowIDs.insert(window.windowID)
                }
            }

            return visibleWindowIDs
        }

        static func shouldUseAsOcclusionBlocker(
            ownerName: String,
            appBundleID: String?,
            windowLayer: Int,
            windowBounds: CGRect?,
            displayBounds: CGRect
        ) -> Bool {
            // CGWindow metadata cannot prove per-pixel opacity (including alpha=1
            // panels). Conservatively scan conference ROIs behind other windows.
            false
        }

        private static func subtractRect(_ subtractor: CGRect, from rects: [CGRect]) -> [CGRect] {
            var result: [CGRect] = []

            for rect in rects {
                let intersection = rect.intersection(subtractor)

                if intersection.isNull || intersection.isEmpty {
                    result.append(rect)
                    continue
                }

                if subtractor.contains(rect) {
                    continue
                }

                if intersection.minY > rect.minY {
                    result.append(CGRect(
                        x: rect.minX,
                        y: rect.minY,
                        width: rect.width,
                        height: intersection.minY - rect.minY
                    ))
                }

                if intersection.maxY < rect.maxY {
                    result.append(CGRect(
                        x: rect.minX,
                        y: intersection.maxY,
                        width: rect.width,
                        height: rect.maxY - intersection.maxY
                    ))
                }

                if intersection.minX > rect.minX {
                    result.append(CGRect(
                        x: rect.minX,
                        y: intersection.minY,
                        width: intersection.minX - rect.minX,
                        height: intersection.height
                    ))
                }

                if intersection.maxX < rect.maxX {
                    result.append(CGRect(
                        x: intersection.maxX,
                        y: intersection.minY,
                        width: rect.maxX - intersection.maxX,
                        height: intersection.height
                    ))
                }
            }

            return result
        }
    }

    struct RedactionSummary: Sendable {
        let reason: String
        let appBundleID: String?
        let appName: String?
    }

    struct VisibleWindowContext: Sendable {
        let windowID: CGWindowID
        let ownerPID: pid_t?
        let appBundleID: String?
        let appName: String?
        let windowName: String?
        let browserURL: String?
        let windowLayer: Int
        let windowBounds: CGRect?
    }

    /// Call lifetime and pixel visibility are separate: hidden windows can still host active calls.
    struct ConferenceWindowSelection: Sendable {
        let tracked: [VisibleWindowContext]
        let visible: [VisibleWindowContext]

        init(
            contexts: [VisibleWindowContext],
            visibleWindowIDs: Set<CGWindowID>,
            redactedWindowIDs: Set<CGWindowID>
        ) {
            tracked = contexts.filter { !redactedWindowIDs.contains($0.windowID) }
            visible = tracked.filter { visibleWindowIDs.contains($0.windowID) }
        }
    }

    private struct ConferenceCallIdentity: Sendable {
        let id: String
    }

    private struct ConferenceWindowMatch: Sendable {
        let context: VisibleWindowContext
        let match: ConferenceSessionMatch
        let callIdentity: ConferenceCallIdentity
    }

    private struct SystemMediaCaptureState: Sendable {
        let cameraInUse: Bool
        let microphoneInUse: Bool

        var hasActiveCapture: Bool {
            cameraInUse || microphoneInUse
        }
    }

    private struct ExclusionComputationResult: Sendable {
        let includedCaptureWindowIDs: [CGWindowID]
        let excludedWindowIDs: Set<CGWindowID>
        let redactedWindowIDs: Set<CGWindowID>
        let redactionContextByWindowID: [CGWindowID: RedactionWindowContext]
        let redactionWindowOrder: [CGWindowID]
        let visibleWindowContext: VisibleWindowContext?
        let conferenceWindowContexts: ConferenceWindowSelection
        let captureBlockReason: String?
    }

    // CGImage is an immutable Core Graphics object safe to transfer after rendering.
    struct FilteredCaptureResult: @unchecked Sendable {
        let image: CGImage
        let visibleExcludedWindowIDs: Set<CGWindowID>
    }

    private struct PrivateWindowDecisionState: Sendable {
        let ownerPID: pid_t
        let isPrivate: Bool
        let observedAt: Date
    }

    /// Positive private detections are retained briefly to avoid one-frame leaks during AX title transitions.
    private var privateWindowDecisionStateByWindowID: [CGWindowID: PrivateWindowDecisionState] = [:]
    private let privateWindowPositiveGraceInterval: TimeInterval = 6
    private let privateWindowStateRetentionInterval: TimeInterval = 90

    private let redactionBlurRadius: Double = 400
    private let redactionMaskCornerRadius: CGFloat = 12
    private let redactionBorderWidth: CGFloat = 2
    private let redactionCIContext = CIContext()
    private let conferenceFaceBlurProcessor = ConferenceFaceBlurProcessor()
    private var lastDisplaySurfaceBytes: Int64 = 0
    private var onConferenceFramePrivacyEvent: (@Sendable (ConferenceFramePrivacyEvent) async -> Void)?
    private var conferenceCallConsent = ConferenceCallConsentState()
    private let conferenceWindowImages: any ConferenceWindowImageProviding
    private let conferenceCallObserver: any ConferenceCallObserving
    private let conferenceObservationClock: @Sendable () -> Date

    init(
        conferenceCallObserver: any ConferenceCallObserving = ConferenceCallActivityProvider(),
        conferenceWindowImages: any ConferenceWindowImageProviding = ConferenceWindowImageProvider(),
        conferenceObservationClock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.conferenceWindowImages = conferenceWindowImages
        self.conferenceCallObserver = conferenceCallObserver
        self.conferenceObservationClock = conferenceObservationClock
    }

    private var lastConferenceObservationAt: Date?
    private var lastConferenceWindowSummary: String?
    private var capturePerformance = CapturePerformanceDiagnostics()
    private var cachedSystemMediaCaptureState = SystemMediaCaptureState(
        cameraInUse: false,
        microphoneInUse: false
    )
    private var cachedSystemMediaCaptureObservedAt = Date.distantPast
    private let systemMediaCaptureCacheInterval: TimeInterval = 0.75

    // MARK: - Lifecycle

    /// Start capturing frames with the given configuration
    /// - Parameters:
    ///   - config: Capture configuration
    ///   - displayID: The display to capture (defaults to main display if nil)
    func startCapture(
        config: CaptureConfig,
        displayID: CGDirectDisplayID? = nil
    ) async throws {
        guard !isActive else { return }

        self.currentConfig = config
        self.isActive = true
        self.lastCaptureBlockReason = nil
        self.conferenceCallConsent.reset()
        self.lastConferenceObservationAt = nil
        self.lastConferenceWindowSummary = nil
        self.capturePerformance = CapturePerformanceDiagnostics()
        self.screenLockStateMonitor.start()

        // Use provided display ID or fall back to main display
        self.currentDisplayID = displayID ?? CGMainDisplayID()
    }

    /// Stop capturing frames
    func stopCapture() async throws {
        guard isActive else { return }

        isActive = false
        lastCaptureBlockReason = nil
        conferenceCallConsent.reset()
        lastConferenceObservationAt = nil
        lastConferenceWindowSummary = nil
        let reports = capturePerformance.flush(at: CapturePerformanceFrame.now())
        capturePerformance.emit(reports)
        screenLockStateMonitor.stop()
        lastDisplaySurfaceBytes = 0
        updatePersistentCaptureNativeLedger()
    }

    /// Update capture configuration
    func updateConfig(_ config: CaptureConfig) async throws {
        self.currentConfig = config
        // No need to update excluded windows here - they're computed on every capture
    }

    /// Check if currently capturing
    var isCapturing: Bool {
        isActive
    }

    /// Get current configuration
    func getConfig() -> CaptureConfig? {
        currentConfig
    }

    func setOnConferenceFramePrivacyEvent(
        _ callback: (@Sendable (ConferenceFramePrivacyEvent) async -> Void)?
    ) {
        onConferenceFramePrivacyEvent = callback
    }

    func disableFaceBlurForConferenceCall(callID: String) -> Bool {
        let normalizedCallID = callID.trimmingCharacters(in: .whitespacesAndNewlines)
        let freshnessInterval = max(8, (currentConfig?.captureIntervalSeconds ?? 2) * 3)
        guard isActive, !normalizedCallID.isEmpty,
              let lastConferenceObservationAt,
              conferenceObservationClock().timeIntervalSince(lastConferenceObservationAt) <= freshnessInterval else {
            return false
        }
        return conferenceCallConsent.disableFaceBlur(callID: normalizedCallID)
    }

    // MARK: - Private Helpers

    func captureFrame(displayID: CGDirectDisplayID) async -> CapturedFrame? {
        currentDisplayID = displayID
        return await captureFrameInternal(displayID: displayID)?.materialize()
    }

    /// Capture a single frame with real-time filtering of excluded apps and private windows
    func captureCandidate(displayID: CGDirectDisplayID) async -> CaptureFrameCandidate? {
        guard isActive else { return nil }
        return await captureFrameInternal(displayID: displayID)
    }

    private func captureFrameInternal(displayID: CGWindowID) async -> CaptureFrameCandidate? {
        guard isActive, let config = currentConfig else { return nil }
        let performance = CapturePerformanceFrame()
        let performanceStart = CapturePerformanceFrame.now()
        var completed = false
        defer {
            performance.record(.total, since: performanceStart)
            performance.increment(completed ? .completed : .dropped)
            let reports = capturePerformance.record(performance.snapshot(), at: CapturePerformanceFrame.now())
            capturePerformance.emit(reports)
        }
        let residualEpoch = await MemoryLedger.beginResidualEpoch(
            ownerFunction: "capture.screen_capture",
            candidateConcurrentFunctions: [
                "processing.ocr.region_reocr",
                "processing.ocr.full_frame",
                "processing.extract_text",
                "processing.ocr.stage"
            ]
        )
        defer {
            Task(priority: .utility) {
                await MemoryLedger.endResidualEpoch(residualEpoch)
            }
        }

        let metadataStart = CapturePerformanceFrame.now()
        let systemMediaCaptureState = currentSystemMediaCaptureState()

        // Compute excluded window IDs for THIS capture (real-time filtering)
        let exclusionResult = await computeExcludedWindowIDs(
            config: config,
            displayID: displayID,
            systemMediaCaptureState: systemMediaCaptureState,
            performance: performance
        )
        performance.record(.metadata, since: metadataStart)
        let excludedIDs = exclusionResult.excludedWindowIDs

        if let captureBlockReason = screenLockStateMonitor.captureBlockReason() ?? exclusionResult.captureBlockReason {
            logCapturePauseIfNeeded(reason: captureBlockReason)
            return nil
        }
        logCaptureResumeIfNeeded()

        let sourceStart = CapturePerformanceFrame.now()
        let sourcesBeforeCapture = prepareConferenceWindowSources(
            windows: exclusionResult.conferenceWindowContexts,
            hasActiveMediaCapture: systemMediaCaptureState.hasActiveCapture)

        performance.record(.sourceSnapshots, since: sourceStart)

        // Capture the frame using CGWindowList with filtering
        let screenshotStart = CapturePerformanceFrame.now()
        let captureResult = captureWithFiltering(
            displayID: displayID,
            excludedWindowIDs: excludedIDs,
            includedWindowIDs: exclusionResult.includedCaptureWindowIDs,
            forceMasking: !exclusionResult.redactedWindowIDs.isEmpty
        )
        performance.record(.screenshot, since: screenshotStart)
        guard let captureResult else {
            Log.warning("[CGWindowListCapture] Failed to capture CGImage for displayID=\(displayID), excludedCount=\(excludedIDs.count)", category: .capture)
            return nil
        }
        let screenshotTime = Date()
        // Bracket the desktop capture before AX discovery or face processing can
        // delay the second source snapshot. Changed content/geometry is untrusted.
        let validationStart = CapturePerformanceFrame.now()
        let validatedWindowSources = validateConferenceWindowSources(sourcesBeforeCapture)
        performance.record(.sourceSnapshots, since: validationStart)
        performance.dimensions(width: captureResult.image.width, height: captureResult.image.height)
        // Best-effort capture-time OCR geometry. No AX calls, text or per-window captures.
        let geometryStart = CapturePerformanceFrame.now()
        let ocrRegions = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID) as? [[String: Any]]).flatMap {
                let displayBounds = CGDisplayBounds(displayID)
                var utilityByPID: [pid_t: Bool] = [:]
                var ignoredWindowIDs = Set<CGWindowID>()
                for window in $0 {
                    guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                          let id = window[kCGWindowNumber as String] as? CGWindowID,
                          pid != ProcessInfo.processInfo.processIdentifier,
                          pid != exclusionResult.visibleWindowContext?.ownerPID else { continue }
                    let isUtility = utilityByPID[pid] ?? {
                        let app = NSRunningApplication(processIdentifier: pid)
                        return app?.activationPolicy != .regular
                    }()
                    utilityByPID[pid] = isUtility
                    guard isUtility,
                          let dict = window[kCGWindowBounds as String] as? [String: Any],
                          let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary) else { continue }
                    let clipped = bounds.intersection(displayBounds)
                    // Background accessory/system apps can publish a screen-sized,
                    // nearly empty surface. It is not another application document.
                    if !clipped.isNull,
                       clipped.width * clipped.height >= displayBounds.width * displayBounds.height * 0.9 {
                        ignoredWindowIDs.insert(id)
                    }
                }
                return WindowOCRGeometry.normalizedRegions(windows: $0, displayBounds: displayBounds,
                    imageSize: CGSize(width: captureResult.image.width, height: captureResult.image.height),
                    excludedWindowIDs: excludedIDs, ignoredWindowIDs: ignoredWindowIDs)
            }
        performance.record(.ocrGeometry, since: geometryStart)
        // AX must never recover content deliberately masked out.
        let accessibilityStart = CapturePerformanceFrame.now()
        let axContext = exclusionResult.visibleWindowContext
        let axSnapshot = axContext.map { !excludedIDs.contains($0.windowID) && !exclusionResult.redactedWindowIDs.contains($0.windowID) } == true
            ? AccessibilitySnapshotCollector.collect(
                pid: axContext?.ownerPID, windowID: axContext?.windowID, windowBounds: axContext?.windowBounds,
                displayBounds: CGDisplayBounds(displayID), width: captureResult.image.width,
                height: captureResult.image.height, capturedAt: screenshotTime, capturedImage: captureResult.image)
            : nil
        performance.record(.accessibilitySnapshot, since: accessibilityStart)
        var cgImage = captureResult.image
        let displaySurfaceBytes = Self.estimatedImageSurfaceBytes(width: cgImage.width, height: cgImage.height)
        lastDisplaySurfaceBytes = displaySurfaceBytes
        updatePersistentCaptureNativeLedger()
        MemoryLedger.set(
            tag: Self.memoryLedgerDisplaySurfaceTag,
            bytes: displaySurfaceBytes,
            count: displaySurfaceBytes > 0 ? 1 : 0,
            unit: "surfaces",
            function: "capture.screen_capture",
            kind: "cgimage-surface",
            note: "estimated-native"
        )
        await CaptureScreenResidualMemoryLedger.emitObservedResidual(
            reason: "capture.screen_capture.memory",
            residualEpoch: residualEpoch
        )
        defer {
            MemoryLedger.set(
                tag: Self.memoryLedgerDisplaySurfaceTag,
                bytes: 0,
                count: 0,
                unit: "surfaces",
                function: "capture.screen_capture",
                kind: "cgimage-surface",
                note: "estimated-native"
            )
        }

        let visibleRedactedWindowIDs = captureResult
            .visibleExcludedWindowIDs
            .intersection(exclusionResult.redactedWindowIDs)
        let redactionSummary = summarizeRedaction(
            for: visibleRedactedWindowIDs,
            contextByWindowID: exclusionResult.redactionContextByWindowID,
            redactionOrder: exclusionResult.redactionWindowOrder
        )
        let visibleWindowContext = exclusionResult.visibleWindowContext
        guard let privacyImage = await applyConferencePrivacy(
            to: cgImage,
            windows: exclusionResult.conferenceWindowContexts,
            visibleWindowContext: visibleWindowContext,
            displayBounds: CGDisplayBounds(displayID),
            hasActiveMediaCapture: systemMediaCaptureState.hasActiveCapture,
            captureIntervalSeconds: config.captureIntervalSeconds,
            validatedWindowSources: validatedWindowSources,
            performance: performance
        ) else { return nil }
        cgImage = privacyImage

        // Get display info and captured image dimensions
        let width = cgImage.width
        let height = cgImage.height

        Log.verbose("[CGWindowListCapture] Frame captured: \(width)x\(height), excluded \(excludedIDs.count) windows", category: .capture)

        // Create captured frame
        let frame = CaptureFrameCandidate(
            image: cgImage,
            timestamp: screenshotTime,
            metadata: Self.frameMetadata(
                primary: visibleWindowContext,
                excludedWindowIDs: excludedIDs,
                redaction: redactionSummary,
                displayID: UInt32(displayID),
                ocrRegions: ocrRegions
            ),
            accessibilitySnapshot: axSnapshot
        )

        completed = true
        return frame
    }

    /// Compute which window IDs should be excluded based on current config
    /// Called on EVERY capture to ensure real-time filtering
    private func computeExcludedWindowIDs(
        config: CaptureConfig,
        displayID: CGWindowID,
        systemMediaCaptureState: SystemMediaCaptureState,
        performance: CapturePerformanceFrame
    ) async -> ExclusionComputationResult {
        var excludedIDs = Set<CGWindowID>()
        var captureEligibleWindowIDs: [CGWindowID] = []
        var redactedWindowIDs = Set<CGWindowID>()
        var redactionContextByWindowID: [CGWindowID: RedactionWindowContext] = [:]
        var redactionWindowOrder: [CGWindowID] = []
        var visibleWindowContext: VisibleWindowContext?
        var conferenceWindowContexts: [VisibleWindowContext] = []
        var visibilityCandidatesInOrder: [ConferenceROIPlanner.WindowVisibilityCandidate] = []
        var captureBlockReason: String?
        let foregroundPID = await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }

        enum BrowserURLLookupResult {
            case found(String)
            case unavailable
        }

        // Observe background/off-screen calls too; pixel capture eligibility is checked below.
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ExclusionComputationResult(
                includedCaptureWindowIDs: [],
                excludedWindowIDs: excludedIDs,
                redactedWindowIDs: redactedWindowIDs,
                redactionContextByWindowID: redactionContextByWindowID,
                redactionWindowOrder: redactionWindowOrder,
                visibleWindowContext: visibleWindowContext,
                conferenceWindowContexts: ConferenceWindowSelection(
                    contexts: [], visibleWindowIDs: [], redactedWindowIDs: []
                ),
                captureBlockReason: "window_list_unavailable"
            )
        }

        let windowTitlePatterns = normalizedPatterns(config.redactWindowTitlePatterns)
        let browserURLPatterns = normalizedPatterns(config.redactBrowserURLPatterns)

        let hasWindowTitlePatterns = !windowTitlePatterns.isEmpty
        let hasBrowserURLPatterns = !browserURLPatterns.isEmpty

        var bundleIDCache: [pid_t: String] = [:]
        var pidsWithoutBundleID = Set<pid_t>()
        var browserURLCache: [String: BrowserURLLookupResult] = [:]
        var privateWindowRedactionCache: [String: Bool] = [:]
        var privateModeByPID: [pid_t: Bool] = [:]
        var privateModeMissByPID = Set<pid_t>()
        var privateBrowserPIDs = Set<pid_t>()
        var privateCompanionCandidatesByPID: [pid_t: [(windowID: CGWindowID, bundleID: String?, ownerName: String)]] = [:]
        var seenWindowIDs = Set<CGWindowID>()
        let decisionTimestamp = Date()
        let displayBounds = CGDisplayBounds(displayID)
        let metadataWindowID = ForegroundWindowSelection.preferredWindowID(
            in: windowList,
            foregroundPID: foregroundPID,
            displayBounds: displayBounds,
            allowOtherApps: config.recordAllDisplays,
            bundleIDForPID: { pid in
                if let cached = bundleIDCache[pid] { return cached }
                guard !pidsWithoutBundleID.contains(pid) else { return nil }
                let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                if let bundleID { bundleIDCache[pid] = bundleID }
                else { pidsWithoutBundleID.insert(pid) }
                return bundleID
            }
        )

        func cachedBrowserURL(
            ownerPID: pid_t,
            bundleID: String,
            ownerName: String,
            windowName: String
        ) async -> String? {
            let windowCacheKey = normalizedWindowCacheKey(windowName: windowName, ownerName: ownerName)
            let browserURLCacheKey = "\(ownerPID)|\(windowCacheKey.lowercased())"

            if let cachedResult = browserURLCache[browserURLCacheKey] {
                performance.increment(.urlCacheHits)
                switch cachedResult {
                case let .found(cachedURL):
                    return cachedURL
                case .unavailable:
                    return nil
                }
            }

            performance.increment(.urlLookups)
            let urlStart = CapturePerformanceFrame.now()
            defer { performance.record(.browserURL, since: urlStart) }
            let fetchedURL = await BrowserURLExtractor.getURLForWindow(
                bundleID: bundleID,
                pid: ownerPID,
                windowCacheKey: windowCacheKey,
                performance: performance
            )?.trimmingCharacters(in: .whitespacesAndNewlines)

            if let fetchedURL, !fetchedURL.isEmpty {
                browserURLCache[browserURLCacheKey] = .found(fetchedURL)
                return fetchedURL
            }

            browserURLCache[browserURLCacheKey] = .unavailable
            performance.increment(.urlUnavailable)
            return nil
        }

        for windowInfo in windowList {
            guard let windowID = windowInfo[kCGWindowNumber as String] as? CGWindowID else { continue }
            let ownerName = windowInfo[kCGWindowOwnerName as String] as? String ?? "unknown"
            let windowName = windowInfo[kCGWindowName as String] as? String ?? ""
            let currentWindowBounds = windowBounds(from: windowInfo)
            let alpha = windowInfo[kCGWindowAlpha as String] as? Double ?? 0
            let isOnScreen = windowInfo[kCGWindowIsOnscreen as String] as? Bool ?? false

            var ownerPID: pid_t?
            var bundleID: String?
            if let pid = windowInfo[kCGWindowOwnerPID as String] as? pid_t {
                ownerPID = pid
                if let cachedBundleID = bundleIDCache[pid] {
                    bundleID = cachedBundleID
                } else if !pidsWithoutBundleID.contains(pid), let resolvedBundleID = bundleIDForPID(pid) {
                    bundleID = resolvedBundleID
                    bundleIDCache[pid] = resolvedBundleID
                } else {
                    pidsWithoutBundleID.insert(pid)
                }
            }

            let layer = windowInfo[kCGWindowLayer as String] as? Int ?? 0
            if layer == 0 && alpha > 0 && isOnScreen {
                captureEligibleWindowIDs.append(windowID)
            }
            let normalizedWindowName = normalizedWindowTitle(windowName)
            let appName = appDisplayName(ownerName: ownerName, bundleID: bundleID)
            let isCaptureEligible = isCaptureEligible(
                alpha: alpha,
                isOnScreen: isOnScreen,
                displayBounds: displayBounds,
                windowBounds: currentWindowBounds
            )
            let overlayQualified = layer != 0 && ConferenceSessionPrivacyPolicy.isLikelyConferenceOverlayWindow(
                layer: layer,
                ownerName: ownerName,
                bundleID: bundleID,
                windowName: windowName
            )
            var currentBrowserURL: String?

            guard isCaptureEligible else {
                // These windows never enter the pixel/redaction path, but an active call
                // in one must retain its session while another app or Space is in front.
                if layer == 0 || overlayQualified {
                    if let ownerPID, let bundleID, BrowserURLExtractor.isBrowser(bundleID) {
                        currentBrowserURL = await cachedBrowserURL(
                            ownerPID: ownerPID, bundleID: bundleID,
                            ownerName: ownerName, windowName: windowName
                        )
                    }
                    conferenceWindowContexts.append(VisibleWindowContext(
                        windowID: windowID, ownerPID: ownerPID, appBundleID: bundleID,
                        appName: appName, windowName: normalizedWindowName,
                        browserURL: currentBrowserURL, windowLayer: layer,
                        windowBounds: currentWindowBounds
                    ))
                }
                continue
            }

            visibilityCandidatesInOrder.append(
                ConferenceROIPlanner.WindowVisibilityCandidate(
                    windowID: windowID,
                    windowBounds: currentWindowBounds,
                    occludesBackgroundWindows: ConferenceROIPlanner.shouldUseAsOcclusionBlocker(
                        ownerName: ownerName,
                        appBundleID: bundleID,
                        windowLayer: layer,
                        windowBounds: currentWindowBounds,
                        displayBounds: displayBounds
                    )
                )
            )

            if layer != 0 {
                if overlayQualified {
                    conferenceWindowContexts.append(
                        VisibleWindowContext(
                            windowID: windowID,
                            ownerPID: ownerPID,
                            appBundleID: bundleID,
                            appName: appName,
                            windowName: normalizedWindowName,
                            browserURL: nil,
                            windowLayer: layer,
                            windowBounds: currentWindowBounds
                        )
                    )
                }
                continue
            }
            seenWindowIDs.insert(windowID)

            if captureBlockReason == nil {
                captureBlockReason = Self.captureBlockReason(ownerName: ownerName, bundleID: bundleID)
            }

            if visibleWindowContext == nil, windowID == metadataWindowID {
                visibleWindowContext = VisibleWindowContext(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    appBundleID: bundleID,
                    appName: appName,
                    windowName: normalizedWindowName,
                    browserURL: nil,
                    windowLayer: layer,
                    windowBounds: currentWindowBounds
                )
            }

            if let ownerPID,
               let bundleID,
               BrowserURLExtractor.isBrowser(bundleID) {
                currentBrowserURL = await cachedBrowserURL(
                    ownerPID: ownerPID,
                    bundleID: bundleID,
                    ownerName: ownerName,
                    windowName: windowName
                )
                if visibleWindowContext?.browserURL == nil,
                   visibleWindowContext?.windowID == windowID,
                   let currentBrowserURL {
                    visibleWindowContext = VisibleWindowContext(
                        windowID: visibleWindowContext?.windowID ?? windowID,
                        ownerPID: visibleWindowContext?.ownerPID ?? ownerPID,
                        appBundleID: visibleWindowContext?.appBundleID,
                        appName: visibleWindowContext?.appName,
                        windowName: visibleWindowContext?.windowName,
                        browserURL: currentBrowserURL,
                        windowLayer: visibleWindowContext?.windowLayer ?? 0,
                        windowBounds: visibleWindowContext?.windowBounds
                    )
                }
            }

            conferenceWindowContexts.append(
                VisibleWindowContext(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    appBundleID: bundleID,
                    appName: appName,
                    windowName: normalizedWindowName,
                    browserURL: currentBrowserURL,
                    windowLayer: layer,
                    windowBounds: currentWindowBounds
                )
            )

            if let ownerPID,
               let bundleID,
               BrowserURLExtractor.isBrowser(bundleID),
               windowName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                privateCompanionCandidatesByPID[ownerPID, default: []].append(
                    (windowID: windowID, bundleID: bundleID, ownerName: ownerName)
                )
            }

            // Check 1: Excluded app bundle IDs (check by bundle ID from PID)
            if let bundleID, config.excludedAppBundleIDs.contains(bundleID) {
                Log.debug("[Exclusion] EXCLUDING app window: '\(windowName)' from \(ownerName) (bundleID: \(bundleID))", category: .capture)
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                if redactionContextByWindowID[windowID] == nil {
                    redactionWindowOrder.append(windowID)
                    let displayName = appDisplayName(ownerName: ownerName, bundleID: bundleID)
                    redactionContextByWindowID[windowID] = RedactionWindowContext(
                        reason: "Excluded app: \(displayName)",
                        appBundleID: bundleID,
                        appName: displayName
                    )
                }
                continue
            }

            // Check 2: Private/incognito redaction via AXTitle markers.
            if config.excludePrivateWindows,
               let ownerPID,
               let bundleID,
               BrowserURLExtractor.isBrowser(bundleID) {
                let windowCacheKey = normalizedWindowCacheKey(windowName: windowName, ownerName: ownerName)
                let privateCacheKey = "\(ownerPID)|\(windowCacheKey.lowercased())"

                let usedCache: Bool
                let usedPIDModeCache: Bool
                let rawAXDetectionResult: Bool?
                let rawAppleScriptModeDetectionResult: Bool?
                let detectedByAXOrCache: Bool
                if let cached = privateWindowRedactionCache[privateCacheKey] {
                    usedCache = true
                    usedPIDModeCache = false
                    rawAXDetectionResult = cached
                    rawAppleScriptModeDetectionResult = nil
                    detectedByAXOrCache = cached
                } else {
                    usedCache = false
                    rawAXDetectionResult = PrivateWindowDetector.isPrivateWindowViaAXTitle(
                        pid: ownerPID,
                        windowTitle: windowName,
                        bundleID: bundleID
                    )
                    let axDetected = rawAXDetectionResult ?? false
                    if axDetected {
                        usedPIDModeCache = false
                        rawAppleScriptModeDetectionResult = nil
                    } else if let cachedModeResult = privateModeByPID[ownerPID] {
                        usedPIDModeCache = true
                        rawAppleScriptModeDetectionResult = cachedModeResult
                    } else if privateModeMissByPID.contains(ownerPID) {
                        usedPIDModeCache = true
                        rawAppleScriptModeDetectionResult = nil
                    } else {
                        usedPIDModeCache = false
                        rawAppleScriptModeDetectionResult = await BrowserURLExtractor.isPrivateModeViaAppleScript(
                            bundleID: bundleID,
                            pid: ownerPID,
                            windowCacheKey: windowCacheKey
                        )
                        if let modeResult = rawAppleScriptModeDetectionResult {
                            privateModeByPID[ownerPID] = modeResult
                        } else {
                            privateModeMissByPID.insert(ownerPID)
                        }
                    }
                    let detected = axDetected || (rawAppleScriptModeDetectionResult ?? false)
                    privateWindowRedactionCache[privateCacheKey] = detected
                    detectedByAXOrCache = detected
                }

                var sourceLabel = usedCache ? "cache" : "ax"
                if !usedCache, rawAXDetectionResult != true, rawAppleScriptModeDetectionResult == true {
                    sourceLabel = "applescript-mode"
                } else if !usedCache, rawAXDetectionResult == false, rawAppleScriptModeDetectionResult == false {
                    sourceLabel = "ax+applescript-mode"
                } else if !usedCache, rawAXDetectionResult == false, rawAppleScriptModeDetectionResult == nil, usedPIDModeCache {
                    sourceLabel = "ax+applescript-mode-miss-cache"
                }
                if !usedCache, usedPIDModeCache, sourceLabel == "applescript-mode" || sourceLabel == "ax+applescript-mode" {
                    sourceLabel += "+pid-cache"
                }
                var shouldRedactPrivateWindow = detectedByAXOrCache
                let existingState = privateWindowDecisionStateByWindowID[windowID]

                if detectedByAXOrCache {
                    privateWindowDecisionStateByWindowID[windowID] = PrivateWindowDecisionState(
                        ownerPID: ownerPID,
                        isPrivate: true,
                        observedAt: decisionTimestamp
                    )
                } else if let existingState,
                          existingState.ownerPID == ownerPID,
                          existingState.isPrivate,
                          decisionTimestamp.timeIntervalSince(existingState.observedAt) <= privateWindowPositiveGraceInterval {
                    shouldRedactPrivateWindow = true
                    sourceLabel += "+sticky"
                    tracePrivateRedaction(
                        "sticky-hit windowID=\(windowID) pid=\(ownerPID) age=\(String(format: "%.2fs", decisionTimestamp.timeIntervalSince(existingState.observedAt)))"
                    )
                } else {
                    privateWindowDecisionStateByWindowID[windowID] = PrivateWindowDecisionState(
                        ownerPID: ownerPID,
                        isPrivate: false,
                        observedAt: decisionTimestamp
                    )
                }

                tracePrivateRedaction(
                    "windowID=\(windowID) pid=\(ownerPID) bundleID=\(bundleID) title='\(tracePreview(windowName))' source=\(sourceLabel) axResult=\(rawAXDetectionResult.map { String($0) } ?? "nil") modeResult=\(rawAppleScriptModeDetectionResult.map { String($0) } ?? "nil") redact=\(shouldRedactPrivateWindow)"
                )

                if shouldRedactPrivateWindow {
                    privateBrowserPIDs.insert(ownerPID)
                    excludedIDs.insert(windowID)
                    redactedWindowIDs.insert(windowID)
                    if redactionContextByWindowID[windowID] == nil {
                        redactionWindowOrder.append(windowID)
                        redactionContextByWindowID[windowID] = RedactionWindowContext(
                            reason: "Private/incognito browsing window",
                            appBundleID: bundleID,
                            appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                        )
                    }
                    Log.debug("[Redaction] Redacting private/incognito window \(windowID) via \(sourceLabel)", category: .capture)
                    continue
                }
            }

            // Check 3: Explicit window title redaction rules (case-insensitive substring)
            if hasWindowTitlePatterns,
               let matchedPattern = firstMatchingPattern(in: windowName, patterns: windowTitlePatterns) {
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                if redactionContextByWindowID[windowID] == nil {
                    redactionWindowOrder.append(windowID)
                    redactionContextByWindowID[windowID] = RedactionWindowContext(
                        reason: "Window title matches '\(matchedPattern)'",
                        appBundleID: bundleID,
                        appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                    )
                }
                Log.debug("[Redaction] Redacting window \(windowID) by title rule '\(matchedPattern)'", category: .capture)
                continue
            }

            guard hasBrowserURLPatterns else {
                continue
            }

            // Fast path: if URL rule text appears in the visible window title, redact immediately.
            if let matchedPattern = firstMatchingPattern(in: windowName, patterns: browserURLPatterns) {
                excludedIDs.insert(windowID)
                redactedWindowIDs.insert(windowID)
                if redactionContextByWindowID[windowID] == nil {
                    redactionWindowOrder.append(windowID)
                    redactionContextByWindowID[windowID] = RedactionWindowContext(
                        reason: "Browser URL matches '\(matchedPattern)'",
                        appBundleID: bundleID,
                        appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                    )
                }
                Log.debug("[Redaction] Redacting window \(windowID) by URL rule text in title '\(matchedPattern)'", category: .capture)
                continue
            }

            // Slow path: query browser URL for this visible browser window.
            guard let ownerPID, let bundleID, BrowserURLExtractor.isBrowser(bundleID) else {
                continue
            }

            let browserURL: String?
            if let currentBrowserURL {
                browserURL = currentBrowserURL
            } else {
                browserURL = await cachedBrowserURL(
                    ownerPID: ownerPID,
                    bundleID: bundleID,
                    ownerName: ownerName,
                    windowName: windowName
                )
            }

            guard let browserURL,
                  let matchedPattern = firstMatchingPattern(in: browserURL, patterns: browserURLPatterns) else {
                continue
            }

            excludedIDs.insert(windowID)
            redactedWindowIDs.insert(windowID)
            if redactionContextByWindowID[windowID] == nil {
                redactionWindowOrder.append(windowID)
                redactionContextByWindowID[windowID] = RedactionWindowContext(
                    reason: "Browser URL matches '\(matchedPattern)'",
                    appBundleID: bundleID,
                    appName: appDisplayName(ownerName: ownerName, bundleID: bundleID)
                )
            }
            Log.debug("[Redaction] Redacting window \(windowID) by URL rule '\(matchedPattern)'", category: .capture)

        }

        for ownerPID in privateBrowserPIDs {
            guard let candidates = privateCompanionCandidatesByPID[ownerPID] else { continue }
            for candidate in candidates {
                guard !excludedIDs.contains(candidate.windowID) else { continue }

                excludedIDs.insert(candidate.windowID)
                redactedWindowIDs.insert(candidate.windowID)
                if redactionContextByWindowID[candidate.windowID] == nil {
                    redactionWindowOrder.append(candidate.windowID)
                    redactionContextByWindowID[candidate.windowID] = RedactionWindowContext(
                        reason: "Private/incognito companion window",
                        appBundleID: candidate.bundleID,
                        appName: appDisplayName(ownerName: candidate.ownerName, bundleID: candidate.bundleID)
                    )
                }

                tracePrivateRedaction(
                    "companion-redaction windowID=\(candidate.windowID) pid=\(ownerPID)"
                )
                Log.debug(
                    "[Redaction] Redacting private/incognito companion window \(candidate.windowID) for pid \(ownerPID)",
                    category: .capture
                )
            }
        }

        privateWindowDecisionStateByWindowID = privateWindowDecisionStateByWindowID.filter { windowID, state in
            if seenWindowIDs.contains(windowID) {
                return true
            }

            return decisionTimestamp.timeIntervalSince(state.observedAt) <= privateWindowStateRetentionInterval
        }

        let visibleWindowIDs = ConferenceROIPlanner.visibleWindowIDs(
            from: visibilityCandidatesInOrder,
            displayBounds: displayBounds
        )
        let conferenceWindows = ConferenceWindowSelection(
            contexts: conferenceWindowContexts, visibleWindowIDs: visibleWindowIDs,
            redactedWindowIDs: redactedWindowIDs
        )

        return ExclusionComputationResult(
            includedCaptureWindowIDs: captureEligibleWindowIDs.filter { !excludedIDs.contains($0) },
            excludedWindowIDs: excludedIDs,
            redactedWindowIDs: redactedWindowIDs,
            redactionContextByWindowID: redactionContextByWindowID,
            redactionWindowOrder: redactionWindowOrder,
            visibleWindowContext: visibleWindowContext,
            conferenceWindowContexts: conferenceWindows,
            captureBlockReason: captureBlockReason
        )
    }

    /// Get bundle ID for a process ID
    private func bundleIDForPID(_ pid: pid_t) -> String? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return app.bundleIdentifier
    }

    private func isCaptureEligible(
        alpha: Double,
        isOnScreen: Bool,
        displayBounds: CGRect,
        windowBounds: CGRect?
    ) -> Bool {
        guard alpha > 0,
              isOnScreen,
              let windowBounds,
              windowBounds.intersects(displayBounds) else {
            return false
        }

        return true
    }

    private func currentSystemMediaCaptureState() -> SystemMediaCaptureState {
        let now = Date()
        if now.timeIntervalSince(cachedSystemMediaCaptureObservedAt) < systemMediaCaptureCacheInterval {
            return cachedSystemMediaCaptureState
        }

        let updatedState = Self.readSystemMediaCaptureState()
        cachedSystemMediaCaptureState = updatedState
        cachedSystemMediaCaptureObservedAt = now
        return updatedState
    }

    nonisolated private static func readSystemMediaCaptureState() -> SystemMediaCaptureState {
        let cameraInUse = AVCaptureDevice.default(for: .video)?.isInUseByAnotherApplication ?? false
        let microphoneInUse = AVCaptureDevice.default(for: .audio)?.isInUseByAnotherApplication ?? false
        return SystemMediaCaptureState(
            cameraInUse: cameraInUse,
            microphoneInUse: microphoneInUse
        )
    }

    /// Capture only sources that can be needed behind an already consented
    /// foreground window. Keep at most two source surfaces per desktop frame.
    func prepareConferenceWindowSources(
        windows: ConferenceWindowSelection, hasActiveMediaCapture: Bool
    ) -> [CGWindowID: ConferenceWindowImageSnapshot] {
        let visibleIDs = Set(windows.visible.map(\.windowID))
        let matches = matchedConferenceWindows(from: windows.tracked, hasActiveMediaCapture: hasActiveMediaCapture)
        var consentedBounds: [CGRect] = []
        var sources: [CGWindowID: ConferenceWindowImageSnapshot] = [:]
        for match in matches where visibleIDs.contains(match.context.windowID) {
            guard let bounds = match.context.windowBounds else { continue }
            if conferenceCallConsent.shouldBypassFaceBlur(for: match.callIdentity.id) {
                consentedBounds.append(bounds)
            } else if sources.count < 2, consentedBounds.contains(where: { $0.intersects(bounds) }),
                      let source = conferenceWindowImages.snapshot(for: match.context.windowID),
                      source.bounds == bounds, source.ownerPID == match.context.ownerPID,
                      ConferenceWindowImageProvider.isReadable(source.image) {
                sources[match.context.windowID] = source
            }
        }
        return sources
    }

    /// Only byte-identical source content with the same owner and geometry on
    /// both sides of the desktop capture may supply masks or a no-face decision.
    func validateConferenceWindowSources(
        _ before: [CGWindowID: ConferenceWindowImageSnapshot]
    ) -> [CGWindowID: ConferenceWindowImageSnapshot] {
        var validated: [CGWindowID: ConferenceWindowImageSnapshot] = [:]
        for (windowID, source) in before {
            if let after = conferenceWindowImages.snapshot(for: windowID),
               source.hasSameContent(as: after) {
                validated[windowID] = source
            }
        }
        return validated
    }

    /// The real pixel-processing stage accepts a captured image and observed
    /// metadata, so integration tests can replay it without screen capture or a call.
    func applyConferencePrivacy(
        to image: CGImage,
        windows: ConferenceWindowSelection,
        visibleWindowContext: VisibleWindowContext?,
        displayBounds: CGRect,
        hasActiveMediaCapture: Bool,
        captureIntervalSeconds: TimeInterval,
        validatedWindowSources: [CGWindowID: ConferenceWindowImageSnapshot] = [:],
        performance: CapturePerformanceFrame? = nil
    ) async -> CGImage? {
        let privacyStartedAt = CapturePerformanceFrame.now()
        var cgImage = image
        let conferenceWindowMatches = matchedConferenceWindows(
            from: windows.tracked,
            hasActiveMediaCapture: hasActiveMediaCapture
        )
        performance?.increment(.trackedWindows, by: windows.tracked.count)
        performance?.increment(.visibleWindows, by: windows.visible.count)
        performance?.increment(.conferenceWindows, by: conferenceWindowMatches.count)
        defer { performance?.record(.privacy, since: privacyStartedAt) }
        let observationTime = conferenceObservationClock()
        let freshnessInterval = max(8, captureIntervalSeconds * 3)
        if let lastConferenceObservationAt,
           observationTime.timeIntervalSince(lastConferenceObservationAt) > freshnessInterval {
            conferenceCallConsent.reset()
        }
        let activeCallIDs = conferenceCallConsent.observe(
            conferenceWindowMatches.map {
                ConferenceCallObservationTarget(identity: $0.callIdentity.id,
                                                pid: $0.context.ownerPID,
                                                windowTitle: $0.context.windowName)
            },
            using: PerformanceConferenceCallObserver(base: conferenceCallObserver, performance: performance),
            at: observationTime,
            uncertaintyGraceInterval: freshnessInterval
        )
        let activeConferenceMatches = conferenceWindowMatches.filter { activeCallIDs.contains($0.callIdentity.id) }
        lastConferenceObservationAt = observationTime
        let visibleConferenceWindowIDs = Set(windows.visible.map(\.windowID))
        let visibleMatches = conferenceWindowMatches.filter { visibleConferenceWindowIDs.contains($0.context.windowID) }
        let bypassedCount = visibleMatches.filter { conferenceCallConsent.shouldBypassFaceBlur(for: $0.callIdentity.id) }.count
        let verifiedCount = visibleMatches.filter { activeCallIDs.contains($0.callIdentity.id) }.count
        let windowSummary = "matched=\(conferenceWindowMatches.count) visible=\(visibleMatches.count) verified=\(verifiedCount) bypassed=\(bypassedCount) scanning=\(visibleMatches.count - bypassedCount)"
        if windowSummary != lastConferenceWindowSummary {
            lastConferenceWindowSummary = windowSummary
            Log.info("[ConferencePrivacy] Window processing changed: matched=\(conferenceWindowMatches.count) visible=\(visibleMatches.count) verified=\(verifiedCount) bypassed=\(bypassedCount) scanning=\(visibleMatches.count - bypassedCount)", category: .capture)
        }
        let preferredConferenceCallID = preferredConferenceCallID(
            from: activeConferenceMatches.filter { visibleConferenceWindowIDs.contains($0.context.windowID) },
            visibleWindowContext: visibleWindowContext
        )

        // Tracked contexts preserve front-to-back CGWindow ordering. Never
        // infer another window's face locations from consented foreground pixels.
        var consentedForegroundBounds: [CGRect] = []
        for conferenceWindowMatch in conferenceWindowMatches
            where visibleConferenceWindowIDs.contains(conferenceWindowMatch.context.windowID) {
            let conferenceContext = conferenceWindowMatch.context
            let conferenceMatch = conferenceWindowMatch.match
            let callIdentity = conferenceWindowMatch.callIdentity
            let callSessionID = activeCallIDs.contains(callIdentity.id)
                ? conferenceCallConsent.sessionID(for: callIdentity.id) : nil
            let isPreferredMenuCandidate = callIdentity.id == preferredConferenceCallID

            // Retained consent is dormant until the call is positively verified again.
            if conferenceCallConsent.shouldBypassFaceBlur(for: callIdentity.id) {
                performance?.increment(.consentBypassed)
                if let bounds = conferenceContext.windowBounds { consentedForegroundBounds.append(bounds) }
                await emitConferenceFramePrivacyOutcome(
                    conferenceMatch: conferenceMatch,
                    outcome: .consentBypassed,
                    appBundleID: conferenceContext.appBundleID,
                    faceCount: 0,
                    windowLayer: conferenceContext.windowLayer,
                    windowName: conferenceContext.windowName,
                    browserURL: conferenceContext.browserURL,
                    callID: callIdentity.id,
                    consentSessionID: callSessionID,
                    isPreferredMenuCandidate: isPreferredMenuCandidate
                )
                continue
            }

            guard let visionROI = ConferenceROIPlanner.normalizedVisionRegionOfInterest(
                windowBounds: conferenceContext.windowBounds,
                displayBounds: displayBounds
            ) else {
                performance?.increment(.fullWindowFallbacks)
                if let fallbackBlurredImage = makeBlurredConferenceWindowImage(
                    from: cgImage,
                    windowBounds: conferenceContext.windowBounds,
                    displayBounds: displayBounds,
                    performance: performance
                ) {
                    cgImage = fallbackBlurredImage
                    await emitConferenceFramePrivacyOutcome(
                        conferenceMatch: conferenceMatch,
                        outcome: .blurred,
                        appBundleID: conferenceContext.appBundleID,
                        faceCount: 0,
                        windowLayer: conferenceContext.windowLayer,
                        windowName: conferenceContext.windowName,
                        browserURL: conferenceContext.browserURL,
                        callID: callIdentity.id,
                        consentSessionID: callSessionID,
                        isPreferredMenuCandidate: isPreferredMenuCandidate
                    )
                    Log.warning(
                        "[ConferencePrivacy] Missing ROI for conference-matched window; applied full-window blur fallback for \(conferenceMatch.kind.rawValue) layer=\(conferenceContext.windowLayer) bounds=\(conferenceContext.windowBounds.map { String(describing: $0) } ?? "nil")",
                        category: .capture
                    )
                    continue
                }

                await emitConferenceFramePrivacyOutcome(
                    conferenceMatch: conferenceMatch,
                    outcome: .droppedDetectionFailure,
                    appBundleID: conferenceContext.appBundleID,
                    faceCount: 0,
                    windowLayer: conferenceContext.windowLayer,
                    windowName: conferenceContext.windowName,
                    browserURL: conferenceContext.browserURL,
                    callID: callIdentity.id,
                    consentSessionID: callSessionID,
                    isPreferredMenuCandidate: isPreferredMenuCandidate
                )
                Log.error(
                    "[ConferencePrivacy] Dropping frame after missing ROI and failed full-window blur fallback for \(conferenceMatch.kind.rawValue) layer=\(conferenceContext.windowLayer)",
                    category: .capture
                )
                return nil
            }

            do {
                performance?.increment(.faceWindows)
                let overlapsConsent = conferenceContext.windowBounds.map { bounds in
                    consentedForegroundBounds.contains { $0.intersects(bounds) }
                } ?? false
                let blurredResult = try await blurConferenceWindow(
                    in: cgImage, context: conferenceContext, regionOfInterest: visionROI,
                    displayBounds: displayBounds, useWindowSource: overlapsConsent,
                    validatedSource: validatedWindowSources[conferenceContext.windowID],
                    performance: performance
                )
                performance?.increment(.faces, by: blurredResult.faceCount)
                if let blurredImage = blurredResult.blurredImage {
                    cgImage = blurredImage
                    await emitConferenceFramePrivacyOutcome(
                        conferenceMatch: conferenceMatch,
                        outcome: .blurred,
                        appBundleID: conferenceContext.appBundleID,
                        faceCount: blurredResult.faceCount,
                        windowLayer: conferenceContext.windowLayer,
                        windowName: conferenceContext.windowName,
                        browserURL: conferenceContext.browserURL,
                        callID: callIdentity.id,
                        consentSessionID: callSessionID,
                        isPreferredMenuCandidate: isPreferredMenuCandidate
                    )
                } else {
                    await emitConferenceFramePrivacyOutcome(
                        conferenceMatch: conferenceMatch,
                        outcome: .noFacesDetected,
                        appBundleID: conferenceContext.appBundleID,
                        faceCount: 0,
                        windowLayer: conferenceContext.windowLayer,
                        windowName: conferenceContext.windowName,
                        browserURL: conferenceContext.browserURL,
                        callID: callIdentity.id,
                        consentSessionID: callSessionID,
                        isPreferredMenuCandidate: isPreferredMenuCandidate
                    )
                }
            } catch {
                performance?.increment(.fullWindowFallbacks)
                if let fallbackBlurredImage = makeBlurredConferenceWindowImage(
                    from: cgImage,
                    windowBounds: conferenceContext.windowBounds,
                    displayBounds: displayBounds,
                    performance: performance
                ) {
                    cgImage = fallbackBlurredImage
                    await emitConferenceFramePrivacyOutcome(
                        conferenceMatch: conferenceMatch,
                        outcome: .blurred,
                        appBundleID: conferenceContext.appBundleID,
                        faceCount: 0,
                        windowLayer: conferenceContext.windowLayer,
                        windowName: conferenceContext.windowName,
                        browserURL: conferenceContext.browserURL,
                        callID: callIdentity.id,
                        consentSessionID: callSessionID,
                        isPreferredMenuCandidate: isPreferredMenuCandidate
                    )
                    Log.warning(
                        "[ConferencePrivacy] Face detection failed; applied full-window blur fallback for \(conferenceMatch.kind.rawValue) layer=\(conferenceContext.windowLayer): \(error.localizedDescription)",
                        category: .capture
                    )
                } else {
                    await emitConferenceFramePrivacyOutcome(
                        conferenceMatch: conferenceMatch,
                        outcome: .droppedDetectionFailure,
                        appBundleID: conferenceContext.appBundleID,
                        faceCount: 0,
                        windowLayer: conferenceContext.windowLayer,
                        windowName: conferenceContext.windowName,
                        browserURL: conferenceContext.browserURL,
                        callID: callIdentity.id,
                        consentSessionID: callSessionID,
                        isPreferredMenuCandidate: isPreferredMenuCandidate
                    )
                    Log.error(
                        "[ConferencePrivacy] Dropping frame after face detection failure and failed full-window blur fallback for \(conferenceMatch.kind.rawValue) layer=\(conferenceContext.windowLayer): \(error.localizedDescription)",
                        category: .capture
                    )
                    return nil
                }
            }
        }

        return cgImage
    }

    private func blurConferenceWindow(
        in image: CGImage, context: VisibleWindowContext, regionOfInterest: CGRect,
        displayBounds: CGRect, useWindowSource: Bool,
        validatedSource: ConferenceWindowImageSnapshot?,
        performance: CapturePerformanceFrame?
    ) async throws -> ConferenceFaceBlurResult {
        guard useWindowSource, let windowBounds = context.windowBounds,
              let snapshot = validatedSource,
              snapshot.bounds == windowBounds, snapshot.ownerPID == context.ownerPID,
              ConferenceWindowImageProvider.isReadable(snapshot.image) else {
            // An unavailable window source must not silently disable protection.
            performance?.increment(.desktopFallbacks)
            return try await conferenceFaceBlurProcessor.blurFaces(
                in: image, regionOfInterest: regionOfInterest, configuration: .production, performance: performance)
        }
        performance?.increment(.isolatedSources)
        let source = snapshot.image
        let detection = try await conferenceFaceBlurProcessor.detectFaces(
            in: source, regionOfInterest: nil, configuration: .production, performance: performance)
        let masks = ConferenceWindowMaskProjection.project(
            detection.maskRects, sourceWidth: source.width, sourceHeight: source.height,
            windowBounds: windowBounds, displayBounds: displayBounds,
            imageWidth: image.width, imageHeight: image.height)
        let output = try await conferenceFaceBlurProcessor.applyBlurMasks(in: image, maskRects: masks, performance: performance)
        let sourceFaces = detection.normalizedFaceRects.map {
            CGRect(x: $0.minX * CGFloat(source.width), y: $0.minY * CGFloat(source.height),
                   width: $0.width * CGFloat(source.width), height: $0.height * CGFloat(source.height))
        }
        let faces = ConferenceWindowMaskProjection.project(
            sourceFaces, sourceWidth: source.width, sourceHeight: source.height,
            windowBounds: windowBounds, displayBounds: displayBounds,
            imageWidth: image.width, imageHeight: image.height).map {
                CGRect(x: $0.minX / CGFloat(image.width), y: $0.minY / CGFloat(image.height),
                       width: $0.width / CGFloat(image.width), height: $0.height / CGFloat(image.height))
            }
        return ConferenceFaceBlurResult(
            blurredImage: output, faceCount: masks.count,
            detectionDurationMs: detection.detectionDurationMs, detectionMode: detection.detectionMode,
            normalizedFaceRects: faces, maskRects: masks)
    }

    private func matchedConferenceWindows(
        from contexts: [VisibleWindowContext],
        hasActiveMediaCapture: Bool
    ) -> [ConferenceWindowMatch] {
        contexts.compactMap { context in
            guard let match = ConferenceSessionPrivacyPolicy.match(
                appBundleID: context.appBundleID,
                browserURL: context.browserURL,
                windowName: context.windowName,
                hasActiveMediaCapture: hasActiveMediaCapture
            ) else {
                return nil
            }

            return ConferenceWindowMatch(
                context: context,
                match: match,
                callIdentity: conferenceCallIdentity(
                    conferenceMatch: match,
                    context: context
                )
            )
        }
    }

    private func preferredConferenceCallID(
        from conferenceWindowMatches: [ConferenceWindowMatch],
        visibleWindowContext: VisibleWindowContext?
    ) -> String? {
        guard !conferenceWindowMatches.isEmpty else {
            return nil
        }

        if let visibleWindowID = visibleWindowContext?.windowID,
           let focusedConferenceWindow = conferenceWindowMatches.first(where: { $0.context.windowID == visibleWindowID }) {
            return focusedConferenceWindow.callIdentity.id
        }

        return conferenceWindowMatches.first?.callIdentity.id
    }

    private func windowBounds(from windowInfo: [String: Any]) -> CGRect? {
        guard let boundsDict = windowInfo[kCGWindowBounds as String] as? [String: Any],
              let x = boundsDict["X"] as? CGFloat,
              let y = boundsDict["Y"] as? CGFloat,
              let width = boundsDict["Width"] as? CGFloat,
              let height = boundsDict["Height"] as? CGFloat,
              width > 1,
              height > 1 else {
            return nil
        }

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func normalizedPatterns(_ patterns: [String]) -> [String] {
        patterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { patternHasContent($0) }
    }

    private func firstMatchingPattern(in value: String, patterns: [String]) -> String? {
        guard !value.isEmpty else { return nil }
        for rawPattern in patterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard patternHasContent(pattern) else { continue }

            if value.range(of: pattern, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return pattern
            }
        }
        return nil
    }

    private func patternHasContent(_ pattern: String) -> Bool {
        pattern.contains(where: { !$0.isWhitespace })
    }

    private func tracePrivateRedaction(_ : String) {}

    private func tracePreview(_ value: String, limit: Int = 180) -> String {
        let collapsed = value
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if collapsed.count <= limit {
            return collapsed
        }

        return String(collapsed.prefix(limit)) + "..."
    }
    private func normalizedWindowCacheKey(windowName: String, ownerName: String) -> String {
        let trimmedWindowName = windowName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWindowName.isEmpty {
            return trimmedWindowName
        }
        return ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedWindowTitle(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return nil
        }
        return title
    }

    private func conferenceCallIdentity(
        conferenceMatch: ConferenceSessionMatch,
        context: VisibleWindowContext?
    ) -> ConferenceCallIdentity {
        let normalizedBundleID = normalizedIdentityField(context?.appBundleID) ?? "unknown_bundle"
        let normalizedWindowName = normalizedIdentityField(context?.windowName) ?? "unknown_window"
        let urlSignature = normalizedBrowserURLSignature(context?.browserURL) ?? "no_url"
        let windowID = context.map { String($0.windowID) } ?? "unknown_window_id"
        let identity = [
            "kind=\(conferenceMatch.kind.rawValue)",
            "bundle=\(normalizedBundleID)",
            "windowID=\(windowID)",
            "window=\(normalizedWindowName)",
            "url=\(urlSignature)"
        ].joined(separator: "|")
        return ConferenceCallIdentity(id: identity)
    }

    private func normalizedIdentityField(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }

        return value
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private func normalizedBrowserURLSignature(_ rawURL: String?) -> String? {
        guard let rawURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else {
            return nil
        }

        if let components = URLComponents(string: rawURL) ?? URLComponents(string: "https://\(rawURL)"),
           let host = components.host?.lowercased() {
            let path = components.path.trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? host : "\(host)\(path.lowercased())"
        }

        return normalizedIdentityField(rawURL)
    }

    private func appDisplayName(ownerName: String, bundleID: String?) -> String {
        let normalizedOwnerName = ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedOwnerName.isEmpty, normalizedOwnerName.lowercased() != "unknown" {
            return normalizedOwnerName
        }

        if let bundleID {
            let fallbackName = bundleID
                .split(separator: ".")
                .last
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if let fallbackName, !fallbackName.isEmpty {
                return fallbackName
            }
        }

        return "this app"
    }

    private func logCapturePauseIfNeeded(reason: String) {
        guard lastCaptureBlockReason != reason else { return }
        lastCaptureBlockReason = reason
        Log.info("[CapturePause] Skipping capture while screen state is blocked (\(reason))", category: .capture)
    }

    private func logCaptureResumeIfNeeded() {
        guard let previousReason = lastCaptureBlockReason else { return }
        lastCaptureBlockReason = nil
        Log.info("[CapturePause] Resuming capture after blocked state ended (\(previousReason))", category: .capture)
    }

    nonisolated static func captureBlockReason(ownerName: String, bundleID: String?) -> String? {
        let normalizedOwnerName = ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedBundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalizedOwnerName == "loginwindow" || normalizedBundleID == "com.apple.loginwindow" {
            return "loginwindow-visible"
        }

        if normalizedOwnerName == "screensaverengine" ||
            normalizedOwnerName == "screen saver engine" ||
            normalizedBundleID == "com.apple.screensaver.engine" ||
            normalizedBundleID == "com.apple.screensaver.engine.legacyscreensaver" {
            return "screensaver-visible"
        }

        return nil
    }

    /// Masking describes the entire image. Attribution follows the selected window
    /// on this display, even when another window from the same app is masked.
    static func frameMetadata(
        primary: VisibleWindowContext?,
        excludedWindowIDs: Set<CGWindowID>,
        redaction: RedactionSummary?,
        displayID: UInt32 = 0,
        ocrRegions: [CGRect]? = nil
    ) -> FrameMetadata {
        let protected = primary.map { excludedWindowIDs.contains($0.windowID) } ?? false
        return FrameMetadata(
            appBundleID: primary == nil ? redaction?.appBundleID : primary?.appBundleID,
            appName: primary == nil ? redaction?.appName : primary?.appName,
            windowName: protected ? nil : primary?.windowName,
            browserURL: protected ? nil : primary?.browserURL,
            redactionReason: redaction?.reason ?? (protected ? "Excluded window" : nil),
            displayID: displayID,
            ocrRegions: ocrRegions
        )
    }

    private func summarizeRedaction(
        for visibleRedactedWindowIDs: Set<CGWindowID>,
        contextByWindowID: [CGWindowID: RedactionWindowContext],
        redactionOrder: [CGWindowID]
    ) -> RedactionSummary? {
        let orderedVisibleWindowIDs = redactionOrder.filter { visibleRedactedWindowIDs.contains($0) }
        guard let firstWindowID = orderedVisibleWindowIDs.first else { return nil }

        let firstContext = contextByWindowID[firstWindowID] ?? RedactionWindowContext(
            reason: "Redaction rule matched",
            appBundleID: nil,
            appName: nil
        )

        let firstReason = firstContext.reason
        let additionalCount = max(0, orderedVisibleWindowIDs.count - 1)
        guard additionalCount > 0 else {
            return RedactionSummary(
                reason: firstReason,
                appBundleID: firstContext.appBundleID,
                appName: firstContext.appName
            )
        }

        let windowLabel = additionalCount == 1 ? "window" : "windows"
        return RedactionSummary(
            reason: "\(firstReason) (+\(additionalCount) more \(windowLabel))",
            appBundleID: firstContext.appBundleID,
            appName: firstContext.appName
        )
    }

    private func emitConferenceFramePrivacyEvent(_ event: ConferenceFramePrivacyEvent) async {
        await onConferenceFramePrivacyEvent?(event)
    }

    private func emitConferenceFramePrivacyOutcome(
        conferenceMatch: ConferenceSessionMatch,
        outcome: ConferenceFramePrivacyOutcome,
        appBundleID: String?,
        faceCount: Int,
        windowLayer: Int?,
        windowName: String?,
        browserURL: String?,
        callID: String?,
        consentSessionID: String?,
        isPreferredMenuCandidate: Bool
    ) async {
        await emitConferenceFramePrivacyEvent(
            ConferenceFramePrivacyEvent(
                timestamp: Date(),
                conferenceKind: conferenceMatch.kind,
                outcome: outcome,
                appBundleID: appBundleID,
                faceCount: faceCount,
                windowLayer: windowLayer,
                windowName: windowName,
                browserURL: browserURL,
                matchedBy: conferenceMatch.matchedBy,
                callID: callID,
                consentSessionID: consentSessionID,
                isPreferredMenuCandidate: isPreferredMenuCandidate
            )
        )
    }

    /// Reuse normal on-screen window IDs from exclusion classification. Array
    /// capture resolves those IDs' current images; masking still needs fresh bounds.
    func captureWithFiltering(
        displayID: CGWindowID,
        excludedWindowIDs: Set<CGWindowID>,
        includedWindowIDs: [CGWindowID],
        forceMasking: Bool,
        copyOnScreenWindows: @Sendable () -> [[String: Any]]? = {
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        },
        captureArray: @Sendable (CGRect, CFArray) -> CGImage? = { bounds, windows in
            CGImage(windowListFromArrayScreenBounds: bounds, windowArray: windows, imageOption: [.bestResolution])
        },
        captureDisplay: @Sendable (CGDirectDisplayID) -> CGImage? = { CGDisplayCreateImage($0) }
    ) -> FilteredCaptureResult? {
        if excludedWindowIDs.isEmpty {
            guard let image = captureDisplay(displayID) else { return nil }
            return FilteredCaptureResult(image: image, visibleExcludedWindowIDs: [])
        }

        if forceMasking || arrayCaptureBroken || includedWindowIDs.isEmpty {
            guard let windowList = copyOnScreenWindows() else {
                Log.warning("[Filtering] Dropping frame because the exclusion window list is unavailable", category: .capture)
                return nil
            }
            return captureWithMasking(displayID: displayID, excludedWindowIDs: excludedWindowIDs,
                windowList: windowList, captureDisplay: captureDisplay)
        }

        let displayBounds = CGDisplayBounds(displayID)

        Log.debug("[Filtering] Display bounds: \(displayBounds), displayID: \(displayID)", category: .capture)
        Log.debug("[Filtering] Attempting to capture \(includedWindowIDs.count) windows, excluding \(excludedWindowIDs.count)", category: .capture)
        Log.debug("[Filtering] Included window IDs: \(includedWindowIDs.prefix(10))...", category: .capture)
        Log.debug("[Filtering] Excluded window IDs: \(excludedWindowIDs)", category: .capture)

        // Create CFArray of window IDs properly - must be CGWindowID (UInt32) wrapped as NSNumber/CFNumber
        let windowNumbers: [NSNumber] = includedWindowIDs.map { NSNumber(value: $0) }
        let windowArray: CFArray = windowNumbers as CFArray

        Log.debug("[Filtering] Created CFArray with \(CFArrayGetCount(windowArray)) elements", category: .capture)

        // Try the array-based capture first
        if let image = captureArray(displayBounds, windowArray) {
            Log.recordRoutine(.captureArraySucceeded)
            return FilteredCaptureResult(image: image, visibleExcludedWindowIDs: [])
        }

        // Array capture failed. Refresh geometry only now: privacy/AX checks can
        // suspend while windows move, so masking must not reuse the initial bounds.
        arrayCaptureBroken = true
        guard let windowList = copyOnScreenWindows() else {
            Log.warning("[Filtering] Dropping frame because the exclusion window list is unavailable", category: .capture)
            return nil
        }

        // Array capture failed - run diagnostic ONCE to log which windows fail
        Log.warning("[Filtering] Array capture failed on macOS, testing individual windows (one-time diagnostic)...", category: .capture)
        for windowID in includedWindowIDs {
            let singleArray: CFArray = [NSNumber(value: windowID)] as CFArray
            if captureArray(displayBounds, singleArray) == nil {
                let info = windowList.first { ($0[kCGWindowNumber as String] as? CGWindowID) == windowID }
                let name = info?[kCGWindowName as String] as? String ?? "(no name)"
                let owner = info?[kCGWindowOwnerName as String] as? String ?? "(no owner)"
                Log.error("[Filtering] Window \(windowID) FAILS individually: '\(name)' from \(owner)", category: .capture)
            }
        }

        // Mark as broken so we skip directly to fallback on future captures
        Log.warning("[Filtering] CGWindowListCreateImageFromArray is broken on this macOS version. Using masking fallback permanently.", category: .capture)

        // FALLBACK: Capture full screen and mask out excluded windows
        return captureWithMasking(displayID: displayID, excludedWindowIDs: excludedWindowIDs, windowList: windowList, captureDisplay: captureDisplay)
    }

    /// Fallback capture method: capture full screen and mask out VISIBLE portions of excluded windows
    /// This avoids the CGWindowListCreateImageFromArray API which is unreliable on macOS 14+
    /// Only masks regions that are actually visible (not covered by other windows)
    private func captureWithMasking(
        displayID: CGWindowID,
        excludedWindowIDs: Set<CGWindowID>,
        windowList: [[String: Any]],
        captureDisplay: @Sendable (CGDirectDisplayID) -> CGImage?
    ) -> FilteredCaptureResult? {
        // Capture the full screen first
        guard let fullScreenImage = captureDisplay(displayID) else {
            Log.error("[Masking] Failed to capture full screen", category: .capture)
            return nil
        }

        // If nothing to exclude, return the full screen capture
        if excludedWindowIDs.isEmpty {
            return FilteredCaptureResult(image: fullScreenImage, visibleExcludedWindowIDs: [])
        }

        let redactionSurfaceBytes = Self.estimatedImageSurfaceBytes(
            width: fullScreenImage.width,
            height: fullScreenImage.height,
            copies: 3
        )
        MemoryLedger.set(
            tag: Self.memoryLedgerRedactionSurfaceTag,
            bytes: redactionSurfaceBytes,
            count: redactionSurfaceBytes > 0 ? 3 : 0,
            unit: "surfaces",
            function: "capture.screen_capture",
            kind: "redaction-surface",
            note: "estimated-native"
        )
        defer {
            MemoryLedger.set(
                tag: Self.memoryLedgerRedactionSurfaceTag,
                bytes: 0,
                count: 0,
                unit: "surfaces",
                function: "capture.screen_capture",
                kind: "redaction-surface",
                note: "estimated-native"
            )
        }

        let displayBounds = CGDisplayBounds(displayID)
        let scale = CGFloat(fullScreenImage.width) / displayBounds.width

        // Window Server orders windows front to back. Restore the exposed-area
        // calculation: a covered excluded window must not blur the app above it.
        // Explicitly transparent windows cannot establish coverage.
        var coveringBounds: [CGRect] = []
        var visibleExcludedRegions: [(windowID: CGWindowID, rect: CGRect)] = []
        for info in windowList {
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  (info[kCGWindowIsOnscreen as String] as? Bool) != false else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0 else { continue }
            let isExcluded = excludedWindowIDs.contains(id)
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard isExcluded || (layer == 0 && alpha >= 1) else { continue }
            guard let dictionary = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
                  bounds.width > 0, bounds.height > 0 else {
                if isExcluded { return nil }
                continue
            }
            let clipped = bounds.intersection(displayBounds)
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            if isExcluded {
                var exposed = [clipped]
                for covering in coveringBounds {
                    exposed = subtractRect(covering, from: exposed)
                    // Bound fragmentation without returning an unprotected image.
                    guard exposed.count <= 256 else { return nil }
                    if exposed.isEmpty { break }
                }
                for rect in exposed {
                    visibleExcludedRegions.append((id, CGRect(
                        x: (rect.minX - displayBounds.minX) * scale,
                        y: (rect.minY - displayBounds.minY) * scale,
                        width: rect.width * scale, height: rect.height * scale)))
                }
            }
            if layer == 0 && alpha >= 1 { coveringBounds.append(clipped) }
        }

        // If no visible regions to mask, return the full capture
        if visibleExcludedRegions.isEmpty {
            Log.recordRoutine(.captureMaskNotNeeded)
            return FilteredCaptureResult(image: fullScreenImage, visibleExcludedWindowIDs: [])
        }

        guard let maskedImage = ExcludedWindowMasker.mask(
            fullScreenImage, regions: visibleExcludedRegions.map(\.rect), blur: makeBlurredRedactionImage
        ) else {
            Log.warning("[Masking] Dropping frame because excluded-window protection failed", category: .capture)
            return nil
        }

        let visibleExcludedWindowIDs = Set(visibleExcludedRegions.map { $0.windowID })
        Log.recordRoutine(.captureMasked, count: visibleExcludedRegions.count)
        return FilteredCaptureResult(image: maskedImage, visibleExcludedWindowIDs: visibleExcludedWindowIDs)
    }

    private func makeBlurredRedactionImage(from image: CGImage) -> CGImage? {
        let inputImage = CIImage(cgImage: image)
        guard let gaussianBlur = CIFilter(name: "CIGaussianBlur") else {
            return nil
        }

        gaussianBlur.setValue(inputImage.clampedToExtent(), forKey: kCIInputImageKey)
        gaussianBlur.setValue(redactionBlurRadius, forKey: kCIInputRadiusKey)

        guard let blurredOutput = gaussianBlur.outputImage?.cropped(to: inputImage.extent) else {
            return nil
        }

        return redactionCIContext.createCGImage(blurredOutput, from: inputImage.extent)
    }

    private func makeBlurredConferenceWindowImage(
        from image: CGImage,
        windowBounds: CGRect?,
        displayBounds: CGRect,
        performance: CapturePerformanceFrame? = nil
    ) -> CGImage? {
        let start = CapturePerformanceFrame.now()
        defer { performance?.record(.faceRender, since: start) }
        guard let windowBounds else {
            return nil
        }

        guard displayBounds.width > 1, displayBounds.height > 1 else {
            return nil
        }

        let intersection = windowBounds.intersection(displayBounds)
        guard !intersection.isNull, intersection.width > 1, intersection.height > 1 else {
            return nil
        }

        let width = image.width
        let height = image.height
        guard width > 1, height > 1 else {
            return nil
        }

        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        guard let blurredImage = makeBlurredRedactionImage(from: image) else {
            return nil
        }

        let normalizedMinX = (intersection.minX - displayBounds.minX) / displayBounds.width
        let normalizedMaxX = (intersection.maxX - displayBounds.minX) / displayBounds.width
        let normalizedTopY = (intersection.minY - displayBounds.minY) / displayBounds.height
        let normalizedBottomY = (intersection.maxY - displayBounds.minY) / displayBounds.height

        let minX = max(0, min(1, normalizedMinX))
        let maxX = max(minX, min(1, normalizedMaxX))
        let topY = max(0, min(1, normalizedTopY))
        let bottomY = max(topY, min(1, normalizedBottomY))
        let pixelRect = CGRect(
            x: minX * CGFloat(width),
            y: (1 - bottomY) * CGFloat(height),
            width: (maxX - minX) * CGFloat(width),
            height: (bottomY - topY) * CGFloat(height)
        ).integral

        guard pixelRect.width > 1, pixelRect.height > 1 else {
            return nil
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let strokeInset = redactionBorderWidth / 2
        let blurRect = pixelRect.insetBy(dx: strokeInset, dy: strokeInset)
        guard blurRect.width > 1, blurRect.height > 1 else {
            return nil
        }

        let maskPath = CGPath(
            roundedRect: blurRect,
            cornerWidth: redactionMaskCornerRadius,
            cornerHeight: redactionMaskCornerRadius,
            transform: nil
        )
        context.saveGState()
        context.addPath(maskPath)
        context.clip()
        context.draw(blurredImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
        context.setLineWidth(redactionBorderWidth)
        context.addPath(maskPath)
        context.strokePath()
        context.restoreGState()

        return context.makeImage()
    }

    /// Subtract a rectangle from a list of rectangles, returning the remaining visible regions
    /// This handles the case where one rect partially or fully overlaps another
    private func subtractRect(_ subtractor: CGRect, from rects: [CGRect]) -> [CGRect] {
        var result: [CGRect] = []

        for rect in rects {
            let intersection = rect.intersection(subtractor)

            // No overlap - keep the original rect
            if intersection.isNull || intersection.isEmpty {
                result.append(rect)
                continue
            }

            // Full overlap - rect is completely hidden
            if subtractor.contains(rect) {
                continue
            }

            // Partial overlap - split into up to 4 remaining rectangles
            // Top portion (above the intersection)
            if intersection.minY > rect.minY {
                result.append(CGRect(
                    x: rect.minX,
                    y: rect.minY,
                    width: rect.width,
                    height: intersection.minY - rect.minY
                ))
            }

            // Bottom portion (below the intersection)
            if intersection.maxY < rect.maxY {
                result.append(CGRect(
                    x: rect.minX,
                    y: intersection.maxY,
                    width: rect.width,
                    height: rect.maxY - intersection.maxY
                ))
            }

            // Left portion (to the left of intersection, between top and bottom)
            if intersection.minX > rect.minX {
                result.append(CGRect(
                    x: rect.minX,
                    y: intersection.minY,
                    width: intersection.minX - rect.minX,
                    height: intersection.height
                ))
            }

            // Right portion (to the right of intersection, between top and bottom)
            if intersection.maxX < rect.maxX {
                result.append(CGRect(
                    x: intersection.maxX,
                    y: intersection.minY,
                    width: rect.maxX - intersection.maxX,
                    height: intersection.height
                ))
            }
        }

        return result
    }

    /// Convert CGImage to BGRA Data format (matching ScreenCaptureKit's kCVPixelFormatType_32BGRA)
    private static func estimatedImageSurfaceBytes(width: Int, height: Int, copies: Int64 = 1) -> Int64 {
        guard width > 0, height > 0, copies > 0 else { return 0 }
        let rowBytes = Int64(width) * 4
        let bytes = rowBytes * Int64(height)
        return max(0, bytes * copies)
    }

    private func updatePersistentCaptureNativeLedger() {
        let displaySurfaceBytes = max(0, lastDisplaySurfaceBytes)
        let ioSurfacePoolBytes = displaySurfaceBytes > 0 ? displaySurfaceBytes * 2 : 0
        let compositorBackingBytes = displaySurfaceBytes

        MemoryLedger.set(
            tag: Self.memoryLedgerIOSurfacePoolTag,
            bytes: ioSurfacePoolBytes,
            count: ioSurfacePoolBytes > 0 ? 2 : 0,
            unit: "surfaces",
            function: "capture.screen_capture",
            kind: "iosurface-pool",
            note: "proxy-native"
        )
        MemoryLedger.set(
            tag: Self.memoryLedgerCompositorBackingTag,
            bytes: compositorBackingBytes,
            count: compositorBackingBytes > 0 ? 1 : 0,
            unit: "surfaces",
            function: "capture.screen_capture",
            kind: "compositor-backing",
            note: "proxy-native"
        )
    }
}
