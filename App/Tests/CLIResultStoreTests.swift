import XCTest
@testable import App
import Database
import Shared
import Search
import Storage
import CoreGraphics

final class CLIResultStoreTests: XCTestCase {
    func testResultStorePersistsAndResolvesLatestSearchResults() throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = tempDirectory.appendingPathComponent("results.json")
        let store = CLIResultStore(fileURL: fileURL)

        let results = [
            CLISearchResultOutput(
                resultID: 1,
                frameID: 101,
                timestamp: Date(timeIntervalSince1970: 100),
                appBundleID: "com.google.Chrome",
                appName: "Chrome",
                windowName: "OpenAI",
                browserURL: "https://openai.com",
                snippet: "OpenAI",
                matchedText: "OpenAI",
                relevanceScore: 0.9,
                segmentID: 11,
                videoID: 21,
                frameIndex: 3,
                source: .native
            ),
            CLISearchResultOutput(
                resultID: 2,
                frameID: 202,
                timestamp: Date(timeIntervalSince1970: 200),
                appBundleID: "com.openai.codex",
                appName: "Codex",
                windowName: "Codex",
                browserURL: nil,
                snippet: "prompt",
                matchedText: "prompt",
                relevanceScore: 0.8,
                segmentID: 12,
                videoID: 22,
                frameIndex: 4,
                source: .native
            )
        ]

        try store.saveLatestSearchResults(queryText: "openai", results: results)
        let loaded = try XCTUnwrap(store.loadLatestSearchResults())

        XCTAssertEqual(loaded.queryText, "openai")
        XCTAssertEqual(loaded.results, results)
        XCTAssertEqual(try store.resolveLatestSearchResult(id: 2), results[1])
    }
}

final class CLIResultNormalizationTests: XCTestCase {
    func testNormalizedSearchResultsAssignSequentialIDsAndApplyLimit() {
        let timestamp = Date(timeIntervalSince1970: 1_776_000_000)
        let results = [
            SearchResult(
                id: FrameID(value: 101),
                timestamp: timestamp,
                snippet: "needle newest",
                matchedText: "needle",
                relevanceScore: 0.95,
                metadata: FrameMetadata(
                    appBundleID: "com.google.Chrome",
                    appName: "Google Chrome",
                    windowName: "Workspace",
                    browserURL: "https://openai.com/new"
                ),
                segmentID: AppSegmentID(value: 201),
                videoID: VideoSegmentID(value: 301),
                frameIndex: 4,
                source: .native
            ),
            SearchResult(
                id: FrameID(value: 102),
                timestamp: timestamp.addingTimeInterval(-60),
                snippet: "needle older",
                matchedText: "needle",
                relevanceScore: 0.80,
                metadata: FrameMetadata(
                    appBundleID: "com.apple.Terminal",
                    appName: "Terminal",
                    windowName: "Shell",
                    browserURL: nil
                ),
                segmentID: AppSegmentID(value: 202),
                videoID: VideoSegmentID(value: 302),
                frameIndex: 9,
                source: .rewind
            )
        ]

        let normalized = RetraceCLIService.normalizedSearchResults(results, limit: 1)

        XCTAssertEqual(
            normalized,
            [
                CLISearchResultOutput(
                    resultID: 1,
                    frameID: 101,
                    timestamp: timestamp,
                    appBundleID: "com.google.Chrome",
                    appName: "Google Chrome",
                    windowName: "Workspace",
                    browserURL: "https://openai.com/new",
                    snippet: "needle newest",
                    matchedText: "needle",
                    relevanceScore: 0.95,
                    segmentID: 201,
                    videoID: 301,
                    frameIndex: 4,
                    source: .native
                )
            ]
        )
    }
}

final class CLIServiceSearchIntegrationTests: XCTestCase {
    func testRewindResultSelectionPreservesSourceWhenFrameIDsCollide() async throws {
        let host = ReviewImageExportHost()
        let f = try await makeReviewFixture(imageExportHost: host)
        let rewind = DatabaseManager(databasePath: "file:cli-rewind-\(UUID().uuidString)?mode=memory&cache=private")
        try await rewind.initialize()
        defer { Task { await f.service.shutdown(); try? await rewind.close(); f.defaults.removePersistentDomain(forName: f.suite); try? FileManager.default.removeItem(at: f.root) } }
        let cutoff = Date(timeIntervalSince1970: 1_770_000_000)
        let native = try await seedFrameRecord(in: f.services.database, timestamp: cutoff.addingTimeInterval(100), bundleID: "com.example.browser", text: "native candidate", windowName: "Native", browserURL: "https://example.com/native")
        let imported = try await seedFrameRecord(in: rewind, timestamp: cutoff.addingTimeInterval(-100), bundleID: "com.example.browser", text: "imported candidate", windowName: "Imported", browserURL: "https://example.com/imported")
        XCTAssertEqual(native.frameID, imported.frameID)
        let rawPointer = await rewind.getConnection()
        let pointer = try XCTUnwrap(rawPointer)
        let rawAdapter = await f.services.dataAdapter
        let adapter = try XCTUnwrap(rawAdapter)
        await adapter.configureRewind(connection: SQLiteConnection(db: pointer), config: DatabaseConfig(dateFormatter: nil, storageRoot: f.root.path, source: .rewind, cutoffDate: cutoff), imageExtractor: ReviewImageExtractor(), cutoffDate: cutoff)
        let results = try await adapter.search(query: SearchQuery(text: "imported", retrievalMode: .fts), rerank: false)
        let normalized = RetraceCLIService.normalizedSearchResults(results.results, limit: 10)
        XCTAssertEqual(normalized.first?.source, .rewind)
        try f.store.saveLatestSearchResults(queryText: "imported", results: normalized)
        let url = try await f.service.extractURL(CLIExtractURLRequest(selector: .resultID(1)))
        XCTAssertEqual(url.target.matchedFrame.source, .rewind)
        XCTAssertEqual(url.browserURL, "https://example.com/imported")
        let text = try await f.service.extractText(CLIExtractTextRequest(selector: .resultID(1)))
        XCTAssertEqual(text.target.matchedFrame.source, .rewind)
        let around = try await f.service.around(CLIAroundRequest(anchor: .resultID(1), beforeCount: 0, afterCount: 0))
        XCTAssertEqual(around.anchor.matchedFrame.source, .rewind)
        let nativeDatabase = await f.services.database
        try await nativeDatabase.replaceFrameInPageURLData(frameID: native.frameID, state: Database.FrameInPageURLState(mouseX: 25, mouseY: 50, scrollX: nil, scrollY: nil, videoCurrentTime: nil), rows: [])
        let inspected = try await f.service.inspectFrame(CLIInspectFrameRequest(selector: .resultID(1)))
        XCTAssertEqual(inspected.target.matchedFrame.source, .rewind)
        XCTAssertNil(inspected.inPageURLState, "Imported frames must not read native metadata by colliding ID")
        XCTAssertEqual(inspected.ocrStatus.state, "unknown")
        let image = try await f.service.extractImage(CLIExtractImageRequest(selector: .resultID(1), outputPath: f.root.appendingPathComponent("candidate.jpg").path))
        XCTAssertEqual(image.target.matchedFrame.source, .rewind)
        let exportedSource = await host.source
        XCTAssertEqual(exportedSource, .rewind)
        do {
            _ = try await f.service.extractURL(CLIExtractURLRequest(selector: .frameID(native.frameID.value)))
            XCTFail("An ambiguous bare frame ID must not pick a source")
        } catch let error as CLIError {
            XCTAssertTrue(String(describing: error).contains("ambiguous"))
        }
        // Sessions spanning the handoff must count only each source's owned interval.
        for database in [nativeDatabase, rewind] {
            _ = try await database.insertSegment(bundleID: "com.example.editor", startDate: cutoff.addingTimeInterval(-60), endDate: cutoff.addingTimeInterval(60), windowName: "Handoff", browserUrl: nil, type: 0)
        }
        let window = CLIUsageTimeRange(from: CLITimeReference(rawValue: "start", date: cutoff.addingTimeInterval(-30)), to: CLITimeReference(rawValue: "end", date: cutoff.addingTimeInterval(30)))
        let sessions = try await f.service.usageSessions(CLIUsageSessionsRequest(timeRange: window))
        XCTAssertEqual(sessions.results.count, 2)
        XCTAssertEqual(sessions.results.reduce(0) { $0 + $1.effectiveDurationSeconds }, 60)
        // Missing results must not silently fall through to the other database.
        try await rewind.deleteFrame(id: imported.frameID)
        do {
            _ = try await f.service.extractURL(CLIExtractURLRequest(selector: .resultID(1)))
            XCTFail("A deleted Rewind result must not resolve to the native frame")
        } catch let error as CLIError {
            XCTAssertEqual(error, .frameNotFound(String(imported.frameID.value)))
        }
    }

    func testUsageSessionsIncludesAndClipsOverlappingSessions() async throws {
        let f = try await makeReviewFixture()
        defer { Task { await f.service.shutdown(); f.defaults.removePersistentDomain(forName: f.suite); try? FileManager.default.removeItem(at: f.root) } }
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let database = await f.services.database
        _ = try await database.insertSegment(bundleID: "com.example.editor", startDate: start.addingTimeInterval(-3600), endDate: start.addingTimeInterval(3600), windowName: "Overlapping", browserUrl: nil, type: 0)
        _ = try await database.insertSegment(bundleID: "com.example.editor", startDate: start.addingTimeInterval(-3600), endDate: start, windowName: "Ended", browserUrl: nil, type: 0)
        _ = try await database.insertSegment(bundleID: "com.example.editor", startDate: start.addingTimeInterval(1800), endDate: start.addingTimeInterval(3600), windowName: "Later", browserUrl: nil, type: 0)
        let rawAdapter = await f.services.dataAdapter
        let adapter = try XCTUnwrap(rawAdapter)
        _ = try await adapter.getSegments(from: start, to: start.addingTimeInterval(1800))
        let parser = CLIArgumentParser()
        let from = ISO8601DateFormatter().string(from: start)
        let to = ISO8601DateFormatter().string(from: start.addingTimeInterval(1800))
        guard case .usage(.sessions(let request)) = try parser.parse(arguments: ["usage", "sessions", "--from", from, "--to", to]) else { return XCTFail("Expected sessions") }
        let output = try await f.service.usageSessions(request)
        XCTAssertEqual(output.results.count, 1)
        XCTAssertEqual(output.results.first?.windowName, "Overlapping")
        XCTAssertEqual(output.results.first?.effectiveDurationSeconds, 1800)
        XCTAssertEqual(output.results.first?.effectiveStart, start)
        XCTAssertEqual(output.results.first?.effectiveEnd, start.addingTimeInterval(1800))
    }

    func testFTSRerankerIsPreparedIndependentlyOfSemanticServices() async throws {
        let f = try await makeReviewFixture()
        defer { Task { await f.service.shutdown(); f.defaults.removePersistentDomain(forName: f.suite); try? FileManager.default.removeItem(at: f.root) } }
        // Valid local runtime/model paths exercise configuration without inference or downloads.
        f.defaults.set("/usr/bin/false", forKey: TextRerankSettings.pythonPathKey)
        f.defaults.set(f.root.path, forKey: TextRerankSettings.modelPathKey)
        _ = try await seedFrameRecord(in: f.services.database, timestamp: Date(), bundleID: "com.example.editor", text: "needle", windowName: "Example", browserURL: nil)
        let parser = CLIArgumentParser()
        for enabled in [false, true] {
            guard case .search(let request) = try parser.parse(arguments: ["search", "needle", "--retrieval", "fts", "--rerank", enabled ? "on" : "off"]) else { return XCTFail("Expected search") }
            _ = try await f.service.search(request)
            let semantic = await f.services.semanticSearch
            let ranker = await f.services.textReranker
            XCTAssertNil(semantic, "FTS reranking must not configure semantic services")
            XCTAssertEqual(ranker != nil, enabled)
        }
    }

    private struct ReviewImageExtractor: ImageExtractor {
        func extractFrame(videoPath: String, frameIndex: Int, frameRate: Double?) async throws -> Data { throw CLIError.usage("Not used") }
        func extractFrameCGImage(videoPath: String, frameIndex: Int, frameRate: Double?) async throws -> CGImage { throw CLIError.usage("Not used") }
    }

    private actor ReviewImageExportHost: CLIImageExportHosting {
        private(set) var source: FrameSource?
        nonisolated func isAppRunning() -> Bool { true }
        func exportImage(frameID: Int64, source: FrameSource, outputPath: String, overwrite: Bool) async throws -> CLIImageExportResponse {
            self.source = source
            return CLIImageExportResponse(requestID: UUID().uuidString, outputPath: outputPath, byteCount: 1, errorMessage: nil)
        }
    }

    private func makeReviewFixture(imageExportHost: any CLIImageExportHosting = AppHostedCLIImageExportHost()) async throws -> (services: ServiceContainer, service: RetraceCLIService, store: CLIResultStore, defaults: UserDefaults, suite: String, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CLIReview-\(UUID().uuidString)")
        let suite = "CLIReview-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let services = ServiceContainer(databasePath: "file:cli-review-\(UUID().uuidString)?mode=memory&cache=shared", storageConfig: StorageConfig(storageRootPath: root.path, retentionDays: nil, maxStorageGB: nil, segmentDurationSeconds: 300), storageCrashReportDirectory: root.appendingPathComponent("crashes").path)
        let coordinator = AppCoordinator(services: services)
        try await coordinator.initializeForCLI(includeRewind: false)
        let store = CLIResultStore(fileURL: root.appendingPathComponent("results.json"))
        return (services, RetraceCLIService(coordinator: coordinator, resultStore: store, defaults: defaults, imageExportHost: imageExportHost), store, defaults, suite, root)
    }

    private struct SeededFrame {
        let frameID: FrameID
        let segmentID: Int64
    }

    private actor TrackingReranker: TextReranking {
        private(set) var calls = 0
        func scores(query: String, documents: [String]) async throws -> [Double] {
            calls += 1
            return documents.map { $0.contains("older chrome") ? 10 : 0 }
        }
        nonisolated func shutdown() {}
    }

    func testSearchUsesSeededDatabaseFiltersAndStoresNormalizedResults() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let resultStore = CLIResultStore(fileURL: tempDirectory.appendingPathComponent("results.json"))
        let suiteName = "cli-search-tests-\(UUID().uuidString)"
        let serviceDefaults = UserDefaults(suiteName: suiteName)!
        defer {
            serviceDefaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        let services = ServiceContainer(
            databasePath: "file:cli-test-\(UUID().uuidString)?mode=memory&cache=shared",
            storageConfig: StorageConfig(
                storageRootPath: tempDirectory.path,
                retentionDays: nil,
                maxStorageGB: nil,
                segmentDurationSeconds: 300
            ),
            storageCrashReportDirectory: tempDirectory.appendingPathComponent("crashes").path
        )
        let coordinator = AppCoordinator(services: services)

        defer {
            Task {
                try? await coordinator.shutdown()
            }
        }

        try await coordinator.initializeForCLI(includeRewind: false)

        let beforeSearch = await services.semanticSearch
        XCTAssertNil(beforeSearch, "Non-search CLI commands should not prepare model services")
        await coordinator.prepareSemanticSearchForCLI()
        let semanticService = await services.semanticSearch
        XCTAssertNotNil(semanticService, "CLI searches must use the shared semantic retrieval service")

        let database = await services.database
        let baseDate = Date(timeIntervalSince1970: 1_776_100_000)
        let older = try await seedFrameRecord(
            in: database,
            timestamp: baseDate,
            bundleID: "com.google.Chrome",
            text: "needle older chrome result",
            windowName: "Workspace Search",
            browserURL: "https://openai.com/older"
        )
        let newest = try await seedFrameRecord(
            in: database,
            timestamp: baseDate.addingTimeInterval(120),
            bundleID: "com.google.Chrome",
            text: "needle newest chrome result",
            windowName: "Workspace Search",
            browserURL: "https://openai.com/newer"
        )
        _ = try await seedFrameRecord(
            in: database,
            timestamp: baseDate.addingTimeInterval(180),
            bundleID: "com.google.Chrome",
            text: "needle wrong website",
            windowName: "Workspace Search",
            browserURL: "https://example.com/off-topic"
        )
        _ = try await seedFrameRecord(
            in: database,
            timestamp: baseDate.addingTimeInterval(240),
            bundleID: "com.google.Chrome",
            text: "needle wrong window",
            windowName: "Notes",
            browserURL: "https://openai.com/window-miss"
        )
        _ = try await seedFrameRecord(
            in: database,
            timestamp: baseDate.addingTimeInterval(300),
            bundleID: "com.apple.Terminal",
            text: "needle wrong app",
            windowName: "Workspace Search",
            browserURL: "https://openai.com/app-miss"
        )

        serviceDefaults.set(["{\"source\":\"cli\",\"command\":\"config_list\",\"entryCount\":1}"], forKey: "cliPendingMetrics")
        let service = RetraceCLIService(
            coordinator: coordinator,
            resultStore: resultStore,
            defaults: serviceDefaults
        )

        let output = try await service.search(
            CLISearchRequest(
                queryText: "needle",
                includeApps: ["Chrome"],
                ranges: [
                    DateRangeCriterion(
                        start: baseDate.addingTimeInterval(-60),
                        end: baseDate.addingTimeInterval(400)
                    )
                ],
                includeURLTerms: ["openai.com"],
                includeWindowTerms: ["Workspace"],
                sort: .newest,
                limit: 1
            )
        )

        XCTAssertEqual(output.query.text, "needle")
        XCTAssertEqual(output.query.limit, 1)
        XCTAssertEqual(output.query.sort, .newest)
        XCTAssertEqual(output.query.filters.appBundleIDs, ["com.google.Chrome"])
        XCTAssertEqual(output.query.filters.urlTerms, ["openai.com"])
        XCTAssertEqual(output.query.filters.windowTerms, ["Workspace"])
        XCTAssertEqual(output.resultCount, 1)
        XCTAssertEqual(output.results.count, 1)
        XCTAssertGreaterThanOrEqual(output.searchTimeMs, 0)
        XCTAssertTrue(output.storedResultsAvailable)

        let result = try XCTUnwrap(output.results.first)
        XCTAssertEqual(result.resultID, 1)
        XCTAssertEqual(result.frameID, newest.frameID.value)
        XCTAssertEqual(result.appBundleID, "com.google.Chrome")
        XCTAssertEqual(result.windowName, "Workspace Search")
        XCTAssertEqual(result.browserURL, "https://openai.com/newer")
        XCTAssertEqual(result.segmentID, newest.segmentID)
        XCTAssertEqual(result.source, .native)

        let storedResults = try XCTUnwrap(resultStore.loadLatestSearchResults())
        XCTAssertEqual(storedResults.queryText, "needle")
        XCTAssertEqual(storedResults.results, output.results)
        XCTAssertEqual(try resultStore.resolveLatestSearchResult(id: 1), result)

        XCTAssertEqual(serviceDefaults.stringArray(forKey: "cliPendingMetrics"), [])
        let metricEvents = try await coordinator.getRecentMetricEvents(limit: 100)
        XCTAssertTrue(metricEvents.contains { $0.details["command"] == "config_list" })
        let status = try await service.status()
        XCTAssertNil(status.pipeline.isRunning)
        XCTAssertNil(status.pipeline.framesProcessed)
        XCTAssertTrue(status.pipeline.runtimeStatus.contains("unavailable"))
        XCTAssertEqual(status.statistics.frameCount, 5)
        let system = try await service.inspectSystem()
        XCTAssertNil(system.isCapturing)
        XCTAssertNil(system.capture)
        XCTAssertNil(system.processing)
        XCTAssertNil(system.search)
        XCTAssertTrue(system.processScope.contains("cli_process"))
        let queue = try await service.inspectQueue()
        XCTAssertNil(queue.queue)
        XCTAssertNil(queue.encoding)
        XCTAssertTrue(queue.runtimeStatus.contains("unavailable"))
        let ocr = try await service.inspectOCR()
        XCTAssertNil(ocr.queue)
        XCTAssertNil(ocr.encoding)
        XCTAssertTrue(ocr.framesProcessedPerMinute.isEmpty) // Seeded frames are older than the ten-minute window.
        let configuredAdapter = await services.dataAdapter
        let adapter = try XCTUnwrap(configuredAdapter)
        await adapter.setSemanticSearch(nil)
        let reranker = TrackingReranker()
        await adapter.setTextReranker(reranker, isEnabled: { true })
        let parser = CLIArgumentParser()
        guard case .search(let offRequest) = try parser.parse(arguments: ["search", "needle", "--rerank", "off"]),
              case .search(let onRequest) = try parser.parse(arguments: ["search", "needle", "--rerank", "on"]) else {
            return XCTFail("Expected search requests")
        }
        let off = try await service.search(offRequest)
        let callsWhileOff = await reranker.calls
        XCTAssertEqual(callsWhileOff, 0)
        XCTAssertFalse(off.query.rerank)
        let on = try await service.search(onRequest)
        let callsWhileOn = await reranker.calls
        XCTAssertEqual(callsWhileOn, 1)
        XCTAssertTrue(on.query.rerank)
        XCTAssertEqual(on.results.first?.frameID, older.frameID.value)
        let offAgain = try await service.search(offRequest)
        let callsAfterOffAgain = await reranker.calls
        XCTAssertEqual(callsAfterOffAgain, 1)
        XCTAssertEqual(offAgain.results.map(\.frameID), off.results.map(\.frameID))
        XCTAssertNil(serviceDefaults.object(forKey: TextRerankSettings.enabledKey))
        let queryJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(offAgain.query)) as? [String: Any])
        XCTAssertEqual(queryJSON["rerank"] as? Bool, false)
        let metrics = try await coordinator.getRecentMetricEvents(limit: 100)
        XCTAssertTrue(metrics.contains { $0.details["command"] == "search" && $0.details["rerankRequested"] == "false" })
        XCTAssertTrue(metrics.contains { $0.details["command"] == "search" && $0.details["rerankRequested"] == "true" })
        for (words, expected) in [
            (["older", "chrome"], Set([older.frameID.value])),
            (["older", "AND", "chrome"], Set([older.frameID.value])),
            (["older", "OR", "newest"], Set([older.frameID.value, newest.frameID.value])),
            (["older", "chrome", "OR", "newest", "chrome"], Set([older.frameID.value, newest.frameID.value]))
        ] {
            guard case .search(let request) = try parser.parse(arguments: ["search"] + words + ["--retrieval", "fts", "--rerank", "off"]) else {
                return XCTFail("Expected Boolean search request")
            }
            let result = try await service.search(request)
            XCTAssertEqual(result.query.retrievalMode, .fts)
            XCTAssertEqual(Set(result.results.map(\.frameID)), expected, words.joined(separator: " "))
        }
        for (arguments, expected) in [
            (["--window", "Workspace Missing"], Set<Int64>()),
            (["--window", "Search Workspace"], Set([older.frameID.value, newest.frameID.value])),
            (["--url", "openai.com /newer"], Set([newest.frameID.value])),
            (["--url", "openai.com missing"], Set<Int64>()),
            (["--not-window", "Workspace Missing"], Set<Int64>())
        ] {
            guard case .search(let request) = try parser.parse(arguments:
                ["search", "needle", "--app", "Chrome", "--url", "openai.com", "--window", "Workspace", "--retrieval", "fts", "--rerank", "off"] + arguments) else {
                return XCTFail("Expected metadata search request")
            }
            let result = try await service.search(request)
            XCTAssertEqual(Set(result.results.map(\.frameID)), expected, arguments.joined(separator: " "))
        }
        await service.shutdown()

    }

    private func seedFrameRecord(
        in database: DatabaseManager,
        timestamp: Date,
        bundleID: String,
        text: String,
        windowName: String,
        browserURL: String?
    ) async throws -> SeededFrame {
        let videoID = try await database.insertVideoSegment(
            VideoSegment(
                id: VideoSegmentID(value: 0),
                startTime: timestamp,
                endTime: timestamp.addingTimeInterval(60),
                frameCount: 1,
                fileSizeBytes: 1,
                relativePath: "\(UUID().uuidString).mp4",
                width: 1920,
                height: 1080,
                source: .native
            )
        )

        let segmentID = try await database.insertSegment(
            bundleID: bundleID,
            startDate: timestamp,
            endDate: timestamp.addingTimeInterval(60),
            windowName: windowName,
            browserUrl: browserURL,
            type: 0
        )

        let frameID = try await database.insertFrame(
            FrameReference(
                id: FrameID(value: 0),
                timestamp: timestamp,
                segmentID: AppSegmentID(value: segmentID),
                videoID: VideoSegmentID(value: videoID),
                frameIndexInSegment: 0,
                metadata: FrameMetadata(
                    appBundleID: bundleID,
                    appName: bundleID,
                    windowName: windowName,
                    browserURL: browserURL
                ),
                source: .native
            )
        )

        _ = try await database.indexFrameText(
            mainText: text,
            chromeText: nil,
            windowTitle: windowName,
            segmentId: segmentID,
            frameId: frameID
        )

        return SeededFrame(frameID: FrameID(value: frameID), segmentID: segmentID)
    }
}

/// Opt-in evaluation of CLI ordering against an externally supplied, privately labeled corpus.
/// The database must be a disposable copy. Saved query vectors isolate retrieval/reranking from embedding latency.
final class CLILabeledSearchEvaluationTests: XCTestCase {
    private struct Query: Decodable {
        let id: String
        let text: String
        let vector: [Float]
        let relevant: [Int64]
        let judged: [Int64]
    }
    private struct Config: Decodable {
        let database: String
        let storage: String
        let python: String
        let model: String
        let output: String
        let queries: [Query]
    }
    private struct SavedQueryEmbedder: TextEmbedding {
        let vectors: [String: [Float]]
        func embed(_ texts: [String]) async throws -> [[Float]] {
            try texts.map { text in
                guard let vector = vectors[text] else { throw CocoaError(.fileReadCorruptFile) }
                return vector
            }
        }
        func shutdown() {}
    }

    private actor MeasuredReranker: TextReranking {
        nonisolated let base: EttinReranker
        private(set) var succeeded = 0
        private(set) var failed = 0
        init(base: EttinReranker) { self.base = base }
        func scores(query: String, documents: [String]) async throws -> [Double] {
            do {
                let values = try await base.scores(query: query, documents: documents)
                succeeded += 1
                return values
            } catch {
                failed += 1
                throw error
            }
        }
        nonisolated func shutdown() { base.shutdown() }
    }

    func testPrivateLabeledCorpusThroughCLIService() async throws {
        guard let path = ProcessInfo.processInfo.environment["RETRACE_CLI_EVALUATION_CONFIG"] else {
            throw XCTSkip("Opt-in private labeled-corpus evaluation")
        }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let suite = "cli-evaluation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let services = ServiceContainer(databasePath: config.database,
            storageConfig: StorageConfig(storageRootPath: config.storage, retentionDays: nil,
                maxStorageGB: nil, segmentDurationSeconds: 300),
            storageCrashReportDirectory: config.storage + "/crashes")
        let coordinator = AppCoordinator(services: services)
        try await coordinator.initializeForCLI(includeRewind: false)
        await coordinator.prepareSemanticSearchForCLI()
        let service = RetraceCLIService(coordinator: coordinator,
            resultStore: CLIResultStore(fileURL: URL(fileURLWithPath: config.storage + "/results.json")),
            defaults: defaults)
        let configuredAdapter = await services.dataAdapter
        let adapter = try XCTUnwrap(configuredAdapter)
        let database = await services.database
        let embedder = SavedQueryEmbedder(vectors: Dictionary(uniqueKeysWithValues:
            config.queries.map { ("task: search result | query: " + $0.text, $0.vector) }))
        let semantic = SemanticSearchService(store: database, embedder: embedder, isEnabled: { true })
        // Preload the real stored index; query vectors were generated by the pinned model previously.
        _ = await semantic.matches(for: config.queries[0].text, limit: 1)
        let reranker = MeasuredReranker(base: try EttinReranker(
            pythonURL: URL(fileURLWithPath: config.python), modelPath: config.model))
        defer { reranker.shutdown() }
        var rows: [[String: Any]] = []
        for mode in ["keyword", "hybrid", "hybrid_reranked"] {
            await adapter.setSemanticSearch(mode == "keyword" ? nil : semantic)
            await adapter.setTextReranker(mode == "hybrid_reranked" ? reranker : nil, isEnabled: { true })
            for query in config.queries {
                let start = Date()
                let result = try await service.search(CLISearchRequest(queryText: query.text, limit: 20))
                let ids = result.results.map(\.frameID)
                let rank = ids.firstIndex(where: { query.relevant.contains($0) }).map { $0 + 1 }
                rows.append(["mode": mode, "queryID": query.id, "frameIDs": ids,
                    "firstKnownRelevantRank": rank as Any? ?? NSNull(),
                    "unjudgedTop5": ids.prefix(5).filter { !query.judged.contains($0) }.count,
                    "elapsedMs": Date().timeIntervalSince(start) * 1000])
                try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
                    .write(to: URL(fileURLWithPath: config.output), options: .atomic)
            }
        }
        let succeeded = await reranker.succeeded
        let failed = await reranker.failed
        try JSONSerialization.data(withJSONObject: ["succeeded": succeeded, "failed": failed])
            .write(to: URL(fileURLWithPath: config.output + ".inference.json"), options: .atomic)
        XCTAssertGreaterThan(succeeded, 0, "The evaluation must run real reranking, rather than silently fall back")
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(rows.count, config.queries.count * 3)
        await service.shutdown()
    }
}
