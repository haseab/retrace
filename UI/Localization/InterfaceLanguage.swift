import SwiftUI
import Shared

// AppKit and SwiftUI readers share one snapshot. No disk or model work on the render path.
final class InterfaceLanguage: ObservableObject, @unchecked Sendable {
    static let shared = InterfaceLanguage()
    private let lock = NSLock()
    private var values = [InterfaceCopy: String]()
    @Published private(set) var revision = 0

    func string(_ key: InterfaceCopy) -> String {
        lock.withLock { values[key] ?? key.rawValue }
    }

    @MainActor func apply(_ snapshot: LanguageSnapshot) {
        let translated = Dictionary(uniqueKeysWithValues: snapshot.values.compactMap { id, value -> (InterfaceCopy, String)? in
            guard let source = LanguagePack.catalog[id], let key = InterfaceCopy(rawValue: source) else { return nil }
            return (key, value)
        })
        lock.withLock { values = translated }
        revision += 1
    }
}

func L10n(_ key: InterfaceCopy, _ arguments: String...) -> String {
    LanguagePack.render(InterfaceLanguage.shared.string(key), arguments)
}

@MainActor
final class LanguageSettings: ObservableObject {
    static let shared = LanguageSettings(defaults: UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard,
        store: LanguageStore(root: URL.applicationSupportDirectory.appendingPathComponent(AppPaths.settingsSuiteName)
            .appendingPathComponent("InterfaceLanguages")), interface: .shared)

    let store: LanguageStore
    private let defaults: UserDefaults
    private let interface: InterfaceLanguage
    @Published private(set) var selection: String
    @Published private(set) var automatic: Bool
    @Published private(set) var snapshot = LanguageSnapshot()
    @Published private(set) var request: UUID?
    @Published var message = ""
    @Published var progress = 0
    private var generation = UUID()
    var translatingRequest: UUID?

    var language: String { Self.resolve(selection) }

    static func resolve(_ selection: String) -> String {
        guard selection == "system" else { return selection }
        let preferred = Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
        let tag = preferred.minimalIdentifier
        if preferred.languageCode?.identifier == "zh" { return preferred.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans" }
        return LanguagePack.validLanguage(tag) ? tag : "en"
    }

    init(defaults: UserDefaults, store: LanguageStore, interface: InterfaceLanguage) {
        self.defaults = defaults
        self.store = store
        self.interface = interface
        let saved = defaults.string(forKey: "interfaceLanguage") ?? "system"
        let initial = LanguagePack.validLanguage(saved) ? saved : "system"
        selection = initial
        automatic = defaults.bool(forKey: "translateInterface." + Self.resolve(initial))
    }

    func select(_ tag: String) async {
        guard tag == "system" || LanguagePack.validLanguage(tag) else { return }
        selection = tag
        defaults.set(tag, forKey: "interfaceLanguage")
        automatic = defaults.bool(forKey: "translateInterface." + language)
        message = ""
        await refresh()
    }

    func enable(_ enabled: Bool) async {
        automatic = enabled
        defaults.set(enabled, forKey: "translateInterface." + language)
        message = ""
        await refresh()
    }

    func reset() async {
        defaults.removeObject(forKey: "interfaceLanguage")
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("translateInterface.") {
            defaults.removeObject(forKey: key)
        }
        selection = "system"
        automatic = false
        message = ""
        await refresh()
    }

    func refresh() async {
        let token = UUID()
        generation = token
        request = nil
        progress = 0
        let next = language == "en" ? LanguageSnapshot() : await store.snapshot(language: language, automatic: automatic)
        guard generation == token else { return }
        snapshot = next
        interface.apply(next)
        if automatic && language != "en" && next.values.count < LanguagePack.catalog.count { request = token }
    }

    func finish(_ token: UUID, error: InterfaceCopy?) async {
        guard request == token else { return }
        let next = await store.snapshot(language: language, automatic: automatic)
        guard request == token else { return }
        request = nil
        progress = 0
        snapshot = next
        interface.apply(next)
        message = error.map { L10n($0) } ?? ""
    }
}
