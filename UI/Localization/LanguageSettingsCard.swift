import SwiftUI
import Translation
import UniformTypeIdentifiers

@MainActor
struct LanguageSettingsCard: View {
    @ObservedObject var model: LanguageSettings = .shared
    @ObservedObject private var interface = InterfaceLanguage.shared
    @State private var languages = ["zh-Hans", "zh-Hant", "fr", "es"]
    @State private var busy = false
    @State private var confirmRemoval = false
    let record: (String, String) -> Void

    private func name(_ tag: String) -> String {
        if tag == "en" { return "English" }
        if tag == "system" { return L10n(.uiSystem) }
        return Locale(identifier: tag).localizedString(forIdentifier: tag) ?? tag
    }

    var body: some View {
        ModernSettingsCard(title: L10n(.uiLanguage), icon: "globe") {
            VStack(alignment: .leading, spacing: 10) {
                Picker(L10n(.uiLanguage), selection: Binding(get: { model.selection }, set: { tag in
                    Task {
                        await model.select(tag)
                        record("select", "success")
                    }
                })) {
                    ForEach(["system", "en"] + languages, id: \.self) { tag in
                        Text(name(tag)).tag(tag)
                    }
                    if !["system", "en"].contains(model.selection), !languages.contains(model.selection) {
                        Text(name(model.selection)).tag(model.selection)
                    }
                }
                .task {
                    languages = await Task.detached {
                        let tags = Locale.availableIdentifiers.map { Locale.Language(identifier: $0).minimalIdentifier }
                        return Set(tags + ["zh-Hans", "zh-Hant"]).filter {
                            $0 != "en" && !$0.hasPrefix("en-") && $0 != "zh" && LanguagePack.validLanguage($0)
                        }.sorted()
                    }.value
                }
                if model.language != "en" {
                    if #available(macOS 15, *) {
                        Toggle(L10n(.uiTranslateOnThisMac), isOn: Binding(get: { model.automatic }, set: { value in
                            Task {
                                await model.enable(value)
                                record(value ? "enable" : "disable", "success")
                            }
                        }))
                        Text(L10n(.uiAppleMayAskToDownloadLanguagesOnly)).foregroundStyle(.secondary)
                        if model.request != nil {
                            ProgressView(value: Double(model.snapshot.values.count + model.progress),
                                         total: Double(InterfaceCopy.allCases.count))
                        } else if model.automatic && model.snapshot.values.count < InterfaceCopy.allCases.count {
                            Button(L10n(.uiRetry)) {
                                record("retry", "started")
                                Task { await model.refresh() }
                            }
                        }
                    } else {
                        Text(L10n(.uiRequiresMacOS15OrLater))
                    }
                    Text(L10n(.ui0Of1Translated, String(model.snapshot.values.count + model.progress),
                              String(InterfaceCopy.allCases.count)) + " · " +
                         L10n(.ui0CommunityOverrides, String(model.snapshot.overrides)))
                    if model.snapshot.stale > 0 { Text(L10n(.ui0OutdatedEntries, String(model.snapshot.stale))) }
                }
                HStack {
                    Button(L10n(.uiImportJSON)) { choose(importing: true) }
                    Button(L10n(.uiExportTranslationKit)) { choose(importing: false) }
                    if model.language != "en" {
                        Button(L10n(.uiExportMissing)) { choose(importing: false, missing: true) }
                    }
                }
                if model.snapshot.overrides + model.snapshot.stale > 0 {
                    Button(L10n(.uiRemoveOverrides), role: .destructive) { confirmRemoval = true }
                        .confirmationDialog(L10n(.uiConfirmRemoval), isPresented: $confirmRemoval, titleVisibility: .visible) {
                            Button(L10n(.uiRemoveOverrides), role: .destructive) {
                                perform("remove") {
                                    try await model.store.remove(language: model.language)
                                    await model.refresh()
                                }
                            }
                        }
                }
                if !model.message.isEmpty { Text(model.message).fixedSize(horizontal: false, vertical: true) }
            }
            .font(.retraceCalloutMedium)
            .foregroundColor(.retracePrimary)
            .disabled(busy)
        }
    }

    private func choose(importing: Bool, missing: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = importing
        panel.canChooseDirectories = !importing
        panel.canCreateDirectories = !importing
        if importing { panel.allowedContentTypes = [.json] }
        let action = importing ? "import" : (missing ? "export_missing" : "export")
        busy = true
        panel.begin { response in
            busy = false
            guard response == .OK, let url = panel.url else { record(action, "cancelled"); return }
            perform(action) {
                if importing {
                    let result = try await model.store.load(url)
                    await model.select(result.language)
                    model.message = L10n(.uiImported0TranslationsSkipped1OutdatedEntries, String(result.count), String(result.stale))
                } else {
                    _ = try await model.store.export(to: url, language: model.language, missingOnly: missing)
                    model.message = L10n(.uiTranslationKitExported)
                }
            }
        }
    }

    private func perform(_ action: String, work: @escaping @MainActor () async throws -> Void) {
        busy = true
        model.message = ""
        Task {
            defer { busy = false }
            do {
                try await work()
                record(action, "success")
            } catch {
                model.message = L10n(action == "import" ? .uiInvalidTranslationFileCheckTheKitInstructions : .uiCouldNotSaveTranslations)
                record(action, "failed")
            }
        }
    }
}

// General and search can display two cards. Host one session above both.
@available(macOS 15, *)
@MainActor
struct LanguageTranslationHost: View {
    @ObservedObject var model: LanguageSettings = .shared
    let record: (String, String) -> Void

    var body: some View {
        if let token = model.request {
            AppleInterfaceTranslation(model: model, token: token, record: record).id(token)
        }
    }
}

@available(macOS 15, *)
@MainActor
private struct AppleInterfaceTranslation: View {
    @ObservedObject var model: LanguageSettings
    let token: UUID
    let record: (String, String) -> Void
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .task {
                let source = Locale.Language(identifier: "en")
                let target = Locale.Language(identifier: model.language)
                let status = await LanguageAvailability().status(from: source, to: target)
                guard !Task.isCancelled, model.request == token else { return }
                if status == .unsupported {
                    await model.finish(token, error: .uiAppleTranslationIsUnavailableForThisLanguage)
                    record("translate", "unsupported")
                } else {
                    configuration = .init(source: source, target: target)
                }
            }
            .translationTask(configuration) { session in
                await model.translate(session, token: token, record: record)
            }
    }
}

@available(macOS 15, *)
extension LanguageSettings {
    func translate(_ session: TranslationSession, token: UUID, record: (String, String) -> Void) async {
        guard request == token, translatingRequest != token else { return }
        translatingRequest = token
        defer {
            if translatingRequest == token { translatingRequest = nil }
        }
        let language = self.language
        do {
            try await session.prepareTranslation()
            let saved = await self.store.snapshot(language: language, automatic: true)
            try Task.checkCancellation()
            guard self.request == token else { return }
            let missing = InterfaceCopy.allCases.filter { saved.values[$0.id] == nil }
            self.progress = saved.values.count - self.snapshot.values.count
            for offset in stride(from: 0, to: missing.count, by: 32) {
                try Task.checkCancellation()
                guard self.request == token else { return }
                let batch = missing[offset...].prefix(32).map {
                    TranslationSession.Request(sourceText: $0.translationSource, clientIdentifier: $0.id)
                }
                let results = try await session.translations(from: batch)
                try Task.checkCancellation()
                guard self.request == token else { return }
                var values = [String: String]()
                for response in results {
                    guard let id = response.clientIdentifier, let source = LanguagePack.catalog[id],
                          LanguagePack.valid(response.targetText, for: source) else { continue }
                    values[id] = response.targetText
                }
                try await self.store.cache(values, language: language)
                guard self.request == token else { return }
                self.progress += values.count
            }
            await self.finish(token, error: nil)
            record("translate", self.snapshot.values.count == InterfaceCopy.allCases.count ? "success" : "partial")
        } catch {
            guard self.request == token else { return }
            await self.finish(token, error: .uiTranslationInterruptedRetryToResume)
            record("translate", "failed")
        }
    }
}
