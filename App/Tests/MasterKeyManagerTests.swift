import XCTest
@testable import Shared
@testable import App
import Security

final class MasterKeyManagerTests: XCTestCase {
    override func tearDown() {
        super.tearDown()
        MasterKeyManager.resetCacheForTests()
    }

    func testRecordingGateRequiresAcknowledgedBackupForTheCurrentKey() async throws {
        let name = "io.retrace.tests.recording-recovery." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recording-recovery-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = AppCoordinator(services: ServiceContainer(inMemory: true, storageConfig: StorageConfig(storageRootPath: root.path)), recordingDefaults: defaults)
        let key = Data(repeating: 15, count: 32)
        do { try await coordinator.requireAcknowledgedRecoveryBackup(for: key); XCTFail("Recording must be blocked before backup acknowledgement") } catch {}
        try MasterKeyManager.acknowledgeRecoveryBackup(fromRecoveryPhrase: MasterKeyManager.recoveryPhrase(for: key), defaults: defaults)
        try await coordinator.requireAcknowledgedRecoveryBackup(for: key)
        do { try await coordinator.requireAcknowledgedRecoveryBackup(for: Data(repeating: 16, count: 32)); XCTFail("A different key needs its own recovery backup") } catch {}
    }

    func testRecoveryImportRejectsOversizedInputWithoutScanningIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-import-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("too-large.txt")
        let text = String(repeating: "x", count: 65_537)
        try Data(text.utf8).write(to: url)
        XCTAssertThrowsError(try MasterKeyManager.readRecoveryDocument(at: url))
        XCTAssertThrowsError(try MasterKeyManager.recoveryPhrase(fromRecoveryText: text))
    }

    func testRecoveryExportReplacesAnExistingFileWithOwnerOnlyPermissions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("recovery.txt")
        try Data("old-document".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let phrase = MasterKeyManager.recoveryPhrase(for: Data(repeating: 14, count: 32))
        try MasterKeyManager.writeRecoveryDocument(recoveryPhrase: phrase, to: url)
        XCTAssertEqual(try MasterKeyManager.recoveryPhrase(fromRecoveryText: String(contentsOf: url)), phrase)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["recovery.txt"])
    }

    func testInvalidRecoveryExportLeavesExistingDocumentUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("recovery.txt")
        let original = Data("existing-backup".utf8)
        try original.write(to: url)
        XCTAssertThrowsError(try MasterKeyManager.writeRecoveryDocument(recoveryPhrase: "invalid", to: url))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testRecoveryBackupAcknowledgementIsBoundToTheExactKey() throws {
        let name = "io.retrace.tests.recovery." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = Data(repeating: 12, count: 32)
        let second = Data(repeating: 13, count: 32)
        MasterKeyManager.noteRecoveryPhraseShown(defaults: defaults)
        XCTAssertFalse(MasterKeyManager.hasAcknowledgedRecoveryBackup(for: first, defaults: defaults), "Displaying a phrase is not a backup acknowledgement")
        try MasterKeyManager.acknowledgeRecoveryBackup(fromRecoveryPhrase: MasterKeyManager.recoveryPhrase(for: first), defaults: defaults)
        XCTAssertTrue(MasterKeyManager.hasAcknowledgedRecoveryBackup(for: first, defaults: defaults))
        XCTAssertFalse(MasterKeyManager.hasAcknowledgedRecoveryBackup(for: second, defaults: defaults))
        XCTAssertFalse(MasterKeyManager.hasAcknowledgedRecoveryBackup(for: Data(), defaults: defaults))
        XCTAssertFalse(String(describing: defaults.dictionaryRepresentation()).contains(MasterKeyManager.recoveryPhrase(for: first)))
    }

    func testRestoringDifferentKeyCannotReportSuccessOrReplaceExistingKey() throws {
        let existing = Data(repeating: 6, count: 32)
        let phrase = MasterKeyManager.recoveryPhrase(for: Data(repeating: 7, count: 32))
        var writes = 0
        XCTAssertThrowsError(try MasterKeyManager.restoreMasterKey(fromRecoveryPhrase: phrase, keychainAccount: "test-only", copyMatching: { _, result in
            result?.pointee = existing as CFTypeRef
            return errSecSuccess
        }, addItem: { _,_ in writes += 1; return errSecSuccess })) { error in
            XCTAssertEqual(error.localizedDescription, MasterKeyManagerError.conflictingRecoveryKey.localizedDescription)
        }
        XCTAssertEqual(writes, 0)
    }

    func testRestoredKeyMustBeReadBackBeforeSuccess() throws {
        let phrase = MasterKeyManager.recoveryPhrase(for: Data(repeating: 8, count: 32))
        var writes = 0
        XCTAssertThrowsError(try MasterKeyManager.restoreMasterKey(fromRecoveryPhrase: phrase, keychainAccount: "test-only", copyMatching: { _,_ in
            errSecItemNotFound
        }, addItem: { _,_ in writes += 1; return errSecSuccess }))
        XCTAssertEqual(writes, 1)
    }

    func testRecoveryRejectsDifferentKeyArrivingDuringInsertionRace() throws {
        let phrase = MasterKeyManager.recoveryPhrase(for: Data(repeating: 9, count: 32))
        var insertionAttempted = false
        XCTAssertThrowsError(try MasterKeyManager.restoreMasterKey(fromRecoveryPhrase: phrase, keychainAccount: "test-only", copyMatching: { _, result in
            guard insertionAttempted else { return errSecItemNotFound }
            result?.pointee = Data(repeating: 10, count: 32) as CFTypeRef
            return errSecSuccess
        }, addItem: { _,_ in insertionAttempted = true; return errSecDuplicateItem }))
        XCTAssertTrue(insertionAttempted)
    }

    func testLockedKeychainRecoveryDoesNotInsertAReplacement() throws {
        let phrase = MasterKeyManager.recoveryPhrase(for: Data(repeating: 11, count: 32))
        var writes = 0
        XCTAssertThrowsError(try MasterKeyManager.restoreMasterKey(fromRecoveryPhrase: phrase, keychainAccount: "test-only", copyMatching: { _,_ in
            errSecInteractionNotAllowed
        }, addItem: { _,_ in writes += 1; return errSecSuccess }))
        XCTAssertEqual(writes, 0)
    }

    func testNewMasterKeyMustBeReadBackBeforeItCanEncryptData() throws {
        let expected = Data(repeating: 42, count: 32)
        try MasterKeyManager.verifyStoredMasterKey(expected: expected, account: "test-only", copyMatching: { query, result in
            XCTAssertEqual((query as NSDictionary)[kSecAttrSynchronizable as String] as? Bool, true)
            result?.pointee = expected as CFTypeRef
            return errSecSuccess
        })
        XCTAssertThrowsError(try MasterKeyManager.verifyStoredMasterKey(expected: expected, account: "test-only", copyMatching: { _,_ in errSecItemNotFound }))
        XCTAssertThrowsError(try MasterKeyManager.verifyStoredMasterKey(expected: expected, account: "test-only", copyMatching: { _, result in
            result?.pointee = Data(repeating: 43, count: 32) as CFTypeRef
            return errSecSuccess
        }))
    }

    func testRecoveryErrorsDoNotEchoEnteredWordsInDiagnostics() {
        let error = MasterKeyManagerError.invalidRecoveryPhraseWord("recovery-input-canary")
        for message in [String(describing: error), String(reflecting: error), error.localizedDescription] {
            XCTAssertFalse(message.contains("recovery-input-canary"))
        }
    }

    func testRecoveryPhraseRoundTripsMasterKeyData() throws {
        let keyData = Data((0..<32).map { UInt8($0) })

        let phrase = MasterKeyManager.recoveryPhrase(for: keyData)
        let recoveredKeyData = try MasterKeyManager.keyData(fromRecoveryPhrase: phrase)

        XCTAssertEqual(recoveredKeyData, keyData)
        XCTAssertEqual(phrase.split(whereSeparator: \.isWhitespace).count, 22)
    }

    func testProtectedPhraseLevelRedactionPayloadRoundTrips() throws {
        let masterKeyData = Data((0..<32).map { UInt8(($0 * 7) % 255) })
        let phrases = ["hunter2", "123-45-6789"]

        let payload = try MasterKeyManager.protectedPhraseLevelRedactionPayload(
            for: phrases,
            masterKeyData: masterKeyData
        )

        XCTAssertTrue(MasterKeyManager.isProtectedPhraseLevelRedactionPayload(payload))
        XCTAssertFalse(payload.contains("hunter2"))
        XCTAssertEqual(
            try MasterKeyManager.phraseLevelRedactionPhrases(
                fromProtectedPayload: payload,
                masterKeyData: masterKeyData
            ),
            phrases
        )
    }

    func testProtectedPhraseLevelRedactionPayloadRejectsTampering() throws {
        let masterKeyData = Data((0..<32).map { UInt8($0) })
        let payload = try MasterKeyManager.protectedPhraseLevelRedactionPayload(
            for: ["sensitive phrase"],
            masterKeyData: masterKeyData
        )
        var tampered = payload
        tampered.removeLast()
        tampered.append(payload.hasSuffix("A") ? "B" : "A")

        XCTAssertThrowsError(
            try MasterKeyManager.phraseLevelRedactionPhrases(
                fromProtectedPayload: tampered,
                masterKeyData: masterKeyData
            )
        )
    }

    func testRecoveryPhraseRejectsChecksumMismatch() throws {
        let keyData = Data((0..<32).map { UInt8($0) })
        var words = MasterKeyManager.recoveryPhrase(for: keyData)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        XCTAssertEqual(words.count, 22)
        words[0] = words[0] == "bab" ? "cec" : "bab"

        XCTAssertThrowsError(try MasterKeyManager.keyData(fromRecoveryPhrase: words.joined(separator: " "))) { error in
            XCTAssertEqual(
                error.localizedDescription,
                MasterKeyManagerError.invalidRecoveryPhraseChecksum.localizedDescription
            )
        }
    }

    func testRecoveryDocumentIncludesPhraseAndWarning() {
        let phrase = Array(repeating: "bab", count: 22).joined(separator: " ")
        let document = MasterKeyManager.recoveryDocumentText(recoveryPhrase: phrase)

        XCTAssertTrue(document.contains("Retrace Recovery Phrase"))
        XCTAssertTrue(document.contains(phrase))
        XCTAssertTrue(document.contains("protected data cannot be recovered"))
    }

    func testRecoveryDocumentIncludesSelectedStoragePolicy() {
        let phrase = Array(repeating: "bab", count: 22).joined(separator: " ")
        let document = MasterKeyManager.recoveryDocumentText(
            recoveryPhrase: phrase,
            storagePolicy: .iCloudKeychain
        )

        XCTAssertTrue(document.contains("iCloud Keychain sync enabled"))
    }

    func testDerivedDatabaseKeyIsStableAndDistinctFromMasterKey() {
        let masterKeyData = Data((0..<32).map { UInt8($0) })

        let first = MasterKeyManager.derivedKeyData(from: masterKeyData, purpose: .databaseEncryption)
        let second = MasterKeyManager.derivedKeyData(from: masterKeyData, purpose: .databaseEncryption)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 32)
        XCTAssertNotEqual(first, masterKeyData)
    }

    func testDerivedRedactionKeyIsStableAndDistinctFromOtherKeyMaterial() {
        let masterKeyData = Data((0..<32).map { UInt8($0) })

        let redactionKey = MasterKeyManager.derivedKeyData(from: masterKeyData, purpose: .phraseRedaction)
        let databaseKey = MasterKeyManager.derivedKeyData(from: masterKeyData, purpose: .databaseEncryption)

        XCTAssertEqual(
            redactionKey,
            MasterKeyManager.derivedKeyData(from: masterKeyData, purpose: .phraseRedaction)
        )
        XCTAssertEqual(redactionKey.count, 32)
        XCTAssertNotEqual(redactionKey, masterKeyData)
        XCTAssertNotEqual(redactionKey, databaseKey)
    }

    func testRecoveryPhraseCanBeRecoveredFromDocumentText() throws {
        let keyData = Data((0..<32).map { UInt8($0) })
        let phrase = MasterKeyManager.recoveryPhrase(for: keyData)
        let document = MasterKeyManager.recoveryDocumentText(recoveryPhrase: phrase)

        XCTAssertEqual(
            try MasterKeyManager.recoveryPhrase(fromRecoveryText: document),
            phrase
        )
    }

    func testTrustedApplicationPathIsNilForAppBundles() {
        XCTAssertNil(
            MasterKeyManager.trustedApplicationPath(
                bundlePath: "/Applications/Retrace.app",
                executablePath: "/Applications/Retrace.app/Contents/MacOS/Retrace"
            )
        )
    }

    func testTrustedApplicationPathUsesExecutableForNakedDevBinary() {
        XCTAssertEqual(
            MasterKeyManager.trustedApplicationPath(
                bundlePath: "/Users/alice/dev/retrace/.build/debug/Retrace",
                executablePath: "/Users/alice/dev/retrace/.build/debug/Retrace"
            ),
            "/Users/alice/dev/retrace/.build/debug/Retrace"
        )
    }

    func testHasMasterKeyTreatsLegacyInteractionRequiredStatusAsPresent() {
        var queriedServices: [String] = []

        let hasMasterKey = MasterKeyManager.hasMasterKey { query, _ in
            let service = (query as NSDictionary)[kSecAttrService as String] as? String ?? ""
            queriedServices.append(service)

            switch service {
            case MasterKeyManager.keychainService:
                return errSecItemNotFound
            case MasterKeyManager.legacyKeychainService:
                return errSecInteractionNotAllowed
            default:
                XCTFail("Unexpected keychain service \(service)")
                return errSecItemNotFound
            }
        }

        XCTAssertTrue(hasMasterKey)
        XCTAssertEqual(
            queriedServices,
            [MasterKeyManager.keychainService, MasterKeyManager.legacyKeychainService]
        )
    }

    func testLoadMasterKeyPrefersCanonicalItemWhenPresent() throws {
        let canonicalKeyData = Data((0..<32).map { UInt8(255 - $0) })
        var addWasCalled = false

        let loadedKey = try MasterKeyManager.loadMasterKey(
            copyMatching: { query, result in
                let service = (query as NSDictionary)[kSecAttrService as String] as? String ?? ""
                XCTAssertEqual(service, MasterKeyManager.keychainService)
                result?.pointee = canonicalKeyData as CFTypeRef
                return errSecSuccess
            },
            addItem: { _, _ in
                addWasCalled = true
                return errSecSuccess
            }
        )

        XCTAssertEqual(loadedKey, canonicalKeyData)
        XCTAssertFalse(addWasCalled)
    }

    func testLoadMasterKeyPromotesLegacyItemIntoCanonicalService() throws {
        let legacyKeyData = Data((0..<32).map { UInt8($0 ^ 0x5A) })
        var queriedServices: [String] = []
        var addedService: String?
        var addedData: Data?
        var synchronizedKey: Data?

        let loadedKey = try MasterKeyManager.loadMasterKey(
            copyMatching: { query, result in
                let service = (query as NSDictionary)[kSecAttrService as String] as? String ?? ""
                queriedServices.append(service)

                switch service {
                case MasterKeyManager.keychainService:
                    guard let synchronizedKey,
                          (query as NSDictionary)[kSecAttrSynchronizable as String] as? Bool == true else { return errSecItemNotFound }
                    result?.pointee = synchronizedKey as CFTypeRef
                    return errSecSuccess
                case MasterKeyManager.legacyKeychainService:
                    result?.pointee = legacyKeyData as CFTypeRef
                    return errSecSuccess
                default:
                    XCTFail("Unexpected keychain service \(service)")
                    return errSecItemNotFound
                }
            },
            addItem: { query, _ in
                let dictionary = query as NSDictionary
                addedService = dictionary[kSecAttrService as String] as? String
                addedData = dictionary[kSecValueData as String] as? Data
                synchronizedKey = addedData
                return errSecSuccess
            }
        )

        XCTAssertEqual(loadedKey, legacyKeyData)
        XCTAssertEqual(
            queriedServices,
            [MasterKeyManager.keychainService, MasterKeyManager.keychainService, MasterKeyManager.legacyKeychainService, MasterKeyManager.keychainService]
        )
        XCTAssertEqual(addedService, MasterKeyManager.keychainService)
        XCTAssertEqual(addedData, legacyKeyData)
    }

    func testResetMasterKeyPreservesDefaultsWhenDeleteFails() throws {
        let defaults = makeDefaults()
        defaults.set(123, forKey: MasterKeyManager.createdAtDefaultsKey)
        defaults.set(456, forKey: MasterKeyManager.lastShownRecoveryDefaultsKey)

        XCTAssertThrowsError(
            try MasterKeyManager.resetMasterKey(
                defaults: defaults,
                deleteMasterKey: { _ in errSecInteractionNotAllowed }
            )
        ) { error in
            XCTAssertEqual(
                error.localizedDescription,
                MasterKeyManagerError.keychainDeleteFailed(errSecInteractionNotAllowed).localizedDescription
            )
        }

        XCTAssertEqual(defaults.object(forKey: MasterKeyManager.createdAtDefaultsKey) as? Int, 123)
        XCTAssertEqual(defaults.object(forKey: MasterKeyManager.lastShownRecoveryDefaultsKey) as? Int, 456)
    }

    func testResetMasterKeyClearsDefaultsWhenDeleteSucceeds() throws {
        let defaults = makeDefaults()
        defaults.set(123, forKey: MasterKeyManager.createdAtDefaultsKey)
        defaults.set(456, forKey: MasterKeyManager.lastShownRecoveryDefaultsKey)

        let removed = try MasterKeyManager.resetMasterKey(
            defaults: defaults,
            deleteMasterKey: { _ in errSecSuccess }
        )

        XCTAssertTrue(removed)
        XCTAssertNil(defaults.object(forKey: MasterKeyManager.createdAtDefaultsKey))
        XCTAssertNil(defaults.object(forKey: MasterKeyManager.lastShownRecoveryDefaultsKey))
    }

    func testResetMasterKeyClearsDefaultsWhenKeyAlreadyMissing() throws {
        let defaults = makeDefaults()
        defaults.set(123, forKey: MasterKeyManager.createdAtDefaultsKey)
        defaults.set(456, forKey: MasterKeyManager.lastShownRecoveryDefaultsKey)

        let removed = try MasterKeyManager.resetMasterKey(
            defaults: defaults,
            deleteMasterKey: { _ in errSecItemNotFound }
        )

        XCTAssertFalse(removed)
        XCTAssertNil(defaults.object(forKey: MasterKeyManager.createdAtDefaultsKey))
        XCTAssertNil(defaults.object(forKey: MasterKeyManager.lastShownRecoveryDefaultsKey))
    }

    func testResetMasterKeyDeletesCanonicalAndLegacyItems() throws {
        var deletedServices: [String] = []

        let removed = try MasterKeyManager.resetMasterKey(
            defaults: makeDefaults(),
            deleteMasterKey: { query in
                let service = (query as NSDictionary)[kSecAttrService as String] as? String ?? ""
                deletedServices.append(service)
                return service == MasterKeyManager.keychainService ? errSecSuccess : errSecItemNotFound
            }
        )

        XCTAssertTrue(removed)
        XCTAssertEqual(
            deletedServices,
            [MasterKeyManager.keychainService, MasterKeyManager.legacyKeychainService]
        )
    }

    func testStoragePolicyIgnoresLegacyLocalOnlyPreference() {
        let defaults = makeDefaults()
        defaults.set("local_only", forKey: MasterKeyManager.storagePolicyDefaultsKey)
        XCTAssertEqual(MasterKeyManager.storagePolicy(defaults: defaults), .iCloudKeychain)
    }

    func testLocalMasterKeyIsCopiedToSynchronizableStorageWithoutChangingBytes() throws {
        let original = Data((0..<32).map { UInt8($0) })
        var synced: Data?
        let loaded = try MasterKeyManager.loadMasterKey(
            account: "migration-test",
            copyMatching: { query, result in
                let fields = query as NSDictionary
                guard fields[kSecAttrService as String] as? String == MasterKeyManager.keychainService else { return errSecItemNotFound }
                let sync = fields[kSecAttrSynchronizable as String] as? Bool
                let key = sync == true ? synced : original
                guard let key else { return errSecItemNotFound }
                result?.pointee = key as CFTypeRef
                return errSecSuccess
            },
            addItem: { query, _ in
                let fields = query as NSDictionary
                XCTAssertEqual(fields[kSecAttrSynchronizable as String] as? Bool, true)
                XCTAssertEqual(fields[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
                synced = fields[kSecValueData as String] as? Data
                return errSecSuccess
            }
        )
        XCTAssertEqual(loaded, original)
        XCTAssertEqual(synced, original)
        XCTAssertEqual(MasterKeyManager.recoveryPhrase(for: loaded), MasterKeyManager.recoveryPhrase(for: original))
    }

    func testSyncFailureDoesNotReturnOrReplaceLocalKey() {
        let original = Data(repeating: 7, count: 32)
        var addedData: Data?
        XCTAssertThrowsError(try MasterKeyManager.loadMasterKey(
            account: "failed-migration-test",
            copyMatching: { query, result in
                let fields = query as NSDictionary
                guard fields[kSecAttrService as String] as? String == MasterKeyManager.keychainService,
                      fields[kSecAttrSynchronizable as String] as? Bool != true else { return errSecItemNotFound }
                result?.pointee = original as CFTypeRef
                return errSecSuccess
            },
            addItem: { query, _ in
                addedData = (query as NSDictionary)[kSecValueData as String] as? Data
                return errSecMissingEntitlement
            }
        ))
        XCTAssertEqual(addedData, original)
    }

    func testConflictingCloudAndLocalKeysAreNotOverwritten() {
        var attemptedWrite = false
        XCTAssertThrowsError(try MasterKeyManager.loadMasterKey(
            account: "conflict-test",
            copyMatching: { query, result in
                let fields = query as NSDictionary
                guard fields[kSecAttrService as String] as? String == MasterKeyManager.keychainService else { return errSecItemNotFound }
                let sync = fields[kSecAttrSynchronizable as String] as? Bool == true
                result?.pointee = Data(repeating: sync ? 1 : 2, count: 32) as CFTypeRef
                return errSecSuccess
            },
            addItem: { _, _ in attemptedWrite = true; return errSecSuccess }
        ))
        XCTAssertFalse(attemptedWrite)
    }

    func testDuplicateCloudItemMustMatchTheExistingLocalKey() {
        var synced: Data?
        let original = Data(repeating: 1, count: 32)
        XCTAssertThrowsError(try MasterKeyManager.loadMasterKey(
            account: "duplicate-test",
            copyMatching: { query, result in
                let fields = query as NSDictionary
                guard fields[kSecAttrService as String] as? String == MasterKeyManager.keychainService else { return errSecItemNotFound }
                let key = fields[kSecAttrSynchronizable as String] as? Bool == true ? synced : original
                guard let key else { return errSecItemNotFound }
                result?.pointee = key as CFTypeRef
                return errSecSuccess
            },
            addItem: { _, _ in synced = Data(repeating: 2, count: 32); return errSecDuplicateItem }
        )) { error in
            guard case MasterKeyManagerError.conflictingICloudKey = error else {
                return XCTFail("Expected conflictingICloudKey, got \(error)")
            }
        }
    }

    func testUnverifiedSyncCopyIsNotReportedAsAMissingMasterKey() {
        XCTAssertThrowsError(try MasterKeyManager.loadMasterKey(
            account: "readback-failure-test",
            copyMatching: { query, result in
                let fields = query as NSDictionary
                guard fields[kSecAttrService as String] as? String == MasterKeyManager.keychainService,
                      fields[kSecAttrSynchronizable as String] as? Bool != true else { return errSecItemNotFound }
                result?.pointee = Data(repeating: 7, count: 32) as CFTypeRef
                return errSecSuccess
            },
            addItem: { _, _ in errSecSuccess }
        )) { error in
            guard case MasterKeyManagerError.keychainStoreFailed = error else {
                XCTFail("A failed readback must not permit generation of a replacement key")
                return
            }
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "MasterKeyManagerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }
}
