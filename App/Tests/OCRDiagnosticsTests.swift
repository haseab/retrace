import Foundation
import XCTest
@testable import Shared

final class OCRDiagnosticsTests: XCTestCase {
    func testOriginalErrorChainSurvivesPersistenceWithoutPrivateUserInfo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OCRDiagnostics(fileURL: root.appendingPathComponent("health.json"), cacheURL: root.appendingPathComponent("missing-cache"))
        let privateText = "PRIVATE_OCR_ERROR_CANARY"
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 28, userInfo: [NSLocalizedDescriptionKey: privateText])
        let error = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [NSUnderlyingErrorKey: underlying, NSFilePathErrorKey: "/private/example/" + privateText])
        store.recordFailure(error, stage: .fullFrame)
        store.recordRetry()
        store.recordFrameFailure()
        await store.flush()
        let snapshot = store.snapshot
        XCTAssertEqual(snapshot.requestFailures, 1)
        XCTAssertEqual(snapshot.retries, 1)
        XCTAssertEqual(snapshot.failedFrames, 1)
        XCTAssertEqual(snapshot.failures.first?.error.chain.map(\.code), [640, 28])
        XCTAssertEqual(snapshot.failures.first?.error.classification, .diskFull)
        XCTAssertEqual(snapshot.failures.first?.context?.cacheState, .missing)
        let saved = try Data(contentsOf: root.appendingPathComponent("health.json"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(privateText))
        let restored = OCRDiagnostics(fileURL: root.appendingPathComponent("health.json"), cacheURL: nil)
        await restored.flush()
        XCTAssertEqual(restored.snapshot.requestFailures, 1)
        XCTAssertEqual(restored.snapshot.failedFrames, 1)
        XCTAssertFalse(restored.snapshot.feedbackLogEntries.isEmpty)
    }

    func testRealMissingFileErrorKeepsCodesAndDropsPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OCRDiagnostics(fileURL: root.appendingPathComponent("health.json"), cacheURL: nil)
        do {
            _ = try Data(contentsOf: root.appendingPathComponent("PRIVATE_MISSING_FILE_CANARY"))
            XCTFail("Expected a real filesystem error")
        } catch {
            store.recordFailure(error, stage: .window)
        }
        await store.flush()
        XCTAssertEqual(store.snapshot.failures.first?.error.chain.first?.domain, .cocoa)
        XCTAssertEqual(store.snapshot.failures.first?.error.chain.first?.code, NSFileReadNoSuchFileError)
        XCTAssertFalse(store.snapshot.feedbackLogEntries.joined().contains("PRIVATE_MISSING_FILE_CANARY"))
    }

    func testUnavailablePersistenceKeepsEvidenceAndRetriesAfterStorageRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("blocked")
        try Data([1]).write(to: blocker)
        let store = OCRDiagnostics(fileURL: blocker.appendingPathComponent("health.json"), cacheURL: root)
        store.recordFailure(NSError(domain: NSPOSIXErrorDomain, code: 28), stage: .window)
        await store.flush()
        XCTAssertNotNil(store.snapshot.persistenceErrorCode)
        XCTAssertEqual(store.snapshot.failures.first?.context?.cacheState, .directoryPresentUnverified)
        XCTAssertNotNil(store.snapshot.failures.first?.context?.availableBytes)
        XCTAssertFalse(store.snapshot.feedbackLogEntries.isEmpty)
        try FileManager.default.removeItem(at: blocker)
        await store.flush()
        XCTAssertNil(store.snapshot.persistenceErrorCode)
        let restored = OCRDiagnostics(fileURL: blocker.appendingPathComponent("health.json"), cacheURL: nil)
        await restored.flush()
        XCTAssertEqual(restored.snapshot.requestFailures, 1)
    }

    func testDistinctErrorGroupsAreBoundedAndDoNotExposeUnknownDomains() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OCRDiagnostics(fileURL: root.appendingPathComponent("health.json"), cacheURL: nil)
        for code in 0..<12 {
            store.recordFailure(NSError(domain: "PRIVATE_DOMAIN_CANARY", code: code), stage: .fullFrame)
        }
        await store.flush()
        XCTAssertEqual(store.snapshot.requestFailures, 12)
        XCTAssertEqual(store.snapshot.failures.count, 8)
        XCTAssertNotNil(store.snapshot.firstFailure)
        XCTAssertEqual(store.snapshot.failures.first?.error.chain.first?.code, 11)
        XCTAssertFalse(store.snapshot.feedbackLogEntries.joined().contains("PRIVATE_DOMAIN_CANARY"))
        XCTAssertTrue(store.snapshot.feedbackLogEntries.allSatisfy { $0.count <= 1_500 })
    }

    func testHealthySessionDoesNotCreatePersistentFailureReport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("health.json")
        let store = OCRDiagnostics(fileURL: file, cacheURL: nil)
        store.recordVisionSuccess()
        store.recordFrameSuccess()
        await store.flush()
        XCTAssertTrue(store.snapshot.feedbackLogEntries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testMissingRecordingSourceAppearsWithoutAnyVisionRequestFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OCRDiagnostics(fileURL: root.appendingPathComponent("health.json"), cacheURL: nil)
        store.recordFailure(StorageError.fileNotFound(path: "/private/example/PRIVATE_SOURCE_CANARY"), stage: .sourceRead)
        store.recordFrameFailure()
        await store.flush()
        XCTAssertEqual(store.snapshot.requestFailures, 0)
        XCTAssertEqual(store.snapshot.processingFailures, 1)
        XCTAssertEqual(store.snapshot.failedFrames, 1)
        XCTAssertEqual(store.snapshot.failures.first?.error.classification, .sourceUnavailable)
        XCTAssertEqual(store.snapshot.failures.first?.error.chain.first?.domain, .retraceStorage)
        XCTAssertEqual(store.snapshot.failures.first?.error.chain.first?.code, 4)
        XCTAssertFalse(store.snapshot.feedbackLogEntries.isEmpty)
        XCTAssertFalse(store.snapshot.feedbackLogEntries.joined().contains("PRIVATE_SOURCE_CANARY"))
    }

    func testSwiftEngineErrorRetainsAssociatedEngineCode() {
        enum EngineError: Error { case e5rtError(String, Int) }
        let original = EngineError.e5rtError("e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options call failed", 13)
        let diagnostic = OCRFailureDiagnostic(error: original, stage: .window)
        XCTAssertEqual(diagnostic.classification, .e5rtPrecompiledCompute)
        XCTAssertEqual(diagnostic.engineCode, 13)
    }

    func testE5RTClassificationAndRecoveryRetainFailureEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OCRDiagnostics(fileURL: root.appendingPathComponent("health.json"), cacheURL: nil)
        let error = NSError(domain: "unrecognized-private-domain", code: 1, userInfo: [NSLocalizedDescriptionKey: "e5rtError(\"e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options call failed\", 13)"])
        for _ in 0..<100 { store.recordFailure(error, stage: .window) }
        store.recordVisionSuccess()
        store.recordFrameSuccess()
        await store.flush()
        XCTAssertEqual(store.snapshot.requestFailures, 100)
        XCTAssertEqual(store.snapshot.consecutiveRequestFailures, 0)
        XCTAssertEqual(store.snapshot.failures.count, 1)
        XCTAssertEqual(store.snapshot.failures.first?.count, 100)
        XCTAssertEqual(store.snapshot.failures.first?.error.classification, .e5rtPrecompiledCompute)
        XCTAssertEqual(store.snapshot.failures.first?.error.engineCode, 13)
        XCTAssertEqual(store.snapshot.failures.first?.error.chain.first?.domain, .other)
        XCTAssertNotNil(store.snapshot.lastVisionSuccess)
        XCTAssertNotNil(store.snapshot.lastFrameSuccess)
        XCTAssertFalse(store.snapshot.feedbackLogEntries.isEmpty)
    }
}
