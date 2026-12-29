import Foundation
import SQLCipher
import Shared

/// SQL for the `frame_embedding` table (semantic search vectors).
///
/// Every frame the indexer has looked at gets a row per kind, so a kind's resume points are simply its lowest and
/// highest docid. A row is a vector, a marker that the frame has nothing to embed, or a marker that it should be
/// tried again later (`FrameEmbeddingRecord.State`); readers of vectors only see the first.
/// Owner: DATABASE agent
enum EmbeddingQueries {
    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: - Sources

    /// Changes whenever a frame is processed again or its video is rewritten, so a screenshot read before the
    /// change can be told from one read after it.
    private static let revisionSQL = """
        (COALESCE(f.processedAt, 0) || ':' || COALESCE(f.rewrittenAt, 0) || ':'
            || COALESCE(f.processingStatus, 0) || ':' || COALESCE(f.rewritePurpose, ''))
        """

    private static let sourceColumnsSQL = """
        ds.frameId,
        ds.docid,
        f.createdAt,
        s.windowName,
        sc.c0,
        v.path,
        f.videoFrameIndex,
        v.frameRate,
        f.processingStatus,
        f.rewritePurpose,
        v.processingState,
        \(revisionSQL)
        """

    /// True for `ds` when it is its frame's current document. A database from before V15 can hold more than one
    /// document for a frame; the one with the highest id is the one keyword search reads, and the others are
    /// leftovers whose text must not be embedded.
    private static let isLatestDocumentSQL = """
        NOT EXISTS (
            SELECT 1 FROM doc_segment newer WHERE newer.frameId = ds.frameId AND newer.docid > ds.docid
        )
        AND COALESCE(f.rewritePurpose, '') != 'deletion'
        AND NOT EXISTS (SELECT 1 FROM segment_tag st JOIN tag t ON t.id=st.tagId
            WHERE st.segmentId=f.segmentId AND t.name='hidden')
        """

    private static let sourceJoinsSQL = """
        JOIN searchRanking_content sc ON sc.id = ds.docid
        JOIN frame f ON f.id = ds.frameId
        LEFT JOIN segment s ON s.id = f.segmentId
        LEFT JOIN video v ON v.id = f.videoId
        """

    static func sources(
        db: OpaquePointer,
        afterDocID docID: Int64,
        limit: Int
    ) throws -> [FrameEmbeddingSource] {
        try sources(db: db, comparison: ">", order: "ASC", docID: docID, limit: limit)
    }

    static func sources(
        db: OpaquePointer,
        beforeDocID docID: Int64,
        limit: Int
    ) throws -> [FrameEmbeddingSource] {
        try sources(db: db, comparison: "<", order: "DESC", docID: docID, limit: limit)
    }

    private static func sources(
        db: OpaquePointer,
        comparison: String,
        order: String,
        docID: Int64,
        limit: Int
    ) throws -> [FrameEmbeddingSource] {
        let sql = """
            SELECT \(sourceColumnsSQL), NULL
            FROM doc_segment ds
            \(sourceJoinsSQL)
            WHERE ds.docid \(comparison) ? AND ds.frameId IS NOT NULL
            AND \(isLatestDocumentSQL)
            ORDER BY ds.docid \(order)
            LIMIT ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, docID)
        sqlite3_bind_int64(statement, 2, Int64(limit))
        return readSources(statement)
    }

    static func missingSources(db: OpaquePointer, kind: EmbeddingKind, model: String, limit: Int) throws -> [FrameEmbeddingSource] {
        let sql = """
            SELECT \(sourceColumnsSQL), NULL FROM doc_segment ds \(sourceJoinsSQL)
            WHERE \(isLatestDocumentSQL) AND NOT EXISTS
              (SELECT 1 FROM frame_embedding e WHERE e.frameId=f.id AND e.kind=?1 AND e.model=?2)
              AND ds.docid>(SELECT MIN(docid) FROM frame_embedding WHERE kind=?1 AND model=?2)
              AND ds.docid<(SELECT MAX(docid) FROM frame_embedding WHERE kind=?1 AND model=?2)
            ORDER BY ds.docid DESC LIMIT ?3
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, Int64(kind.rawValue))
        sqlite3_bind_text(statement, 2, model, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 3, Int64(max(1, limit)))
        return readSources(statement)
    }

    /// Frames whose `kind` row says "try again later", newest first, as they are now.
    static func retrySources(
        db: OpaquePointer,
        kind: EmbeddingKind,
        model: String,
        beforeFrameID: Int64?,
        limit: Int
    ) throws -> [FrameEmbeddingSource] {
        let sql = """
            SELECT \(sourceColumnsSQL), e.updatedAt
            FROM frame_embedding e
            JOIN doc_segment ds ON ds.frameId = e.frameId AND ds.docid = e.docid
            \(sourceJoinsSQL)
            WHERE e.kind = ? AND e.state = 2 AND e.model = ? AND e.frameId < ?
            ORDER BY e.frameId DESC
            LIMIT ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, Int64(kind.rawValue))
        sqlite3_bind_text(statement, 2, model, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 3, beforeFrameID ?? Int64.max)
        sqlite3_bind_int64(statement, 4, Int64(limit))
        return readSources(statement)
    }

    private static func readSources(_ statement: OpaquePointer?) -> [FrameEmbeddingSource] {
        var results: [FrameEmbeddingSource] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let videoPath = sqlite3_column_text(statement, 5).map { String(cString: $0) }
            let rewritePurpose = sqlite3_column_text(statement, 9).map { String(cString: $0) }
            let videoFinalized = sqlite3_column_type(statement, 10) != SQLITE_NULL
                && sqlite3_column_int64(statement, 10) == 0
            results.append(
                FrameEmbeddingSource(
                    frameID: sqlite3_column_int64(statement, 0),
                    docID: sqlite3_column_int64(statement, 1),
                    createdAt: Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 2)) / 1000),
                    windowName: sqlite3_column_text(statement, 3).map { String(cString: $0) },
                    text: sqlite3_column_text(statement, 4).map { String(cString: $0) } ?? "",
                    videoPath: videoPath,
                    frameIndex: Int(sqlite3_column_int64(statement, 6)),
                    videoFrameRate: sqlite3_column_type(statement, 7) != SQLITE_NULL
                        ? sqlite3_column_double(statement, 7)
                        : nil,
                    imageState: imageState(
                        processingStatus: Int(sqlite3_column_int64(statement, 8)),
                        rewritePurpose: rewritePurpose,
                        hasVideo: videoPath != nil,
                        videoFinalized: videoFinalized
                    ),
                    isMarkedForDeletion: rewritePurpose == "deletion",
                    revision: sqlite3_column_text(statement, 11).map { String(cString: $0) } ?? "",
                    retryingSince: sqlite3_column_type(statement, 12) != SQLITE_NULL
                        ? Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 12)) / 1000)
                        : nil
                )
            )
        }
        return results
    }

    /// Whether a frame's pixels are final. A screenshot is embedded only once OCR has finished and any
    /// redaction has been burned into the video, so a vector can never describe pixels the user had removed.
    /// (processingStatus: 2 completed, 3 failed, 5/6 redaction rewrite pending, 7 rewrite completed, 8 rewrite failed.)
    ///
    /// A failed rewrite counts as pending, not as final: the processing queue retries it, and a retry that
    /// succeeds does not replace the frame's document, so nothing else would bring the frame back.
    static func imageState(
        processingStatus: Int,
        rewritePurpose: String?,
        hasVideo: Bool,
        videoFinalized: Bool
    ) -> FrameEmbeddingSource.ImageState {
        if processingStatus == 3 || rewritePurpose == "deletion" {
            return .unavailable
        }
        if processingStatus == 8 { return .pending }
        guard hasVideo, videoFinalized else { return .pending }
        if processingStatus == 7 { return .ready }
        if processingStatus == 2 { return rewritePurpose == nil ? .ready : .pending }
        return .pending
    }

    /// Of these frames, the ones whose pixels are final (`imageState` is `.ready`): the only screenshots anything
    /// may look at. The rest are still being encoded, processed or redacted, or will never be readable.
    static func framesWithFinalImage(db: OpaquePointer, among frameIDs: [Int64]) throws -> Set<Int64> {
        Set(try finalImageRevisions(db: db, among: frameIDs).keys)
    }

    /// For each of these frames whose pixels are final, a value that changes whenever the frame is processed
    /// again or its video is rewritten. A frame read while its value stays the same was read from final pixels.
    static func finalImageRevisions(db: OpaquePointer, among frameIDs: [Int64]) throws -> [Int64: String] {
        guard !frameIDs.isEmpty else { return [:] }
        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ", ")
        let sql = """
            SELECT f.id, f.processingStatus, f.rewritePurpose, v.path, v.processingState, \(revisionSQL)
            FROM frame f
            LEFT JOIN video v ON v.id = f.videoId
            WHERE f.id IN (\(placeholders));
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        for (offset, frameID) in frameIDs.enumerated() {
            sqlite3_bind_int64(statement, Int32(offset + 1), frameID)
        }
        var ready: [Int64: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let state = imageState(
                processingStatus: Int(sqlite3_column_int64(statement, 1)),
                rewritePurpose: sqlite3_column_text(statement, 2).map { String(cString: $0) },
                hasVideo: sqlite3_column_type(statement, 3) != SQLITE_NULL,
                videoFinalized: sqlite3_column_type(statement, 4) != SQLITE_NULL
                    && sqlite3_column_int64(statement, 4) == 0
            )
            if state == .ready {
                ready[sqlite3_column_int64(statement, 0)] = sqlite3_column_text(statement, 5).map { String(cString: $0) } ?? ""
            }
        }
        return ready
    }

    static func latestIndexedDocID(db: OpaquePointer) throws -> Int64? {
        try singleInt64(
            db: db,
            sql: "SELECT docid FROM doc_segment WHERE frameId IS NOT NULL ORDER BY docid DESC LIMIT 1;"
        )
    }

    static func indexedDocumentCount(db: OpaquePointer) throws -> Int {
        // Frames, not documents: a frame with a leftover document (see `isLatestDocumentSQL`) counts once.
        Int(try singleInt64(db: db, sql: "SELECT COUNT(DISTINCT frameId) FROM doc_segment WHERE frameId IS NOT NULL;") ?? 0)
    }

    // MARK: - Embeddings

    static func docIDBounds(
        db: OpaquePointer,
        kind: EmbeddingKind,
        model: String
    ) throws -> (min: Int64, max: Int64)? {
        // Two walks of the (kind, model, docid) index rather than one MIN/MAX scan.
        guard let lowest = try singleInt64(
            db: db,
            sql: "SELECT docid FROM frame_embedding WHERE kind = ? AND model = ? ORDER BY docid ASC LIMIT 1;",
            kind: kind,
            text: model
        ), let highest = try singleInt64(
            db: db,
            sql: "SELECT docid FROM frame_embedding WHERE kind = ? AND model = ? ORDER BY docid DESC LIMIT 1;",
            kind: kind,
            text: model
        ) else {
            return nil
        }
        return (lowest, highest)
    }

    /// Writes each record whose source is unchanged since it was read, and returns the ones written.
    ///
    /// "Unchanged" is checked in the same statement as the write. A vector, and a note that there is nothing to
    /// embed, need the frame to still have the same document with the same text (a document's id alone is not
    /// enough: SQLite can give a replacement the id of the document it replaced). A vector also needs the frame
    /// not to be marked for deletion and, for a screenshot, the same revision as when its pixels were read.
    /// "Try again later" says nothing about the frame's content, so it only needs the frame and its document
    /// to exist: it is what gets written when one of the others was refused.
    ///
    /// A row that is already in the state being written keeps its `updatedAt`, so "retry later" remembers when
    /// the frame was first found not ready.
    static func store(
        db: OpaquePointer,
        records: [FrameEmbeddingRecord],
        sources: [FrameEmbeddingSource],
        model: String,
        now: Date = Date()
    ) throws -> [FrameEmbeddingRecord] {
        guard !records.isEmpty else { return [] }
        let sourceOfFrame = Dictionary(sources.map { ($0.frameID, $0) }, uniquingKeysWith: { first, _ in first })

        // ?1 frame, ?2 kind, ?3 state, ?4 docid, ?5 model, ?6 now, ?7 vector, ?8 source text, ?9 source revision
        let sql = """
            INSERT INTO frame_embedding (frameId, kind, state, docid, model, updatedAt, vector)
            SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7
            WHERE EXISTS (
                SELECT 1
                FROM doc_segment ds
                JOIN searchRanking_content sc ON sc.id = ds.docid
                JOIN frame f ON f.id = ds.frameId
                WHERE ds.frameId = ?1 AND ds.docid = ?4
                AND \(isLatestDocumentSQL)
                AND (?3 = 2 OR COALESCE(sc.c0, '') = ?8)
                AND (
                    ?3 != 0
                    OR (
                        (f.rewritePurpose IS NULL OR f.rewritePurpose != 'deletion')
                        AND (?2 != 1 OR \(revisionSQL) = ?9)
                    )
                )
            )
            ON CONFLICT (frameId, kind) DO UPDATE SET
                updatedAt = CASE
                    WHEN frame_embedding.state = excluded.state AND frame_embedding.state != 0
                        AND frame_embedding.docid = excluded.docid AND frame_embedding.model = excluded.model
                    THEN frame_embedding.updatedAt
                    ELSE excluded.updatedAt
                END,
                state = excluded.state,
                docid = excluded.docid,
                model = excluded.model,
                vector = excluded.vector;
            """
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        var stored: [FrameEmbeddingRecord] = []
        try exec(db: db, sql: "SAVEPOINT frame_embedding_store;")
        do {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
            }
            for record in records {
                guard let source = sourceOfFrame[record.frameID], source.docID == record.docID else { continue }
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_int64(statement, 1, record.frameID)
                sqlite3_bind_int64(statement, 2, Int64(record.kind.rawValue))
                sqlite3_bind_int64(statement, 3, Int64(record.state.rawValue))
                sqlite3_bind_int64(statement, 4, record.docID)
                sqlite3_bind_text(statement, 5, model, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(statement, 6, nowMs)
                if record.vector.isEmpty {
                    sqlite3_bind_zeroblob(statement, 7, 0)
                } else {
                    _ = record.vector.withUnsafeBytes { bytes in
                        sqlite3_bind_blob(statement, 7, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
                    }
                }
                sqlite3_bind_text(statement, 8, source.text, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 9, source.revision, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
                }
                if sqlite3_changes(db) > 0 {
                    stored.append(record)
                }
            }
            let images = stored.filter { $0.kind == .image && $0.state == .vector && !$0.vector.isEmpty }.count
            if images > 0 {
                let minute = Int(nowMs / 60000)
                try addImageSaves(db: db, minute: minute, count: images)
                try exec(db: db, sql: "DELETE FROM image_embedding_activity WHERE minute < \(minute - 29)")
            }
            try exec(db: db, sql: "RELEASE frame_embedding_store;")
        } catch {
            try? exec(db: db, sql: "ROLLBACK TO frame_embedding_store; RELEASE frame_embedding_store;")
            throw error
        }
        return stored
    }

    /// Keep counts with the vector transaction, independent of monitor visibility and later deletions.
    /// On upgrade, defer reading pre-existing vectors until the chart actually needs those minutes.
    static func ensureImageActivity(db: OpaquePointer, now: Date = Date()) throws {
        let start = Int64(now.timeIntervalSince1970 * 1000)
        try exec(db: db, sql: """
            CREATE TABLE IF NOT EXISTS image_embedding_activity(
                minute INTEGER PRIMARY KEY, saved INTEGER NOT NULL, legacyBeforeMs INTEGER
            );
            INSERT INTO image_embedding_activity(minute, saved, legacyBeforeMs)
            SELECT \(start / 60000), 0, \(start)
            WHERE NOT EXISTS(SELECT 1 FROM image_embedding_activity)
              AND EXISTS(SELECT 1 FROM frame_embedding WHERE kind=1);
            """)
    }

    private static func addImageSaves(db: OpaquePointer, minute: Int, count: Int) throws {
        try exec(db: db, sql: """
            INSERT INTO image_embedding_activity(minute, saved) VALUES(\(minute), \(count))
            ON CONFLICT(minute) DO UPDATE SET saved = saved + excluded.saved;
            """)
    }

    static func activityRows(db: OpaquePointer, sql: String) throws -> [Int: Int] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        var counts: [Int: Int] = [:]
        while try SQLiteReadStep.next(statement) == SQLITE_ROW {
            counts[Int(sqlite3_column_int64(statement, 0))] = Int(sqlite3_column_int64(statement, 1))
        }
        return counts
    }

    static func mergeLegacyActivity(db: OpaquePointer, before: Int, counts: [Int: Int]) throws {
        try exec(db: db, sql: "SAVEPOINT image_activity_seed")
        do {
            // A second reader or a new batch may already have consumed or expired this marker.
            try exec(db: db, sql: "UPDATE image_embedding_activity SET legacyBeforeMs=NULL WHERE legacyBeforeMs=\(before)")
            if sqlite3_changes(db) > 0 {
                for (minute, count) in counts {
                    try addImageSaves(db: db, minute: minute, count: count)
                }
            }
            try exec(db: db, sql: "RELEASE image_activity_seed")
        } catch {
            try? exec(db: db, sql: "ROLLBACK TO image_activity_seed; RELEASE image_activity_seed")
            throw error
        }
    }

    static func framesWithEmbedding(
        db: OpaquePointer,
        kind: EmbeddingKind,
        model: String,
        among frameIDs: [Int64]
    ) throws -> Set<Int64> {
        var found = Set<Int64>()
        // In pieces, to stay well under SQLite's bound-parameter limit.
        var start = 0
        while start < frameIDs.count {
            let chunk = Array(frameIDs[start..<min(start + 500, frameIDs.count)])
            start += chunk.count
            let placeholders = chunk.map { _ in "?" }.joined(separator: ", ")
            let sql = """
                SELECT frameId FROM frame_embedding
                WHERE +kind = ? AND model = ? AND state = 0 AND frameId IN (\(placeholders));
                """
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_bind_int64(statement, 1, Int64(kind.rawValue))
            sqlite3_bind_text(statement, 2, model, -1, SQLITE_TRANSIENT)
            for (offset, frameID) in chunk.enumerated() {
                sqlite3_bind_int64(statement, Int32(offset + 3), frameID)
            }
            while sqlite3_step(statement) == SQLITE_ROW {
                found.insert(sqlite3_column_int64(statement, 0))
            }
        }
        return found
    }

    /// One page of a kind's vectors, in frame order.
    ///
    /// The unary plus keeps SQLite from answering this through the (kind, model, docid) index, which would
    /// collect and sort every row of the kind for each page. Walking the primary key from `frameId` on is what
    /// makes reading N vectors a page at a time take time proportional to N.
    static let vectorPageSQL = """
        SELECT frameId, docid, vector
        FROM frame_embedding
        WHERE frameId > ? AND +kind = ? AND +model = ? AND state = 0
        ORDER BY frameId ASC
        LIMIT ?;
        """

    static func embeddings(
        db: OpaquePointer,
        kind: EmbeddingKind,
        model: String,
        afterFrameID frameID: Int64,
        limit: Int
    ) throws -> [FrameEmbeddingRecord] {
        let sql = vectorPageSQL
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, frameID)
        sqlite3_bind_int64(statement, 2, Int64(kind.rawValue))
        sqlite3_bind_text(statement, 3, model, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 4, Int64(limit))

        var results: [FrameEmbeddingRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let byteCount = Int(sqlite3_column_bytes(statement, 2))
            guard byteCount > 0, let bytes = sqlite3_column_blob(statement, 2) else { continue }
            results.append(
                FrameEmbeddingRecord(
                    frameID: sqlite3_column_int64(statement, 0),
                    kind: kind,
                    docID: sqlite3_column_int64(statement, 1),
                    vector: Data(bytes: bytes, count: byteCount)
                )
            )
        }
        return results
    }

    /// Frames dealt with (a vector, or nothing to embed). Both counts are answered from indexes alone.
    static func count(db: OpaquePointer, kind: EmbeddingKind, model: String) throws -> Int {
        let all = try singleInt64(
            db: db,
            sql: "SELECT COUNT(*) FROM frame_embedding WHERE kind = ? AND model = ?;",
            kind: kind,
            text: model
        ) ?? 0
        let waiting = try singleInt64(
            db: db,
            sql: "SELECT COUNT(*) FROM frame_embedding WHERE kind = ? AND state = 2;",
            kind: kind
        ) ?? 0
        return Int(max(0, all - waiting))
    }

    /// Marks the vectors made from document `docID` as out of date: its text was changed in place, which no
    /// trigger sees. The vectors are emptied at once and the frame is embedded again by the indexer's retry pass.
    static func requeue(db: OpaquePointer, docID: Int64, now: Date = Date()) throws {
        let sql = """
            UPDATE frame_embedding
            SET state = 2, vector = zeroblob(0), updatedAt = ?
            WHERE frameId IN (SELECT frameId FROM doc_segment WHERE docid = ? AND frameId IS NOT NULL);
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, Int64(now.timeIntervalSince1970 * 1000))
        sqlite3_bind_int64(statement, 2, docID)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    static func delete(db: OpaquePointer, kind: EmbeddingKind, exceptModel model: String) throws -> Int {
        let sql = "DELETE FROM frame_embedding WHERE kind = ? AND model != ?;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, Int64(kind.rawValue))
        sqlite3_bind_text(statement, 2, model, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    static func deleteAll(db: OpaquePointer, kind: EmbeddingKind?) throws {
        if let kind {
            try exec(db: db, sql: "DELETE FROM frame_embedding WHERE kind = \(kind.rawValue);")
        } else {
            try exec(db: db, sql: "DELETE FROM frame_embedding;")
        }
    }

    // MARK: - Helpers

    fileprivate static func exec(db: OpaquePointer, sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.flatMap { String(cString: $0) } ?? "Unknown error"
            sqlite3_free(errorPointer)
            throw DatabaseError.queryFailed(query: sql, underlying: message)
        }
    }

    fileprivate static func singleInt64(
        db: OpaquePointer,
        sql: String,
        kind: EmbeddingKind? = nil,
        text: String? = nil
    ) throws -> Int64? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        var index: Int32 = 1
        if let kind {
            sqlite3_bind_int64(statement, index, Int64(kind.rawValue))
            index += 1
        }
        if let text {
            sqlite3_bind_text(statement, index, text, -1, SQLITE_TRANSIENT)
        }
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_int64(statement, 0)
    }
}

// MARK: - DatabaseManager conformance

extension DatabaseManager: EmbeddingStoreProtocol {
    private func embeddingConnection() throws -> OpaquePointer {
        guard let db = getConnection() else {
            throw DatabaseError.connectionFailed(underlying: "Database not initialized")
        }
        return db
    }

    /// Of these frames, the ones whose screenshot is final: encoded, OCR finished, any redaction burned in.
    public func framesWithFinalImage(among frameIDs: [Int64]) async throws -> Set<Int64> {
        try EmbeddingQueries.framesWithFinalImage(db: try embeddingConnection(), among: frameIDs)
    }

    /// A value that changes whenever this frame's pixels change, or nil while they are not final.
    public func finalImageRevision(ofFrame frameID: Int64) async throws -> String? {
        try EmbeddingQueries.finalImageRevisions(db: try embeddingConnection(), among: [frameID])[frameID]
    }

    public func embeddingSources(afterDocID docID: Int64, limit: Int) async throws -> [FrameEmbeddingSource] {
        try EmbeddingQueries.sources(db: try embeddingConnection(), afterDocID: docID, limit: limit)
    }

    public func embeddingSources(beforeDocID docID: Int64, limit: Int) async throws -> [FrameEmbeddingSource] {
        try EmbeddingQueries.sources(db: try embeddingConnection(), beforeDocID: docID, limit: limit)
    }

    public func embeddingSources(
        retryingKind kind: EmbeddingKind,
        model: String,
        beforeFrameID: Int64?,
        limit: Int
    ) async throws -> [FrameEmbeddingSource] {
        try EmbeddingQueries.retrySources(
            db: try embeddingConnection(),
            kind: kind,
            model: model,
            beforeFrameID: beforeFrameID,
            limit: limit
        )
    }

    public func embeddingDocIDBounds(
        kind: EmbeddingKind,
        model: String
    ) async throws -> (min: Int64, max: Int64)? {
        try EmbeddingQueries.docIDBounds(db: try embeddingConnection(), kind: kind, model: model)
    }

    public func latestIndexedDocID() async throws -> Int64? {
        try EmbeddingQueries.latestIndexedDocID(db: try embeddingConnection())
    }

    public func storeFrameEmbeddings(
        _ records: [FrameEmbeddingRecord],
        from sources: [FrameEmbeddingSource],
        model: String
    ) async throws -> [FrameEmbeddingRecord] {
        try EmbeddingQueries.store(db: try embeddingConnection(), records: records, sources: sources, model: model)
    }

    public func framesWithEmbedding(
        kind: EmbeddingKind,
        model: String,
        among frameIDs: [Int64]
    ) async throws -> Set<Int64> {
        try EmbeddingQueries.framesWithEmbedding(
            db: try embeddingConnection(),
            kind: kind,
            model: model,
            among: frameIDs
        )
    }

    public func frameEmbeddings(
        kind: EmbeddingKind,
        model: String,
        afterFrameID frameID: Int64,
        limit: Int
    ) async throws -> [FrameEmbeddingRecord] {
        try EmbeddingQueries.embeddings(
            db: try embeddingConnection(),
            kind: kind,
            model: model,
            afterFrameID: frameID,
            limit: limit
        )
    }

    public nonisolated func missingEmbeddingSources(kind: EmbeddingKind, model: String, limit: Int) async throws -> [FrameEmbeddingSource] {
        try await readConnectionPool.withConnection(operation: "smarter_search.reconcile") { connection in
            guard let db = connection.getConnection() else { throw DatabaseError.connectionFailed(underlying: "Read connection unavailable") }
            return try EmbeddingQueries.missingSources(db: db, kind: kind, model: model, limit: limit)
        }
    }

    /// The current calendar minute and the preceding 29, keyed by Unix minute.
    public func imageEmbeddingHistory(through minute: Int) async throws -> [Int: Int] {
        let first = minute - 29
        let window = "minute BETWEEN \(first) AND \(minute)"
        let marker = try EmbeddingQueries.activityRows(db: embeddingConnection(), sql:
            "SELECT minute, legacyBeforeMs FROM image_embedding_activity WHERE \(window) AND legacyBeforeMs IS NOT NULL")
        if let before = marker.values.first {
            let legacy = try await readConnectionPool.withConnection(operation: "smarter_search.image_history") { connection in
                guard let db = connection.getConnection() else {
                    throw DatabaseError.connectionFailed(underlying: "Read connection unavailable")
                }
                return try EmbeddingQueries.activityRows(db: db, sql: """
                    SELECT updatedAt / 60000, COUNT(*) FROM frame_embedding
                    WHERE kind=1 AND state=0 AND length(vector)>0
                      AND updatedAt >= \(first * 60000) AND updatedAt < \(before)
                    GROUP BY 1
                    """)
            }
            try EmbeddingQueries.mergeLegacyActivity(db: embeddingConnection(), before: before, counts: legacy)
        }
        return try EmbeddingQueries.activityRows(db: embeddingConnection(), sql:
            "SELECT minute, saved FROM image_embedding_activity WHERE \(window) AND saved>0")
    }

    public nonisolated func semanticCoverage() async throws -> SemanticCoverage {
        try await readConnectionPool.withConnection(operation: "smarter_search.coverage") { connection in
        guard let db = connection.getConnection() else {
            throw DatabaseError.connectionFailed(underlying: "Read connection unavailable")
        }
        let sql = """
            SELECT COUNT(*),
              SUM(CASE WHEN t.state=0 THEN 1 ELSE 0 END),
              SUM(CASE WHEN i.state=0 THEN 1 ELSE 0 END),
              SUM(CASE WHEN t.state=1 THEN 1 ELSE 0 END),
              SUM(CASE WHEN i.state=1 THEN 1 ELSE 0 END),
              SUM(CASE WHEN i.state=2 THEN 1 ELSE 0 END),
              SUM(CASE WHEN f.createdAt<=?3 THEN 1 ELSE 0 END),
              SUM(CASE WHEN f.createdAt<=?3 AND t.state=0 THEN 1 ELSE 0 END),
              SUM(CASE WHEN f.createdAt<=?3 AND i.state=0 THEN 1 ELSE 0 END),
              (SELECT members FROM vec1_progress WHERE kind=0 AND cursor>=0),
              (SELECT members FROM vec1_progress WHERE kind=1 AND cursor>=0)
            FROM doc_segment ds JOIN frame f ON f.id=ds.frameId
            LEFT JOIN frame_embedding t ON t.frameId=f.id AND t.docid=ds.docid AND t.kind=0 AND t.model=?1
            LEFT JOIN frame_embedding i ON i.frameId=f.id AND i.docid=ds.docid AND i.kind=1 AND i.model=?2
            WHERE NOT EXISTS (SELECT 1 FROM doc_segment newer WHERE newer.frameId=f.id AND newer.docid>ds.docid)
              AND COALESCE(f.rewritePurpose,'')!='deletion'
              AND NOT EXISTS (SELECT 1 FROM segment_tag st JOIN tag tag ON tag.id=st.tagId
                WHERE st.segmentId=f.segmentId AND tag.name='hidden')
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, SemanticSearchSettings.modelIdentifier(for: .text), -1, transient)
        sqlite3_bind_text(statement, 2, SemanticSearchSettings.modelIdentifier(for: .image), -1, transient)
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        let cutoff = (defaults.object(forKey: SmarterSearchSettings.historyCutoffKey) as? Date) ?? Date.distantFuture
        sqlite3_bind_double(statement, 3, cutoff.timeIntervalSince1970 * 1000)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        var pendingStatement: OpaquePointer?
        defer { sqlite3_finalize(pendingStatement) }
        let pendingSQL = """
            SELECT SUM(CASE WHEN NOT EXISTS (SELECT 1 FROM doc_segment d WHERE d.frameId=f.id) THEN 1 ELSE 0 END),
              SUM(CASE WHEN f.createdAt>=?1 AND f.createdAt<=?2 THEN 1 ELSE 0 END),
              MIN(CASE WHEN f.createdAt<=?2 THEN f.createdAt END)
            FROM frame f WHERE COALESCE(f.rewritePurpose,'')!='deletion' AND COALESCE(f.processingStatus,0)!=3
              AND NOT EXISTS (SELECT 1 FROM segment_tag st JOIN tag t ON t.id=st.tagId
                WHERE st.segmentId=f.segmentId AND t.name='hidden')
            """
        guard sqlite3_prepare_v2(db, pendingSQL, -1, &pendingStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: pendingSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let now = Date().timeIntervalSince1970 * 1000
        sqlite3_bind_double(pendingStatement, 1, now - 30 * 86_400_000)
        sqlite3_bind_double(pendingStatement, 2, now)
        guard sqlite3_step(pendingStatement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: pendingSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        var coverage = SemanticCoverage(total: Int(sqlite3_column_int64(statement, 0)),
            text: Int(sqlite3_column_int64(statement, 1)), images: Int(sqlite3_column_int64(statement, 2)),
            skippedText: Int(sqlite3_column_int64(statement, 3)), skippedImages: Int(sqlite3_column_int64(statement, 4)),
            pendingImages: Int(sqlite3_column_int64(statement, 5)), awaitingOCR: Int(sqlite3_column_int64(pendingStatement, 0)),
            historicalTotal: Int(sqlite3_column_int64(statement, 6)), historicalText: Int(sqlite3_column_int64(statement, 7)),
            historicalImages: Int(sqlite3_column_int64(statement, 8)),
            recentFrames: Int(sqlite3_column_int64(pendingStatement, 1)),
            observedDays: sqlite3_column_type(pendingStatement, 2) == SQLITE_NULL ? nil
                : min(30, max(0, (now - sqlite3_column_double(pendingStatement, 2)) / 86_400_000)))
        for (column, existing) in [(Int32(9), coverage.text), (Int32(10), coverage.images)]
            where sqlite3_column_type(statement, column) != SQLITE_NULL {
            coverage.pendingIndexVectors += max(0, existing - Int(sqlite3_column_int64(statement, column)))
        }
        return coverage
        }
    }

    public func hasStoredSemanticIndex() async throws -> Bool {
        try EmbeddingQueries.singleInt64(db: embeddingConnection(),
            sql: "SELECT EXISTS(SELECT 1 FROM frame_embedding)") == 1
    }

    public func frameEmbeddingCount(kind: EmbeddingKind, model: String) async throws -> Int {
        try EmbeddingQueries.count(db: try embeddingConnection(), kind: kind, model: model)
    }

    public func indexedDocumentCount() async throws -> Int {
        try EmbeddingQueries.indexedDocumentCount(db: try embeddingConnection())
    }

    public func deleteFrameEmbeddings(kind: EmbeddingKind, exceptModel model: String) async throws -> Int {
        try EmbeddingQueries.delete(db: try embeddingConnection(), kind: kind, exceptModel: model)
    }

    public func deleteAllFrameEmbeddings(kind: EmbeddingKind?) async throws {
        try Vec1Store.clear(try embeddingConnection(), kind: kind)
    }
}

// A connection-local journal keeps the first state of each changed frame. SQLite
// rolls it back with the write, including changes made by cascading triggers.
enum MonitorCoverage {
    static func version(_ db: OpaquePointer) throws -> Int64 {
        guard let version = try EmbeddingQueries.singleInt64(db: db, sql: "PRAGMA data_version") else {
            throw DatabaseConnectionError.notConnected
        }
        return version
    }

    static func clear(_ db: OpaquePointer) throws {
        try EmbeddingQueries.exec(db: db, sql: "DELETE FROM coverage_before; UPDATE coverage_size SET n=0")
    }

    static func overflowed(_ db: OpaquePointer) throws -> Bool {
        try EmbeddingQueries.singleInt64(db: db, sql: "SELECT n>=65536 FROM coverage_size") == 1
    }

    static let rows = """
        SELECT f.id AS frameId, f.createdAt AS stamp, d.docid AS document,
               t.state AS txt, i.state AS img, COALESCE(f.processingStatus,0)!=3 AS eligibleOCR
        FROM frame f
        LEFT JOIN doc_segment d ON d.frameId=f.id AND d.docid=(
            SELECT MAX(docid) FROM doc_segment WHERE frameId=f.id)
        LEFT JOIN frame_embedding t ON t.frameId=f.id AND t.kind=0 AND t.docid=d.docid
            AND t.model=(SELECT textModel FROM coverage_models)
        LEFT JOIN frame_embedding i ON i.frameId=f.id AND i.kind=1 AND i.docid=d.docid
            AND i.model=(SELECT imageModel FROM coverage_models)
        WHERE COALESCE(f.rewritePurpose,'')!='deletion'
          AND NOT EXISTS (SELECT 1 FROM segment_tag st JOIN tag tag ON tag.id=st.tagId
                          WHERE st.segmentId=f.segmentId AND tag.name='hidden')
        """

    private static func bindModels(_ statement: OpaquePointer?, startingAt index: Int32) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, index, SemanticSearchSettings.modelIdentifier(for: .text), -1, transient) == SQLITE_OK,
              sqlite3_bind_text(statement, index + 1, SemanticSearchSettings.modelIdentifier(for: .image), -1, transient) == SQLITE_OK else {
            throw DatabaseConnectionError.statementPreparationFailed(sql: "Coverage models", error: "Binding failed")
        }
    }

    static func install(_ db: OpaquePointer) throws {
        try EmbeddingQueries.exec(db: db, sql: """
            CREATE TEMP TABLE IF NOT EXISTS coverage_models(textModel TEXT, imageModel TEXT);
            DELETE FROM coverage_models;
            CREATE TEMP TABLE IF NOT EXISTS coverage_before(
                frameId INTEGER PRIMARY KEY, stamp, document, txt, img, eligibleOCR);
            CREATE TEMP TABLE IF NOT EXISTS coverage_size(n INTEGER);
            INSERT INTO coverage_size SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM coverage_size);
            CREATE TEMP TRIGGER IF NOT EXISTS coverage_limit AFTER INSERT ON coverage_before BEGIN
                UPDATE coverage_size SET n=n+1;
            END;
            CREATE TEMP VIEW IF NOT EXISTS coverage_current AS \(rows);
            """)
        let insert = "INSERT INTO coverage_models VALUES(?1,?2)"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, insert, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: insert, underlying: String(cString: sqlite3_errmsg(db)))
        }
        try bindModels(statement, startingAt: 1)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: insert, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let sources = [
            ("frame", "id", "UPDATE OF createdAt,processingStatus,rewritePurpose,segmentId"),
            ("frame_embedding", "frameId", "UPDATE OF state,model,docid,kind,frameId"),
            ("doc_segment", "frameId", "UPDATE OF docid,frameId"),
            ("segment_tag", "segmentId", "UPDATE OF segmentId,tagId"),
            ("tag", "id", "UPDATE OF name")
        ]
        for (table, key, update) in sources {
            for (event, references) in [("INSERT", ["NEW"]), ("DELETE", ["OLD"]), (update, ["OLD","NEW"])] {
                let operation = event.prefix(6)
                let ids = references.map { "\($0).\(key)" }.joined(separator: ",")
                let select: String
                let visibility: String
                switch table {
                case "segment_tag":
                    let tagIDs = references.map { "\($0).tagId" }.joined(separator: ",")
                    visibility = "EXISTS(SELECT 1 FROM tag WHERE name='hidden' AND id IN (\(tagIDs)))"
                    select = "SELECT id FROM frame WHERE segmentId IN (\(ids))"
                case "tag":
                    visibility = references.map { "\($0).name='hidden'" }.joined(separator: " OR ")
                    select = "SELECT id FROM frame WHERE segmentId IN (SELECT segmentId FROM segment_tag WHERE tagId IN (\(ids)))"
                default:
                    visibility = "1"
                    select = references.map { "SELECT \($0).\(key) AS id" }.joined(separator: " UNION ")
                }
                // An auto-assigned frame ID is only known after insertion.
                let insertingFrame = table == "frame" && event == "INSERT"
                // Keep the indexed frame lookup on the left of the joins. A
                // LEFT JOIN onto the whole view can materialize the library.
                let existing = insertingFrame ? "" : """
                    INSERT INTO coverage_before SELECT * FROM coverage_current
                    WHERE frameId IN (\(select)) AND frameId NOT IN (SELECT frameId FROM coverage_before)
                    LIMIT (SELECT 65536-n FROM coverage_size);
                    """
                let capture = """
                    \(existing)
                    INSERT INTO coverage_before(frameId) SELECT id FROM (\(select))
                    WHERE id IS NOT NULL AND id NOT IN (SELECT frameId FROM coverage_before)
                    LIMIT (SELECT 65536-n FROM coverage_size);
                    """
                try EmbeddingQueries.exec(db: db, sql: """
                    CREATE TEMP TRIGGER IF NOT EXISTS coverage_\(table)_\(operation)
                    \(insertingFrame ? "AFTER" : "BEFORE") \(event) ON main.\(table)
                    WHEN (SELECT n FROM coverage_size)<65536 AND (\(visibility)) BEGIN
                        \(capture)
                    END;
                    """)
            }
        }
    }

    static func counts(_ db: OpaquePointer, from source: String, cutoff: Double, seed: Bool = false) throws -> SemanticCoverage {
        let models = seed ? "WITH coverage_models(textModel,imageModel) AS (VALUES(?2,?3))" : ""
        let sql = """
            \(models)
            SELECT COUNT(document),SUM(txt=0),SUM(img=0),SUM(txt=1),SUM(img=1),SUM(img=2),
                   SUM(document IS NULL AND eligibleOCR),SUM(document IS NOT NULL AND stamp<=?1),
                   SUM(txt=0 AND stamp<=?1),SUM(img=0 AND stamp<=?1)
            FROM \(source)
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_bind_double(stmt, 1, cutoff) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        if seed { try bindModels(stmt, startingAt: 2) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        func n(_ column: Int32) -> Int { Int(sqlite3_column_int64(stmt, column)) }
        return SemanticCoverage(total: n(0), text: n(1), images: n(2), skippedText: n(3),
            skippedImages: n(4), pendingImages: n(5), awaitingOCR: n(6),
            historicalTotal: n(7), historicalText: n(8), historicalImages: n(9))
    }

    static func reconcile(_ db: OpaquePointer, base: SemanticCoverage, cutoff: Double) throws -> SemanticCoverage {
        let before = try counts(db, from: "coverage_before", cutoff: cutoff)
        let after = try counts(db, from: "coverage_current WHERE frameId IN (SELECT frameId FROM coverage_before)", cutoff: cutoff)
        var result = base
        for key in [\SemanticCoverage.total, \.text, \.images, \.skippedText, \.skippedImages, \.pendingImages, \.awaitingOCR] {
            result[keyPath: key] += after[keyPath: key] - before[keyPath: key]
        }
        for key in [\SemanticCoverage.historicalTotal, \.historicalText, \.historicalImages] {
            result[keyPath: key] = (base[keyPath: key] ?? 0) + (after[keyPath: key] ?? 0) - (before[keyPath: key] ?? 0)
        }
        result.pendingIndexVectors = 0
        for (kind, total) in [(0, result.text), (1, result.images)] {
            if let indexed = try EmbeddingQueries.singleInt64(db: db, sql:
                "SELECT members FROM vec1_progress WHERE kind=\(kind) AND cursor>=0") {
                result.pendingIndexVectors += max(0, total - Int(indexed))
            }
        }
        try clear(db)
        return result
    }
}
