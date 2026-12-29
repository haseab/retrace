import CVec1
import Foundation
import Shared
import SQLCipher

/// A derived index inside the same transaction and encryption boundary as frame_embedding.
/// Installing it only creates empty tables. The normal indexer fills historical rows in pages.
enum Vec1Store {
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let trainingRows = 25_600

    static func register(_ db: OpaquePointer) throws {
        guard retrace_register_vec1(db) == SQLITE_OK else { throw failure(db) }
    }

    private static func failure(_ db: OpaquePointer) -> DatabaseError {
        .queryFailed(query: "Vec1", underlying: String(cString: sqlite3_errmsg(db)))
    }

    static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
    }

    private static func rows(_ db: OpaquePointer, _ sql: String, blob: Data? = nil,
                             visit: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure(db)
        }
        defer { sqlite3_finalize(statement) }
        if let blob {
            let result = blob.withUnsafeBytes {
                sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), transient)
            }
            guard result == SQLITE_OK else { throw failure(db) }
        }
        while try SQLiteReadStep.next(statement) == SQLITE_ROW {
            try Task.checkCancellation()
            try visit(statement)
        }
    }

    private static func number(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        var result: Int64 = 0
        try rows(db, sql) { result = sqlite3_column_int64($0, 0) }
        return result
    }

    private static func transaction<T>(_ db: OpaquePointer, _ body: () throws -> T) throws -> T {
        try execute(db, "SAVEPOINT vector_work")
        do {
            let result = try body()
            try execute(db, "RELEASE vector_work")
            return result
        } catch {
            try? execute(db, "ROLLBACK TO vector_work; RELEASE vector_work")
            throw error
        }
    }

    private static func table(_ kind: EmbeddingKind) -> String {
        kind == .text ? "vec2_text" : "vec2_image"
    }

    // Unary + prevents SQLite choosing the kind/model index over the frameId primary key.
    // Model identifiers are compile-time constants, never query/user input.
    private static func eligible(_ kind: EmbeddingKind, _ alias: String) -> String {
        let model = SemanticSearchSettings.modelIdentifier(for: kind).replacingOccurrences(of: "'", with: "''")
        return """
        +\(alias).kind=\(kind.rawValue) AND \(alias).model='\(model)' AND \(alias).state=0
        AND retrace_f32(\(alias).vector) IS NOT NULL
        """
    }

    static func install(_ db: OpaquePointer) throws {
        try register(db)
        try ensureSchema(db)
    }

    // A LEFT JOIN keeps the id visible to Vec1 during AFTER DELETE even after
    // the source row has gone. Only the bucket number lives in the base table.
    private static func ensureSchema(_ db: OpaquePointer) throws {
        try transaction(db) {
            try execute(db, """
                CREATE TABLE IF NOT EXISTS vec2_progress(
                    kind INTEGER PRIMARY KEY, cursor INTEGER NOT NULL, trained INTEGER NOT NULL DEFAULT 0,
                    members INTEGER NOT NULL DEFAULT 0, model TEXT NOT NULL,
                    legacyChecked INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS vec2_member(
                    kind INTEGER, frameId INTEGER, sample INTEGER NOT NULL DEFAULT (random()),
                    PRIMARY KEY(kind,frameId)) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS vec2_sample ON vec2_member(kind,sample);
                """)
            for kind in EmbeddingKind.allCases {
                let k = kind.rawValue
                let name = table(kind)
                let model = SemanticSearchSettings.modelIdentifier(for: kind).replacingOccurrences(of: "'", with: "''")
                if try number(db, "SELECT count(*) FROM vec2_progress WHERE kind=\(k) AND model!='\(model)'") != 0 {
                    try resetIndex(db, kind: kind)
                }
                try execute(db, """
                    CREATE VIRTUAL TABLE IF NOT EXISTS \(name) USING retrace_vec2(vector);
                    CREATE VIEW IF NOT EXISTS \(name)_source AS
                        SELECT b.id AS id,retrace_f32(e.vector) AS vector FROM \(name)_base b
                        LEFT JOIN frame_embedding e ON e.frameId=b.id AND e.kind=\(k);
                    INSERT OR IGNORE INTO vec2_progress(kind,cursor,model)
                        VALUES(\(k),CASE WHEN EXISTS(SELECT 1 FROM frame_embedding WHERE kind=\(k)) THEN 0 ELSE -1 END,'\(model)');
                    CREATE TRIGGER IF NOT EXISTS \(name)_add AFTER INSERT ON vec2_member
                    WHEN NEW.kind=\(k) BEGIN
                        INSERT INTO \(name)(rowid,vector)
                            SELECT frameId,retrace_f32(vector) FROM frame_embedding
                            WHERE frameId=NEW.frameId AND kind=\(k);
                        UPDATE vec2_progress SET members=members+1 WHERE kind=\(k);
                    END;
                    CREATE TRIGGER IF NOT EXISTS \(name)_remove AFTER DELETE ON vec2_member
                    WHEN OLD.kind=\(k) BEGIN
                        DELETE FROM \(name) WHERE rowid=OLD.frameId;
                        UPDATE vec2_progress SET members=members-1 WHERE kind=\(k);
                    END;
                    CREATE TRIGGER IF NOT EXISTS \(name)_insert AFTER INSERT ON frame_embedding
                    WHEN \(eligible(kind, "NEW")) BEGIN
                        INSERT INTO vec2_member(kind,frameId) VALUES(\(k),NEW.frameId);
                    END;
                    CREATE TRIGGER IF NOT EXISTS \(name)_update AFTER UPDATE ON frame_embedding
                    WHEN OLD.kind=\(k) BEGIN
                        DELETE FROM vec2_member WHERE kind=\(k) AND frameId=OLD.frameId;
                        INSERT INTO vec2_member(kind,frameId) SELECT \(k),NEW.frameId WHERE \(eligible(kind, "NEW"));
                    END;
                    """)
            }
            try execute(db, """
                CREATE TRIGGER IF NOT EXISTS vec2_delete AFTER DELETE ON frame_embedding BEGIN
                    DELETE FROM vec2_member WHERE kind=OLD.kind AND frameId=OLD.frameId;
                END;
                """)
        }
    }

    // Reset through Vec1's public command. Dropping both virtual tables in one
    // SQLite savepoint can abort the transaction when destroying the second.
    private static func resetIndex(_ db: OpaquePointer, kind: EmbeddingKind) throws {
        let name = table(kind)
        let k = kind.rawValue
        try execute(db, """
            DROP TRIGGER IF EXISTS \(name)_insert;
            DROP TRIGGER IF EXISTS \(name)_update;
            DROP TRIGGER IF EXISTS \(name)_remove;
            DROP TRIGGER IF EXISTS \(name)_add;
            INSERT INTO \(name)(cmd,arg) VALUES('rebuild','{index:"none"}');
            DELETE FROM \(name);
            DELETE FROM vec2_member WHERE kind=\(k);
            DELETE FROM vec2_progress WHERE kind=\(k);
            """)
    }

    // Clear the trained centroids as well as the raw rows and PQ codes.
    static func clear(_ db: OpaquePointer, kind: EmbeddingKind?) throws {
        try transaction(db) {
            for target in EmbeddingKind.allCases where kind == nil || target == kind {
                try resetIndex(db, kind: target)
            }
            try EmbeddingQueries.deleteAll(db: db, kind: kind)
            try ensureSchema(db)
        }
    }

    static func pending(_ db: OpaquePointer) throws -> Bool {
        try number(db, """
            SELECT EXISTS(SELECT 1 FROM vec2_progress
                WHERE cursor>=0 OR (trained=0 AND members>=\(trainingRows)))
                OR EXISTS(SELECT 1 FROM sqlite_master WHERE type='table'
                          AND name IN ('vec1_text','vec1_image','vec1_progress','vec1_member'))
            """) != 0
    }

    static func trainingKind(_ db: OpaquePointer) throws -> EmbeddingKind? {
        for kind in EmbeddingKind.allCases {
            if try number(db, "SELECT members FROM vec2_progress WHERE kind=\(kind.rawValue) AND trained=0") >= trainingRows {
                return kind
            }
        }
        return nil
    }

    static func train(_ db: OpaquePointer, kind: EmbeddingKind) throws -> Data {
        var model: Data?
        try rows(db, """
            SELECT vec1_train(v,'{nbucket:256,quantizer:"pq",codesize:32,distance:"cos"}')
            FROM (SELECT retrace_f32(e.vector) AS v FROM vec2_member m INDEXED BY vec2_sample
                CROSS JOIN frame_embedding e ON e.frameId=m.frameId AND e.kind=m.kind
                WHERE m.kind=\(kind.rawValue) ORDER BY m.sample LIMIT \(trainingRows))
            """) { stmt in
            if let p = sqlite3_column_blob(stmt, 0) {
                model = Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 0)))
            }
        }
        guard let model else { throw failure(db) }
        return model
    }

    static func rebuild(_ db: OpaquePointer, kind: EmbeddingKind, model: Data) throws {
        try transaction(db) {
            guard try trainingKind(db) == kind else { return }
            try rows(db, "INSERT INTO \(table(kind))(cmd,arg) VALUES('rebuild',?1)", blob: model) { _ in }
            try execute(db, "UPDATE vec2_progress SET trained=1 WHERE kind=\(kind.rawValue)")
        }
    }

    // Walk actual legacy ids, including rows beyond a partially built cursor.
    // An orphan could be the only surviving copy. Fail closed instead of
    // dropping it just because the new index matches the canonical row count.
    private static func checkLegacyPage(_ db: OpaquePointer, kind: EmbeddingKind) throws -> Bool {
        let legacy = kind == .text ? "vec1_text" : "vec1_image"
        let k = kind.rawValue
        let cursor = try number(db, "SELECT legacyChecked FROM vec2_progress WHERE kind=\(k)")
        guard cursor >= 0,
              try number(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='\(legacy)'") == 1
        else { return false }

        var last: Int64 = -1
        var count = 0
        try rows(db, """
            SELECT old.id, e.state=0 AND retrace_f32(e.vector) IS NOT NULL
                AND (fresh.id IS NOT NULL OR e.model<>(SELECT model FROM vec2_progress WHERE kind=\(k)))
            FROM \(legacy)_base old
            LEFT JOIN \(table(kind))_base fresh ON fresh.id=old.id
            LEFT JOIN frame_embedding e ON e.frameId=old.id AND e.kind=\(k)
            WHERE old.id>\(cursor) ORDER BY old.id LIMIT 1024
            """) { row in
            // The encoder prunes previous models after migration. Until then their
            // canonical vectors must survive, but they cannot enter the active index.
            guard sqlite3_column_int(row, 1) == 1 else {
                throw DatabaseError.queryFailed(query: "Verify legacy index", underlying: "Unmatched saved embedding")
            }
            last = sqlite3_column_int64(row, 0)
            count += 1
        }
        try execute(db, "UPDATE vec2_progress SET legacyChecked=\(count == 1024 ? last : -1) WHERE kind=\(k)")
        return true
    }

    // Older releases may have indexed only part of either history. Never trust
    // their cursors. Each new page is checked against the canonical rows below.
    // Retire just one virtual table per transaction so a restart between drops
    // is safe. SQLite reuses the released pages without a full database VACUUM.
    private static func retireLegacy(_ db: OpaquePointer, whileAllowed: () -> Bool) throws -> Bool {
        guard try pending(db), try trainingKind(db) == nil else { return false }
        return try transaction(db) {
            for kind in EmbeddingKind.allCases {
                if try checkLegacyPage(db, kind: kind) {
                    try Task.checkCancellation()
                    guard whileAllowed() else { throw CancellationError() }
                    return true
                }
            }
            for kind in EmbeddingKind.allCases {
                let k = kind.rawValue
                guard try number(db, """
                    SELECT EXISTS(SELECT 1 FROM vec2_progress WHERE kind=\(k) AND cursor=-1
                        AND members=(SELECT count(*) FROM \(table(kind))_base)
                        AND members=(SELECT count(*) FROM vec2_member WHERE kind=\(k)))
                    """) == 1 else {
                    throw DatabaseError.queryFailed(query: "Verify compact index", underlying: "Membership mismatch")
                }
            }
            for name in ["vec1_text", "vec1_image"] {
                guard try number(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='\(name)'") == 1 else { continue }
                try execute(db, """
                    DROP TRIGGER IF EXISTS \(name)_insert;
                    DROP TRIGGER IF EXISTS \(name)_update;
                    DROP TRIGGER IF EXISTS \(name)_remove;
                    DROP TRIGGER IF EXISTS \(name)_add;
                    DROP TABLE \(name);
                    """)
                break
            }
            if try number(db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('vec1_text','vec1_image')") == 0 {
                try execute(db, """
                    DROP TRIGGER IF EXISTS vec1_delete;
                    DROP TABLE IF EXISTS vec1_member;
                    DROP TABLE IF EXISTS vec1_progress;
                    """)
            }
            try Task.checkCancellation()
            guard whileAllowed() else { throw CancellationError() }
            return true
        }
    }

    static func advance(_ db: OpaquePointer, whileAllowed: @Sendable () -> Bool) throws -> Bool {
        for kind in EmbeddingKind.allCases {
            let k = kind.rawValue
            let cursor = try number(db, "SELECT cursor FROM vec2_progress WHERE kind=\(k)")
            guard cursor >= 0 else { continue }
            try transaction(db) {
                let next = try number(db, """
                    SELECT coalesce(max(frameId),-1) FROM
                        (SELECT frameId FROM frame_embedding WHERE frameId>\(cursor) ORDER BY frameId LIMIT 1024)
                    """)
                if next > cursor {
                    let eligibleRows = eligible(kind, "e")
                    try execute(db, """
                        INSERT OR IGNORE INTO vec2_member(kind,frameId)
                        SELECT kind,frameId FROM frame_embedding e
                        WHERE frameId>\(cursor) AND frameId<=\(next) AND \(eligibleRows);
                        """)
                    guard try number(db, """
                        SELECT EXISTS(SELECT 1 FROM frame_embedding e
                            LEFT JOIN vec2_member m ON m.kind=e.kind AND m.frameId=e.frameId
                            LEFT JOIN \(table(kind))_base b ON b.id=e.frameId
                            WHERE e.frameId>\(cursor) AND e.frameId<=\(next) AND \(eligibleRows)
                            AND (m.frameId IS NULL OR typeof(b.vector)!='integer'))
                        """) == 0 else {
                        throw DatabaseError.queryFailed(query: "Verify compact index page", underlying: "Missing vector")
                    }
                }
                try Task.checkCancellation()
                guard whileAllowed() else { throw CancellationError() }
                // A live insert is indexed by its trigger, even if it races the final page.
                try execute(db, """
                    UPDATE vec2_progress SET cursor=CASE
                        WHEN \(next)>=0 AND EXISTS(SELECT 1 FROM frame_embedding WHERE frameId>\(next))
                        THEN \(next) ELSE -1 END WHERE kind=\(k)
                    """)
            }
            return true
        }
        return try retireLegacy(db, whileAllowed: whileAllowed)
    }
}

extension Vec1Store {
    // Never normalize against nearest neighbours alone. Use a stable random sample
    // of the population (all rows for small histories), independent of the query.
    private static func distribution(_ db: OpaquePointer, kind: EmbeddingKind, query: Data,
                                     building: Bool) throws -> (Double, Double) {
        let source = building
            ? "frame_embedding e WHERE \(eligible(kind,"e"))"
            : """
              vec2_member m INDEXED BY vec2_sample CROSS JOIN frame_embedding e ON e.frameId=m.frameId AND e.kind=m.kind
              WHERE m.kind=\(kind.rawValue) ORDER BY m.sample
              """
        var count = 0.0, mean = 0.0, squares = 0.0
        try rows(db, "SELECT 1-vec1_cos_distance(?1,retrace_f32(e.vector)) FROM \(source) LIMIT 2048", blob: query) { stmt in
            let value = sqlite3_column_double(stmt, 0)
            count += 1
            let delta = value - mean
            mean += delta / count
            squares += delta * (value - mean)
        }
        return (mean, max(0.02, sqrt(squares / max(count, 1))))
    }

    static func scores(_ db: OpaquePointer, query: [Float], limit: Int,
                       scope: Set<Int64>?) throws -> [VectorSearchStore.Score] {
        guard query.count == SemanticSearchSettings.dimension, limit > 0 else { return [] }
        let blob = query.withUnsafeBytes { Data($0) }
        return try transaction(db) {
            var candidates = scope ?? []
            var stats: [EmbeddingKind: (Double,Double)] = [:]
            for kind in EmbeddingKind.allCases {
                let building = try number(db, "SELECT cursor FROM vec2_progress WHERE kind=\(kind.rawValue)") >= 0
                if try !building && (number(db, "SELECT members FROM vec2_progress WHERE kind=\(kind.rawValue)")) == 0 { continue }
                stats[kind] = try distribution(db, kind: kind, query: blob, building: building)
                // Scoped ranking must retain every eligible keyword hit, including
                // weak matches outside a global shortlist.
                guard scope == nil else { continue }
                let k = max(1000, limit)
                let sql: String
                if building {
                    // A partial index must never silently hide old recordings.
                    sql = """
                        SELECT frameId FROM frame_embedding e WHERE \(eligible(kind,"e"))
                        ORDER BY vec1_cos_distance(?1,retrace_f32(vector)) LIMIT \(k)
                        """
                } else {
                    // Values >= 1 are absolute counts in Vec1. Probe every bucket,
                    // then rescore the union of both shortlists from original rows.
                    sql = "SELECT rowid FROM \(table(kind))(?1,'{K:\(k),nprobe:256}')"
                }
                try rows(db, sql, blob: blob) { candidates.insert(sqlite3_column_int64($0, 0)) }
            }
            var result: [VectorSearchStore.Score] = []
            let ids = Array(candidates)
            for start in stride(from: 0, to: ids.count, by: 500) {
                let page = ids[start..<min(start+500, ids.count)].map(String.init).joined(separator: ",")
                try rows(db, """
                    SELECT frameId,kind,1-vec1_cos_distance(?1,retrace_f32(vector))
                    FROM frame_embedding e WHERE frameId IN (\(page))
                    AND ((\(eligible(.text,"e"))) OR (\(eligible(.image,"e"))))
                    """, blob: blob) { stmt in
                    guard let kind = EmbeddingKind(rawValue: Int(sqlite3_column_int(stmt, 1))),
                          let (mean, spread) = stats[kind] else { return }
                    let cosine = sqlite3_column_double(stmt, 2)
                    result.append((sqlite3_column_int64(stmt, 0),kind,Float(cosine),(cosine-mean)/spread))
                }
            }
            return result
        }
    }
}

extension DatabaseManager: VectorSearchStore {
    public nonisolated func vectorScores(query: [Float], limit: Int, scope: Set<Int64>?) async throws -> [Score] {
        try await readConnectionPool.withConnection(operation: "semantic.vec1") { connection in
            guard let db = connection.getConnection() else { throw DatabaseConnectionError.notConnected }
            return try Vec1Store.scores(db, query: query, limit: limit, scope: scope)
        }
    }

    public func hasPendingVectorWork() async throws -> Bool {
        guard let db = getConnection() else { throw DatabaseConnectionError.notConnected }
        return try Vec1Store.pending(db)
    }

    public func advanceVectorIndex(whileAllowed: @Sendable () -> Bool = { true }) async throws -> Bool {
        try Task.checkCancellation()
        guard whileAllowed() else { throw CancellationError() }
        guard let db = getConnection() else { throw DatabaseConnectionError.notConnected }
        if let kind = try Vec1Store.trainingKind(db) {
            let model = try await readConnectionPool.withConnection(operation: "semantic.train") { connection in
                guard let reader = connection.getConnection() else { throw DatabaseConnectionError.notConnected }
                return try Vec1Store.train(reader, kind: kind)
            }
            try Task.checkCancellation()
            guard whileAllowed() else { throw CancellationError() }
            guard let writer = getConnection() else { throw DatabaseConnectionError.notConnected }
            try Vec1Store.rebuild(writer, kind: kind, model: model)
            return true
        }
        return try Vec1Store.advance(db, whileAllowed: whileAllowed)
    }
}
