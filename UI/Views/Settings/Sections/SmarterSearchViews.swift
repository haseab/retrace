import SwiftUI
import App
import Shared

/// Same confirmation is presented by the announcement and the permanent Settings entry.
struct SmarterSearchConfirmation: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @ObservedObject var model: SemanticSearchSettingsModel
    @State private var isStorageExpanded = false
    @State private var pageHeight: CGFloat = 540
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label(L10n(.uiSmartSearch), systemImage: "sparkle.magnifyingglass")
                        .font(.retraceHeadline)
                    Text(L10n(.uiPending))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceWarning)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.retraceWarning.opacity(0.15))
                        .clipShape(Capsule())
                        .help(L10n(.uiSmartSearchIsWaitingForYouTo))
                    Spacer()
                    Button { model.closeConfirmation() } label: {
                        Image(systemName: "xmark").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain).foregroundColor(.retraceSecondary)
                    .accessibilityLabel(L10n(.uiCloseSmartSearch))
                    .help(L10n(.uiCloseWithoutDismissingTheAnnouncement))
                    .keyboardShortcut(.cancelAction)
                }
                Text(L10n(.uiYouCanAsk))
                    .font(.retraceBody).foregroundColor(.retraceSecondary)
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n(.uiFindTheHotelIWasLookingAt))
                    Divider()
                    Text(L10n(.uiShowMeTheConversationAboutDinnerPlans))
                    Divider()
                    Text(L10n(.uiFindTheBlueJacketIWasShopping))
                }
                .font(.retraceBody)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.retraceCard).cornerRadius(12)
                Text(L10n(.uiEverythingIsProcessedOnYourMac))
                    .font(.retraceCaption).foregroundColor(.retraceSecondary)
                if model.isEstimating {
                    ProgressView(L10n(.uiCalculatingStorage))
                } else if let estimate = model.estimate {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isStorageExpanded.toggle()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(spacing: 16) {
                                Image(systemName: "chevron.right")
                                    .font(.retraceCaptionMedium)
                                    .frame(width: 20, height: 24)
                                    .rotationEffect(.degrees(isStorageExpanded ? 90 : 0))
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(L10n(.uiStorageMemory), systemImage: "internaldrive")
                                        .font(.retraceCaptionMedium)
                                    Text(L10n(.uiDisplayUpToAdditionalStorage, String(describing: SemanticSearchSettingsModel.bytes(estimate.additionalBytes))))
                                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            if isStorageExpanded {
                                Divider()
                                VStack(alignment: .leading, spacing: 6) {
                                    estimateRow("Fixed model storage", SemanticSearchSettingsModel.bytes(estimate.missingModelBytes))
                                    Text(L10n(.uiEmbeddingGemma2Ettin68M))
                                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                }
                                Divider()
                                let details = model.storageDetails ?? estimate
                                estimateRow("Search data", "Up to " + SemanticSearchSettingsModel.bytes(details.vectorBytes + details.databaseAllowanceBytes))
                                Divider()
                                if let error = model.storageDetailsError {
                                    Text(error).font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                } else if model.storageDetails == nil {
                                    ProgressView(L10n(.uiCalculatingDetailedEstimate))
                                        .font(.retraceCaption2)
                                } else {
                                    VStack(alignment: .leading, spacing: 6) {
                                        estimateRow("Estimated growth", details.monthlySearchBytes.map {
                                            (Double($0) / 1_000_000_000).formatted(.number.precision(.fractionLength(3))) + " GB/month"
                                        } ?? "Not enough history yet")
                                        if let baseline = details.monthlyRecordingBytes,
                                           let percent = details.monthlyStorageIncreasePercent {
                                            Text(L10n(.uiDisplayYouCurrentlyUseGbMonthThis, String(describing: (Double(baseline) / 1_000_000_000).formatted(.number.precision(.fractionLength(1)))), String(describing: percent.formatted(.number.precision(.fractionLength(0...1))))))
                                                .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                                .help(L10n(.uiCurrentRecordingStorageIsEstimatedFromThe))
                                        }
                                    }
                                }
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.retraceSecondaryBackground)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.retraceBorder, lineWidth: 1))
                        .cornerRadius(12)
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n(.uiStorageMemory))
                    .accessibilityValue(isStorageExpanded ? "Expanded" : "Collapsed")
                    .accessibilityHint(L10n(.uiShowOrHideStorageEstimates))
                    if !estimate.hasCapacity {
                        Text(L10n(.uiMoreFreeSpaceIsNeededIncludingTemporary))
                            .foregroundColor(.orange).font(.retraceCaption)
                    }
                    if !estimate.rerankerReady {
                        Text(L10n(.uiTheEmbeddingModelsCanBePreparedIn))
                            .foregroundColor(.orange).font(.retraceCaption)
                    }
                }
                if let error = model.estimateError {
                    Text(error).foregroundColor(.orange)
                    Button(L10n(.uiTryAgain)) { model.requestActivation() }
                }
                Text(L10n(.uiRecordingAndSearchContinueWhileYourHistory))
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                HStack {
                    Spacer()
                    Button(L10n(.uiTurnOn)) { model.confirmActivation() }
                        .font(.retraceCaptionMedium)
                        .buttonStyle(RetracePrimaryButtonStyle())
                        .disabled(model.isEstimating || model.estimate?.hasCapacity != true)
                        .opacity(model.isEstimating || model.estimate?.hasCapacity != true ? 0.5 : 1)
                        .keyboardShortcut(.defaultAction)
                    Spacer()
                }
            }
            .padding(24)
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: SmarterSearchPageHeight.self, value: geometry.size.height)
                }
            }
        }
        .frame(width: 540, height: min(pageHeight, 640))
        .onPreferenceChange(SmarterSearchPageHeight.self) { height in
            // Expansion adds scrollable content without resizing the consent window.
            guard !isStorageExpanded, height > 0, abs(pageHeight - height) > 0.5 else { return }
            pageHeight = height
        }
        .background(Color.retraceBackground)
        .task(id: isStorageExpanded) {
            if isStorageExpanded { await model.loadStorageDetails() }
        }
    }
    private func estimateRow(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundColor(.retraceSecondary); Spacer(); Text(value).monospacedDigit() }
            .font(.retraceCaption)
    }
}

private struct SmarterSearchPageHeight: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct SmarterSearchModelDetails: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    var body: some View {
        DisclosureGroup(L10n(.uiHowSmarterSearchWorks)) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n(.uiEmbeddingGemma2ConvertsExtractedTextAndScreenshots))
                Text(L10n(.uiEttin68MIsAnOCRRerankerIt))
                Text(L10n(.uiTheBundledEttinRuntimeRequiresMacOS14))
            }
            .font(.retraceCaption2).foregroundColor(.retraceSecondary).padding(.top, 8)
        }
        .font(.retraceCaption)
    }
}

struct SmarterSearchAnnouncement: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @ObservedObject var model: SemanticSearchSettingsModel
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "sparkle.magnifyingglass").font(.title2).foregroundColor(.retraceAccent)
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n(.uiTurnOnSmarterSearch2)).font(.retraceCalloutBold)
                Text(L10n(.uiFindRecordingsByWhatYouRememberBeyond))
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
            }
            Spacer()
            Button(L10n(.uiSeeMore)) { model.requestActivation() }
                .font(.retraceCaptionMedium)
                .buttonStyle(RetraceSecondaryButtonStyle())
            Button { model.dismissAnnouncementFromBanner() } label: {
                Image(systemName: "xmark").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain).foregroundColor(.retraceSecondary)
            .accessibilityLabel(L10n(.uiDismissSmartSearchAnnouncement))
            .help(L10n(.uiDismissAnnouncement))
        }
        .padding(16).background(Color.retraceAccent.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.retraceAccent.opacity(0.3)))
        .cornerRadius(12)
        .onAppear {
            model.noteAnnouncementShown()
            Task { await model.refresh() }
        }
        .sheet(isPresented: $model.isConfirmingActivation) { SmarterSearchConfirmation(model: model) }
    }
}

/// Native System Monitor card: distinct coverage, real observed writes, quiet diagnostics.
struct SmarterSearchMonitorCard: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    @ObservedObject var model: SemanticSearchSettingsModel
    @State private var hoveredActivityIndex: Int?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L10n(.uiSmarterSearch), systemImage: "sparkle.magnifyingglass").font(.retraceCalloutBold)
                Spacer()
                Text(model.preparationTitle)
                    .font(.retraceCaption2).foregroundColor(.retraceAccent)
            }
            Divider().background(Color.retraceBorder)
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n(.ui1ModelDownloads)).font(.retraceCallout)
                modelRow(L10n(.uiMonitorEmbeddinggemmaTextModel), state: model.modelDownloadState(.text),
                    progress: model.downloadProgress)
                modelRow(L10n(.uiMonitorEmbeddinggemmaScreenshotEncoder), state: model.modelDownloadState(.imageEncoder),
                    progress: model.downloadProgress)
                modelRow(L10n(.uiMonitorEttinMTextReranker), state: model.rerankerDownloadState,
                    progress: model.rerankerProgress)
            }
            if model.coverage == nil && model.isEnabled {
                Text(L10n(.uiCountingTextAndScreenshotHistory))
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
            }
            if let coverage = model.coverage {
                coverageRow(L10n(.uiMonitorTextHistory), ready: coverage.historicalText ?? coverage.text, total: coverage.historicalTotal ?? coverage.total, estimate: model.textHistoryEstimate)
                coverageRow(L10n(.uiMonitorScreenshotHistory), ready: coverage.historicalImages ?? coverage.images, total: coverage.historicalTotal ?? coverage.total, estimate: model.imageHistoryEstimate)
                if let total = coverage.historicalTotal, total < coverage.total {
                    Text(L10n(.uiDisplayNewRecordingsTextAndScreenshotEntries, String(describing: coverage.text + coverage.images - (coverage.historicalText ?? 0) - (coverage.historicalImages ?? 0)), String(describing: (coverage.total - total) * 2)))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
                if coverage.pendingIndexVectors > 0 {
                    Text(L10n(.uiDisplaySearchIndexUpgradeSavedEmbeddingsRemaining, String(describing: coverage.pendingIndexVectors.formatted())))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
                if coverage.awaitingOCR > 0 {
                    Text(L10n(.uiDisplayFramesAwaitOcrOrSearchableText, String(describing: coverage.awaitingOCR.formatted())))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
                if coverage.skippedText + coverage.skippedImages + coverage.pendingImages > 0 {
                    Text(L10n(.uiDisplayUnavailableEntriesScreenshotsWaitingForFinal, String(describing: coverage.skippedText + coverage.skippedImages), String(describing: coverage.pendingImages)))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                Text(L10n(.uiPreparationUsesExtraPowerAndMaySlow))
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(L10n(.uiPerformancePower)) { model.openPerformanceSettings() }
                    .font(.retraceCaption2)
                    .buttonStyle(RetraceSecondaryButtonStyle())
            }
            if let date = model.status?.currentRecordingDate, model.status?.state == .indexing {
                Label("Current batch: " + date.formatted(date: .abbreviated, time: .omitted) + " recordings", systemImage: "calendar")
                    .font(.retraceCaption).foregroundColor(.retraceSecondary)
            }
            if let detail = model.status?.detail {
                Text(detail).font(.retraceCaption2).foregroundColor(.retraceSecondary)
            }
            if let error = model.errorMessage {
                Text(error).font(.retraceCaption2).foregroundColor(.orange)
                Button(L10n(.uiRetryPreparation)) { model.retryPreparation() }.font(.retraceCaption)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(L10n(.uiImageEmbeddingsSaved))
                        .font(.retraceCaption).foregroundColor(.retraceSecondary)
                    Text("·")
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary.opacity(0.5))
                    Text(L10n(.uiLast30Min))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary.opacity(0.7))
                    Spacer()
                }
                ActivityBarChart(
                    dataPoints: model.completionHistory,
                    pendingCount: 0,
                    processingCount: 0,
                    completedTint: .retraceAccent,
                    activeTint: .green,
                    pendingTint: .orange,
                    backlogLabel: "queue",
                    maxVisibleBacklogBars: 3,
                    hoveredIndex: $hoveredActivityIndex
                )
                .frame(height: 88)
            }
            .padding(.vertical, 8)
            Divider().background(Color.white.opacity(0.06))
            HStack(spacing: 4) {
                if model.imageHistoryUnavailable {
                    Text(L10n(.uiImageHistoryUnavailable)).font(.retraceCaption2).foregroundColor(.orange)
                } else if model.completionHistory.isEmpty {
                    Text(L10n(.uiLoadingImageHistory)).font(.retraceCaption2).foregroundColor(.retraceSecondary)
                } else {
                    Text(model.recentCompletions.reduce(0, +).formatted())
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundColor(.retraceAccent)
                    Text(L10n(.uiSavedInTheLast30Minutes))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary.opacity(0.7))
                }
                Spacer()
            }
            HStack {
                Button(model.isPreparationPaused ? "Resume preparation" : "Pause preparation") {
                    model.setPreparationPaused(!model.isPreparationPaused)
                }.buttonStyle(.plain).foregroundColor(.retraceAccent)
                Spacer()
                DisclosureGroup(L10n(.uiDetails)) {
                    Text(L10n(.uiProgressUpdatesWithTheRestOfSystem))
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                    SmarterSearchModelDetails()
                }.frame(maxWidth: 240)
            }.font(.retraceCaption)
        }
        .padding(20).background(Color.retraceCard).cornerRadius(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.retraceBorder))
        .onAppear { model.cardDidAppear() }.onDisappear { model.cardDidDisappear() }
    }
    private func modelRow(_ title: String, state: SemanticSearchSettingsModel.ModelDownloadState, progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: state == .complete ? "checkmark.circle.fill" : state == .paused ? "pause.circle" : "circle")
                    .foregroundColor(state == .complete ? .retraceSuccess : .retraceSecondary)
                Text(title).foregroundColor(.retracePrimary)
                Spacer()
                Text(modelStateLabel(state, progress: progress))
                    .foregroundColor(state == .complete ? .retraceSuccess : .retraceSecondary)
            }.font(.retraceCaption2)
            if state == .downloading {
                ProgressView(value: min(1, max(0, progress))).tint(.retraceAccent)
            }
        }
    }

    private func modelStateLabel(_ state: SemanticSearchSettingsModel.ModelDownloadState, progress: Double) -> String {
        switch state {
        case .complete: return L10n(.uiMonitorComplete)
        case .downloading: return progress >= 1 ? "Verifying…" : "\(Int(progress * 100))%"
        case .paused: return L10n(.uiPaused)
        case .waiting: return L10n(.uiMonitorWaiting)
        case .checking: return L10n(.uiMonitorChecking)
        case .failed: return L10n(.uiMonitorNeedsAttention)
        }
    }

    private func coverageRow(_ title: String, ready: Int, total: Int, estimate: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title); Spacer(); Text("\(ready.formatted()) / \(total.formatted())").monospacedDigit() }
                .font(.retraceCaption)
            ProgressView(value: Double(min(max(0, ready), max(1, total))), total: Double(max(1, total))).tint(.retraceAccent)
            Text(estimate)
                .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                .help(L10n(.uiEstimatedFromRecentProgressForThisBar))
        }
    }
}
