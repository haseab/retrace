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

                HStack(spacing: 12) {
                    ModernButton(
                        title: effectiveDatabaseEncryptionEnabled ? "Decrypt Database" : "Encrypt Database",
                        icon: effectiveDatabaseEncryptionEnabled ? "lock.open.rotation" : "lock.rotation",
                        style: effectiveDatabaseEncryptionEnabled ? .secondary : .primary
                    ) {
                        openDatabaseMigrationWizard(kind: effectiveDatabaseEncryptionEnabled ? .decrypt : .encrypt)
                    }
                    .disabled(
                        isRunningDatabaseMigration ||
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

        if !databaseSupportsMigration {
            return "Retrace has not created a local database yet, so there is nothing to migrate. Capture some data first, then you can encrypt or decrypt the on-disk database here."
        }

        if effectiveDatabaseEncryptionEnabled {
            if hasDatabaseKeyInKeychain {
                return "Your Retrace database is currently encrypted. Decryption will place the app in migration mode, but the master key remains available for future encrypt or recovery operations."
            }
            return "Your database is marked encrypted, but the required key is missing. Restore the master key before continuing."
        }

        return "Your Retrace database is currently plaintext. Encryption runs in maintenance mode with a dual-shadow copy, verify, and atomic swap."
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
                    Text("Warnings")
                        .font(.retraceCalloutBold)
                        .foregroundColor(.retracePrimary)

                    Text("The app will enter database migration mode. Recording stops immediately, timeline/search/dashboard/settings are blocked, and OCR queue polling is disabled until the migration completes.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)

                    Text("Quitting during migration will mark the job interrupted and Retrace will auto-resume it on next launch.")
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Final Confirmation")
                        .font(.retraceCalloutBold)
                        .foregroundColor(.retracePrimary)

                    Text("Retrace will be unusable for about \(max(migrationEstimateMinutes, 1)) minute(s) while the database is migrated.")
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
                    if panel.runModal() == .OK,
                       let url = panel.url,
                       let contents = try? String(contentsOf: url) {
                        recoveryPhraseImportText = contents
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
                try DatabaseManager.saveDatabaseKeyToKeychain(phrase.derivedKeyData, storagePolicy: policy)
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

    static func availableCapacityBytes(at path: String) -> Int64? {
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
