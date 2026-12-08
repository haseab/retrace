import Foundation
import XCTest
import CryptoKit
import Security
import SQLCipher
import Shared
@testable import Database

final class EncryptionSnapshotTests: XCTestCase {
    private func open(_ path: String, key: Data? = nil) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let handle else { throw failure("Open failed") }
        do {
            if let key { try DatabaseManager.applyRetraceSQLCipherSettings(key, to: handle) }
            return handle
        } catch { sqlite3_close_v2(handle); throw error }
    }
    private func failure(_ message: String) -> NSError { NSError(domain: "EncryptionExperiment", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    private func digest(_ path: String, key: Data? = nil) throws -> (String, Int, Int) {
        let db = try open(path, key: key); defer { sqlite3_close_v2(db) }
        var tables: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name != 'database_identity' ORDER BY name", -1, &tables, nil) == SQLITE_OK else { throw failure("Table enumeration failed") }
        defer { sqlite3_finalize(tables) }
        var hash = SHA256(); var rows = 0; var count = 0
        while sqlite3_step(tables) == SQLITE_ROW {
            let name = String(cString: sqlite3_column_text(tables, 0)); count += 1
            hash.update(data: Data((name + "\0").utf8))
            var stmt: OpaquePointer?
            let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            guard sqlite3_prepare_v2(db, "SELECT * FROM \(quoted) LIMIT 0", -1, &stmt, nil) == SQLITE_OK else { throw failure("Column enumeration failed") }
            let columns = sqlite3_column_count(stmt); sqlite3_finalize(stmt)
            let order = (1...Int(columns)).map(String.init).joined(separator: ",")
            guard sqlite3_prepare_v2(db, "SELECT * FROM \(quoted) ORDER BY \(order)", -1, &stmt, nil) == SQLITE_OK else { throw failure("Content query failed") }
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw failure("Content read failed") }
                rows += 1
                hash.update(data: Data([0xfe]))
                for col in 0..<columns {
                    let type = sqlite3_column_type(stmt,col)
                    hash.update(data: Data([UInt8(type)]))
                    let bytes = Int(sqlite3_column_bytes(stmt,col))
                    var length = UInt64(bytes).littleEndian
                    withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
                    if let value = sqlite3_column_blob(stmt,col), bytes > 0 { hash.update(data: Data(bytes:value,count:bytes)) }
                }
            }
        }
        return (hash.finalize().map { String(format:"%02x",$0) }.joined(), count, rows)
    }
    private func require(_ condition: Bool, _ message: String) throws { if !condition { throw failure(message) } }
    func testSnapshotEncryptionRoundTrip() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let snapshot = environment["RETRACE_ENCRYPTION_EXPERIMENT_SNAPSHOT"] else {
            throw XCTSkip("Set RETRACE_ENCRYPTION_EXPERIMENT_SNAPSHOT to a private SQLite backup for this opt-in experiment")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("encryption-trial-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let live = root.appendingPathComponent("retrace.db"); try FileManager.default.copyItem(atPath:snapshot,toPath:live.path)
        var key = Data(count:32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault,32,$0.baseAddress!) }
        guard status == errSecSuccess else { throw failure("Random key generation failed") }
        let ephemeralKey = key
        let engine = DatabaseMigrationEngine(databasePath:live.path,storageRootPath:root.path,keyLoader:{ _,_ in ephemeralKey })
        let schema = try await engine.scheduleJob(kind:.schema)
        _ = try await engine.run(job:schema)
        let before = try digest(live.path)
        let encrypt = try await engine.scheduleJob(kind:.encrypt,keychainAccount:AppPaths.keychainAccount,keyMaterialSource:.masterKeyDerived)
        _ = try await engine.run(job:encrypt)
        try require(DatabaseManager.databaseFileEncryptionState(at:live.path) == .encrypted,"Encryption header not changed")
        let encrypted = try digest(live.path,key:ephemeralKey)
        try require(before == encrypted,"Encrypted content differs")
        do { try DatabaseManager.verifyDatabaseAccess(at:live.path,keyData:Data(repeating:0x17,count:32)); throw failure("Wrong key accepted") }
        catch let error as NSError where error.domain != "EncryptionExperiment" {}
        let reader = try SQLiteReadOnlyConnectionFactory.makeRetraceConnection(databasePath:live.path,configureEncryption:{ try DatabaseManager.applyRetraceSQLCipherSettings(ephemeralKey,to:$0) })
        let stmt = try reader.prepare(sql:"SELECT count(*) FROM frame")
        try require(sqlite3_step(stmt) == SQLITE_ROW,"Read factory failed")
        let frames = sqlite3_column_int64(stmt,0);reader.finalize(stmt);sqlite3_close_v2(reader.getConnection())
        for suffix in [".migration.shadow_a",".migration.shadow_b",".migration.backup"] {
            try require(!FileManager.default.fileExists(atPath:live.path+suffix),"Migration artifact remains")
        }
        let decrypt = try await engine.scheduleJob(kind:.decrypt,keychainAccount:AppPaths.keychainAccount,keyMaterialSource:.masterKeyDerived)
        _ = try await engine.run(job:decrypt)
        let after = try digest(live.path)
        try require(before == after,"Decrypted content differs")
        try require(DatabaseManager.databaseFileEncryptionState(at:live.path) == .plaintext,"Decryption header not changed")
        XCTAssertGreaterThan(frames, 0)
        XCTAssertGreaterThan(before.1, 0)
        XCTAssertGreaterThan(before.2, 0)
    }
    func testSnapshotCleanupFailureAndInterruptedSwapResume() async throws {
        guard let snapshot = ProcessInfo.processInfo.environment["RETRACE_ENCRYPTION_EXPERIMENT_SNAPSHOT"] else {
            throw XCTSkip("Requires a private database snapshot")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("encryption-recovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("retrace.db")
        try FileManager.default.copyItem(atPath: snapshot, toPath: live.path)
        let key = Data(repeating: 57, count: 32)
        let engine = DatabaseMigrationEngine(databasePath: live.path, storageRootPath: root.path, keyLoader: { _,_ in key })
        let schema = try await engine.scheduleJob(kind: .schema)
        _ = try await engine.run(job: schema)
        let before = try digest(live.path)
        let failing = DatabaseMigrationEngine(databasePath: live.path, storageRootPath: root.path, beforeRemovingArtifact: { _ in
            throw NSError(domain: "InjectedCleanupFailure", code: 1)
        }, keyLoader: { _,_ in key })
        let job = try await failing.scheduleJob(kind: .encrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        do { _ = try await failing.run(job: job); XCTFail("Expected cleanup failure") } catch {}
        let saved = try await failing.loadPendingJob()
        var pending = try XCTUnwrap(saved)
        XCTAssertEqual(pending.phase, .cleanup)
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path + ".migration.shadow_a"))
        XCTAssertEqual(try digest(live.path, key: key).0, before.0)
        // Model process loss after rename but before the next job checkpoint:
        // the live target exists, shadow B has moved, and the persisted phase is swap.
        var liveWriter: OpaquePointer?
        XCTAssertEqual(sqlite3_open(live.path, &liveWriter), SQLITE_OK)
        defer { sqlite3_close_v2(liveWriter) }
        try DatabaseManager.applyRetraceSQLCipherSettings(key, to: XCTUnwrap(liveWriter))
        XCTAssertEqual(sqlite3_exec(liveWriter, "PRAGMA journal_mode=WAL; CREATE TABLE post_swap_canary(value INTEGER); INSERT INTO post_swap_canary VALUES(1);", nil, nil, nil), SQLITE_OK)
        let afterNewWrites = try digest(live.path, key: key)
        pending.phase = .swap
        try await engine.persist(job: pending)
        let resumed = try await engine.resumeIfNeeded()
        XCTAssertEqual(resumed?.phase, .completed)
        XCTAssertEqual(try digest(live.path, key: key).0, afterNewWrites.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path + ".migration.shadow_a"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path + ".migration.backup"))
    }

    func testSnapshotReplacementFailureRebuildsFromNewWrites() async throws {
        guard let snapshot = ProcessInfo.processInfo.environment["RETRACE_ENCRYPTION_EXPERIMENT_SNAPSHOT"] else {
            throw XCTSkip("Requires a private database snapshot")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("encryption-retry-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appendingPathComponent("retrace.db")
        try FileManager.default.copyItem(atPath: snapshot, toPath: live.path)
        let key = Data(repeating: 58, count: 32)
        let engine = DatabaseMigrationEngine(databasePath: live.path, storageRootPath: root.path, keyLoader: { _,_ in key })
        let schema = try await engine.scheduleJob(kind: .schema)
        _ = try await engine.run(job: schema)
        let failing = DatabaseMigrationEngine(databasePath: live.path, storageRootPath: root.path, beforeReplacingDatabase: {
            throw NSError(domain: "InjectedReplacementFailure", code: 1)
        }, keyLoader: { _,_ in key })
        let job = try await failing.scheduleJob(kind: .encrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        do { _ = try await failing.run(job: job); XCTFail("Expected replacement failure") } catch {}
        let pending = try await failing.loadPendingJob()
        XCTAssertEqual(pending?.phase, .preflight)
        // The app may accept new writes after reopening the original database.
        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(live.path, &writer), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TABLE retry_canary(value TEXT); INSERT INTO retry_canary VALUES('after-failure');", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(writer)
        let expected = try digest(live.path)
        let resumed = try await engine.resumeIfNeeded()
        XCTAssertEqual(resumed?.phase, .completed)
        XCTAssertEqual(try digest(live.path, key: key).0, expected.0)
    }

}
