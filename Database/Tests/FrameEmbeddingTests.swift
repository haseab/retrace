import XCTest
import Foundation
import Shared
import SQLCipher
@testable import Database

/// The `frame_embedding` table against a real SQLite database: the V22 migration, the indexer's cursors, and the
/// triggers that keep a vector from outliving the text it was made from.
final class FrameEmbeddingTests: XCTestCase {
    private let model = "test-model/1"
    private var database: DatabaseManager!
    private var videoID: Int64 = 0
    private var segmentID: Int64 = 0

    func testUpgradeFromProductionV21CreatesEmbeddingsWithoutChangingHistory() async throws {
        let frame = try await insertFrame(text: "Quarterly project notes", index: 0)
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE frame_embedding; DELETE FROM schema_migrations WHERE version > 21;", nil, nil, nil), SQLITE_OK)
        try await MigrationRunner(db: db).runMigrations()
        XCTAssertEqual(try scalar(db, "SELECT MAX(version) FROM schema_migrations"), 22)
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM frame WHERE id=\(frame.frameID)"), 1)
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM frame_embedding"), 0)
        try await MigrationRunner(db: db).runMigrations()
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM schema_migrations WHERE version=22"), 1)
    }

    func testUpgradeFromLegacyEmbeddingV20PreservesVectorsAndRepairsStatusIndex() async throws {
        let frame = try await insertFrame(text: "Quarterly project notes", index: 0)
        _ = try await store([(source: frame, vector: Data(repeating: 0, count: 512))], model: model)
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM schema_migrations WHERE version > 20; DROP INDEX idx_frame_processing_status; CREATE INDEX idx_frame_processing_status ON frame(processingStatus);", nil, nil, nil), SQLITE_OK)
        try await MigrationRunner(db: db).runMigrations()
        XCTAssertEqual(try scalar(db, "SELECT MAX(version) FROM schema_migrations"), 22)
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM frame_embedding WHERE frameId=\(frame.frameID)"), 1)
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_frame_processing_status' AND sql LIKE '%WHERE processingStatus != 2%'"), 1)
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return sqlite3_column_int64(statement, 0)
    }

    func testLiveCoverageOnDiskJoinsReadersAndTracksNewFrames() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = DatabaseManager(databasePath: dir.appendingPathComponent("coverage.db").path)
        try await disk.initialize()
        let connection = await disk.getConnection()
        let db = try XCTUnwrap(connection)
        try Vec1Store.execute(db, """
            PRAGMA foreign_keys=OFF;
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<10000)
            INSERT INTO frame(createdAt,imageFileName,processingStatus) SELECT n,'',3 FROM ids;
            """)
        async let first = disk.liveSemanticCoverage()
        async let second = disk.liveSemanticCoverage()
        let (a, b) = try await (first, second)
        XCTAssertEqual(a, b)
        // Abort any warm tick that scans the library, without relying on wall-clock timing.
        sqlite3_progress_handler(db, 5000, { _ in 1 }, nil)
        try Vec1Store.execute(db, "INSERT INTO frame(createdAt,imageFileName,segmentId) VALUES(1,'',1)")
        let pending = try await disk.liveSemanticCoverage()
        XCTAssertEqual(pending.awaitingOCR, 1)
        try Vec1Store.execute(db, "INSERT INTO doc_segment(docid,segmentId,frameId) VALUES(1,1,last_insert_rowid())")
        let indexed = try await disk.liveSemanticCoverage()
        XCTAssertEqual(indexed.awaitingOCR, 0)
        XCTAssertEqual(indexed.historicalTotal, 1)
        sqlite3_progress_handler(db, 0, nil, nil)
        try await disk.close()
    }

    func testLiveCoverageTracksOnlyChangedFramesAndRollbacks() async throws {
        let source = try await insertFrame(text: "historical notes", index: 0)
        try await database.updateFrameProcessingStatus(frameID: source.frameID, status: 2)
        let ready = try await current(source)
        guard let db = await database.getConnection() else { return XCTFail("No connection") }
        func execute(_ sql: String) {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
        execute("UPDATE frame SET createdAt=1")
        let initial = try await database.liveSemanticCoverage()
        XCTAssertEqual(initial.historicalImages, 0)
        let imageModel = SemanticSearchSettings.modelIdentifier(for: .image)
        _ = try await database.storeFrameEmbeddings([marker(ready, .retryLater)], from: [ready], model: imageModel)
        let pending = try await database.liveSemanticCoverage()
        XCTAssertEqual(pending.pendingImages, 1)
        for _ in 0..<2 {
            try await store([(ready, Data(repeating: 0, count: 512))], kind: .image, model: imageModel)
        }
        execute("SAVEPOINT undo; DELETE FROM frame_embedding; ROLLBACK TO undo; RELEASE undo")
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM temp.coverage_before"), 1)
        let saved = try await database.liveSemanticCoverage()
        XCTAssertEqual(saved.historicalImages, 1)
        XCTAssertEqual(saved.pendingImages, 0)
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM temp.coverage_before"), 0)
        execute("INSERT INTO segment_tag(segmentId,tagId) SELECT \(segmentID),id FROM tag WHERE name='hidden'")
        let hidden = try await database.liveSemanticCoverage()
        let retained = try await database.hasStoredSemanticIndex()
        XCTAssertTrue(retained)
        XCTAssertEqual(hidden.total, 0)
        XCTAssertEqual(hidden.images, 0)
        execute("DELETE FROM segment_tag")
        let visible = try await database.liveSemanticCoverage()
        XCTAssertEqual(visible.images, 1)
        execute("INSERT INTO tag(name) VALUES('ordinary')")
        execute("INSERT INTO segment_tag(segmentId,tagId) SELECT \(segmentID),id FROM tag WHERE name='ordinary'")
        execute("DELETE FROM tag WHERE name='ordinary'")
        XCTAssertEqual(try scalar(db, "SELECT COUNT(*) FROM temp.coverage_before"), 0)
        execute("DELETE FROM doc_segment")
        let deleted = try await database.liveSemanticCoverage()
        XCTAssertEqual(deleted.images, 0)
        XCTAssertEqual(deleted.awaitingOCR, 1)
    }

    func testMonthlySearchGrowthUsesRecentHistoryAndIncludesStoredVectors() async throws {
        let old = try await insertFrame(text: "Earlier project notes", index: 0)
        let recent = try await insertFrame(text: "Recent project notes", index: 1)
        let now = Date().timeIntervalSince1970 * 1000
        guard let db = await database.getConnection() else { return XCTFail("No database connection") }
        XCTAssertEqual(sqlite3_exec(db, "UPDATE frame SET createdAt=\(now - 45 * 86400000) WHERE id=\(old.frameID)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE frame SET createdAt=\(now - 5 * 86400000) WHERE id=\(recent.frameID)", nil, nil, nil), SQLITE_OK)
        let coverage = try await database.semanticCoverage()
        XCTAssertEqual(coverage.recentFrames, 1)
        XCTAssertEqual(coverage.observedDays ?? 0, 30, accuracy: 0.001)
        let estimate = SmarterSearchStorageEstimate(coverage: coverage, missingModelBytes: 0, freeBytes: 0, rerankerReady: true)
        XCTAssertEqual(estimate.monthlySearchBytes, 4608)
        let comparison = SmarterSearchStorageEstimate(coverage: coverage, missingModelBytes: 0,
            freeBytes: 0, rerankerReady: true, monthlyRecordingBytes: 30_720)
        XCTAssertEqual(try XCTUnwrap(comparison.monthlyStorageIncreasePercent), 15, accuracy: 0.001)
        XCTAssertNil(estimate.monthlyStorageIncreasePercent, "Missing recording history must not invent a percentage")
        let zeroBaseline = SmarterSearchStorageEstimate(coverage: coverage, missingModelBytes: 0,
            freeBytes: 0, rerankerReady: true, monthlyRecordingBytes: 0)
        XCTAssertNil(zeroBaseline.monthlyStorageIncreasePercent, "A zero baseline must not divide by zero")
        _ = try await store([(source: recent, vector: Data(repeating: 0, count: 512))], model: SemanticSearchSettings.modelIdentifier(for: .text))
        let indexedCoverage = try await database.semanticCoverage()
        let indexedEstimate = SmarterSearchStorageEstimate(coverage: indexedCoverage, missingModelBytes: 0, freeBytes: 0, rerankerReady: true)
        XCTAssertEqual(indexedEstimate.monthlySearchBytes, estimate.monthlySearchBytes, "Indexing progress must not reduce the projected recording rate")
        let empty = SmarterSearchStorageEstimate(coverage: SemanticCoverage(total: 0), missingModelBytes: 0, freeBytes: 0, rerankerReady: true)
        XCTAssertNil(empty.monthlySearchBytes, "No history must not produce an invented growth estimate")
    }

    override func setUp() async throws {
        database = DatabaseManager(databasePath: "file:memdb_\(UUID().uuidString)?mode=memory&cache=private")
        try await database.initialize()

        videoID = try await database.insertVideoSegment(
            VideoSegment(
                id: VideoSegmentID(value: 0),
                startTime: Date(),
                endTime: Date().addingTimeInterval(300),
                frameCount: 150,
                fileSizeBytes: 1024,
                relativePath: "chunks/test",
                width: 1920,
                height: 1080,
                source: .native
            )
        )
        segmentID = try await database.insertSegment(
            bundleID: "com.test.app",
            startDate: Date(),
            endDate: Date().addingTimeInterval(300),
            windowName: "Quarterly plan",
            browserUrl: nil,
            type: 0
        )
    }

    override func tearDown() async throws {
        try await database.close()
        database = nil
    }

    /// A frame with indexed OCR text, as the indexer would read it.
    private func insertFrame(text: String, index: Int) async throws -> FrameEmbeddingSource {
        let frameID = try await database.insertFrame(
            FrameReference(
                id: FrameID(value: 0),
                timestamp: Date().addingTimeInterval(Double(index)),
                segmentID: AppSegmentID(value: segmentID),
                videoID: VideoSegmentID(value: videoID),
                frameIndexInSegment: index,
                metadata: .empty,
                source: .native
            )
        )
        let docID = try await database.indexFrameText(
            mainText: text,
            chromeText: nil,
            windowTitle: "Quarterly plan",
            segmentId: segmentID,
            frameId: frameID
        )
        return FrameEmbeddingSource(frameID: frameID, docID: docID, windowName: "Quarterly plan", text: text)
    }

    /// Stores one vector per source, as the indexer does after embedding.
    @discardableResult
    private func store(
        _ vectors: [(source: FrameEmbeddingSource, vector: Data)],
        kind: EmbeddingKind = .text,
        model: String? = nil
    ) async throws -> [FrameEmbeddingRecord] {
        try await database.storeFrameEmbeddings(
            vectors.map { FrameEmbeddingRecord(frameID: $0.source.frameID, kind: kind, docID: $0.source.docID, vector: $0.vector) },
            from: vectors.map(\.source),
            model: model ?? self.model
        )
    }

    private func vector(_ value: UInt8) -> Data {
        Data(repeating: value, count: 8)
    }

    /// The frame as the indexer would read it now (its current state and revision).
    private func current(_ source: FrameEmbeddingSource) async throws -> FrameEmbeddingSource {
        let sources = try await database.embeddingSources(beforeDocID: source.docID + 1, limit: 1)
        return try XCTUnwrap(sources.first { $0.frameID == source.frameID })
    }

    private func marker(
        _ source: FrameEmbeddingSource,
        _ state: FrameEmbeddingRecord.State,
        kind: EmbeddingKind = .image
    ) -> FrameEmbeddingRecord {
        FrameEmbeddingRecord(frameID: source.frameID, kind: kind, docID: source.docID, state: state)
    }

    func testSourcesWalkDocumentsInBothDirectionsWithTextAndWindowName() async throws {
        let first = try await insertFrame(text: "alpha budget review", index: 0)
        let second = try await insertFrame(text: "beta hiring plan", index: 1)
        let third = try await insertFrame(text: "gamma launch notes", index: 2)

        let latest = try await database.latestIndexedDocID()
        XCTAssertEqual(latest, third.docID)

        let newestFirst = try await database.embeddingSources(beforeDocID: third.docID + 1, limit: 2)
        XCTAssertEqual(newestFirst.map(\.frameID), [third.frameID, second.frameID])
        XCTAssertEqual(newestFirst.first?.text, "gamma launch notes")
        XCTAssertEqual(newestFirst.first?.windowName, "Quarterly plan")

        let forward = try await database.embeddingSources(afterDocID: first.docID, limit: 10)
        XCTAssertEqual(forward.map(\.docID), [second.docID, third.docID])

        let indexed = try await database.indexedDocumentCount()
        XCTAssertEqual(indexed, 3)
    }

    func testInsertedVectorsRoundTripAndBoundsFollowDocumentIDs() async throws {
        let first = try await insertFrame(text: "alpha budget review", index: 0)
        let second = try await insertFrame(text: "beta hiring plan", index: 1)
        let third = try await insertFrame(text: "x", index: 2)

        let none = try await database.embeddingDocIDBounds(kind: .text, model: model)
        XCTAssertNil(none)

        try await store([(second, vector(2)), (third, Data())])

        let bounds = try await database.embeddingDocIDBounds(kind: .text, model: model)
        XCTAssertEqual(bounds?.min, second.docID)
        XCTAssertEqual(bounds?.max, third.docID)

        // Readers get only real vectors; the count covers every frame looked at.
        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(stored, [FrameEmbeddingRecord(frameID: second.frameID, docID: second.docID, vector: vector(2))])
        let count = try await database.frameEmbeddingCount(kind: .text, model: model)
        XCTAssertEqual(count, 2)

        // Embedding a frame again replaces its vector.
        try await store([(second, vector(9))])
        let replaced = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(replaced.map(\.vector), [vector(9)])

        // Paging by frame id.
        try await store([(first, vector(1))])
        let afterFirst = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: first.frameID, limit: 10)
        XCTAssertEqual(afterFirst.map(\.frameID), [second.frameID])
    }

    func testVectorForAFrameDeletedMeanwhileIsSkippedNotAnError() async throws {
        let kept = try await insertFrame(text: "alpha budget review", index: 0)
        let deleted = try await insertFrame(text: "beta hiring plan", index: 1)

        // The frame is deleted while its text is being embedded.
        try await database.deleteFrame(id: FrameID(value: deleted.frameID))
        let written = try await store([(kept, vector(1)), (deleted, vector(2))])

        XCTAssertEqual(written.map(\.frameID), [kept.frameID])
        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(stored.map(\.frameID), [kept.frameID])
    }

    func testVectorMadeFromTextThatWasReplacedMeanwhileIsNotStored() async throws {
        let source = try await insertFrame(text: "alpha budget review with a secret phrase", index: 0)

        // While the text is being embedded, a redaction rewrites the frame's document. SQLite gives the new
        // document the old one's id here (it was the highest), so the id alone would not reveal the change.
        let newDocID = try await database.indexFrameText(
            mainText: "alpha budget review",
            chromeText: nil,
            windowTitle: "Quarterly plan",
            segmentId: segmentID,
            frameId: source.frameID
        )
        XCTAssertEqual(newDocID, source.docID)

        let written = try await store([(source, vector(1))])

        XCTAssertTrue(written.isEmpty, "a vector made from the redacted text must not be written")
        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertTrue(stored.isEmpty)
        let present = try await database.framesWithEmbedding(kind: .text, model: model, among: [source.frameID])
        XCTAssertTrue(present.isEmpty)
    }

    func testAFrameWhoseTextChangedInPlaceCanBeMarkedToTryAgainButNotAsHavingNothingToEmbed() async throws {
        let source = try await insertFrame(text: "alpha budget review with a private note", index: 0)

        // The text is rewritten in place while it is being embedded: same document, different text.
        try await database.updateDocument(id: source.docID, content: "alpha budget review")

        var written = try await store([(source, vector(1))])
        XCTAssertTrue(written.isEmpty, "a vector made from the old text is refused")
        // "Nothing to embed" was concluded from the old text too.
        written = try await database.storeFrameEmbeddings(
            [marker(source, .nothingToEmbed, kind: .text)], from: [source], model: model
        )
        XCTAssertTrue(written.isEmpty)
        // "Try again later" says nothing about the text, and is how the frame gets looked at again.
        written = try await database.storeFrameEmbeddings(
            [marker(source, .retryLater, kind: .text)], from: [source], model: model
        )
        XCTAssertEqual(written.map(\.frameID), [source.frameID])
        let waiting = try await database.embeddingSources(retryingKind: .text, model: model, beforeFrameID: nil, limit: 10)
        XCTAssertEqual(waiting.map(\.text), ["alpha budget review"], "it is offered again with its new text")

        // A frame that is gone is not marked.
        try await database.deleteFrame(id: FrameID(value: source.frameID))
        written = try await database.storeFrameEmbeddings(
            [marker(source, .retryLater, kind: .text)], from: [source], model: model
        )
        XCTAssertTrue(written.isEmpty)
    }

    func testAFrameWithALeftoverOlderDocumentIsOfferedOnceWithItsCurrentText() async throws {
        let leftover = try await insertFrame(text: "legacy old text with a private note", index: 0)
        let other = try await insertFrame(text: "beta hiring plan", index: 1)
        // A database from before V15 can hold two documents for one frame. The one with the higher id is the
        // current one: the one keyword search reads.
        let currentDocID = other.docID + 100
        guard let db = await database.getConnection() else { return XCTFail("no connection") }
        for sql in [
            "INSERT INTO searchRanking(rowid, text, otherText, title) VALUES (\(currentDocID), 'legacy current text', NULL, 'Quarterly plan');",
            "INSERT INTO doc_segment (docid, segmentId, frameId) VALUES (\(currentDocID), \(segmentID), \(leftover.frameID));",
        ] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        // Walking in either direction, the frame comes up once, with its current document.
        let forward = try await database.embeddingSources(afterDocID: 0, limit: 10)
        XCTAssertEqual(forward.map(\.docID), [other.docID, currentDocID])
        XCTAssertEqual(forward.last?.frameID, leftover.frameID)
        XCTAssertEqual(forward.last?.text, "legacy current text")
        let backward = try await database.embeddingSources(beforeDocID: currentDocID + 1, limit: 10)
        XCTAssertEqual(backward.map(\.docID), [currentDocID, other.docID])
        let indexed = try await database.indexedDocumentCount()
        XCTAssertEqual(indexed, 2, "two frames, however many documents")

        // A vector made from the leftover document is refused; one made from the current document is stored.
        var written = try await store([(leftover, vector(1))])
        XCTAssertTrue(written.isEmpty)
        written = try await store([(try XCTUnwrap(forward.last), vector(2))])
        XCTAssertEqual(written.map(\.frameID), [leftover.frameID])
    }

    func testScreenshotVectorIsStoredOnlyIfTheFrameIsAsItWasWhenItsPixelsWereRead() async throws {
        let imageModel = "image-model/1"
        let inserted = try await insertFrame(text: "alpha budget review", index: 0)
        try await database.updateFrameProcessingStatus(frameID: inserted.frameID, status: 2)
        let readBeforeRedaction = try await current(inserted)

        // A redaction is queued while the screenshot is being embedded.
        try await database.updateFrameProcessingStatus(frameID: inserted.frameID, status: 5, rewritePurpose: "redaction")
        var written = try await store([(readBeforeRedaction, vector(7))], kind: .image, model: imageModel)
        XCTAssertTrue(written.isEmpty, "these pixels still show what is about to be redacted")

        // A "try again later" marker describes no pixels: it is accepted as long as the frame has its document.
        written = try await database.storeFrameEmbeddings(
            [marker(readBeforeRedaction, .retryLater)],
            from: [readBeforeRedaction],
            model: imageModel
        )
        XCTAssertEqual(written.count, 1)

        // The redaction is burned in. A vector made from pixels read before that is still refused, even though
        // the frame is "final" again; one made from pixels read afterwards is stored.
        try await database.updateFrameProcessingStatus(frameID: inserted.frameID, status: 7, rewritePurpose: "redaction")
        written = try await store([(readBeforeRedaction, vector(7))], kind: .image, model: imageModel)
        XCTAssertTrue(written.isEmpty, "the video was rewritten after these pixels were read")

        let readAfterRedaction = try await current(inserted)
        XCTAssertNotEqual(readAfterRedaction.revision, readBeforeRedaction.revision)
        written = try await store([(readAfterRedaction, vector(8))], kind: .image, model: imageModel)
        XCTAssertEqual(written.count, 1)
        let present = try await database.framesWithEmbedding(kind: .image, model: imageModel, among: [inserted.frameID, 999])
        XCTAssertEqual(present, [inserted.frameID])
    }

    func testImageActivityCountsOnlySuccessfulSavesAcrossMinuteBoundaries() async throws {
        let source = try await insertFrame(text: "chart activity", index: 0)
        try await database.updateFrameProcessingStatus(frameID: source.frameID, status: 2)
        let ready = try await current(source)
        guard let db = await database.getConnection() else { return XCTFail("No connection") }
        let minute = Int(Date().timeIntervalSince1970 / 60) + 1
        let image = FrameEmbeddingRecord(frameID: ready.frameID, kind: .image, docID: ready.docID, vector: vector(1))
        func save(_ records: [FrameEmbeddingRecord], second: Int) throws {
            _ = try EmbeddingQueries.store(db: db, records: records, sources: [ready], model: model,
                now: Date(timeIntervalSince1970: Double(minute * 60 + second)))
        }
        try save([marker(ready, .retryLater), marker(ready, .nothingToEmbed)], second: 0)
        try await store([(ready, vector(1))], kind: .text)
        try save([image], second: 1)
        try save([image], second: 59)
        try save([image], second: 60)
        try save([FrameEmbeddingRecord(frameID: ready.frameID, kind: .image,
            docID: ready.docID + 1, vector: vector(2))], second: 61)
        let history = try await database.imageEmbeddingHistory(through: minute + 1)
        XCTAssertEqual(history, [minute: 2, minute + 1: 1])
        let rolled = try await database.imageEmbeddingHistory(through: minute + 30)
        XCTAssertEqual(rolled, [minute + 1: 1])
    }

    func testImageActivitySeedsEarlierSavesOnceAndMergesCurrentMinute() async throws {
        let first = try await insertFrame(text: "invoice", index: 0)
        let second = try await insertFrame(text: "contract", index: 1)
        guard let db = await database.getConnection() else { return XCTFail("No connection") }
        let minute = Int(Date().timeIntervalSince1970 / 60)
        let start = Date(timeIntervalSince1970: Double(minute * 60))
        func save(_ source: FrameEmbeddingSource, second: Double) async throws {
            try await database.updateFrameProcessingStatus(frameID: source.frameID, status: 2)
            let ready = try await current(source)
            let row = FrameEmbeddingRecord(frameID: ready.frameID, kind: .image, docID: ready.docID, vector: vector(1))
            _ = try EmbeddingQueries.store(db: db, records: [row], sources: [ready], model: model,
                now: start.addingTimeInterval(second))
        }
        try await save(first, second: 10)
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE image_embedding_activity", nil, nil, nil), SQLITE_OK)
        try EmbeddingQueries.ensureImageActivity(db: db, now: start.addingTimeInterval(20))
        try await save(second, second: 30)
        let history = try await database.imageEmbeddingHistory(through: minute)
        XCTAssertEqual(history, [minute: 2])
        try EmbeddingQueries.ensureImageActivity(db: db, now: start.addingTimeInterval(40))
        let reopened = try await database.imageEmbeddingHistory(through: minute)
        XCTAssertEqual(reopened, history)
    }

    func testAFrameWaitingToBeRetriedIsOfferedAgainAndNotCountedAsDone() async throws {
        let imageModel = "image-model/1"
        let waiting = try await insertFrame(text: "alpha budget review", index: 0)
        let done = try await insertFrame(text: "beta hiring plan", index: 1)
        try await database.updateFrameProcessingStatus(frameID: done.frameID, status: 2)
        let doneNow = try await current(done)
        try await store([(doneNow, vector(3))], kind: .image, model: imageModel)

        let firstMarked = Date(timeIntervalSince1970: 1_800_000_000)
        guard let db = await database.getConnection() else { return XCTFail("no connection") }
        var written = try EmbeddingQueries.store(
            db: db, records: [marker(waiting, .retryLater)], sources: [waiting], model: imageModel, now: firstMarked
        )
        XCTAssertEqual(written.count, 1)

        // Both frames have a row, so the walk has moved past them; only one is done.
        let bounds = try await database.embeddingDocIDBounds(kind: .image, model: imageModel)
        XCTAssertEqual(bounds?.min, waiting.docID)
        XCTAssertEqual(bounds?.max, done.docID)
        let doneCount = try await database.frameEmbeddingCount(kind: .image, model: imageModel)
        XCTAssertEqual(doneCount, 1)
        let vectors = try await database.frameEmbeddings(kind: .image, model: imageModel, afterFrameID: -1, limit: 10)
        XCTAssertEqual(vectors.map(\.frameID), [done.frameID])

        var retry = try await database.embeddingSources(retryingKind: .image, model: imageModel, beforeFrameID: nil, limit: 10)
        XCTAssertEqual(retry.map(\.frameID), [waiting.frameID])
        XCTAssertEqual(retry.first?.retryingSince, firstMarked)
        XCTAssertEqual(retry.first?.imageState, .pending)

        // The waiting frames can be paged through, newest first.
        let pastIt = try await database.embeddingSources(
            retryingKind: .image, model: imageModel, beforeFrameID: waiting.frameID, limit: 10
        )
        XCTAssertTrue(pastIt.isEmpty)

        // Marked again later: it remembers when it was first marked.
        written = try EmbeddingQueries.store(
            db: db,
            records: [marker(waiting, .retryLater)],
            sources: [waiting],
            model: imageModel,
            now: firstMarked.addingTimeInterval(3600)
        )
        retry = try await database.embeddingSources(retryingKind: .image, model: imageModel, beforeFrameID: nil, limit: 10)
        XCTAssertEqual(retry.first?.retryingSince, firstMarked)

        // Its video is finalized and OCR finishes: it is offered as ready, and a vector takes the marker's place.
        try await database.updateFrameProcessingStatus(frameID: waiting.frameID, status: 2)
        try await database.markVideoFinalized(id: videoID, frameCount: 150, fileSize: 1024)
        retry = try await database.embeddingSources(retryingKind: .image, model: imageModel, beforeFrameID: nil, limit: 10)
        XCTAssertEqual(retry.first?.imageState, .ready)
        try await store([(try XCTUnwrap(retry.first), vector(4))], kind: .image, model: imageModel)

        let stillWaiting = try await database.embeddingSources(retryingKind: .image, model: imageModel, beforeFrameID: nil, limit: 10)
        XCTAssertTrue(stillWaiting.isEmpty)
        let finalCount = try await database.frameEmbeddingCount(kind: .image, model: imageModel)
        XCTAssertEqual(finalCount, 2)
    }

    func testAFrameTheUserDeletedLosesItsVectorsAtOnceAndGetsNoNewOnes() async throws {
        let kept = try await insertFrame(text: "alpha budget review", index: 0)
        let deleted = try await insertFrame(text: "beta hiring plan with a private note", index: 1)
        try await store([(kept, vector(1)), (deleted, vector(2))])

        // Deleting from the timeline: the frame row stays until its video has been rewritten.
        let result = try await database.deleteOrScheduleNativeFramesForDeletion(frameIDs: [deleted.frameID])
        XCTAssertEqual(result.scheduledJobs.map(\.frameID), [deleted.frameID], "the frame is only marked for now")

        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(stored.map(\.frameID), [kept.frameID], "its vector goes when it is marked, not when the video is rewritten")

        // Deleted history is excluded from the cursor entirely. A stale in-flight write
        // cannot restore either its vector or a completion marker after deletion.
        let offered = try await database.embeddingSources(beforeDocID: deleted.docID + 1, limit: 10)
        XCTAssertFalse(offered.contains { $0.frameID == deleted.frameID })
        var written = try await store([(deleted, vector(2))])
        XCTAssertTrue(written.isEmpty)
        written = try await database.storeFrameEmbeddings(
            [marker(deleted, .nothingToEmbed, kind: .text)],
            from: [deleted],
            model: model
        )
        XCTAssertTrue(written.isEmpty)
        let present = try await database.framesWithEmbedding(kind: .text, model: model, among: [kept.frameID, deleted.frameID])
        XCTAssertEqual(present, [kept.frameID])
    }

    func testDeletingAFrameDeletesItsVector() async throws {
        let kept = try await insertFrame(text: "alpha budget review", index: 0)
        let deleted = try await insertFrame(text: "beta hiring plan", index: 1)
        try await store([(kept, vector(1)), (deleted, vector(2))])

        try await database.deleteFrame(id: FrameID(value: deleted.frameID))

        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(stored.map(\.frameID), [kept.frameID])
    }

    func testReindexingAFramesTextDeletesItsVectorAndOffersItAgain() async throws {
        let frame = try await insertFrame(text: "alpha budget review with a secret phrase", index: 0)
        try await store([(frame, vector(1))])

        // OCR reprocessing or a redaction rewrite replaces the frame's document.
        let newDocID = try await database.indexFrameText(
            mainText: "alpha budget review",
            chromeText: nil,
            windowTitle: "Quarterly plan",
            segmentId: segmentID,
            frameId: frame.frameID
        )

        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertTrue(stored.isEmpty, "a vector made from the old text must not survive it")

        // With its vector gone the frame is outside the embedded range again, which is how the indexer finds it.
        // (SQLite may give the new document the old one's id, so the id alone can't tell them apart.)
        let bounds = try await database.embeddingDocIDBounds(kind: .text, model: model)
        XCTAssertNil(bounds)
        let offered = try await database.embeddingSources(beforeDocID: newDocID + 1, limit: 10)
        XCTAssertEqual(offered.map(\.frameID), [frame.frameID])
        XCTAssertEqual(offered.first?.text, "alpha budget review")
    }

    func testTextAndImageVectorsOfAFrameAreSeparateRowsWithSeparateCursors() async throws {
        let first = try await insertFrame(text: "alpha budget review", index: 0)
        let second = try await insertFrame(text: "beta hiring plan", index: 1)

        try await store([(first, vector(1)), (second, vector(2))])
        try await database.updateFrameProcessingStatus(frameID: second.frameID, status: 2)
        try await store([(try await current(second), vector(7))], kind: .image, model: "image-model/1")

        let textBounds = try await database.embeddingDocIDBounds(kind: .text, model: model)
        XCTAssertEqual(textBounds?.min, first.docID)
        XCTAssertEqual(textBounds?.max, second.docID)
        let imageBounds = try await database.embeddingDocIDBounds(kind: .image, model: "image-model/1")
        XCTAssertEqual(imageBounds?.min, second.docID)
        XCTAssertEqual(imageBounds?.max, second.docID)

        let images = try await database.frameEmbeddings(kind: .image, model: "image-model/1", afterFrameID: -1, limit: 10)
        XCTAssertEqual(images, [FrameEmbeddingRecord(frameID: second.frameID, kind: .image, docID: second.docID, vector: vector(7))])
        let texts = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(texts.map(\.vector), [vector(1), vector(2)])

        // Removing one kind leaves the other.
        try await database.deleteAllFrameEmbeddings(kind: .image)
        let textCount = try await database.frameEmbeddingCount(kind: .text, model: model)
        XCTAssertEqual(textCount, 2)
        let imageCount = try await database.frameEmbeddingCount(kind: .image, model: "image-model/1")
        XCTAssertEqual(imageCount, 0)
    }

    func testEveryWayAFrameLosesItsContentRemovesItsScreenshotVectorToo() async throws {
        let imageModel = "image-model/1"
        var frames: [FrameEmbeddingSource] = []
        for index in 0..<4 {
            let frame = try await insertFrame(text: "alpha budget review number \(index)", index: index)
            try await database.updateFrameProcessingStatus(frameID: frame.frameID, status: 2)
            try await store([(frame, vector(1))])
            try await store([(try await current(frame), vector(9))], kind: .image, model: imageModel)
            frames.append(frame)
        }
        func screenshotVectors() async throws -> Set<Int64> {
            Set(try await database.frameEmbeddings(kind: .image, model: imageModel, afterFrameID: -1, limit: 10).map(\.frameID))
        }
        func textVectors() async throws -> Set<Int64> {
            Set(try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10).map(\.frameID))
        }
        var withScreenshot = try await screenshotVectors()
        XCTAssertEqual(withScreenshot, Set(frames.map(\.frameID)))

        // The frame is deleted outright (retention).
        try await database.deleteFrame(id: FrameID(value: frames[0].frameID))
        // The frame is deleted from the timeline (marked, removed from its video later).
        _ = try await database.deleteOrScheduleNativeFramesForDeletion(frameIDs: [frames[1].frameID])
        // The frame's text is replaced (OCR reprocessing, redaction).
        _ = try await database.indexFrameText(
            mainText: "alpha budget review",
            chromeText: nil,
            windowTitle: "Quarterly plan",
            segmentId: segmentID,
            frameId: frames[2].frameID
        )

        withScreenshot = try await screenshotVectors()
        XCTAssertEqual(withScreenshot, [frames[3].frameID], "only the untouched frame keeps its screenshot vector")
        let withText = try await textVectors()
        XCTAssertEqual(withText, [frames[3].frameID])
    }

    func testAFramesScreenshotIsReadyOnlyWhenItsPixelsAreFinal() async throws {
        let frame = try await insertFrame(text: "alpha budget review", index: 0)

        // Freshly captured: OCR hasn't finished and the video is still being written.
        var source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .pending)
        XCTAssertEqual(source?.videoPath, "chunks/test")
        XCTAssertEqual(source?.frameIndex, 0)

        // OCR finished, but the video chunk isn't finalized yet.
        try await database.updateFrameProcessingStatus(frameID: frame.frameID, status: 2)
        source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .pending)

        try await database.markVideoFinalized(id: videoID, frameCount: 150, fileSize: 1024)
        source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .ready)

        // A redaction is waiting to be burned into the video: the current pixels still show what was redacted.
        try await database.updateFrameProcessingStatus(frameID: frame.frameID, status: 5, rewritePurpose: "redaction")
        source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .pending)

        try await database.updateFrameProcessingStatus(frameID: frame.frameID, status: 7, rewritePurpose: "redaction")
        source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .ready)

        // The redaction could not be applied: this screenshot must not be embedded as it is. The rewrite is
        // retried, so the frame waits rather than being written off.
        try await database.updateFrameProcessingStatus(frameID: frame.frameID, status: 8, rewritePurpose: "redaction")
        source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .pending)

        // OCR itself failed: nothing more will come of this frame.
        try await database.updateFrameProcessingStatus(frameID: frame.frameID, status: 3)
        source = try await database.embeddingSources(beforeDocID: frame.docID + 1, limit: 1).first
        XCTAssertEqual(source?.imageState, .unavailable)
    }

    func testChangingADocumentsTextInPlaceEmptiesItsVectorsAndQueuesThemAgain() async throws {
        let kept = try await insertFrame(text: "alpha budget review", index: 0)
        let changed = try await insertFrame(text: "beta hiring plan with a private note", index: 1)
        try await store([(kept, vector(1)), (changed, vector(2))])

        // No document is deleted here, so none of the triggers fires.
        try await database.updateDocument(id: changed.docID, content: "beta hiring plan")

        let present = try await database.framesWithEmbedding(kind: .text, model: model, among: [kept.frameID, changed.frameID])
        XCTAssertEqual(present, [kept.frameID], "the vector made from the old text is not served")
        let vectors = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(vectors.map(\.frameID), [kept.frameID])
        let waiting = try await database.embeddingSources(retryingKind: .text, model: model, beforeFrameID: nil, limit: 10)
        XCTAssertEqual(waiting.map(\.frameID), [changed.frameID])
        XCTAssertEqual(waiting.first?.text, "beta hiring plan", "and it is offered again with its new text")
    }

    func testReadingVectorsAPageAtATimeWalksThePrimaryKeyInsteadOfSortingTheTable() async throws {
        // Reading a million vectors took 149 seconds instead of one when SQLite chose the (kind, model, docid)
        // index for this query and sorted every row of the kind for each page.
        guard let db = await database.getConnection() else { return XCTFail("no connection") }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + EmbeddingQueries.vectorPageSQL, -1, &statement, nil),
            SQLITE_OK
        )
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            plan.append(String(cString: sqlite3_column_text(statement, 3)))
        }
        XCTAssertTrue(plan.contains { $0.contains("PRIMARY KEY") && $0.contains("frameId>") }, "\(plan)")
        XCTAssertFalse(plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
    }

    func testVectorsFromAnotherModelAreRemoved() async throws {
        let first = try await insertFrame(text: "alpha budget review", index: 0)
        let second = try await insertFrame(text: "beta hiring plan", index: 1)
        try await store([(first, vector(1))], model: "old-model/1")
        try await store([(second, vector(2))])

        let removed = try await database.deleteFrameEmbeddings(kind: .text, exceptModel: model)
        XCTAssertEqual(removed, 1)

        let oldCount = try await database.frameEmbeddingCount(kind: .text, model: "old-model/1")
        XCTAssertEqual(oldCount, 0)
        let stored = try await database.frameEmbeddings(kind: .text, model: model, afterFrameID: -1, limit: 10)
        XCTAssertEqual(stored.map(\.frameID), [second.frameID])
    }
}

extension FrameEmbeddingTests {
    func testVec1ExistingAndLiveVectorsFollowEditsAndDeletes() async throws {
        let name = SemanticSearchSettings.modelIdentifier(for: .text)
        let a = try await insertFrame(text: "The first indexed document contains project notes", index: 1)
        let b = try await insertFrame(text: "The next indexed document contains design notes", index: 2)
        var query = [Float](repeating: 0, count: 256)
        query[0] = 1
        let vector = query.map(Float16.init).withUnsafeBytes { Data($0) }
        _ = try await store([(a, vector)], model: name)
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(try scalar(db, "SELECT count(*) FROM vec2_text"), 1)
        // Simulate an existing V22 row that predates the derived index.
        XCTAssertEqual(sqlite3_exec(db, "DELETE FROM vec2_member; UPDATE vec2_progress SET cursor=0", nil, nil, nil), SQLITE_OK)
        let migrating = try await database.semanticCoverage()
        XCTAssertEqual(migrating.pendingIndexVectors, 1)
        let livePending = try await database.liveSemanticCoverage()
        XCTAssertEqual(livePending.pendingIndexVectors, 1)
        let pending = try await database.vectorScores(query: query, limit: 10, scope: nil)
        XCTAssertEqual(pending.map(\.frameID), [a.frameID])
        while try await database.advanceVectorIndex() {}
        let migrated = try await database.semanticCoverage()
        XCTAssertEqual(migrated.pendingIndexVectors, 0)
        let liveDone = try await database.liveSemanticCoverage()
        XCTAssertEqual(liveDone.pendingIndexVectors, 0)
        func estimate(_ coverage: SemanticCoverage) -> SmarterSearchStorageEstimate {
            SmarterSearchStorageEstimate(coverage: coverage, missingModelBytes: 0, freeBytes: 0, rerankerReady: true)
        }
        XCTAssertEqual(estimate(migrating).additionalBytes - estimate(migrated).additionalBytes, 1536)
        XCTAssertEqual(estimate(migrating).monthlySearchBytes, estimate(migrated).monthlySearchBytes)
        _ = try await store([(b, vector)], model: name)
        let both = try await database.vectorScores(query: query, limit: 10, scope: nil)
        XCTAssertEqual(Set(both.map(\.frameID)), [a.frameID, b.frameID])
        let scoped = try await database.vectorScores(query: query, limit: 1, scope: [b.frameID])
        XCTAssertEqual(scoped.map(\.frameID), [b.frameID])
        try EmbeddingQueries.requeue(db: db, docID: a.docID)
        XCTAssertEqual(try scalar(db, "SELECT count(*) FROM vec2_text"), 1)
        try await database.deleteAllFrameEmbeddings(kind: nil)
        XCTAssertEqual(try scalar(db, "SELECT count(*) FROM vec2_text"), 0)
        XCTAssertEqual(try scalar(db, "SELECT count(*) FROM vec2_member"), 0)
    }
}

extension FrameEmbeddingTests {
    func testVec1TrainsOnDiskReopensAndRemovesIndexedRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("test.db").path
        let store = DatabaseManager(databasePath: file)
        try await store.initialize()
        let connection = await store.getConnection()
        let db = try XCTUnwrap(connection)
        // Exercise the shipped 256-bucket configuration and actual SQLite triggers.
        // Use a disposable, vector-only fixture instead of creating 25,600 videos.
        try Vec1Store.execute(db, "PRAGMA foreign_keys=OFF; BEGIN")
        let name = SemanticSearchSettings.modelIdentifier(for: .image)
        var stmt: OpaquePointer?
        let sql = "INSERT INTO frame_embedding VALUES(?1,1,0,?1,'\(name)',0,?2)"
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
        var seed: UInt32 = 123456
        var query = [Float]()
        for i in 1...25600 {
            let vector = (0..<256).map { _ -> Float16 in
                seed = seed &* 1664525 &+ 1013904223
                return Float16(Float(Int32(bitPattern: seed)) / 2147483648)
            }
            if i == 100 { query = vector.map(Float.init) }
            sqlite3_bind_int(stmt, 1, Int32(i))
            let rc = vector.withUnsafeBytes { data in
                sqlite3_bind_blob(stmt, 2, data.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                return sqlite3_step(stmt)
            }
            guard rc == SQLITE_DONE else { return XCTFail(String(cString: sqlite3_errmsg(db))) }
            sqlite3_reset(stmt)
        }
        sqlite3_finalize(stmt)
        try Vec1Store.execute(db, "COMMIT; PRAGMA foreign_keys=ON")
        let before = try await store.vectorScores(query: query, limit: 5, scope: nil)
        XCTAssertTrue(before.contains { $0.frameID == 100 })
        _ = try await store.advanceVectorIndex()
        let after = try await store.vectorScores(query: query, limit: 5, scope: nil)
        XCTAssertTrue(after.contains { $0.frameID == 100 })
        XCTAssertEqual(try scalar(db, "SELECT trained FROM vec2_progress WHERE kind=1"), 1)
        XCTAssertEqual(try scalar(db, "SELECT count(*) FROM vec2_image_base WHERE typeof(vector)='integer' AND vector BETWEEN 0 AND 255"), 25600)
        XCTAssertGreaterThan(try scalar(db, "SELECT count(DISTINCT vector) FROM vec2_image_base"), 1)
        try await store.close()
        let reopened = DatabaseManager(databasePath: file)
        try await reopened.initialize()
        let matches = try await reopened.vectorScores(query: query, limit: 5, scope: nil)
        XCTAssertEqual(matches.max { $0.cosine < $1.cosine }?.frameID, 100)
        let writer = await reopened.getConnection()
        try Vec1Store.execute(try XCTUnwrap(writer), "DELETE FROM frame_embedding WHERE frameId=100")
        let remaining = try await reopened.vectorScores(query: query, limit: 5, scope: nil)
        XCTAssertFalse(remaining.contains { $0.frameID == 100 })
        XCTAssertFalse(remaining.isEmpty)
        let handle = try XCTUnwrap(writer)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_image WHERE rowid=100"), 0)
        try Vec1Store.execute(handle, """
            PRAGMA foreign_keys=OFF;
            INSERT INTO frame_embedding SELECT 30000,kind,state,30000,model,0,vector
                FROM frame_embedding WHERE frameId=101;
            PRAGMA foreign_keys=ON;
            """)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_image WHERE rowid=30000"), 1)
        try await reopened.deleteAllFrameEmbeddings(kind: .image)
        XCTAssertEqual(try scalar(handle, "SELECT trained FROM vec2_progress WHERE kind=1"), 0)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_image"), 0)
        try await reopened.close()
    }
}

extension FrameEmbeddingTests {
    func testRetirePartialLegacyIndexesOnlyAfterVerifiedTransfer() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("legacy.db").path
        let store = DatabaseManager(databasePath: file)
        try await store.initialize()
        let connection = await store.getConnection()
        let db = try XCTUnwrap(connection)
        try Vec1Store.execute(db, """
            PRAGMA foreign_keys=OFF;
            CREATE TABLE vec1_progress(kind INTEGER PRIMARY KEY,cursor INTEGER);
            CREATE TABLE vec1_member(kind INTEGER,frameId INTEGER,PRIMARY KEY(kind,frameId));
            CREATE TRIGGER vec1_delete AFTER DELETE ON frame_embedding BEGIN
                DELETE FROM vec1_member WHERE kind=OLD.kind AND frameId=OLD.frameId;
            END;
            """)
        for kind in EmbeddingKind.allCases {
            let k = kind.rawValue
            let model = SemanticSearchSettings.modelIdentifier(for: kind)
            let table = kind == .text ? "vec1_text" : "vec1_image"
            try Vec1Store.execute(db, """
                DROP TRIGGER vec2_\(kind == .text ? "text" : "image")_insert;
                CREATE VIRTUAL TABLE \(table) USING vec1(vector);
                INSERT INTO frame_embedding VALUES
                    (1,\(k),0,1,'\(model)',0,CAST(x'003C'||zeroblob(510) AS BLOB)),
                    (2,\(k),0,2,'\(model)',0,CAST(x'003C'||zeroblob(510) AS BLOB));
                INSERT INTO \(table)(rowid,vector) SELECT frameId,retrace_f32(vector)
                    FROM frame_embedding WHERE kind=\(k) AND frameId=1;
                INSERT INTO vec1_member VALUES(\(k),1);
                INSERT INTO vec1_progress VALUES(\(k),1);
                CREATE TRIGGER \(table)_remove AFTER DELETE ON vec1_member WHEN OLD.kind=\(k) BEGIN
                    DELETE FROM \(table) WHERE rowid=OLD.frameId;
                END;
                """)
        }
        try Vec1Store.execute(db, "DELETE FROM vec2_progress")
        try await store.close()

        let upgrade = DatabaseManager(databasePath: file)
        try await upgrade.initialize()
        let second = await upgrade.getConnection()
        let writer = try XCTUnwrap(second)
        try Vec1Store.execute(writer, "DROP TRIGGER vec2_text_add")
        XCTAssertThrowsError(try Vec1Store.advance(writer, whileAllowed: { true }))
        XCTAssertEqual(try scalar(writer, "SELECT count(*) FROM vec2_member"), 0)
        XCTAssertEqual(try scalar(writer, "SELECT length(vector) FROM vec1_text_base"), 1024)
        try await upgrade.close()

        let retry = DatabaseManager(databasePath: file)
        try await retry.initialize()
        let third = await retry.getConnection()
        let handle = try XCTUnwrap(third)
        // Older installations can still have both kinds indexed under a previous model.
        try Vec1Store.execute(handle, """
            PRAGMA foreign_keys=OFF;
            INSERT INTO frame_embedding SELECT 3,kind,state,3,'obsolete',0,vector
                FROM frame_embedding WHERE frameId=1;
            INSERT INTO vec1_text(rowid,vector) SELECT 3,vector FROM vec1_text_base WHERE id=1;
            INSERT INTO vec1_image(rowid,vector) SELECT 3,vector FROM vec1_image_base WHERE id=1;
            INSERT INTO vec1_member VALUES(0,3),(1,3);
            PRAGMA foreign_keys=ON;
            """)
        for _ in 0..<2 { _ = try await retry.advanceVectorIndex() }
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_member"), 4)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec1_image"), 2)
        // An unmatched old id must prevent retirement even when new counts agree.
        try Vec1Store.execute(handle, """
            INSERT INTO vec1_text(rowid,vector) SELECT 99,vector FROM vec1_text_base WHERE id=1
            """)
        XCTAssertThrowsError(try Vec1Store.advance(handle, whileAllowed: { true }))
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec1_text"), 3)
        try Vec1Store.execute(handle, "DELETE FROM vec1_text WHERE rowid=99")
        // A damaged old-model source or an untransferred current vector still blocks retirement.
        for change in [
            "UPDATE frame_embedding SET vector=zeroblob(512) WHERE frameId=3 AND kind=0",
            "DELETE FROM vec2_member WHERE frameId=1 AND kind=0"
        ] {
            try Vec1Store.execute(handle, "SAVEPOINT damage; \(change)")
            XCTAssertThrowsError(try Vec1Store.advance(handle, whileAllowed: { true }))
            try Vec1Store.execute(handle, "ROLLBACK TO damage; RELEASE damage")
        }
        XCTAssertThrowsError(try Vec1Store.advance(handle, whileAllowed: { false })) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(try scalar(handle, "SELECT sum(legacyChecked) FROM vec2_progress"), 0)
        for _ in 0..<2 { _ = try await retry.advanceVectorIndex() }
        XCTAssertThrowsError(try Vec1Store.advance(handle, whileAllowed: { false }))
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec1_text"), 2)
        _ = try await retry.advanceVectorIndex()
        try await retry.close()

        let finish = DatabaseManager(databasePath: file)
        try await finish.initialize()
        _ = try await finish.advanceVectorIndex()
        let pending = try await finish.hasPendingVectorWork()
        XCTAssertFalse(pending)
        let fourth = await finish.getConnection()
        let finalDB = try XCTUnwrap(fourth)
        XCTAssertEqual(try scalar(finalDB, "SELECT count(*) FROM sqlite_master WHERE name GLOB 'vec1_*'"), 0)
        XCTAssertEqual(try scalar(finalDB, "SELECT count(*) FROM frame_embedding WHERE length(vector)=512"), 6)
        XCTAssertEqual(try scalar(finalDB, "SELECT count(*) FROM vec2_image_base WHERE typeof(vector)='integer'"), 2)
        try Vec1Store.execute(finalDB, "DELETE FROM frame_embedding WHERE frameId=1")
        XCTAssertEqual(try scalar(finalDB, "SELECT count(*) FROM vec2_member"), 2)
        try await finish.close()
    }

    func testUpgradeRollsBackInterruptedPageAndResumesAcrossLaunchesWithLiveChanges() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("upgrade.db").path
        let old = DatabaseManager(databasePath: file)
        try await old.initialize()
        let first = await old.getConnection()
        let db = try XCTUnwrap(first)
        let name = SemanticSearchSettings.modelIdentifier(for: .text)
        // Populate the real canonical table as it was before the derived index existed.
        try Vec1Store.execute(db, """
            DROP TRIGGER vec2_text_insert;
            DELETE FROM vec2_progress;
            PRAGMA foreign_keys=OFF;
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<1028)
            INSERT INTO frame_embedding
                SELECT n,0,0,n,'\(name)',0,CAST(x'003C'||zeroblob(510) AS BLOB) FROM ids;
            UPDATE frame_embedding SET state=2,vector=x'' WHERE frameId=1027;
            UPDATE frame_embedding SET model='obsolete' WHERE frameId=1028;
            """)
        try await old.close()

        let upgraded = DatabaseManager(databasePath: file)
        try await upgraded.initialize()
        let second = await upgraded.getConnection()
        let writer = try XCTUnwrap(second)
        XCTAssertEqual(try scalar(writer, "SELECT COUNT(*) FROM vec2_member"), 0)
        do {
            _ = try Vec1Store.advance(writer, whileAllowed: { false })
            XCTFail("A pause before the checkpoint should roll back the entire page")
        } catch is CancellationError {}
        XCTAssertEqual(try scalar(writer, "SELECT COUNT(*) FROM vec2_text"), 0)
        XCTAssertEqual(try scalar(writer, "SELECT cursor FROM vec2_progress WHERE kind=0"), 0)
        _ = try await upgraded.advanceVectorIndex()
        XCTAssertEqual(try scalar(writer, "SELECT cursor FROM vec2_progress WHERE kind=0"), 1024)
        try Vec1Store.execute(writer, """
            DELETE FROM frame_embedding WHERE frameId IN (4,1025);
            UPDATE frame_embedding SET updatedAt=1 WHERE frameId=1026;
            PRAGMA foreign_keys=OFF;
            INSERT INTO frame_embedding SELECT 1029,0,0,1029,model,0,vector FROM frame_embedding WHERE frameId=1;
            """)
        try await upgraded.close()

        let resumed = DatabaseManager(databasePath: file)
        try await resumed.initialize()
        let third = await resumed.getConnection()
        let handle = try XCTUnwrap(third)
        XCTAssertEqual(try scalar(handle, "SELECT cursor FROM vec2_progress WHERE kind=0"), 1024)
        _ = try await resumed.advanceVectorIndex()
        let pending = try await resumed.hasPendingVectorWork()
        XCTAssertFalse(pending)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_text_base WHERE typeof(vector)='integer'"), 1025)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_text WHERE length(vector)=1024"), 1025)
        XCTAssertEqual(try scalar(handle, "SELECT members FROM vec2_progress WHERE kind=0"), 1025)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM vec2_text WHERE rowid IN (4,1025,1027,1028)"), 0)
        XCTAssertEqual(try scalar(handle, "SELECT count(*) FROM frame_embedding"), 1027)
        try await resumed.close()
    }
}
