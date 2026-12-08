import SwiftUI
import LocalAuthentication
import Shared
import App
import Database
import AppKit
import UniformTypeIdentifiers

enum DatabaseMigrationWizardStep { case recovery, warning, confirm }

extension SettingsView {
    var databaseEncryptionCard: some View {
        ModernSettingsCard(title: "Database Encryption", icon: "lock.doc") {
            VStack(alignment: .leading, spacing: 14) {
                Text(databaseEncryptionSummaryText)
                    .font(.retraceCaption)
                    .foregroundColor(.retraceSecondary)

                if databaseMigrationRequiresRestart {
                    Text("Restart Retrace to apply the new database folder before managing encryption or recovery. Until then, these controls stay bound to the currently running database.")
                        .font(.retraceCaption)
                        .foregroundColor(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.orange.opacity(0.08))
                        )
                }

                if effectiveDatabaseEncryptionEnabled && !hasDatabaseKeyInKeychain {
                    Text("The database is marked encrypted, but the required key is missing. Restore the master key before using encrypted data.")
                        .font(.retraceCaption)
                        .foregroundColor(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(Color.orange.opacity(0.08))
                        )
                }

                if let pending = pendingDatabaseMigrationJob, !pending.isTerminal {
                    ModernButton(title: "Retry Pending Migration", icon: "arrow.clockwise", style: .secondary) {
                        Task { @MainActor in
                            try? await coordinatorWrapper.coordinator.recordMetricEvent(metricType: .masterKeyFlow,
                                metadata: "action=migration_retry_requested;source=databaseEncryption")
                            AppRelaunch.relaunch()
                        }
                    }
                    .disabled(isRunningDatabaseMigration || databaseMigrationRequiresRestart)
                }

                HStack(spacing: 12) {
                    ModernButton(
                        title: effectiveDatabaseEncryptionEnabled ? "Decrypt Database" : "Encrypt Database",
                        icon: effectiveDatabaseEncryptionEnabled ? "lock.open.rotation" : "lock.rotation",
                        style: effectiveDatabaseEncryptionEnabled ? .secondary : .primary
                    ) {
                        openDatabaseMigrationWizard(kind: effectiveDatabaseEncryptionEnabled ? .decrypt : .encrypt)
                    }
                    .disabled(
                        isRunningDatabaseMigration || isPreparingEncryptionRecovery ||
                        databaseMigrationRecoveryReadError != nil ||
                        (pendingDatabaseMigrationJob.map { !$0.isTerminal } ?? false) ||
                        databaseMigrationRequiresRestart ||
                        !databaseSupportsMigration ||
                        (effectiveDatabaseEncryptionEnabled && !hasDatabaseKeyInKeychain)
                    )

                    ModernButton(title: "Recovery Phrase", icon: "key", style: .secondary) {
                        Task { @MainActor in
                            do {
                                let context = LAContext()
                                guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Show your database recovery phrase") else { return }
                                let key = try await MasterKeyManager.loadMasterKeyAsync()
                                masterKeySetupSession = MasterKeySetupSession(
                                    feature: .databaseEncryption,
                                    recoveryPhrase: MasterKeyManager.recoveryPhrase(for: key),
                                    step: .recovery
                                )
                                recordMasterKeyMetric(action: "recovery_step_opened", source: "databaseEncryption")
                            } catch {
                                showSettingsToast("Couldn't load the master recovery phrase", isError: true)
                            }
                        }
                    }.disabled(!hasMasterKeyInKeychain || isRunningDatabaseMigration)

                    ModernButton(title: "Restore Key", icon: "key.fill", style: .secondary) {
                        recoveryPhraseImportText = ""
                        recoveryPhraseImportError = nil
                        recoveryPhraseRestorePolicy = MasterKeyManager.storagePolicy(defaults: settingsStore)
                        showRecoveryKeyRestoreSheet = true
                    }
                    .disabled(isRunningDatabaseMigration || databaseMigrationRequiresRestart)
                }

                if !databaseMigrationRequiresRestart,
                   let required = migrationRequiredSpaceBytes,
                   let available = migrationAvailableSpaceBytes {
                    Text("Latest estimate: requires \(Self.formatBytes(required)) free, currently \(Self.formatBytes(available)) available.")
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary.opacity(0.85))
                }

                if !databaseSupportsMigration {
                    Text("Retrace has not created a database yet. Record once to create it, then come back here to encrypt or decrypt it.")
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary.opacity(0.85))
                }
            }
            .task(id: activeMigrationStorageRoot) {
                await refreshDetectedDatabaseEncryptionState()
            }
        }
        .id(Self.databaseEncryptionTargetID)
        .sheet(isPresented: $showDatabaseMigrationWizard) {
            databaseMigrationWizardSheet
        }
        .sheet(isPresented: $showRecoveryKeyRestoreSheet) {
            recoveryKeyRestoreSheet
        }
    }

    var databaseEncryptionSummaryText: String {
        if databaseMigrationRequiresRestart {
            return "Retrace is still using the database location it launched with. Restart the app before running encryption, decryption, or key-recovery actions so they target the same on-disk database."
        }

        if let error = databaseMigrationRecoveryReadError {
            return "Migration recovery state could not be read. Keep this library and every migration recovery copy intact before troubleshooting. " + error
        }
        if let pending = pendingDatabaseMigrationJob, pending.phase != .completed {
            let reason = pending.lastError.map { " " + $0 } ?? ""
            if pending.phase == .cleanup {
                return "The database was replaced, but migration cleanup is incomplete. Recovery copies may still contain plaintext. Resolve the error and retry the pending migration; do not delete recovery files manually." + reason
            }
            return "A previous migration did not finish. Your library and its recovery copies have been retained. Resolve the error before retrying the same operation." + reason
        }

        if !databaseSupportsMigration {
            return "Retrace has not created a local database yet, so there is nothing to migrate. Capture some data first, then you can encrypt or decrypt the on-disk database here."
        }

        if effectiveDatabaseEncryptionEnabled {
            if hasDatabaseKeyInKeychain {
                return "Your Retrace database is currently encrypted. Decryption will place the app in migration mode, but the master key remains available for future encrypt or recovery operations."
            }
            return "Your database is marked encrypted, but the required key is missing. Restore the master key before continuing."
        }

        return "Your Retrace database is currently plaintext. Before encryption, back up your 22-word recovery phrase somewhere separate from this library. iCloud Keychain sync is enabled, but Retrace cannot confirm that another device has received your key. Screen recordings remain unencrypted."
    }

    var databaseMigrationWizardSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(databaseMigrationKind == .encrypt ? "Encrypt Database" : "Decrypt Database")
                .font(.retraceTitle2)
                .foregroundColor(.retracePrimary)

            if databaseMigrationKind == .encrypt && databaseMigrationStep == .recovery {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Master Key Ready")
                        .font(.retraceCalloutBold)
                        .foregroundColor(.retracePrimary)

                    Text("Database encryption now derives its SQLCipher key from your Retrace master key. No separate database recovery key will be generated for new encryptions.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)

                    Text(
                        MasterKeyManager.storagePolicy(defaults: settingsStore) == .iCloudKeychain
                            ? "The master key is configured to sync with iCloud Keychain. Keep the 22-word recovery phrase anyway in case the synced copy is unavailable."
                            : "The master key is stored only on this Mac. Keep the 22-word recovery phrase somewhere safe because it is the only fallback if the local Keychain copy is lost."
                    )
                    .font(.retraceCaption)
                    .foregroundColor(.retraceSecondary)

                    if !hasMasterKeyInKeychain {
                        Text("Restore or create the master key before continuing.")
                            .font(.retraceCaption)
                            .foregroundColor(.retraceDanger)
                    }
                }
            } else if databaseMigrationStep == .warning {
                VStack(alignment: .leading, spacing: 12) {
                    Text(databaseMigrationKind == .decrypt ? "Remove Database Encryption" : "Before You Encrypt")
                        .font(.retraceCalloutBold)
                        .foregroundColor(.retracePrimary)

                    if databaseMigrationKind == .decrypt {
                        Text("Decryption makes recorded text and database metadata readable to anyone who can access the database file. Keep your recovery keys: older encrypted backups still need them.")
                            .font(.retraceCaption)
                            .foregroundColor(.retraceSecondary)
                    }

                    Text("The app will enter database migration mode. Recording stops immediately, timeline/search/dashboard/settings are blocked, and OCR queue polling is disabled until the migration completes.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)

                    Text("If the app quits or the Mac restarts, reopen this same library to resume. Keep the storage device connected. If a check fails, Retrace preserves the source and recovery copies and shows the reason.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Final Confirmation")
                        .font(.retraceCalloutBold)
                        .foregroundColor(.retracePrimary)

                    Text("Recording and library access pause during migration. Current estimate: \(max(migrationEstimateMinutes, 1)) minute(s). Larger libraries and slower storage can take longer; keep the storage device connected.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)

                    if let required = migrationRequiredSpaceBytes,
                       let available = migrationAvailableSpaceBytes {
                        Text("Free space required: \(Self.formatBytes(required)). Available now: \(Self.formatBytes(available)).")
                            .font(.retraceCaption)
                            .foregroundColor(.retraceSecondary)
                    }

                    if let shortfall = migrationShortfallBytes, shortfall > 0 {
                        Text("Not enough disk space. Free at least \(Self.formatBytes(shortfall)) before starting. No bypass is available.")
                            .font(.retraceCaption)
                            .foregroundColor(.retraceDanger)
                    }
                }
            }

            Spacer()

            HStack {
                Button("Cancel") {
                    showDatabaseMigrationWizard = false
                }

                Spacer()

                if databaseMigrationKind == .encrypt && databaseMigrationStep == .warning {
                    Button("Back") {
                        databaseMigrationStep = .recovery
                    }
                } else if databaseMigrationStep == .confirm {
                    Button("Back") {
                        databaseMigrationStep = .warning
                    }
                }

                Button(databaseMigrationStep == .confirm ? "Start Migration" : "Continue") {
                    if databaseMigrationStep == .recovery {
                        databaseMigrationStep = .warning
                    } else if databaseMigrationStep == .warning {
                        databaseMigrationStep = .confirm
                    } else {
                        Task { await startSelectedDatabaseMigration() }
                    }
                }
                .disabled(
                    isRunningDatabaseMigration ||
                    (databaseMigrationStep == .recovery && !recoveryPhraseStepIsComplete) ||
                    (databaseMigrationStep == .confirm && (migrationShortfallBytes ?? 0) > 0)
                )
            }
        }
        .padding(24)
        .frame(width: 640, height: 520)
        .background(Color.retraceBackground)
    }

    var recoveryKeyRestoreSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore Master Key")
                .font(.retraceTitle3)
                .foregroundColor(.retracePrimary)

            Text("Paste the 22-word master recovery phrase or load a `.txt` export. Older encrypted libraries can also restore from the legacy 24-word database recovery key.")
                .font(.retraceCaption)
                .foregroundColor(.retraceSecondary)

            Text("The restored key will use iCloud Keychain synchronization.")
                .font(.retraceCaption)

            TextEditor(text: $recoveryPhraseImportText)
                .font(.retraceCaption)
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.white.opacity(0.04))
                )

            if let recoveryPhraseImportError {
                Text(recoveryPhraseImportError)
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceDanger)
            }

            HStack(spacing: 12) {
                ModernButton(title: "Load TXT", icon: "doc.text", style: .secondary) {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.plainText]
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        Task { @MainActor in
                            do {
                                recoveryPhraseImportText = try await Task.detached(priority: .userInitiated) {
                                    try MasterKeyManager.readRecoveryDocument(at: url)
                                }.value
                            } catch { recoveryPhraseImportError = error.localizedDescription }
                        }
                    }
                }

                ModernButton(title: "Restore Key", icon: "key.fill", style: .primary) {
                    Task { await restoreRecoveryKeyFromPhrase() }
                }
            }

            Spacer()
        }
        .padding(24)
        .frame(width: 560, height: 360)
        .background(Color.retraceBackground)
    }

    var recoveryPhraseStepIsComplete: Bool {
        if databaseMigrationKind != .encrypt || databaseMigrationStep != .recovery {
            return true
        }
        return hasMasterKeyInKeychain
    }

    func openDatabaseMigrationWizard(
        kind: DatabaseMigrationKind,
        skipMasterKeyCheck: Bool = false
    ) {
        guard !isPreparingEncryptionRecovery else { return }
        guard !databaseMigrationRequiresRestart else {
            showDatabaseAlert(
                type: .warning,
                title: "Restart Required",
                message: "Restart Retrace to apply the new database folder before starting an encryption or decryption migration."
            )
            return
        }

        guard databaseSupportsMigration else {
            showDatabaseAlert(
                type: .error,
                title: "Database Not Ready",
                message: "Retrace has not created a database yet. Record once before starting an encryption or decryption migration."
            )
            return
        }

        if kind == .encrypt, !skipMasterKeyCheck, !hasMasterKeyInKeychain {
            promptForMasterKey(feature: .databaseEncryption)
            return
        }

        if kind == .encrypt && !skipMasterKeyCheck {
            isPreparingEncryptionRecovery = true
            Task { @MainActor in
                defer { isPreparingEncryptionRecovery = false }
                do {
                    let key = try await MasterKeyManager.loadMasterKeyAsync()
                    if !MasterKeyManager.hasAcknowledgedRecoveryBackup(for: key, defaults: settingsStore) {
                        let context = LAContext()
                        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Back up the recovery phrase before encrypting your database") else { return }
                        masterKeySetupSession = MasterKeySetupSession(feature: .databaseEncryption,
                            recoveryPhrase: MasterKeyManager.recoveryPhrase(for: key),
                            continuesWithDatabaseEncryption: true, step: .recovery)
                        recordMasterKeyMetric(action: "recovery_step_opened", source: "databaseEncryption")
                    } else {
                        isPreparingEncryptionRecovery = false
                        openDatabaseMigrationWizard(kind: kind, skipMasterKeyCheck: true)
                    }
                } catch {
                    showSettingsToast("Couldn't verify the master key. Unlock Keychain or restore the original key before encrypting.", isError: true)
                }
            }
            return
        }

        databaseMigrationKind = kind
        databaseMigrationStep = .warning
        migrationEstimateMinutes = 0
        migrationRequiredSpaceBytes = nil
        migrationAvailableSpaceBytes = nil
        migrationShortfallBytes = nil
        showDatabaseMigrationWizard = true

        Task {
            await prepareDatabaseMigrationEstimate(for: kind)
        }
    }

    func prepareDatabaseMigrationEstimate(for kind: DatabaseMigrationKind) async {
        isPreparingDatabaseMigrationEstimate = true
        let engine = DatabaseMigrationEngine(
            databasePath: activeMigrationDatabasePath,
            storageRootPath: activeMigrationStorageRoot
        )

        let footprint = (try? await engine.sourceFootprintBytes()) ?? 0
        let required = await engine.requiredFreeSpace(forFootprintBytes: footprint, kind: kind)
        let estimate = await engine.estimateDuration(forFootprintBytes: footprint, kind: kind)
        let root = activeMigrationStorageRoot
        let available = await Task.detached(priority: .utility) { Self.availableCapacityBytes(at: root) ?? 0 }.value

        migrationEstimateMinutes = max(Int(ceil(estimate / 60)), 1)
        migrationRequiredSpaceBytes = required
        migrationAvailableSpaceBytes = available
        migrationShortfallBytes = max(required - available, 0)
        isPreparingDatabaseMigrationEstimate = false
    }

    var effectiveDatabaseEncryptionEnabled: Bool {
        switch detectedDatabaseEncryptionState {
        case .encrypted:
            return true
        case .plaintext:
            return false
        case .missing, .empty:
            return false
        }
    }

    var databaseSupportsMigration: Bool {
        switch detectedDatabaseEncryptionState {
        case .encrypted, .plaintext:
            return true
        case .missing, .empty:
            return false
        }
    }

    func refreshDetectedDatabaseEncryptionState() async {
        let databasePath = activeMigrationDatabasePath
        let state = await Task.detached(priority: .utility) {
            DatabaseManager.databaseFileEncryptionState(at: databasePath)
        }.value
        hasMasterKeyInKeychain = await MasterKeyManager.hasMasterKeyAsync()
        detectedDatabaseEncryptionState = state
        do {
            let engine = DatabaseMigrationEngine(databasePath: databasePath, storageRootPath: activeMigrationStorageRoot)
            pendingDatabaseMigrationJob = try await engine.loadPendingJob()
            databaseMigrationRecoveryReadError = nil
        } catch {
            pendingDatabaseMigrationJob = nil
            databaseMigrationRecoveryReadError = error.localizedDescription
        }
        hasDatabaseKeyInKeychain = await Task.detached(priority: .utility) { DatabaseManager.hasDatabaseKeyInKeychain() }.value
    }

    func startSelectedDatabaseMigration() async {
        guard !isRunningDatabaseMigration else { return }
        isRunningDatabaseMigration = true

        do {
            if databaseMigrationRequiresRestart {
                showDatabaseAlert(
                    type: .warning,
                    title: "Restart Required",
                    message: "Restart Retrace to apply the new database folder before starting a migration."
                )
                isRunningDatabaseMigration = false
                return
            }

            let migrationKeychainAccount: String?
            let migrationKeyMaterialSource: DatabaseKeyMaterialSource?

            if databaseMigrationKind == .decrypt, !hasDatabaseKeyInKeychain {
                showDatabaseAlert(
                    type: .error,
                    title: "Master Key Required",
                    message: "Restore the master key before attempting decryption."
                )
                isRunningDatabaseMigration = false
                return
            }

            if databaseMigrationKind == .encrypt {
                let masterKey = try await MasterKeyManager.loadMasterKeyAsync()
                guard MasterKeyManager.hasAcknowledgedRecoveryBackup(for: masterKey, defaults: settingsStore) else {
                    throw DatabaseError.connectionFailed(underlying: "Save and confirm the recovery phrase for the current master key before encrypting this library.")
                }
            }

            switch databaseMigrationKind {
            case .encrypt:
                migrationKeychainAccount = MasterKeyManager.keychainAccount
                migrationKeyMaterialSource = .masterKeyDerived
            case .decrypt:
                let resolution = try DatabaseManager.resolveDatabaseConnection(
                    at: activeMigrationDatabasePath,
                    preferredEncrypted: true
                )
                guard resolution.mode == .encrypted else {
                    throw DatabaseError.connectionFailed(
                        underlying: "The current database is not encrypted."
                    )
                }
                migrationKeychainAccount = resolution.keychainAccount
                migrationKeyMaterialSource = resolution.keyMaterialSource
            case .schema:
                migrationKeychainAccount = nil
                migrationKeyMaterialSource = nil
            }

            let job = try await coordinatorWrapper.coordinator.scheduleDatabaseMigration(
                kind: databaseMigrationKind,
                keychainAccount: migrationKeychainAccount,
                keyMaterialSource: migrationKeyMaterialSource
            )
            _ = job

            showDatabaseMigrationWizard = false
            AppRelaunch.relaunch()
            return
        } catch {
            showDatabaseAlert(type: .error, title: "Database Migration Failed", message: error.localizedDescription)
        }

        isRunningDatabaseMigration = false
    }

    func restoreRecoveryKeyFromPhrase() async {
        guard !databaseMigrationRequiresRestart else {
            recoveryPhraseImportError = "Restart Retrace before restoring a key for the new location."
            return
        }
        let path = activeMigrationDatabasePath
        let text = recoveryPhraseImportText
        let policy = recoveryPhraseRestorePolicy
        do {
            let isMaster = try await Task.detached(priority: .utility) {
                guard DatabaseManager.databaseFileEncryptionState(at: path).isEncrypted else {
                    throw DatabaseError.connectionFailed(underlying: "Key restore requires an encrypted database")
                }
                if let phrase = try? MasterKeyManager.recoveryPhrase(fromRecoveryText: text) {
                    let master = try MasterKeyManager.keyData(fromRecoveryPhrase: phrase)
                    let key = MasterKeyManager.derivedKeyData(from: master, purpose: .databaseEncryption)
                    try DatabaseManager.verifyDatabaseAccess(at: path, keyData: key)
                    _ = try MasterKeyManager.restoreMasterKey(fromRecoveryPhrase: phrase, defaults: settingsStore, storagePolicy: policy)
                    return true
                }
                let phrase = try DatabaseRecoveryPhrase.parse(text)
                try DatabaseManager.verifyDatabaseAccess(at: path, keyData: phrase.derivedKeyData)
                try DatabaseManager.restoreLegacyDatabaseKey(phrase.derivedKeyData)
                return false
            }.value
            recoveryPhraseImportError = nil
            showRecoveryKeyRestoreSheet = false
            hasDatabaseKeyInKeychain = true
            if isMaster { hasMasterKeyInKeychain = true }
            showSettingsToast(isMaster ? "Master key restored." : "Legacy database key restored.")
            try? await coordinatorWrapper.coordinator.recordMetricEvent(
                metricType: .recoveryKeyRestored,
                metadata: isMaster ? "kind=master_key" : "kind=legacy_database_key"
            )
        } catch {
            recoveryPhraseImportError = error.localizedDescription
            try? await coordinatorWrapper.coordinator.recordMetricEvent(metricType: .masterKeyFlow, metadata: "action=database_key_restore_failed")
        }
    }

    nonisolated static func availableCapacityBytes(at path: String) -> Int64? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return Int64(capacity)
        }
        if let values = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let free = values[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var launchedRetraceStorageRoot: String {
        NSString(string: launchedWithRetraceDBPath ?? AppPaths.defaultStorageRoot).expandingTildeInPath
    }

    var launchedRetraceDatabasePath: String {
        "\(launchedRetraceStorageRoot)/retrace.db"
    }

    var activeMigrationStorageRoot: String {
        launchedPathInitialized ? launchedRetraceStorageRoot : AppPaths.expandedStorageRoot
    }

    var activeMigrationDatabasePath: String {
        launchedPathInitialized ? launchedRetraceDatabasePath : AppPaths.databasePath
    }

    var databaseMigrationRequiresRestart: Bool {
        retraceDBLocationChanged
    }
}
