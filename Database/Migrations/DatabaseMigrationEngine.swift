import Foundation
import SQLCipher
import Shared
import Darwin
import CryptoKit

public actor DatabaseMigrationEngine {
    private static let migrationDirectoryName = "Migration"
    private static let jobFileName = "database_migration_job.json"
    private static let sourceThroughputBytesPerSecond: Double = 80 * 1024 * 1024

    private let fileManager = FileManager.default
    private let defaultDatabasePath: String
    private let defaultStorageRootPath: String
    private let appSupportRootPath: String

    private let keyLoader: @Sendable (String, DatabaseKeyMaterialSource?) throws -> Data
    private let beforeReplacingDatabase: @Sendable () throws -> Void
    private let beforeVerifyingDatabase: @Sendable () throws -> Void
    private let beforeRemovingArtifact: @Sendable (URL) throws -> Void

    public init(
        databasePath: String = AppPaths.databasePath,
        storageRootPath: String = AppPaths.expandedStorageRoot
    ) {
        self.appSupportRootPath = AppPaths.expandedAppSupportRoot
        self.keyLoader = { try DatabaseManager.loadDatabaseKeyFromKeychain(account: $0, source: $1) }
        self.beforeReplacingDatabase = {}
        self.beforeVerifyingDatabase = {}
        self.beforeRemovingArtifact = { _ in }
        self.defaultDatabasePath = NSString(string: databasePath).expandingTildeInPath
        self.defaultStorageRootPath = NSString(string: storageRootPath).expandingTildeInPath
    }

    // Fault injection observes real filesystem operations; production always uses atomic rename.
    init(databasePath: String, storageRootPath: String,
         beforeReplacingDatabase: @escaping @Sendable () throws -> Void = {},
         beforeRemovingArtifact: @escaping @Sendable (URL) throws -> Void = { _ in },
         beforeVerifyingDatabase: @escaping @Sendable () throws -> Void = {},
         keyLoader: @escaping @Sendable (String, DatabaseKeyMaterialSource?) throws -> Data = { try DatabaseManager.loadDatabaseKeyFromKeychain(account: $0, source: $1) }) {
        self.defaultDatabasePath = NSString(string: databasePath).expandingTildeInPath
        self.defaultStorageRootPath = NSString(string: storageRootPath).expandingTildeInPath
        self.appSupportRootPath = storageRootPath
        self.keyLoader = keyLoader
        self.beforeReplacingDatabase = beforeReplacingDatabase
        self.beforeRemovingArtifact = beforeRemovingArtifact
        self.beforeVerifyingDatabase = beforeVerifyingDatabase
    }

    private func loadKey(account: String, source: DatabaseKeyMaterialSource? = nil) throws -> Data {
        try keyLoader(account, source)
    }

    public nonisolated static func jobFileURL(storageRootPath: String) -> URL {
        let expanded = NSString(string: storageRootPath).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
            .appendingPathComponent(migrationDirectoryName, isDirectory: true)
            .appendingPathComponent(jobFileName, isDirectory: false)
    }

    public static func hasPendingJob(storageRootPath: String = AppPaths.expandedStorageRoot) -> Bool {
        let url = jobFileURL(storageRootPath: storageRootPath)
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func loadPendingJob() throws -> DatabaseMigrationJob? {
        let url = Self.jobFileURL(storageRootPath: defaultStorageRootPath)
        guard fileManager.fileExists(atPath: url.path) else {
            return nil
        }

        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DatabaseMigrationJob.self, from: data)
    }

    public func persist(job: DatabaseMigrationJob) throws {
        let migrationLock = try acquireMigrationLock()
        defer { releaseMigrationLock(migrationLock) }
        try validateJobPaths(job)
        if let pending = try loadPendingJob(), pending.id != job.id {
            throw verificationFailure("A different migration owns the recovery state. Its job was not replaced.")
        }
        try persistJob(job)
    }

    private func clearPendingJob() throws {
        let url = Self.jobFileURL(storageRootPath: defaultStorageRootPath)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    public func scheduleJob(
        kind: DatabaseMigrationKind,
        keychainAccount: String? = nil,
        keyMaterialSource: DatabaseKeyMaterialSource? = nil,
        databasePath: String? = nil,
        storageRootPath: String? = nil
    ) throws -> DatabaseMigrationJob {
        let migrationLock = try acquireMigrationLock()
        defer { releaseMigrationLock(migrationLock) }
        if var pending = try loadPendingJob(), pending.phase != .completed {
            // Explicit retry of the same failed operation keeps its recovery ID.
            // A different operation must never overwrite unresolved artifacts.
            guard pending.phase == .failed, pending.kind == kind,
                  pending.keychainAccount == keychainAccount,
                  pending.keyMaterialSource == keyMaterialSource,
                  databasePath == nil, storageRootPath == nil else {
                throw verificationFailure("A migration already needs attention. Resume or resolve it before scheduling another migration.")
            }
            try validateJobPaths(pending)
            pending.phase = .preflight
            pending.updatedAt = Date()
            pending.lastMessage = "Retrying migration from the current source database"
            try persistJob(pending)
            return pending
        }
        if try loadPendingJob() == nil {
            for suffix in [".migration.shadow_a", ".migration.shadow_b", ".migration.backup"] {
                guard !fileManager.fileExists(atPath: defaultDatabasePath + suffix) else {
                    throw verificationFailure("Recovery copies exist without a migration job. Keep these files intact and resolve the previous migration before starting another.")
                }
            }
        }
        let dbPath = NSString(string: databasePath ?? defaultDatabasePath).expandingTildeInPath
        let rootPath = NSString(string: storageRootPath ?? defaultStorageRootPath).expandingTildeInPath
        var job = DatabaseMigrationJob(
            kind: kind,
            databasePath: dbPath,
            storageRootPath: rootPath,
            scheduledSchemaVersion: MigrationRunner.latestVersion,
            keychainAccount: keychainAccount,
            keyMaterialSource: keyMaterialSource
        )

        try validateJobPaths(job)
        let footprint = try sourceFootprintBytes(databasePath: dbPath)
        job.observedFootprintBytes = footprint
        job.requiredFreeSpaceBytes = requiredFreeSpace(forFootprintBytes: footprint, kind: kind)
        job.estimatedDurationSeconds = estimateDuration(forFootprintBytes: footprint, kind: kind)
        job.lastMessage = "Scheduled"

        try persistJob(job)
        return job
    }

    public func markInterrupted(reason: String) throws {
        guard var job = try loadPendingJob(), !job.isTerminal else { return }
        job.interruptionReason = reason
        job.updatedAt = Date()
        job.lastMessage = "Interrupted: \(reason)"
        try persistJob(job)
    }

    public func resumeIfNeeded(
        progress: (@Sendable (DatabaseMigrationStatus) -> Void)? = nil
    ) async throws -> DatabaseMigrationJob? {
        guard let job = try loadPendingJob(), !job.isTerminal else {
            return nil
        }
        return try await run(job: job, progress: progress)
    }

    public func run(
        job: DatabaseMigrationJob,
        progress: (@Sendable (DatabaseMigrationStatus) -> Void)? = nil
    ) async throws -> DatabaseMigrationJob {
        let migrationLock = try acquireMigrationLock()
        defer { releaseMigrationLock(migrationLock) }
        try validateJobPaths(job)
        guard job.phase != .failed else {
            throw verificationFailure("This migration previously failed. Retry the same operation from Settings after resolving the error.")
        }
        if let version = job.scheduledSchemaVersion, version > MigrationRunner.latestVersion {
            throw verificationFailure("This migration was created by a newer Retrace version. Use that version or newer; recovery copies were left untouched.")
        }
        if let pending = try loadPendingJob(), pending.id != job.id {
            throw verificationFailure("A different migration owns the recovery state. Reload the pending job before continuing.")
        }
        var sourceLock: OpaquePointer?
        defer {
            if let sourceLock {
                sqlite3_exec(sourceLock, "ROLLBACK;", nil, nil, nil)
                sqlite3_close_v2(sourceLock)
            }
        }
        var job = job
        if job.kind != .schema, !job.isTerminal,
           job.phase != .cleanup,
           !(try swapAlreadyApplied(job: job, sourceURL: URL(fileURLWithPath: job.databasePath), shadowB: shadowBURL(for: job))) {
            // After a crash the app may have accepted writes. Never promote a
            // persisted shadow from an earlier run over the current live source.
            job.phase = .preflight
        }
        if job.startedAt == nil {
            job.startedAt = Date()
        }
        job.updatedAt = Date()
        job.interruptionReason = nil
        try normalizePendingTransformJobForCurrentBuild(&job)
        if job.scheduledSchemaVersion == nil {
            job.scheduledSchemaVersion = MigrationRunner.latestVersion
        }
        try persistJob(job)
        emit(job: job, progress: progress)

        do {
            while !job.isTerminal {
                try Task.checkCancellation()
                switch job.phase {
                case .preflight:
                    try performPreflight(job: &job)
                    if job.kind != .schema {
                        sourceLock = try lockSourceForMigration(job: job)
                    }
                    job.phase = .shadowA
                case .shadowA:
                    try performShadowACopy(job: &job)
                    job.phase = .shadowBTransform
                case .shadowBTransform:
                    try await performTransform(job: &job)
                    job.phase = .verify
                case .verify:
                    try performVerification(job: &job)
                    job.phase = .swap
                case .swap:
                    try performSwap(job: &job)
                    if let locked = sourceLock {
                        sqlite3_exec(locked, "ROLLBACK;", nil, nil, nil)
                        sqlite3_close_v2(locked)
                        sourceLock = nil
                    }
                    job.phase = .cleanup
                case .cleanup:
                    try performCleanup(job: &job)
                    job.phase = .completed
                    job.completedAt = Date()
                case .completed:
                    break
                case .failed:
                    break
                }

                job.updatedAt = Date()
                try persistJob(job)
                emit(job: job, progress: progress)
            }
        } catch {
            // Replacement is atomic and cleanup is idempotent. Keep those phases
            // resumable so an interruption never discards the recovery context.
            if job.phase == .swap {
                // The app may reopen the original database and accept writes after
                // failure. Rebuild from that live state instead of swapping a stale copy.
                let applied = (try? swapAlreadyApplied(job: job, sourceURL: URL(fileURLWithPath: job.databasePath), shadowB: shadowBURL(for: job))) == true
                job.phase = applied ? .cleanup : .preflight
            } else if job.phase != .cleanup {
                job.phase = .failed
            }
            job.lastError = error.localizedDescription
            job.lastMessage = "Failed: \(error.localizedDescription)"
            job.updatedAt = Date()
            try? persistJob(job)
            emit(job: job, progress: progress)
            throw error
        }

        if job.phase == .completed {
            try? clearPendingJob()
            emitInactive(progress: progress)
        }

        return job
    }

    public func estimateDuration(forFootprintBytes footprintBytes: Int64, kind: DatabaseMigrationKind) -> TimeInterval {
        switch kind {
        case .encrypt, .decrypt:
            // Copy, export, full-content verification, rollback backup and the
            // post-swap integrity pass all perform I/O over the database.
            let copiedBytes = max(Double(footprintBytes) * 9.0, 1)
            return max(45, copiedBytes / Self.sourceThroughputBytesPerSecond)
        case .schema:
            return 30
        }
    }

    public func requiredFreeSpace(
        forFootprintBytes footprintBytes: Int64,
        kind: DatabaseMigrationKind = .encrypt
    ) -> Int64 {
        let safeFootprint = max(footprintBytes, 0)
        let headroom = max(Int64(512 * 1024 * 1024), safeFootprint / 10)
        switch kind {
        case .encrypt, .decrypt:
            // Peak usage keeps the live source DB plus shadow A, shadow B,
            // and the rollback backup created during swap.
            let (copies, copyOverflow) = safeFootprint.multipliedReportingOverflow(by: 3)
            let (required, totalOverflow) = copies.addingReportingOverflow(headroom)
            return copyOverflow || totalOverflow ? Int64.max : required
        case .schema:
            return headroom
        }
    }

    public func sourceFootprintBytes(databasePath: String? = nil) throws -> Int64 {
        let dbPath = NSString(string: databasePath ?? defaultDatabasePath).expandingTildeInPath
        let dbURL = URL(fileURLWithPath: dbPath)
        let walURL = URL(fileURLWithPath: dbPath + "-wal")
        let shmURL = URL(fileURLWithPath: dbPath + "-shm")

        return try allocatedFileSizeIfPresent(at: dbURL)
            + allocatedFileSizeIfPresent(at: walURL)
            + allocatedFileSizeIfPresent(at: shmURL)
    }

    public func detectPendingSchemaMigration(
        databasePath: String? = nil,
        keychainAccount: String? = nil
    ) throws -> Bool {
        let dbPath = NSString(string: databasePath ?? defaultDatabasePath).expandingTildeInPath
        guard fileManager.fileExists(atPath: dbPath) else {
            return false
        }

        var db: OpaquePointer?
        defer {
            if let db {
                sqlite3_close_v2(db)
            }
        }

        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            return false
        }

        let encryptionState = DatabaseManager.databaseFileEncryptionState(at: dbPath)
        if encryptionState.isEncrypted {
            let resolution = try DatabaseManager.resolveDatabaseConnection(
                at: dbPath,
                preferredEncrypted: true,
                encryptedKeyAccounts: [keychainAccount ?? AppPaths.keychainAccount]
            )
            try DatabaseManager.applyDatabaseConnectionResolution(resolution, to: db)
        }

        let currentVersion = try currentSchemaVersion(db: db)
        return currentVersion < MigrationRunner.latestVersion
    }

    // MARK: - Internal Phases

    private func performPreflight(job: inout DatabaseMigrationJob) throws {
        job.lastMessage = "Running migration preflight"

        if job.kind != .schema {
            try ensureWALCheckpointed(
                path: job.databasePath,
                keychainAccount: job.keychainAccount,
                keyMaterialSource: job.keyMaterialSource
            )
        }

        let footprint = try sourceFootprintBytes(databasePath: job.databasePath)
        let required = requiredFreeSpace(forFootprintBytes: footprint, kind: job.kind)
        let available = try availableCapacityBytes(at: URL(fileURLWithPath: job.databasePath).deletingLastPathComponent())

        job.observedFootprintBytes = footprint
        job.requiredFreeSpaceBytes = required
        job.estimatedDurationSeconds = estimateDuration(
            forFootprintBytes: footprint,
            kind: job.kind
        )

        guard available >= required else {
            let shortfall = required - available
            throw DatabaseError.connectionFailed(
                underlying: "Insufficient disk space for database migration kind=\(job.kind.rawValue) (required=\(required), available=\(available), shortfall=\(shortfall))"
            )
        }

        job.bytesProcessed = 0
    }

    private func performShadowACopy(job: inout DatabaseMigrationJob) throws {
        job.lastMessage = "Creating shadow database copy"
        guard job.kind != .schema else {
            return
        }

        let sourceURL = URL(fileURLWithPath: job.databasePath)
        let shadowAURL = shadowAURL(for: job)
        try copyReplacing(sourceURL, shadowAURL)

        job.bytesProcessed = try allocatedFileSizeIfPresent(at: shadowAURL)
    }

    private func performTransform(job: inout DatabaseMigrationJob) async throws {
        switch job.kind {
        case .schema:
            job.lastMessage = "Applying schema migrations"
            try await runSchemaMigration(job: job)
        case .encrypt:
            job.lastMessage = "Transforming database to encrypted format"
            job.targetGenerationID = try transformDatabase(job: job, toEncrypted: true)
        case .decrypt:
            job.lastMessage = "Transforming database to plaintext format"
            job.targetGenerationID = try transformDatabase(job: job, toEncrypted: false)
        }

        let targetPath: String = {
            switch job.kind {
            case .schema:
                return job.databasePath
            case .encrypt, .decrypt:
                return shadowBURL(for: job).path
            }
        }()

        job.bytesProcessed = try allocatedFileSizeIfPresent(at: URL(fileURLWithPath: targetPath))
    }

    private func performVerification(job: inout DatabaseMigrationJob) throws {
        try beforeVerifyingDatabase()
        job.lastMessage = "Verifying migrated database"

        switch job.kind {
        case .schema:
            let encryptionState = DatabaseManager.databaseFileEncryptionState(at: job.databasePath)
            let db = try openVerificationDatabase(
                at: job.databasePath,
                isEncrypted: encryptionState.isEncrypted,
                keychainAccount: encryptionState.isEncrypted ? (job.keychainAccount ?? AppPaths.keychainAccount) : nil,
                keyMaterialSource: job.keyMaterialSource
            )
            defer { sqlite3_close_v2(db) }

            try verifyIntegrity(of: db, label: "schema-migrated database")
            _ = try queryInt(db: db, sql: "SELECT COUNT(*) FROM sqlite_master;")

            let currentVersion = try currentSchemaVersion(db: db)
            guard currentVersion >= MigrationRunner.latestVersion else {
                throw DatabaseError.migrationFailed(
                    version: currentVersion,
                    underlying: "Schema migration verification failed (expected >= \(MigrationRunner.latestVersion))"
                )
            }

        case .encrypt:
            let sourceDB = try openVerificationDatabase(
                at: shadowAURL(for: job).path,
                isEncrypted: false,
                keychainAccount: nil,
                keyMaterialSource: nil
            )
            defer { sqlite3_close_v2(sourceDB) }
            let targetDB = try openVerificationDatabase(
                at: shadowBURL(for: job).path,
                isEncrypted: true,
                keychainAccount: job.keychainAccount ?? AppPaths.keychainAccount,
                keyMaterialSource: job.keyMaterialSource
            )
            defer { sqlite3_close_v2(targetDB) }

            try verifyIntegrity(of: sourceDB, label: "shadow source database")
            try verifyIntegrity(of: targetDB, label: "encrypted migrated database")
            try verifyLogicalTableParity(sourceDB: sourceDB, targetDB: targetDB, job: job)

        case .decrypt:
            let sourceDB = try openVerificationDatabase(
                at: shadowAURL(for: job).path,
                isEncrypted: true,
                keychainAccount: job.keychainAccount ?? AppPaths.keychainAccount,
                keyMaterialSource: job.keyMaterialSource
            )
            defer { sqlite3_close_v2(sourceDB) }
            let targetDB = try openVerificationDatabase(
                at: shadowBURL(for: job).path,
                isEncrypted: false,
                keychainAccount: nil,
                keyMaterialSource: nil
            )
            defer { sqlite3_close_v2(targetDB) }

            try verifyIntegrity(of: sourceDB, label: "shadow source database")
            try verifyIntegrity(of: targetDB, label: "plaintext migrated database")
            try verifyLogicalTableParity(sourceDB: sourceDB, targetDB: targetDB, job: job)
        }
    }

    private func performSwap(job: inout DatabaseMigrationJob) throws {
        job.lastMessage = "Swapping migrated database into place"
        guard job.kind != .schema else {
            return
        }

        let sourceURL = URL(fileURLWithPath: job.databasePath)
        let shadowB = shadowBURL(for: job)
        let backup = backupURL(for: job)
        if try swapAlreadyApplied(job: job, sourceURL: sourceURL, shadowB: shadowB) {
            job.lastMessage = "Detected prior swap completion; advancing to cleanup"
            // This is the new live database. Its WAL may contain writes made
            // after a previous attempt reopened the app; never delete it here.
            return
        }

        if job.kind == .encrypt, job.keyMaterialSource != .masterKeyDerived {
            let account = job.keychainAccount ?? AppPaths.keychainAccount
            if account != AppPaths.keychainAccount {
                try DatabaseManager.restoreLegacyDatabaseKey(loadKey(account: account, source: .legacyDatabaseKey))
            }
        }

        do {
            // Preflight checkpointed the old generation and all app connections
            // are drained. Remove its sidecars before replacing the pathname.
            try removeIfPresent(URL(fileURLWithPath: sourceURL.path + "-wal"))
            try removeIfPresent(URL(fileURLWithPath: sourceURL.path + "-shm"))
            if fileManager.fileExists(atPath: sourceURL.path) {
                try copyReplacing(sourceURL, backup)
            }
            try synchronizeFile(at: backup.path)
            try synchronizeFile(at: shadowB.path)
            try beforeReplacingDatabase()
            // Both files are siblings. POSIX rename replaces the live pathname atomically:
            // readers see either the original or the verified target, including on crash.
            guard Darwin.rename(shadowB.path, sourceURL.path) == 0 else {
                throw DatabaseError.connectionFailed(underlying: "Atomic database replacement failed (errno: \(errno))")
            }
            try synchronizeFile(at: sourceURL.deletingLastPathComponent().path)
        } catch {
            // Retain all key material even when replacement fails. A synchronized
            // key may already protect a library on another Mac.
            throw error
        }
    }


    private func performCleanup(job: inout DatabaseMigrationJob) throws {
        job.lastMessage = "Cleaning migration artifacts"
        // A schema job never owns transform copies left by another operation.
        guard job.kind != .schema else { return }
        if job.kind != .schema {
            guard try swapAlreadyApplied(job: job, sourceURL: URL(fileURLWithPath: job.databasePath), shadowB: shadowBURL(for: job)) else {
                throw verificationFailure("Cannot confirm the migrated database generation. Recovery copies have been preserved; do not delete or replace them.")
            }
            let live = try openVerificationDatabase(at: job.databasePath, isEncrypted: job.kind == .encrypt,
                keychainAccount: job.keychainAccount, keyMaterialSource: job.keyMaterialSource)
            defer { sqlite3_close_v2(live) }
            try verifyIntegrity(of: live, label: "live migrated database before recovery-copy cleanup")
        }

        // A successful encryption must not silently leave plaintext copies behind.
        for artifact in [shadowAURL(for: job), shadowBURL(for: job), backupURL(for: job)] {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let url = URL(fileURLWithPath: artifact.path + suffix)
                if fileManager.fileExists(atPath: url.path) {
                    try beforeRemovingArtifact(url)
                    try removeIfPresent(url)
                }
            }
        }

        try synchronizeFile(at: URL(fileURLWithPath: job.databasePath).deletingLastPathComponent().path)
        // Database cleanup never deletes Keychain entries. A synced key may
        // still unlock another library or an offline backup.
    }

    // MARK: - Helpers

    private func transformDatabase(job: DatabaseMigrationJob, toEncrypted: Bool) throws -> String {
        let sourcePath = shadowAURL(for: job).path
        let targetPath = shadowBURL(for: job).path
        let targetURL = URL(fileURLWithPath: targetPath)

        try removeIfPresent(targetURL)
        for suffix in ["-wal", "-shm", "-journal"] {
            try removeIfPresent(URL(fileURLWithPath: targetPath + suffix))
        }
        try fileManager.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !fileManager.fileExists(atPath: targetPath),
           !fileManager.createFile(atPath: targetPath, contents: Data(), attributes: [.posixPermissions: 0o600]) {
            throw DatabaseError.connectionFailed(
                underlying: "Failed to create migration target database at \(targetPath)"
            )
        }

        var db: OpaquePointer?
        defer {
            if let db {
                sqlite3_close_v2(db)
            }
        }

        guard sqlite3_open_v2(sourcePath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            throw DatabaseError.connectionFailed(underlying: "Failed to open shadow source database")
        }

        try executeSQL(db: db, sql: "PRAGMA temp_store=MEMORY;")
        if !toEncrypted {
            let sourceAccount = job.keychainAccount ?? AppPaths.keychainAccount
            let sourceKey = try loadKey(
                account: sourceAccount,
                source: job.keyMaterialSource
            )
            try applySQLCipherKey(sourceKey, to: db)
        }

        let targetKey: Data?
        if toEncrypted {
            targetKey = try loadKey(
                account: job.keychainAccount ?? AppPaths.keychainAccount,
                source: job.keyMaterialSource
            )
        } else {
            targetKey = nil
        }
        try DatabaseManager.attachMigrationDatabase(at: targetPath, keyData: targetKey, to: db)
        if toEncrypted {
            try executeSQL(
                db: db,
                sql: "PRAGMA migrated.cipher_compatibility = \(DatabaseManager.retraceSQLCipherCompatibility);"
            )
        }
        try executeSQL(db: db, sql: "SELECT sqlcipher_export('migrated');")
        let userVersion = try queryInt(db: db, sql: "PRAGMA main.user_version;")
        let applicationID = try queryInt(db: db, sql: "PRAGMA main.application_id;")
        try executeSQL(db: db, sql: "PRAGMA migrated.user_version = \(userVersion);")
        try executeSQL(db: db, sql: "PRAGMA migrated.application_id = \(applicationID);")
        try executeSQL(db: db, sql: "DETACH DATABASE migrated;")

        let targetKeychainAccount = toEncrypted ? (job.keychainAccount ?? AppPaths.keychainAccount) : nil
        let identity = try DatabaseIdentityStore.rollGeneration(
            at: targetPath,
            keychainAccount: targetKeychainAccount,
            storageRootPath: job.storageRootPath,
            appSupportRootPath: appSupportRootPath,
            keyData: targetKey
        )
        return identity.generationID
    }

    private func runSchemaMigration(job: DatabaseMigrationJob) async throws {
        var db: OpaquePointer?
        defer {
            if let db {
                sqlite3_close_v2(db)
            }
        }

        guard sqlite3_open_v2(job.databasePath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            throw DatabaseError.connectionFailed(underlying: "Failed to open database for schema migration")
        }

        let encryptionState = DatabaseManager.databaseFileEncryptionState(at: job.databasePath)
        if encryptionState.isEncrypted {
            let account = job.keychainAccount ?? AppPaths.keychainAccount
            let keyData = try loadKey(
                account: account,
                source: job.keyMaterialSource
            )
            try applySQLCipherKey(keyData, to: db)
        }

        let runner = MigrationRunner(db: db)
        try await runner.runMigrations()
    }

    private func ensureWALCheckpointed(
        path: String,
        keychainAccount: String?,
        keyMaterialSource: DatabaseKeyMaterialSource?
    ) throws {
        var db: OpaquePointer?
        defer {
            if let db {
                sqlite3_close_v2(db)
            }
        }

        guard fileManager.fileExists(atPath: path) else {
            throw DatabaseError.connectionFailed(
                underlying: "Database file missing before migration preflight: \(path)"
            )
        }

        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            throw DatabaseError.connectionFailed(
                underlying: db.map { String(cString: sqlite3_errmsg($0)) } ?? "Failed to open database for WAL checkpoint"
            )
        }

        let encryptionState = DatabaseManager.databaseFileEncryptionState(at: path)
        if encryptionState.isEncrypted {
            let account = keychainAccount ?? AppPaths.keychainAccount
            let keyData = try loadKey(
                account: account,
                source: keyMaterialSource
            )
            try applySQLCipherKey(keyData, to: db)
        }

        let checkpoint = try runWALCheckpoint(db: db)
        let walURL = URL(fileURLWithPath: path + "-wal")
        let walBytes = try fileSizeIfPresent(at: walURL)

        guard checkpoint.busyFrames == 0, walBytes == 0 else {
            throw DatabaseError.connectionFailed(
                underlying: """
                Unable to fully checkpoint WAL before migration \
                (busy=\(checkpoint.busyFrames), walFrames=\(checkpoint.walFrames), \
                checkpointed=\(checkpoint.checkpointedFrames), walBytes=\(walBytes))
                """
            )
        }

        // SQLite owns the live sidecars. Another connection could write after
        // the checkpoint result, so never unlink WAL/SHM here. The subsequent
        // exclusive DELETE-mode lock drains them through SQLite itself.
    }

    private func swapAlreadyApplied(
        job: DatabaseMigrationJob,
        sourceURL: URL,
        shadowB: URL
    ) throws -> Bool {
        guard !fileManager.fileExists(atPath: shadowB.path) else {
            return false
        }

        guard fileManager.fileExists(atPath: sourceURL.path) else {
            return false
        }

        guard let expectedGeneration = job.targetGenerationID else { return false }
        switch job.kind {
        case .encrypt:
            guard DatabaseManager.databaseFileEncryptionState(at: sourceURL.path) == .encrypted else {
                return false
            }

            for account in [job.keychainAccount, AppPaths.keychainAccount].compactMap({ $0 }) {
                guard let key = try? loadKey(account: account, source: job.keyMaterialSource) else { continue }
                if let identity = try? DatabaseIdentityStore.readIdentity(at: sourceURL.path, keyData: key), identity.generationID == expectedGeneration { return true }
            }
            return false

        case .decrypt:
            return try DatabaseManager.databaseFileEncryptionState(at: sourceURL.path) == .plaintext
                && DatabaseIdentityStore.readIdentity(at: sourceURL.path)?.generationID == expectedGeneration

        case .schema:
            return false
        }
    }

    private func currentSchemaVersion(db: OpaquePointer) throws -> Int {
        let tableExists = try queryInt(
            db: db,
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='schema_migrations';"
        )

        guard tableExists > 0 else {
            return 0
        }

        return try queryInt(db: db, sql: "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;")
    }

    private func openVerificationDatabase(
        at path: String,
        isEncrypted: Bool,
        keychainAccount: String?,
        keyMaterialSource: DatabaseKeyMaterialSource?
    ) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db else {
            throw verificationFailure("Failed to open verification database at \(path)")
        }

        do {
            try executeSQL(db: db, sql: "PRAGMA temp_store=MEMORY;")
            if isEncrypted {
                let account = keychainAccount ?? AppPaths.keychainAccount
                let keyData = try loadKey(
                    account: account,
                    source: keyMaterialSource
                )
                try applySQLCipherKey(keyData, to: db)
            }
            return db
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
    }

    private func verifyIntegrity(of db: OpaquePointer, label: String) throws {
        let rows = try queryStrings(db: db, sql: "PRAGMA integrity_check;")
        guard rows.count == 1, rows.first == "ok" else {
            let details = rows.isEmpty ? "no response" : rows.prefix(5).joined(separator: "; ")
            throw verificationFailure("Integrity check failed for \(label): \(details)")
        }
    }

    private func verifyLogicalTableParity(
        sourceDB: OpaquePointer,
        targetDB: OpaquePointer,
        job: DatabaseMigrationJob
    ) throws {
        let schemaSQL = "SELECT type || ':' || length(name) || ':' || name || ':' || COALESCE(sql, '') FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' AND tbl_name != 'database_identity' ORDER BY type, name;"
        guard try queryStrings(db: sourceDB, sql: schemaSQL) == queryStrings(db: targetDB, sql: schemaSQL),
              (try queryInt(db: sourceDB, sql: "PRAGMA user_version;")) == (try queryInt(db: targetDB, sql: "PRAGMA user_version;")),
              (try queryInt(db: sourceDB, sql: "PRAGMA application_id;")) == (try queryInt(db: targetDB, sql: "PRAGMA application_id;")) else {
            throw verificationFailure("Database schema or metadata changed during migration. The original database has been preserved.")
        }
        let sourceTables = try logicalTableNames(db: sourceDB)
        let targetTables = try logicalTableNames(db: targetDB)
        guard sourceTables == targetTables else {
            throw verificationFailure(
                "Logical table set mismatch during \(job.kind.rawValue) verification (source=\(sourceTables), target=\(targetTables))"
            )
        }

        for tableName in sourceTables {
            let sourceCount = try queryInt(
                db: sourceDB,
                sql: "SELECT COUNT(*) FROM \"\(tableName.sqlIdentifierEscaped())\";"
            )
            let targetCount = try queryInt(
                db: targetDB,
                sql: "SELECT COUNT(*) FROM \"\(tableName.sqlIdentifierEscaped())\";"
            )

            guard sourceCount == targetCount,
                  try tableContentDigest(db: sourceDB, table: tableName) == tableContentDigest(db: targetDB, table: tableName) else {
                throw verificationFailure(
                    "Content parity failed for table '\(tableName)' during \(job.kind.rawValue) verification (source=\(sourceCount), target=\(targetCount))"
                )
            }
        }
    }

    private func logicalTableNames(db: OpaquePointer) throws -> [String] {
        let allTables = try queryStrings(
            db: db,
            sql: """
            SELECT name
            FROM sqlite_master
            WHERE type='table'
              AND (name NOT LIKE 'sqlite_%' OR name = 'sqlite_sequence')
              AND name != 'database_identity'
            ORDER BY name;
            """
        )

        return allTables
    }

    private func emit(
        job: DatabaseMigrationJob,
        progress: (@Sendable (DatabaseMigrationStatus) -> Void)?
    ) {
        guard let progress else { return }
        let normalizedProgress = normalizedProgress(for: job.phase)
        let remaining: TimeInterval?
        if let estimate = job.estimatedDurationSeconds {
            remaining = max(0, estimate * (1 - normalizedProgress))
        } else {
            remaining = nil
        }

        progress(
            DatabaseMigrationStatus(
                isActive: !job.isTerminal,
                jobID: job.id,
                kind: job.kind,
                phase: job.phase,
                progress: normalizedProgress,
                message: job.lastMessage,
                estimatedSecondsRemaining: remaining,
                updatedAt: Date()
            )
        )
    }

    private func emitInactive(progress: (@Sendable (DatabaseMigrationStatus) -> Void)?) {
        progress?(DatabaseMigrationStatus.inactive)
    }

    private struct WALCheckpointStatus {
        let busyFrames: Int
        let walFrames: Int
        let checkpointedFrames: Int
    }

    private func normalizedProgress(for phase: DatabaseMigrationPhase) -> Double {
        switch phase {
        case .preflight:
            return 0.05
        case .shadowA:
            return 0.20
        case .shadowBTransform:
            return 0.55
        case .verify:
            return 0.75
        case .swap:
            return 0.90
        case .cleanup:
            return 0.98
        case .completed:
            return 1.0
        case .failed:
            return 0.0
        }
    }

    private func acquireMigrationLock() throws -> Int32 {
        let lockPath = defaultDatabasePath + ".migration.lock"
        let descriptor = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw verificationFailure("Cannot create the migration lock. Check that the database folder is connected and writable.")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw verificationFailure("Another database migration is running. Close other Retrace instances before retrying.")
        }
        return descriptor
    }

    private func releaseMigrationLock(_ descriptor: Int32) {
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        // Keep the lock inode: unlinking it can let two processes lock different files.
    }

    private func validateJobPaths(_ job: DatabaseMigrationJob) throws {
        guard URL(fileURLWithPath: job.databasePath).standardizedFileURL.path == URL(fileURLWithPath: defaultDatabasePath).standardizedFileURL.path,
              URL(fileURLWithPath: job.storageRootPath).standardizedFileURL.path == URL(fileURLWithPath: defaultStorageRootPath).standardizedFileURL.path else {
            throw verificationFailure("Migration recovery belongs to a different database folder. Reopen the original library before continuing.")
        }
        for path in [job.databasePath, shadowAURL(for: job).path, shadowBURL(for: job).path, backupURL(for: job).path] {
            if let attributes = try? fileManager.attributesOfItem(atPath: path),
               attributes[.type] as? FileAttributeType != .typeRegular {
                throw verificationFailure("A migration database path is not a regular file. Keep the original files intact and select a library without database-file links.")
            }
        }
    }

    private func lockSourceForMigration(job: DatabaseMigrationJob) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(job.databasePath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw verificationFailure("Cannot open the source database for exclusive migration access.")
        }
        do {
            if DatabaseManager.databaseFileEncryptionState(at: job.databasePath).isEncrypted {
                try applySQLCipherKey(loadKey(account: job.keychainAccount ?? AppPaths.keychainAccount, source: job.keyMaterialSource), to: handle)
            }
            // In WAL mode BEGIN EXCLUSIVE still allows readers. DELETE mode
            // requires all old readers/writers to drain before we copy or swap.
            let modes = try queryStrings(db: handle, sql: "PRAGMA journal_mode=DELETE;")
            guard modes == ["delete"] else {
                throw verificationFailure("The database is still in use. Close other Retrace instances and retry; the source has not been replaced.")
            }
            try executeSQL(db: handle, sql: "BEGIN EXCLUSIVE;")
            return handle
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
    }

    private func tableContentDigest(db: OpaquePointer, table: String) throws -> Data {
        let quoted = "\"" + table.sqlIdentifierEscaped() + "\""
        var info: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT * FROM \(quoted) LIMIT 0", -1, &info, nil) == SQLITE_OK,
              let info else { throw verificationFailure("Cannot inspect a table during content verification.") }
        let count = sqlite3_column_count(info)
        let columns = (0..<count).map { String(cString: sqlite3_column_name(info, $0)) }
        sqlite3_finalize(info)
        // BLOB ordering avoids locale/collation ties, and typeof distinguishes
        // NULL, empty strings, blobs and numbers. Primary-key prefixes avoid large
        // sorts for ordinary indexed tables; each result row is hashed immediately.
        var primaryColumns: [(Int, String)] = []
        var metadata: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(quoted))", -1, &metadata, nil) == SQLITE_OK else {
            throw verificationFailure("Cannot inspect primary keys during content verification.")
        }
        while sqlite3_step(metadata) == SQLITE_ROW {
            let position = Int(sqlite3_column_int(metadata, 5))
            if position > 0, let name = sqlite3_column_text(metadata, 1) {
                primaryColumns.append((position, String(cString: name)))
            }
        }
        sqlite3_finalize(metadata)
        let primaryOrder = primaryColumns.sorted { $0.0 < $1.0 }.map { "\"" + $0.1.sqlIdentifierEscaped() + "\"" }
        let stableOrder = columns.map {
            let name = "\"" + $0.sqlIdentifierEscaped() + "\""
            return "typeof(\(name)), CAST(\(name) AS BLOB)"
        }
        let order = (primaryOrder + stableOrder).joined(separator: ",")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT * FROM \(quoted) ORDER BY \(order)", -1, &statement, nil) == SQLITE_OK,
              let statement else { throw verificationFailure("Cannot read a table during content verification.") }
        defer { sqlite3_finalize(statement) }
        var hash = SHA256()
        for column in columns { hash.update(data: Data((column + "\0").utf8)) }
        while true {
            try Task.checkCancellation()
            let rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw verificationFailure("Reading database content failed during verification.") }
            hash.update(data: Data([0xfe]))
            for column in 0..<count {
                let type = sqlite3_column_type(statement, column)
                hash.update(data: Data([UInt8(type)]))
                switch type {
                case SQLITE_INTEGER:
                    var value = sqlite3_column_int64(statement, column).littleEndian
                    withUnsafeBytes(of: &value) { hash.update(data: Data($0)) }
                case SQLITE_FLOAT:
                    var value = sqlite3_column_double(statement, column).bitPattern.littleEndian
                    withUnsafeBytes(of: &value) { hash.update(data: Data($0)) }
                case SQLITE_TEXT, SQLITE_BLOB:
                    let size = sqlite3_column_bytes(statement, column)
                    var length = UInt64(size).littleEndian
                    withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
                    if size > 0, let bytes = sqlite3_column_blob(statement, column) {
                        hash.update(data: Data(bytes: bytes, count: Int(size)))
                    }
                default: break
                }
            }
        }
        return Data(hash.finalize())
    }

    private func shadowAURL(for job: DatabaseMigrationJob) -> URL {
        URL(fileURLWithPath: job.databasePath + ".migration.shadow_a")
    }

    private func shadowBURL(for job: DatabaseMigrationJob) -> URL {
        URL(fileURLWithPath: job.databasePath + ".migration.shadow_b")
    }

    private func backupURL(for job: DatabaseMigrationJob) -> URL {
        URL(fileURLWithPath: job.databasePath + ".migration.backup")
    }

    private func normalizePendingTransformJobForCurrentBuild(_ job: inout DatabaseMigrationJob) throws {
        guard job.kind != .schema, job.phase != .preflight else {
            return
        }
        guard let scheduledSchemaVersion = job.scheduledSchemaVersion,
              scheduledSchemaVersion < MigrationRunner.latestVersion else {
            return
        }

        let sourceURL = URL(fileURLWithPath: job.databasePath)
        let shadowB = shadowBURL(for: job)
        if try swapAlreadyApplied(job: job, sourceURL: sourceURL, shadowB: shadowB) {
            return
        }

        let sourceKeychainAccount: String? = {
            switch job.kind {
            case .encrypt:
                return nil
            case .decrypt:
                return job.keychainAccount ?? AppPaths.keychainAccount
            case .schema:
                return job.keychainAccount
            }
        }()

        guard try detectPendingSchemaMigration(
            databasePath: job.databasePath,
            keychainAccount: sourceKeychainAccount
        ) else {
            return
        }

        try removeTransformArtifacts(for: job)
        job.phase = .preflight
        job.bytesProcessed = 0
        job.lastMessage = "Discarded partial migrated database after build upgrade; restarting from live source"
        job.updatedAt = Date()

        Log.warning(
            "[DatabaseMigrationEngine] Discarded partial \(job.kind.rawValue) artifacts because a newer build requires a schema migration on the live source database",
            category: .database
        )
    }

    private func removeTransformArtifacts(for job: DatabaseMigrationJob) throws {
        try removeIfPresent(shadowAURL(for: job))
        try removeIfPresent(URL(fileURLWithPath: shadowAURL(for: job).path + "-wal"))
        try removeIfPresent(URL(fileURLWithPath: shadowAURL(for: job).path + "-shm"))
        try removeIfPresent(shadowBURL(for: job))
        try removeIfPresent(URL(fileURLWithPath: shadowBURL(for: job).path + "-wal"))
        try removeIfPresent(URL(fileURLWithPath: shadowBURL(for: job).path + "-shm"))
        try removeIfPresent(backupURL(for: job))
    }

    private func persistJob(_ job: DatabaseMigrationJob) throws {
        let url = Self.jobFileURL(storageRootPath: job.storageRootPath)
        let parent = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: parent.path) {
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(job)
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try synchronizeFile(at: url.path)
        try synchronizeFile(at: parent.path)
    }

    private func synchronizeFile(at path: String) throws {
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw verificationFailure("Cannot open a migration artifact for durable storage. The migration must be retried.") }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw verificationFailure("Cannot safely flush migration data to this disk. Check the storage device before retrying; recovery copies are preserved.")
        }
    }

    private func executeSQL(db: OpaquePointer, sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        defer {
            sqlite3_free(errorMessage)
        }

        guard sqlite3_exec(db, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "Unknown SQL error"
            throw DatabaseError.queryFailed(query: sql, underlying: message)
        }
    }

    private func queryInt(db: OpaquePointer, sql: String) throws -> Int {
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
        }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(
                query: sql,
                underlying: String(cString: sqlite3_errmsg(db))
            )
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No rows")
        }

        return Int(sqlite3_column_int64(statement, 0))
    }

    private func queryStrings(db: OpaquePointer, sql: String) throws -> [String] {
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
        }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(
                query: sql,
                underlying: String(cString: sqlite3_errmsg(db))
            )
        }

        var rows: [String] = []
        while true {
            let stepResult = sqlite3_step(statement)
            switch stepResult {
            case SQLITE_ROW:
                let value = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
                rows.append(value)
            case SQLITE_DONE:
                return rows
            default:
                throw DatabaseError.queryFailed(
                    query: sql,
                    underlying: String(cString: sqlite3_errmsg(db))
                )
            }
        }
    }

    private func runWALCheckpoint(db: OpaquePointer) throws -> WALCheckpointStatus {
        let sql = "PRAGMA wal_checkpoint(TRUNCATE);"
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
        }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(
                query: sql,
                underlying: String(cString: sqlite3_errmsg(db))
            )
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No rows")
        }

        return WALCheckpointStatus(
            busyFrames: Int(sqlite3_column_int(statement, 0)),
            walFrames: Int(sqlite3_column_int(statement, 1)),
            checkpointedFrames: Int(sqlite3_column_int(statement, 2))
        )
    }

    private func verificationFailure(_ underlying: String) -> DatabaseError {
        .migrationFailed(version: MigrationRunner.latestVersion, underlying: underlying)
    }

    private func applySQLCipherKey(_ keyData: Data, to db: OpaquePointer) throws {
        try DatabaseManager.applyRetraceSQLCipherSettings(keyData, to: db)
    }

    private func copyReplacing(_ source: URL, _ destination: URL) throws {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        for suffix in ["-wal", "-shm", "-journal"] {
            try removeIfPresent(URL(fileURLWithPath: destination.path + suffix))
        }
        try fileManager.copyItem(at: source, to: destination)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    private func removeIfPresent(_ url: URL) throws {
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    private func availableCapacityBytes(at rootURL: URL) throws -> Int64 {
        do {
            let values = try rootURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let capacity = values.volumeAvailableCapacityForImportantUsage {
                return Int64(capacity)
            }

            let fsValues = try fileManager.attributesOfFileSystem(forPath: rootURL.path)
            if let free = fsValues[.systemFreeSize] as? NSNumber {
                return free.int64Value
            }

            return 0
        } catch {
            throw StorageError.fileReadFailed(path: rootURL.path, underlying: error.localizedDescription)
        }
    }

    private func allocatedFileSizeIfPresent(at url: URL) throws -> Int64 {
        guard fileManager.fileExists(atPath: url.path) else {
            return 0
        }

        let values = try url.resourceValues(forKeys: [
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ])

        if let totalAllocated = values.totalFileAllocatedSize {
            return Int64(max(totalAllocated, values.fileSize ?? 0))
        }
        if let allocated = values.fileAllocatedSize {
            return Int64(max(allocated, values.fileSize ?? 0))
        }
        if let size = values.fileSize {
            return Int64(size)
        }
        return 0
    }

    private func fileSizeIfPresent(at url: URL) throws -> Int64 {
        guard fileManager.fileExists(atPath: url.path) else {
            return 0
        }

        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let fileSize = attributes[.size] as? NSNumber
        return fileSize?.int64Value ?? 0
    }
}

private extension Data {
    func hexEncodedString() -> String {
        map { String(format: "%02hhx", $0) }.joined()
    }
}

private extension String {
    func sqlEscaped() -> String {
        replacingOccurrences(of: "'", with: "''")
    }

    func sqlIdentifierEscaped() -> String {
        replacingOccurrences(of: "\"", with: "\"\"")
    }
}
