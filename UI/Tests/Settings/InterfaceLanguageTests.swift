import Translation
import XCTest
import SwiftUI
@testable import Retrace

final class InterfaceLanguageTests: XCTestCase {
    func testKitRoundTripAndPrecedence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LanguageStore(root: root)
        let kit = try await store.export(to: root, language: "fr", missingOnly: false)
        let file = kit.appendingPathComponent("template.json")
        for name in ["AGENTS.md", "README.md", "schema.json"] {
            XCTAssertFalse(try Data(contentsOf: kit.appendingPathComponent(name)).isEmpty)
        }
        var pack = try JSONDecoder().decode(LanguagePack.self, from: Data(contentsOf: file))
        XCTAssertGreaterThan(pack.entries.count, 300)
        XCTAssertEqual(pack.entries.count, InterfaceCopy.allCases.count)
        pack.entries = pack.entries.filter { $0.source == "Dashboard" }
        XCTAssertEqual(pack.entries.count, 1)
        guard let first = pack.entries.first else { return }
        try await store.cache([first.id: "Automatique"], language: "fr")
        let automatic = await store.snapshot(language: "fr", automatic: true)
        XCTAssertEqual(automatic.values[first.id], "Automatique")
        let disabled = await store.snapshot(language: "fr", automatic: false)
        XCTAssertNil(disabled.values[first.id])
        pack.entries[0].translation = "Accueil"
        try JSONEncoder().encode(pack).write(to: file)
        _ = try await store.load(file)
        let restored = await LanguageStore(root: root).snapshot(language: "fr", automatic: true)
        XCTAssertEqual(restored.values[first.id], "Accueil")
        let delta = try await store.export(to: root, language: "fr", missingOnly: true)
        let diff = try JSONDecoder().decode(LanguagePack.self, from: Data(contentsOf: delta.appendingPathComponent("template.json")))
        XCTAssertEqual(diff.entries.count, InterfaceCopy.allCases.count - 1)
        pack.entries.append(pack.entries[0])
        try JSONEncoder().encode(pack).write(to: file)
        do { _ = try await store.load(file); XCTFail("Duplicate ID accepted") } catch {}
        try await store.remove(language: "fr")
        let cleared = await store.snapshot(language: "fr", automatic: true)
        XCTAssertEqual(cleared.values[first.id], "Automatique")
    }

    func testPlaceholdersAndPaths() {
        XCTAssertFalse(LanguagePack.validLanguage("../fr"))
        XCTAssertTrue(LanguagePack.validLanguage("zh-Hans"))
        XCTAssertFalse(LanguagePack.valid("Hello", for: "Hello {0}"))
        XCTAssertFalse(LanguagePack.valid("{0} {0}", for: "Hello {0}"))
        XCTAssertTrue(LanguagePack.valid("{1} {0}", for: "{0} of {1}"))
        XCTAssertEqual(LanguagePack.render("{1} {0}", ["{1}", "50%"]), "50% {1}")
    }
}

extension InterfaceLanguageTests {
    @MainActor
    func testLiveSwitchPersistenceAndFallback() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = LanguageStore(root: root)
        let interface = InterfaceLanguage()
        let model = LanguageSettings(defaults: defaults, store: store, interface: interface)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let kit = try await store.export(to: root, language: "zh-Hans", missingOnly: false)
        let file = kit.appendingPathComponent("template.json")
        let pack = LanguagePack(language: "zh-Hans", entries: [
            .init(id: InterfaceCopy.uiDashboard.id, source: "Dashboard", translation: "仪表盘"),
            .init(id: InterfaceCopy.uiLanguage.id, source: "Old label", translation: "旧")
        ])
        try JSONEncoder().encode(pack).write(to: file)
        let loaded = try await store.load(file)
        XCTAssertEqual(loaded.stale, 1)
        await model.select("en")
        struct Heading: View {
            @ObservedObject var interface: InterfaceLanguage
            var body: some View { Text(interface.string(.uiDashboard)).font(.title) }
        }
        let host = NSHostingView(rootView: Heading(interface: interface))
        let english = host.fittingSize
        XCTAssertGreaterThan(english.width, 0)
        await model.select(loaded.language)
        XCTAssertEqual(interface.string(.uiDashboard), "仪表盘")
        XCTAssertEqual(interface.string(.uiLanguage), "Language")
        for _ in 0..<50 where host.fittingSize.width == english.width { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotEqual(host.fittingSize.width, english.width)
        let reopened = LanguageSettings(defaults: defaults, store: store, interface: interface)
        await reopened.refresh()
        XCTAssertEqual(reopened.language, "zh-Hans")
        XCTAssertEqual(interface.string(.uiDashboard), "仪表盘")
        await reopened.select("en")
        for _ in 0..<50 where host.fittingSize != english { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(host.fittingSize, english)
    }

    @MainActor
    func testProductionCardAndOutdatedTranslationTask() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = LanguageSettings(defaults: defaults, store: LanguageStore(root:
            FileManager.default.temporaryDirectory.appendingPathComponent(suite)), interface: InterfaceLanguage())
        await model.select("fr")
        let card = NSHostingView(rootView: LanguageSettingsCard(model: model) { _, _ in }.frame(width: 640))
        XCTAssertGreaterThan(card.fittingSize.height, 50)
        await model.enable(true)
        let token = try XCTUnwrap(model.request)
        await model.select("es")
        await model.enable(true)
        await model.reset()
        XCTAssertEqual(model.selection, "system")
        XCTAssertNil(defaults.string(forKey: "interfaceLanguage"))
        XCTAssertFalse(defaults.bool(forKey: "translateInterface.fr"))
        XCTAssertFalse(defaults.bool(forKey: "translateInterface.es"))
        await model.finish(token, error: .uiTranslationInterruptedRetryToResume)
        XCTAssertNil(model.request)
        XCTAssertTrue(model.message.isEmpty)
        XCTAssertFalse(model.automatic)
    }
}

extension InterfaceLanguageTests {
    func testPartialImportPreservesGoodEntriesAfterRejectedUpdate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LanguageStore(root: root)
        let kit = try await store.export(to: root, language: "fr", missingOnly: false)
        let file = kit.appendingPathComponent("template.json")
        let schema = try Data(contentsOf: kit.appendingPathComponent("schema.json"))
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: schema))
        let key = InterfaceCopy.ui0Of1Translated
        for (index, entry) in [
            LanguagePack.Entry(id: InterfaceCopy.uiDashboard.id, source: "Dashboard", translation: "Accueil"),
            .init(id: key.id, source: key.rawValue, translation: "{0} sur {1}"),
            .init(id: key.id, source: key.rawValue, translation: "{0} sur {0}")
        ].enumerated() {
            let pack = LanguagePack(language: "fr", entries: [entry])
            try JSONEncoder().encode(pack).write(to: file)
            do {
                _ = try await store.load(file)
                XCTAssertLessThan(index, 2)
            } catch {
                XCTAssertEqual(index, 2)
            }
        }
        let saved = await store.snapshot(language: "fr", automatic: false)
        XCTAssertEqual(saved.values[key.id], "{0} sur {1}")
        XCTAssertEqual(saved.values[InterfaceCopy.uiDashboard.id], "Accueil")
    }
}

extension InterfaceLanguageTests {
    @MainActor
    func testInstalledChineseTranslationAndCommunityOverride() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires installed-session API") }
        let source = Locale.Language(identifier: "en")
        let target = Locale.Language(identifier: "zh-Hans")
        guard await LanguageAvailability().status(from: source, to: target) == .installed else {
            throw XCTSkip("No installed English to Simplified Chinese pair")
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let interface = InterfaceLanguage()
        let store = LanguageStore(root: root)
        let model = LanguageSettings(defaults: defaults, store: store, interface: interface)
        await model.select("zh-Hans")
        await model.enable(true)
        let token = try XCTUnwrap(model.request)
        let session = TranslationSession(installedSource: source, target: target)
        var outcomes = [String]()
        let first = Task { @MainActor in
            await model.translate(session, token: token) { _, outcome in outcomes.append(outcome) }
        }
        await Task.yield()
        await model.translate(session, token: token) { _, outcome in outcomes.append(outcome) }
        await first.value
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertTrue(["success", "partial"].contains(outcomes.first ?? ""))
        XCTAssertGreaterThan(model.snapshot.values.count, InterfaceCopy.allCases.count / 2)
        let apple = interface.string(.uiDashboard)
        XCTAssertNotEqual(apple, "Dashboard")
        print("Validated Apple entries", model.snapshot.values.count, "of", InterfaceCopy.allCases.count,
              interface.string(.uiGeneral), interface.string(.uiPrivacy), interface.string(.uiPower))
        let file = root.appendingPathComponent("pack.json")
        let custom = LanguagePack(language: "zh-Hans", entries: [
            .init(id: InterfaceCopy.uiDashboard.id, source: "Dashboard", translation: "概览页")
        ])
        try JSONEncoder().encode(custom).write(to: file)
        _ = try await store.load(file)
        await model.refresh()
        XCTAssertEqual(interface.string(.uiDashboard), "概览页")
        try await store.remove(language: model.language)
        await model.refresh()
        XCTAssertEqual(interface.string(.uiDashboard), apple)
        await model.enable(false)
        XCTAssertEqual(interface.string(.uiDashboard), "Dashboard")
    }
}
