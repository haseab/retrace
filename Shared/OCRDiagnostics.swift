import Foundation

/// Fixed diagnostic vocabulary. No arbitrary strings or NSError userInfo are retained.
public struct OCRFailureDiagnostic: Codable, Sendable, Equatable {
    public enum Stage: String, Codable, Sendable { case window, fullFrame, liveScreenshot, tile, frameProcessing, sourceRead }
    public enum Domain: String, Codable, Sendable { case vision, coreML, cocoa, posix, osStatus, e5rt, retraceStorage, other }
    public enum Classification: String, Codable, Sendable { case e5rtPrecompiledCompute, visionRequestFailed, processingFailed, sourceUnavailable, sourceReadFailed, diskFull, permissionDenied }
    public struct ErrorCode: Codable, Sendable, Equatable {
        public let domain: Domain
        public let code: Int
    }
    public let stage: Stage
    public let classification: Classification
    public let engineCode: Int?
    public let chain: [ErrorCode]

    public init(error: Error, stage: Stage) {
        self.stage = stage
        var chain: [ErrorCode] = []
        var current: NSError? = error as NSError
        var visited = Set<ObjectIdentifier>()
        var e5rt = false
        var engineCode: Int?
        while let value = current, chain.count < 4, visited.insert(ObjectIdentifier(value)).inserted {
            let domain: Domain
            switch value.domain {
            case "com.apple.Vision": domain = .vision
            case "com.apple.CoreML": domain = .coreML
            case NSCocoaErrorDomain: domain = .cocoa
            case NSPOSIXErrorDomain: domain = .posix
            case NSOSStatusErrorDomain: domain = .osStatus
            case "com.apple.e5rt", "E5RTErrorDomain": domain = .e5rt
            default: domain = .other
            }
            chain.append(ErrorCode(domain: domain, code: value.code))
            // Match only the known engine operation; never retain the free-form description.
            let description = String(value.localizedDescription.prefix(4096))
            if description.contains("e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options") {
                e5rt = true
                if domain == .e5rt { engineCode = value.code }
                if let expression = try? NSRegularExpression(pattern: #"e5rtError\("[^"]*",\s*(-?\d+)\)"#),
                   let match = expression.firstMatch(in: description, range: NSRange(description.startIndex..., in: description)),
                   let range = Range(match.range(at: 1), in: description) {
                    engineCode = Int(description[range])
                }
            }
            current = (value.userInfo[NSUnderlyingErrorKey] as? Error).map { $0 as NSError }
        }
        // Swift enum errors can expose the E5RT operation through their debug description only.
        let swiftDescription = String(String(describing: error).prefix(4096))
        if swiftDescription.contains("e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options") {
            e5rt = true
            if let expression = try? NSRegularExpression(pattern: #"e5rtError\("[^"]*",\s*(-?\d+)\)"#),
               let match = expression.firstMatch(in: swiftDescription, range: NSRange(swiftDescription.startIndex..., in: swiftDescription)),
               let range = Range(match.range(at: 1), in: swiftDescription) {
                engineCode = Int(swiftDescription[range])
            }
        }
        var classification: Classification = stage == .frameProcessing || stage == .sourceRead ? .processingFailed : .visionRequestFailed
        if let storageError = error as? StorageError {
            chain.insert(ErrorCode(domain: .retraceStorage, code: Int(storageError.errorCode.suffix(3)) ?? 0), at: 0)
            chain = Array(chain.prefix(4))
            switch storageError {
            case .fileNotFound: classification = .sourceUnavailable
            case .fileReadFailed: classification = .sourceReadFailed
            case .insufficientDiskSpace: classification = .diskFull
            default: break
            }
        }
        if chain.contains(where: { ($0.domain == .posix && $0.code == 28) || ($0.domain == .cocoa && $0.code == NSFileWriteOutOfSpaceError) }) {
            classification = .diskFull
        } else if chain.contains(where: { ($0.domain == .posix && $0.code == 2) || ($0.domain == .cocoa && $0.code == NSFileReadNoSuchFileError) }) {
            classification = .sourceUnavailable
        } else if chain.contains(where: { ($0.domain == .posix && $0.code == 13) || ($0.domain == .cocoa && $0.code == NSFileReadNoPermissionError) }) {
            classification = .permissionDenied
        }
        self.chain = chain
        self.classification = e5rt ? .e5rtPrecompiledCompute : classification
        self.engineCode = engineCode
    }
}

public struct OCRHealthSnapshot: Codable, Sendable {
    public struct Context: Codable, Sendable {
        public enum CacheState: String, Codable, Sendable { case missing, directoryPresentUnverified, unreadable, unknown }
        public let cacheState: CacheState
        public let availableBytes: Int64?
        public let availableBytesForImportantUsage: Int64?
        public let sampledAt: Date
    }
    public struct Failure: Codable, Sendable {
        public let error: OCRFailureDiagnostic
        public var count: Int
        public let firstSeen: Date
        public var lastSeen: Date
        public var context: Context?
    }
    public var requestFailures = 0
    public var consecutiveRequestFailures = 0
    public var processingFailures = 0
    public var firstFailure: Date?
    public var lastFailure: Date?
    public var retries = 0
    public var failedFrames = 0
    public var droppedEvents = 0
    public var lastVisionSuccess: Date?
    public var lastFrameSuccess: Date?
    public var failures: [Failure] = []
    public var persistenceErrorCode: Int?

    /// A reserved summary in the existing diagnostics channel survives server ingestion and
    /// log-tail limits. Only Codable enums, numbers and timestamps can enter this JSON.
    public var feedbackLogEntries: [String] {
        guard requestFailures > 0 || processingFailures > 0 else { return [] }
        struct Summary: Encodable {
            let requestFailures: Int
            let consecutiveRequestFailures: Int
            let processingFailures: Int
            let retries: Int
            let failedFrames: Int
            let droppedEvents: Int
            let firstFailure: Date?
            let lastFailure: Date?
            let lastVisionSuccess: Date?
            let lastFrameSuccess: Date?
            let persistenceErrorCode: Int?
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        func entry<T: Encodable>(_ value: T, event: String) -> String? {
            guard let data = try? encoder.encode(value), let json = String(data: data, encoding: .utf8) else { return nil }
            return "[\(Log.timestamp(from: lastFailure ?? Date()))] [INFO] [Processing] OCRDiagnostics.swift:1 - [privacy-v1] [\(event)] \(json)"
        }
        let summary = Summary(requestFailures: requestFailures, consecutiveRequestFailures: consecutiveRequestFailures, processingFailures: processingFailures,
            retries: retries, failedFrames: failedFrames, droppedEvents: droppedEvents, firstFailure: firstFailure, lastFailure: lastFailure,
            lastVisionSuccess: lastVisionSuccess, lastFrameSuccess: lastFrameSuccess, persistenceErrorCode: persistenceErrorCode)
        return [entry(summary, event: "OCRHealth")].compactMap { $0 }
            + failures.compactMap { entry($0, event: "OCRFailure") }
    }

}

/// Serial, bounded, local-only diagnostics. All filesystem access runs on the utility queue.
/// The main thread can read the cached value without waiting for filesystem work.
public final class OCRDiagnostics: @unchecked Sendable {
    public static let shared: OCRDiagnostics = {
        // Unit-test OCR must never replace the running application's health record.
        let isTest = NSClassFromString("XCTestCase") != nil || NSClassFromString("XCTest.XCTestCase") != nil
        let root = isTest
            ? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("retrace-ocr-tests-\(ProcessInfo.processInfo.processIdentifier)")
            : URL(fileURLWithPath: AppPaths.defaultStorageRoot)
        let store = OCRDiagnostics(fileURL: root.appendingPathComponent("Diagnostics/ocr-health.json"), cacheURL: nil)
        // Resolve application paths on the utility queue, before accepting request events.
        store.queue.async {
            store.cacheURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
                .appendingPathComponent("com.apple.e5rt.e5bundlecache")
            store.useApplicationStorage = true
        }
        return store
    }()
    private let queue = DispatchQueue(label: "io.retrace.ocr-diagnostics", qos: .utility)
    private let lock = NSLock()
    private var cached = OCRHealthSnapshot()
    private var state = OCRHealthSnapshot() // queue-owned
    private var lastWrite = Date.distantPast
    private let fileURL: URL
    private var cacheURL: URL? // queue-owned
    private var useApplicationStorage = false
    private let storageURL: URL?
    private var pendingEvents = 0 // lock-protected admission
    private var droppedEvents = 0

    public init(fileURL: URL, cacheURL: URL?, storageURL: URL? = nil) {
        self.fileURL = fileURL
        self.cacheURL = cacheURL
        self.storageURL = storageURL
        queue.async { [self] in
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65_536,
               let data = try? Data(contentsOf: fileURL),
               let restored = try? JSONDecoder().decode(OCRHealthSnapshot.self, from: data),
               restored.failures.count <= 8, restored.failures.allSatisfy({ $0.error.chain.count <= 4 }) {
                state = restored
            }
            publish()
        }
    }

    public var snapshot: OCRHealthSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    public func recordFailure(_ error: Error, stage: OCRFailureDiagnostic.Stage) {
        let diagnostic = OCRFailureDiagnostic(error: error, stage: stage)
        let now = Date()
        schedule { [self] in
            if state.firstFailure == nil { state.firstFailure = now }
            state.lastFailure = now
            if stage == .frameProcessing || stage == .sourceRead {
                state.processingFailures += 1
            } else {
                state.requestFailures += 1
                state.consecutiveRequestFailures += 1
            }
            let existing = state.failures.firstIndex { $0.error == diagnostic }
            var failure = existing.map { state.failures.remove(at: $0) }
                ?? OCRHealthSnapshot.Failure(error: diagnostic, count: 0, firstSeen: now, lastSeen: now)
            failure.count += 1
            failure.lastSeen = now
            if failure.context == nil || now.timeIntervalSince(failure.context!.sampledAt) >= 60 {
                failure.context = collectContext(at: now)
            }
            state.failures.insert(failure, at: 0)
            state.failures = Array(state.failures.prefix(8))
            saveIfNeeded(force: existing == nil)
        }
    }

    public func recordVisionSuccess() {
        schedule { [self] in
            state.lastVisionSuccess = Date()
            state.consecutiveRequestFailures = 0
            saveIfNeeded()
        }
    }

    public func recordFrameSuccess() {
        schedule { [self] in state.lastFrameSuccess = Date(); saveIfNeeded() }
    }

    public func recordRetry() {
        schedule { [self] in state.retries += 1; saveIfNeeded() }
    }

    public func recordFrameFailure() {
        schedule { [self] in state.failedFrames += 1; saveIfNeeded() }
    }

    public func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in saveIfNeeded(force: true); continuation.resume() }
        }
    }

    private func schedule(_ operation: @escaping @Sendable () -> Void) {
        lock.lock()
        guard pendingEvents < 256 else {
            droppedEvents += 1
            lock.unlock()
            return
        }
        pendingEvents += 1
        queue.async { [self] in
            lock.lock()
            pendingEvents -= 1
            let dropped = droppedEvents
            droppedEvents = 0
            lock.unlock()
            state.droppedEvents += dropped
            operation()
        }
        lock.unlock()
    }

    private func publish() {
        lock.lock()
        cached = state
        lock.unlock()
    }

    private func saveIfNeeded(force: Bool = false) {
        defer { publish() }
        // Keep success-only sessions in memory; persist failure evidence at most once/minute.
        guard state.requestFailures > 0 || state.processingFailures > 0 else { return }
        guard force || Date().timeIntervalSince(lastWrite) >= 60 else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            state.persistenceErrorCode = nil
            try JSONEncoder().encode(state).write(to: fileURL, options: .atomic)
            lastWrite = Date()
        } catch {
            state.persistenceErrorCode = (error as NSError).code
            lastWrite = Date() // Back off even on a full disk; keep the evidence in memory.
        }
    }

    private func collectContext(at now: Date) -> OCRHealthSnapshot.Context {
        let manager = FileManager.default
        let cacheState: OCRHealthSnapshot.Context.CacheState
        if let cacheURL {
            do {
                let values = try cacheURL.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
                cacheState = values.isReadable == false ? .unreadable
                    : values.isDirectory == true ? .directoryPresentUnverified : .unknown
            } catch {
                let error = error as NSError
                cacheState = error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError ? .missing : .unknown
            }
        } else { cacheState = .unknown }
        // Find the volume even before the diagnostic directory has been created.
        var volumeURL = storageURL ?? (useApplicationStorage
            ? URL(fileURLWithPath: AppPaths.expandedStorageRoot) : fileURL.deletingLastPathComponent())
        while !manager.fileExists(atPath: volumeURL.path), volumeURL.path != "/" {
            volumeURL.deleteLastPathComponent()
        }
        let capacity = try? volumeURL.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return OCRHealthSnapshot.Context(cacheState: cacheState,
            availableBytes: capacity?.volumeAvailableCapacity.map(Int64.init),
            availableBytesForImportantUsage: capacity?.volumeAvailableCapacityForImportantUsage,
            sampledAt: now)
    }
}
