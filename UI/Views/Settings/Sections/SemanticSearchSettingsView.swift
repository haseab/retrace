import SwiftUI
import Shared
import App

/// Settings card for semantic search (search by meaning).
///
/// The card holds no state of its own apart from its confirmation alert: every instance for a coordinator
/// (the Advanced tab, settings search) observes the same `SemanticSearchSettingsModel`, which goes on
/// downloading and turns the setting on when the card is no longer on screen.
struct SemanticSearchSettingsCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @ObservedObject private var model: SemanticSearchSettingsModel
    @State private var isConfirmingIndexRemoval = false
    @State private var isConfirmingDataRemoval = false

    init(coordinator: AppCoordinator) {
        _model = ObservedObject(wrappedValue: SemanticSearchSettingsModel.shared(for: coordinator))
    }

    /// The card over a model made elsewhere (previews and tests).
    init(model: SemanticSearchSettingsModel) {
        _model = ObservedObject(wrappedValue: model)
    }

    var body: some View {
        ModernSettingsCard(title: L10n(.uiSmarterSearch), icon: "sparkle.magnifyingglass") {
            VStack(alignment: .leading, spacing: 12) {
                SmarterSearchModelDetails()
                if !model.isEnabled {
                    Button(L10n(.uiTurnOnSmarterSearch)) { model.requestActivation() }.disabled(model.isRemovingIndex)
                }
                if model.isEnabled || model.downloading != nil {
                    HStack {
                        Button(L10n(.uiViewProgressInSystemMonitor)) {
                            NotificationCenter.default.post(name: .openSystemMonitor, object: nil)
                        }
                        Spacer()
                        Button(model.isPreparationPaused ? "Resume preparation" : "Pause preparation") {
                            model.setPreparationPaused(!model.isPreparationPaused)
                        }
                    }.font(.retraceCaption)
                }
                ModernToggleRow(
                    title: L10n(.uiSearchByMeaning),
                    subtitle: L10n(.uiFindAMomentByDescribingItEven)
                        + "Runs entirely on this Mac and makes Relevance the default search order. "
                        + "Downloads a \(model.textModelSizeMB) MB model once.",
                    isOn: Binding(get: { model.isEnabled }, set: { if $0 { model.requestActivation() } else { model.setEnabled(false) } }),
                    disabled: !model.canChangeSwitches || model.isRemovingIndex,
                    badge: "BETA"
                )

                ModernToggleRow(
                    title: L10n(.uiAlsoIndexWhatScreensLookLike),
                    subtitle: L10n(.uiFindsAScreenByWhatItShowed)
                        + "text. Screens with no readable text at all aren't indexed yet. "
                        + "Downloads a \(model.imageModelSizeMB) MB image encoder once. Screenshots are indexed "
                        + "only while on power, about ten times more slowly than text.",
                    isOn: Binding(get: { model.isImagesEnabled }, set: { model.setImagesEnabled($0) }),
                    disabled: !model.canChangeSwitches || !model.isEnabled
                )

                ModernToggleRow(
                    title: L10n(.uiImproveRelevanceWithALocalReranker),
                    subtitle: model.isRerankAvailable
                        ? "Ettin 68M reads the text and title of up to 20 results and refines their order after the first results appear. Runs entirely on this Mac."
                        : "Prepared automatically when you turn on Smarter Search. No additional history index is needed.",
                    isOn: Binding(get: { model.isRerankEnabled }, set: { model.setRerankEnabled($0) }),
                    disabled: !model.isEnabled || !model.isRerankAvailable,
                    badge: "BETA"
                )

                if model.downloading != nil {
                    ProgressView(value: model.downloadProgress)
                        .tint(.retraceAccent)
                }

                if let statusText = model.statusText {
                    Text(statusText)
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let errorMessage = model.errorMessage {
                    Button(L10n(.uiRetryPreparation)) { model.retryPreparation() }
                        .font(.retraceCaption)
                    Text(errorMessage)
                        .font(.retraceCaption2)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.downloading == nil {
                    Button(L10n(.uiRemoveDownloadedSearchData), role: .destructive) { isConfirmingDataRemoval = true }
                        .font(.retraceCaption).disabled(model.isRemovingIndex)
                }
                if model.hasIndex && model.downloading == nil {
                    HStack {
                        Spacer()
                        ModernButton(title: L10n(.uiRemoveIndex), icon: "trash", style: .secondary) {
                            isConfirmingIndexRemoval = true
                        }
                        .disabled(model.isRemovingIndex)
                    }
                }
            }
        }
        .sheet(isPresented: $model.isConfirmingActivation) { SmarterSearchConfirmation(model: model) }
        .confirmationDialog(L10n(.uiRemoveDownloadedSearchData2), isPresented: $isConfirmingDataRemoval) {
            Button(L10n(.uiRemoveSearchData), role: .destructive) { model.removeDownloadedData() }
        } message: {
            Text(L10n(.uiThisTurnsOffSmarterSearchRemovesIts))
        }
        .alert(L10n(.uiRemoveSemanticSearchIndex), isPresented: $isConfirmingIndexRemoval) {
            Button(L10n(.uiCancel), role: .cancel) {}
            Button(L10n(.uiRemoveIndex), role: .destructive) {
                model.removeIndex()
            }
        } message: {
            Text(model.removeIndexConfirmation)
        }
        .onAppear { model.cardDidAppear() }
        .onDisappear { model.cardDidDisappear() }
    }
}
