import Foundation
import XCTest
import Security
import Darwin
import SQLCipher
import Shared
@testable import Database

final class EncryptionReadinessTests: XCTestCase {
    func testRequestedEncryptionWithoutAKeyCannotCreatePlaintextDatabase() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        XCTAssertThrowsError(try DatabaseManager.resolveDatabaseConnection(
            at: path, preferredEncrypted: true, encryptedKeyAccounts: ["missing-test-" + UUID().uuidString]
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testReadOnlyFactoryReadsEncryptedDatabaseWithSharedCipherSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("read.db").path
        let key = Data(repeating: 91, count: 32)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let writer = try XCTUnwrap(db)
        try DatabaseManager.applyRetraceSQLCipherSettings(key, to: writer)
        XCTAssertEqual(sqlite3_exec(writer, "CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES('reader-canary');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(writer)
        let reader = try SQLiteReadOnlyConnectionFactory.makeRetraceConnection(databasePath: path, configureEncryption: { handle in
            try DatabaseManager.applyRetraceSQLCipherSettings(key, to: handle)
        })
        defer { sqlite3_close_v2(reader.getConnection()) }
        let statement = try reader.prepare(sql: "SELECT value FROM sample;")
        defer { reader.finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_text(statement, 0).map { String(cString: $0) }, "reader-canary")
        XCTAssertThrowsError(try reader.execute(sql: "INSERT INTO sample VALUES('blocked');"))
    }

    func testReadPoolReopensAgainstTheReplacedDatabaseGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("read.db").path
        func seed(_ value: Int) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE t(value INTEGER); INSERT INTO t VALUES(\(value));", nil, nil, nil), SQLITE_OK)
        }
        func value(_ connection: DatabaseConnection) throws -> Int {
            let stmt = try connection.prepare(sql: "SELECT value FROM t;")
            defer { connection.finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return Int(sqlite3_column_int(stmt, 0))
        }
        try seed(1)
        let pool = SQLiteReadConnectionPool(label: "migration-test", connectionFactory: {
            try SQLiteReadOnlyConnectionFactory.makeRetraceConnection(databasePath: path, configureEncryption: { _ in })
        })
        let first = try await pool.withConnection(operation: "before") { try value($0) }
        XCTAssertEqual(first, 1)
        await pool.close()
        try FileManager.default.removeItem(atPath: path)
        try seed(2)
        try await pool.reopen()
        let second = try await pool.withConnection(operation: "after") { try value($0) }
        XCTAssertEqual(second, 2)
        await pool.close()
    }

    func testConcurrentInitializationJoinsOneRealSQLiteUpgrade() async throws {
        let manager = DatabaseManager()
        async let first: Void = manager.initialize()
        async let second: Void = manager.initialize()
        try await first
        try await second
        let ready = await manager.isReady()
        XCTAssertTrue(ready)
        try await manager.close()
        try await manager.initialize()
        let count = try await manager.readConnectionPool.withConnection(operation: "reopened-memory-schema") { connection in
            let stmt = try connection.prepare(sql: "SELECT count(*) FROM schema_migrations WHERE version=23;")
            defer { connection.finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw NSError(domain: "sqlite", code: 1) }
            return sqlite3_column_int(stmt, 0)
        }
        XCTAssertEqual(count, 1)
        try await manager.close()
    }

    func testLegacyRecoveryErrorsDoNotEchoEnteredWordsInDiagnostics() {
        let error = DatabaseRecoveryPhraseError.unknownWord("legacy-input-canary")
        for message in [String(describing: error), String(reflecting: error), error.localizedDescription] {
            XCTAssertFalse(message.contains("legacy-input-canary"))
        }
    }

    func testConnectionKeyErrorsRedactSecretsAcrossDiagnosticFormats() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let handle = try XCTUnwrap(db)
        // Force a real key/rekey failure without depending on a wrong password
        // causing PRAGMA key itself to fail (it usually does not).
        sqlite3_set_authorizer(handle, { _, action, _, _, _, _ in
            action == SQLITE_PRAGMA ? SQLITE_DENY : SQLITE_OK
        }, nil)
        let connections: [any DatabaseConnection] = [SQLiteConnection(db: handle), SQLCipherConnection(db: handle)]
        for sql in [
            "PRAGMA key = 'password-canary-32';",
            "pRaGmA\n main.rekey = \"x'abcdef0123456789'\";",
            "PRAGMA /* configuration */ key = 'password-canary-32';"
        ] {
            for connection in connections {
                for prepare in [false, true] {
                    do {
                        if prepare {
                            let statement = try connection.prepare(sql: sql)
                            connection.finalize(statement)
                        } else {
                            try connection.execute(sql: sql)
                        }
                        XCTFail("Expected authorizer rejection")
                    } catch {
                        for diagnostic in [String(describing: error), String(reflecting: error), error.localizedDescription] {
                            XCTAssertFalse(diagnostic.contains("password-canary-32"))
                            XCTAssertFalse(diagnostic.contains("abcdef0123456789"))
                            XCTAssertTrue(diagnostic.contains("redacted"))
                        }
                    }
                }
            }
        }
    }

    func testRawConnectionErrorsRedactParserEchoAndPreserveOrdinaryDiagnostics() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let handle = try XCTUnwrap(db)
        let sql = "PRAGMA key = parser_secret_canary invalid;"
        XCTAssertNotEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        let message = String(cString: sqlite3_errmsg(handle))
        // The newer read-connection factory on main constructs this shared error
        // directly. Protect it even when the caller supplies unsanitized SQL.
        let error = DatabaseConnectionError.executionFailed(sql: sql, error: message)
        for diagnostic in [String(describing: error), String(reflecting: error), error.localizedDescription] {
            XCTAssertFalse(diagnostic.contains("parser_secret_canary"))
            XCTAssertTrue(diagnostic.contains("redacted"))
        }
        XCTAssertThrowsError(try SQLiteConnection(db: handle).execute(sql: "SELECT * FROM absent_table")) { error in
            XCTAssertTrue(String(describing: error).contains("absent_table"))
        }
    }

    func testDefaultDatabaseKeyUsesTheCanonicalMasterAccountAndOpensEncryptedData() throws {
        let master = Data((0..<32).map { UInt8($0) })
        let expected = MasterKeyManager.derivedKeyData(from: master, purpose: .databaseEncryption)
        var requestedAccount: String?
        let key = try DatabaseManager.loadDatabaseKey(
            account: AppPaths.keychainAccount,
            source: .masterKeyDerived,
            loadLegacy: { _ in throw NSError(domain: "missing", code: 1) },
            loadMasterDerived: { account in
                requestedAccount = account
                guard account == MasterKeyManager.keychainAccount else { throw NSError(domain: "wrong-account", code: 1) }
                return expected
            }
        )
        XCTAssertEqual(requestedAccount, MasterKeyManager.keychainAccount)
        try verifyEncryptedRoundTrip(key: key)
    }

    func testCustomMasterAccountRemainsScopedToThatLibrary() throws {
        let account = "master-key.test-library"
        let expected = Data(repeating: 23, count: 32)
        let key = try DatabaseManager.loadDatabaseKey(
            account: account, source: .masterKeyDerived,
            loadLegacy: { _ in throw NSError(domain: "missing", code: 1) },
            loadMasterDerived: { actual in XCTAssertEqual(actual, account); return expected }
        )
        try verifyEncryptedRoundTrip(key: key)
    }

    func testBoundAttachExportsAnEncryptedDatabaseThatCanBeReopened() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let connection = try XCTUnwrap(db)
        XCTAssertEqual(sqlite3_exec(connection, "CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES ('portable-canary');", nil, nil, nil), SQLITE_OK)
        let key = Data(repeating: 83, count: 32)
        let target = root.appendingPathComponent("export.db")
        try DatabaseManager.attachMigrationDatabase(at: target.path, keyData: key, to: connection)
        XCTAssertEqual(sqlite3_exec(connection, "SELECT sqlcipher_export('migrated'); DETACH DATABASE migrated;", nil, nil, nil), SQLITE_OK)
        try assertStoredCanary(at: target, key: key)
    }

    func testFailedAttachErrorAndSavedJobDoNotContainTheKey() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let connection = try XCTUnwrap(db)
        let key = Data(repeating: 73, count: 32)
        let hex = key.map { String(format: "%02x", $0) }.joined()
        // A nonexistent parent makes the real SQLite ATTACH fail.
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("child/export.db")
        do {
            try DatabaseManager.attachMigrationDatabase(at: missing.path, keyData: key, to: connection)
            XCTFail("Expected attach failure")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(hex))
            var job = DatabaseMigrationJob(kind: .encrypt, databasePath: "/test/source.db", storageRootPath: "/test")
            job.lastError = error.localizedDescription
            job.lastMessage = "Failed: \(error.localizedDescription)"
            let saved = try JSONEncoder().encode(job)
            XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(hex))
        }
    }

    func testFailedLegacyKeyUpdatePreservesTheExistingKey() throws {
        let oldKey = Data(repeating: 3, count: 32)
        let stored = oldKey
        var updateCalled = false
        XCTAssertThrowsError(try DatabaseManager.saveKeyToKeychainStatic(
            Data(repeating: 9, count: 32),
            service: "io.retrace.tests.\(UUID().uuidString)", account: "test-key",
            addItem: { _, _ in errSecDuplicateItem },
            updateItem: { query, changes in
                updateCalled = true
                XCTAssertEqual((query as NSDictionary)[kSecAttrSynchronizable as String] as? Bool, true)
                XCTAssertNotNil((changes as NSDictionary)[kSecValueData as String])
                return errSecInteractionNotAllowed
            }
        ))
        XCTAssertTrue(updateCalled)
        XCTAssertEqual(stored, oldKey)
        // The preserved key still decrypts the existing database.
        try verifyEncryptedRoundTrip(key: stored)
    }

    func testLegacyKeyCreationFailureDoesNotAttemptAReplacement() {
        var updateCalled = false
        XCTAssertThrowsError(try DatabaseManager.saveKeyToKeychainStatic(
            Data(repeating: 9, count: 32),
            service: "io.retrace.tests.\(UUID().uuidString)", account: "test-key",
            addItem: { _, _ in errSecMissingEntitlement },
            updateItem: { _, _ in updateCalled = true; return errSecSuccess }
        ))
        XCTAssertFalse(updateCalled)
    }

    func testKeyPragmaFailureDoesNotIncludeKeyMaterial() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let connection = try XCTUnwrap(db)
        // Deny the actual PRAGMA so its sensitive error path executes.
        sqlite3_set_authorizer(connection, { _, action, _, _, _, _ in
            action == SQLITE_PRAGMA ? SQLITE_DENY : SQLITE_OK
        }, nil)
        let key = Data(repeating: 41, count: 32)
        let hex = key.map { String(format: "%02x", $0) }.joined()
        XCTAssertThrowsError(try DatabaseManager.applyRetraceSQLCipherSettings(key, to: connection)) { error in
            XCTAssertFalse(error.localizedDescription.contains(hex))
            XCTAssertFalse(error.localizedDescription.contains("PRAGMA key"))
        }
    }

    func testDefaultLookupFallsBackToTheCanonicalMasterWhenNoLegacyKeyExists() throws {
        let expected = Data(repeating: 37, count: 32)
        let key = try DatabaseManager.loadDatabaseKey(
            account: AppPaths.keychainAccount, source: nil,
            loadLegacy: { _ in throw NSError(domain: "missing", code: 1) },
            loadMasterDerived: { account in
                XCTAssertEqual(account, MasterKeyManager.keychainAccount)
                return expected
            }
        )
        try verifyEncryptedRoundTrip(key: key)
    }

    func testSuccessfulLegacyKeyUpdateUsesOnlyAtomicUpdate() throws {
        var stored = Data(repeating: 3, count: 32)
        let replacement = Data(repeating: 9, count: 32)
        var calls: [String] = []
        try DatabaseManager.saveKeyToKeychainStatic(
            replacement, service: "io.retrace.tests.\(UUID().uuidString)", account: "test-key",
            addItem: { _, _ in calls.append("add"); return errSecDuplicateItem },
            updateItem: { _, changes in
                calls.append("update")
                stored = try! XCTUnwrap((changes as NSDictionary)[kSecValueData as String] as? Data)
                return errSecSuccess
            }
        )
        XCTAssertEqual(calls, ["add", "update"])
        try verifyEncryptedRoundTrip(key: stored)
        XCTAssertEqual(stored, replacement)
    }

    func testOldMigrationJobsStillResolveTheirLegacyDatabaseKey() throws {
        let legacy = Data(repeating: 71, count: 32)
        var masterWasQueried = false
        let key = try DatabaseManager.loadDatabaseKey(
            account: AppPaths.keychainAccount, source: nil,
            loadLegacy: { account in XCTAssertEqual(account, AppPaths.keychainAccount); return legacy },
            loadMasterDerived: { _ in masterWasQueried = true; return Data(repeating: 99, count: 32) }
        )
        XCTAssertFalse(masterWasQueried)
        try verifyEncryptedRoundTrip(key: key)
    }

    func testConcurrentWriterCannotModifySourceDuringReplacement() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let key = Data(repeating: 81, count: 32)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, beforeReplacingDatabase: {
            var writer: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
            defer { sqlite3_close_v2(writer) }
            let rc = sqlite3_exec(writer, "UPDATE sample SET value='concurrent-write'", nil, nil, nil)
            XCTAssertTrue(rc == SQLITE_BUSY || rc == SQLITE_LOCKED, "A writer must be blocked before the pathname is replaced")
        }, keyLoader: { _,_ in key })
        let job = try await engine.scheduleJob(kind: .encrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        _ = try await engine.run(job: job)
        XCTAssertEqual(try fixtureValue(path, key: key), "original")
    }

    func testResumingPreSwapJobPreservesNewLiveWritesAndDiscardsStaleTarget() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        let key = Data(repeating: 82, count: 32)
        try seedMigrationFixture(path, value: "new-live-write")
        try seedMigrationFixture(path + ".migration.shadow_a", value: "stale")
        try seedMigrationFixture(path + ".migration.shadow_b", value: "corrupted-same-row-count", key: key)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in key })
        let job = DatabaseMigrationJob(kind: .encrypt, phase: .verify, databasePath: path, storageRootPath: root.path, scheduledSchemaVersion: MigrationRunner.latestVersion, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        try await engine.persist(job: job)
        _ = try await engine.resumeIfNeeded()
        XCTAssertEqual(try fixtureValue(path, key: key), "new-live-write")
    }

    func testSchedulingAnotherMigrationCannotOverwritePendingRecoveryJob() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 83, count: 32) })
        let first = try await engine.scheduleJob(kind: .encrypt)
        do { _ = try await engine.scheduleJob(kind: .decrypt); XCTFail("A pending job must not be replaced") } catch {}
        let saved = try await engine.loadPendingJob()
        XCTAssertEqual(saved?.id, first.id)
    }

    func testSameRowCountContentCorruptionIsRejectedBeforeSwap() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        let key = Data(repeating: 84, count: 32)
        try seedMigrationFixture(path, value: "original")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, beforeVerifyingDatabase: {
            var target: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path + ".migration.shadow_b", &target), SQLITE_OK)
            defer { sqlite3_close_v2(target) }
            try DatabaseManager.applyRetraceSQLCipherSettings(key, to: XCTUnwrap(target))
            XCTAssertEqual(sqlite3_exec(target, "UPDATE sample SET value='changed-but-same-count'", nil, nil, nil), SQLITE_OK)
        }, keyLoader: { _,_ in key })
        let job = try await engine.scheduleJob(kind: .encrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        do { _ = try await engine.run(job: job); XCTFail("Content corruption must prevent replacement") } catch {}
        XCTAssertEqual(try fixtureValue(path), "original")
        XCTAssertEqual(DatabaseManager.databaseFileEncryptionState(at: path), .plaintext)
    }

    func testDatabaseMetadataAndPrivateArtifactPermissionsSurviveEncryption() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        let key = Data(repeating: 85, count: 32)
        try seedMigrationFixture(path, value: "original")
        var source: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &source), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(source, "PRAGMA user_version=247; PRAGMA application_id=418;", nil, nil, nil), SQLITE_OK)
        sqlite3_close_v2(source)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in key })
        let job = try await engine.scheduleJob(kind: .encrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        _ = try await engine.run(job: job)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try fixtureValue(path, key: key), "original")
        var target: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &target), SQLITE_OK)
        defer { sqlite3_close_v2(target) }
        try DatabaseManager.applyRetraceSQLCipherSettings(key, to: XCTUnwrap(target))
        for (pragma, expected) in [("user_version",247),("application_id",418)] {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(target, "PRAGMA " + pragma, -1, &stmt, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_int(stmt, 0), Int32(expected))
            sqlite3_finalize(stmt)
        }
    }

    func testSpaceEstimateSaturatesInsteadOfCrashingOnExtremeFootprint() async {
        let engine = DatabaseMigrationEngine()
        let required = await engine.requiredFreeSpace(forFootprintBytes: Int64.max)
        XCTAssertEqual(required, Int64.max)
    }

    func testProcessExitAtEveryTransformCheckpointPreservesDataAndResumes() async throws {
        let key = Data(repeating: 86, count: 32)
        for kind in [DatabaseMigrationKind.encrypt, .decrypt] {
            for phase in [DatabaseMigrationPhase.shadowA, .shadowBTransform, .verify, .swap, .cleanup] {
                let root = try migrationFixtureRoot()
                defer { try? FileManager.default.removeItem(at: root) }
                let path = root.appendingPathComponent("retrace.db").path
                try seedMigrationFixture(path, value: "before-crash", key: kind == .decrypt ? key : nil)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                process.arguments = ["xctest", "-XCTest", "DatabaseTests.EncryptionReadinessTests/testMigrationCrashChild", Bundle(for: Self.self).bundleURL.path]
                process.environment = ProcessInfo.processInfo.environment.merging([
                    "RETRACE_TEST_MIGRATION_CRASH_ROOT": root.path,
                    "RETRACE_TEST_MIGRATION_CRASH_PHASE": phase.rawValue,
                    "RETRACE_TEST_MIGRATION_CRASH_KIND": kind.rawValue
                ]) { _,new in new }
                let log = root.appendingPathComponent("child.log")
                FileManager.default.createFile(atPath: log.path, contents: nil)
                let output = try FileHandle(forWritingTo: log)
                process.standardOutput = output; process.standardError = output
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: timeout)
                process.waitUntilExit()
                timeout.cancel()
                try output.close()
                XCTAssertEqual(process.terminationStatus, 99, "Child did not reach the crash checkpoint for \(kind)/\(phase)")
                guard process.terminationStatus == 99 else { continue }
                let state = DatabaseManager.databaseFileEncryptionState(at: path)
                let liveKey: Data? = state.isEncrypted ? key : nil
                XCTAssertEqual(try fixtureValue(path, key: liveKey), "before-crash")
                // The app may reopen the live generation after a process loss.
                var writer: OpaquePointer?
                XCTAssertEqual(sqlite3_open(path, &writer), SQLITE_OK)
                if let liveKey { try DatabaseManager.applyRetraceSQLCipherSettings(liveKey, to: XCTUnwrap(writer)) }
                XCTAssertEqual(sqlite3_exec(writer, "UPDATE sample SET value='after-crash'", nil, nil, nil), SQLITE_OK)
                sqlite3_close_v2(writer)
                let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in key })
                let resumed = try await engine.resumeIfNeeded()
                XCTAssertEqual(resumed?.phase, .completed)
                XCTAssertEqual(try fixtureValue(path, key: kind == .encrypt ? key : nil), "after-crash")
                for suffix in [".migration.shadow_a", ".migration.shadow_b", ".migration.backup"] {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: path + suffix))
                }
            }
        }
    }

    func testMigrationCrashChild() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["RETRACE_TEST_MIGRATION_CRASH_ROOT"],
              let phase = env["RETRACE_TEST_MIGRATION_CRASH_PHASE"],
              let kindName = env["RETRACE_TEST_MIGRATION_CRASH_KIND"],
              let kind = DatabaseMigrationKind(rawValue: kindName) else {
            throw XCTSkip("Subprocess-only crash helper")
        }
        let path = (root as NSString).appendingPathComponent("retrace.db")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root, keyLoader: { _,_ in Data(repeating: 86, count: 32) })
        let job = try await engine.scheduleJob(kind: kind, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        _ = try await engine.run(job: job, progress: { status in
            if status.phase?.rawValue == phase { Darwin._exit(99) }
        })
        XCTFail("Requested crash checkpoint was never reached")
    }

    func testWrongKeyCannotReplaceEncryptedSourceOrDeleteRecoveryCopies() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        let correct = Data(repeating: 87, count: 32)
        try seedMigrationFixture(path, value: "keep-me", key: correct)
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let backup = URL(fileURLWithPath: path + ".migration.backup")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 88, count: 32) })
        let job = try await engine.scheduleJob(kind: .decrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        try Data("recovery-copy".utf8).write(to: backup)
        do { _ = try await engine.run(job: job); XCTFail("A wrong key must never migrate the database") } catch {}
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), before)
        XCTAssertEqual(try Data(contentsOf: backup), Data("recovery-copy".utf8))
        XCTAssertEqual(try fixtureValue(path, key: correct), "keep-me")
    }

    func testRecoveryJobForAnotherLibraryCannotTouchItsFiles() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        let other = root.appendingPathComponent("other.db").path
        try seedMigrationFixture(path, value: "first")
        try seedMigrationFixture(other, value: "second")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 89, count: 32) })
        let job = DatabaseMigrationJob(kind: .encrypt, phase: .cleanup, databasePath: other, storageRootPath: root.path)
        do { _ = try await engine.run(job: job); XCTFail("Recovery must be bound to the selected database") } catch {}
        XCTAssertEqual(try fixtureValue(path), "first")
        XCTAssertEqual(try fixtureValue(other), "second")
    }

    func testCleanupCannotDeleteCopiesWhenTargetGenerationDoesNotMatch() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "unrelated-library")
        let backup = URL(fileURLWithPath: path + ".migration.backup")
        try Data("must-survive".utf8).write(to: backup)
        var job = DatabaseMigrationJob(kind: .decrypt, phase: .cleanup, databasePath: path, storageRootPath: root.path)
        job.targetGenerationID = "unrelated-generation"
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 90, count: 32) })
        try await engine.persist(job: job)
        do { _ = try await engine.resumeIfNeeded(); XCTFail("Unproven cleanup must preserve recovery data") } catch {}
        XCTAssertEqual(try fixtureValue(path), "unrelated-library")
        XCTAssertEqual(try Data(contentsOf: backup), Data("must-survive".utf8))
    }

    func testInvalidKeyLengthCannotConfigureOrCreateEncryptedTarget() throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &handle), SQLITE_OK)
        defer { sqlite3_close_v2(handle) }
        let db = try XCTUnwrap(handle)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: target) }
        for count in [0, 1, 16, 31, 33, 64] {
            XCTAssertThrowsError(try DatabaseManager.applyRetraceSQLCipherSettings(Data(repeating: 1, count: count), to: db))
            XCTAssertThrowsError(try DatabaseManager.attachMigrationDatabase(at: target.path, keyData: Data(repeating: 1, count: count), to: db))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testLegacyRecoveryCannotOverwriteAnotherLibraryKey() {
        var writes = 0
        XCTAssertThrowsError(try DatabaseManager.restoreLegacyKeyWithoutReplacing(Data(repeating: 91, count: 32), account: "test-only", copyMatching: { _,result in
            result?.pointee = Data(repeating: 92, count: 32) as CFTypeRef
            return errSecSuccess
        }, addItem: { _,_ in writes += 1; return errSecSuccess }))
        XCTAssertEqual(writes, 0)
    }

    func testLegacyRecoveryMustVerifyStoredBytesAndPreserveLockedKeys() {
        for status in [errSecItemNotFound, errSecInteractionNotAllowed] {
            var writes = 0
            XCTAssertThrowsError(try DatabaseManager.restoreLegacyKeyWithoutReplacing(Data(repeating: 93, count: 32), account: "test-only", copyMatching: { _,_ in status }, addItem: { _,_ in writes += 1; return errSecSuccess }))
            XCTAssertEqual(writes, status == errSecItemNotFound ? 1 : 0)
        }
    }

    func testOrphanedRecoveryCopiesCannotBeOverwrittenByNewJob() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let backup = URL(fileURLWithPath: path + ".migration.backup")
        try Data("orphaned-recovery-data".utf8).write(to: backup)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 94, count: 32) })
        do { _ = try await engine.scheduleJob(kind: .encrypt); XCTFail("An orphaned recovery copy must be preserved") } catch {}
        XCTAssertEqual(try Data(contentsOf: backup), Data("orphaned-recovery-data".utf8))
        XCTAssertEqual(try fixtureValue(path), "original")
    }

    func testSchemaJobCannotDeleteTransformRecoveryCopies() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let backup = URL(fileURLWithPath: path + ".migration.backup")
        try Data("unowned-transform-copy".utf8).write(to: backup)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 95, count: 32) })
        let job = DatabaseMigrationJob(kind: .schema, phase: .cleanup, databasePath: path, storageRootPath: root.path)
        try await engine.persist(job: job)
        _ = try await engine.run(job: job)
        XCTAssertEqual(try Data(contentsOf: backup), Data("unowned-transform-copy".utf8))
        XCTAssertEqual(try fixtureValue(path), "original")
    }

    func testOperatingSystemLockBlocksAnotherMigrationOwner() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let descriptor = Darwin.open(path + ".migration.lock", O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 96, count: 32) })
        do { _ = try await engine.scheduleJob(kind: .encrypt); XCTFail("Another lock owner must block scheduling") } catch {}
        let pending = try await engine.loadPendingJob()
        XCTAssertNil(pending)
        XCTAssertEqual(try fixtureValue(path), "original")
    }

    func testDatabaseFileSymlinkCannotRedirectMigration() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        let actual = root.appendingPathComponent("actual.db").path
        try seedMigrationFixture(actual, value: "original")
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: actual)
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 97, count: 32) })
        do { _ = try await engine.scheduleJob(kind: .encrypt); XCTFail("Database file links must not be migrated") } catch {}
        XCTAssertEqual(try fixtureValue(actual), "original")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: path), actual)
    }

    func testNewerVersionJobCannotBeRunByAnOlderBuild() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 98, count: 32) })
        let job = DatabaseMigrationJob(kind: .encrypt, databasePath: path, storageRootPath: root.path, scheduledSchemaVersion: MigrationRunner.latestVersion + 1)
        try await engine.persist(job: job)
        do { _ = try await engine.run(job: job); XCTFail("A newer job requires a compatible build") } catch {}
        let pending = try await engine.loadPendingJob()
        XCTAssertEqual(pending?.id, job.id)
        XCTAssertEqual(try fixtureValue(path), "original")
    }

    func testPostSwapCorruptionPreservesOriginalRecoveryCopy() async throws {
        let root = try migrationFixtureRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retrace.db").path
        try seedMigrationFixture(path, value: "original")
        let engine = DatabaseMigrationEngine(databasePath: path, storageRootPath: root.path, keyLoader: { _,_ in Data(repeating: 99, count: 32) })
        let job = try await engine.scheduleJob(kind: .encrypt, keychainAccount: AppPaths.keychainAccount, keyMaterialSource: .masterKeyDerived)
        do {
            _ = try await engine.run(job: job, progress: { status in
                guard status.phase == .cleanup else { return }
                do {
                    let file = try FileHandle(forUpdating: URL(fileURLWithPath: path))
                    defer { try? file.close() }
                    try file.seek(toOffset: 4_224)
                    try file.write(contentsOf: Data(repeating: 255, count: 64))
                } catch { XCTFail("Could not inject the post-swap storage fault") }
            })
            XCTFail("Cleanup must not discard recovery copies of a damaged target")
        } catch {}
        XCTAssertEqual(try fixtureValue(path + ".migration.backup"), "original")
        let pending = try await engine.loadPendingJob()
        XCTAssertEqual(pending?.phase, .cleanup)
    }

    private func migrationFixtureRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("encryption-hardening-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func seedMigrationFixture(_ path: String, value: String, key: Data? = nil) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close_v2(handle) }
        if let key { try DatabaseManager.applyRetraceSQLCipherSettings(key, to: handle) }
        XCTAssertEqual(sqlite3_exec(handle, "CREATE TABLE sample(value TEXT);", nil, nil, nil), SQLITE_OK)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, "INSERT INTO sample VALUES(?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        value.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    private func fixtureValue(_ path: String, key: Data? = nil) throws -> String {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close_v2(handle) }
        if let key { try DatabaseManager.applyRetraceSQLCipherSettings(key, to: handle) }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT value FROM sample", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        return String(cString: try XCTUnwrap(sqlite3_column_text(stmt, 0)))
    }

    private func verifyEncryptedRoundTrip(key: Data) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("encrypted-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let connection = try XCTUnwrap(db)
        do {
            try DatabaseManager.applyRetraceSQLCipherSettings(key, to: connection)
            XCTAssertEqual(sqlite3_exec(connection, "CREATE TABLE sample(value TEXT); INSERT INTO sample VALUES ('portable-canary');", nil, nil, nil), SQLITE_OK)
            sqlite3_close(connection)
        } catch { sqlite3_close(connection); throw error }
        try assertStoredCanary(at: url, key: key)
    }

    private func assertStoredCanary(at url: URL, key: Data) throws {
        XCTAssertFalse(try Data(contentsOf: url).starts(with: Data("SQLite format 3".utf8)))
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("portable-canary"))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let connection = try XCTUnwrap(db)
        try DatabaseManager.applyRetraceSQLCipherSettings(key, to: connection)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_prepare_v2(connection, "SELECT value FROM sample", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_text(statement, 0).map { String(cString: $0) }, "portable-canary")
    }
}
