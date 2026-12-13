import SwiftUI
import App
import Shared

/// Same confirmation is presented by the announcement and the permanent Settings entry.
struct SmarterSearchConfirmation: View {
    @ObservedObject var model: SemanticSearchSettingsModel
    @State private var isStorageExpanded = false
    @State private var pageHeight: CGFloat = 540
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("Smart Search", systemImage: "sparkle.magnifyingglass")
                        .font(.retraceHeadline)
                    Text("Pending")
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceWarning)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.retraceWarning.opacity(0.15))
                        .clipShape(Capsule())
                        .help("Smart Search is waiting for you to turn it on.")
                    Spacer()
                    Button { model.closeConfirmation() } label: {
                        Image(systemName: "xmark").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain).foregroundColor(.retraceSecondary)
                    .accessibilityLabel("Close Smart Search")
                    .help("Close without dismissing the announcement")
                    .keyboardShortcut(.cancelAction)
                }
                Text("You can ask…")
                    .font(.retraceBody).foregroundColor(.retraceSecondary)
                VStack(alignment: .leading, spacing: 12) {
                    Text("“Find the hotel I was looking at for my trip.”")
                    Divider()
                    Text("“Show me the conversation about dinner plans.”")
                    Divider()
                    Text("“Find the blue jacket I was shopping for.”")
                }
                .font(.retraceBody)
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.retraceCard).cornerRadius(12)
                Text("Everything is processed on your Mac.")
                    .font(.retraceCaption).foregroundColor(.retraceSecondary)
                if model.isEstimating {
                    ProgressView("Calculating storage…")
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
                                    Label("Storage & memory", systemImage: "internaldrive")
                                        .font(.retraceCaptionMedium)
                                    Text("Up to \(SemanticSearchSettingsModel.bytes(estimate.additionalBytes)) additional storage")
                                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            if isStorageExpanded {
                                Divider()
                                VStack(alignment: .leading, spacing: 6) {
                                    estimateRow("Fixed model storage", SemanticSearchSettingsModel.bytes(estimate.missingModelBytes))
                                    Text("EmbeddingGemma 2 · Ettin 68M")
                                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                }
                                Divider()
                                let details = model.storageDetails ?? estimate
                                estimateRow("Search data", "Up to " + SemanticSearchSettingsModel.bytes(details.vectorBytes + details.databaseAllowanceBytes))
                                Divider()
                                if let error = model.storageDetailsError {
                                    Text(error).font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                } else if model.storageDetails == nil {
                                    ProgressView("Calculating detailed estimate…")
                                        .font(.retraceCaption2)
                                } else {
                                    VStack(alignment: .leading, spacing: 6) {
                                        estimateRow("Estimated growth", details.monthlySearchBytes.map {
                                            (Double($0) / 1_000_000_000).formatted(.number.precision(.fractionLength(3))) + " GB/month"
                                        } ?? "Not enough history yet")
                                        if let baseline = details.monthlyRecordingBytes,
                                           let percent = details.monthlyStorageIncreasePercent {
                                            Text("You currently use \((Double(baseline) / 1_000_000_000).formatted(.number.precision(.fractionLength(1)))) GB/month. This adds \(percent.formatted(.number.precision(.fractionLength(0...1))))%.")
                                                .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                                                .help("Current recording storage is estimated from the last seven days, as on the Dashboard.")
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
                    .accessibilityLabel("Storage & memory")
                    .accessibilityValue(isStorageExpanded ? "Expanded" : "Collapsed")
                    .accessibilityHint("Show or hide storage estimates")
                    if !estimate.hasCapacity {
                        Text("More free space is needed, including temporary setup space. Free some storage and try again.")
                            .foregroundColor(.orange).font(.retraceCaption)
                    }
                    if !estimate.rerankerReady {
                        Text("The embedding models can be prepared in this build. The Ettin runtime is not available yet; relevance reranking will remain off until it is installed.")
                            .foregroundColor(.orange).font(.retraceCaption)
                    }
                }
                if let error = model.estimateError {
                    Text(error).foregroundColor(.orange)
                    Button("Try again") { model.requestActivation() }
                }
                Text("Recording and search continue while your history is prepared.")
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                HStack {
                    Spacer()
                    Button("Turn on") { model.confirmActivation() }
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
    var body: some View {
        DisclosureGroup("How Smarter Search works") {
            VStack(alignment: .leading, spacing: 8) {
                Text("EmbeddingGemma 2 converts extracted text and screenshots into 256-dimensional embeddings, compact representations that help find related meaning beyond exact words.")
                Text("Ettin 68M is an OCR reranker. It reads the query alongside the text and titles of up to 20 candidate results to improve their order. It does not analyze screenshot pixels or create another history index.")
                Text("The bundled Ettin runtime requires macOS 14 or later. Both models run locally. Your recordings and searches are not uploaded. Models unload when idle; preparation follows Power Settings.")
            }
            .font(.retraceCaption2).foregroundColor(.retraceSecondary).padding(.top, 8)
        }
        .font(.retraceCaption)
    }
}

struct SmarterSearchAnnouncement: View {
    @ObservedObject var model: SemanticSearchSettingsModel
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "sparkle.magnifyingglass").font(.title2).foregroundColor(.retraceAccent)
            VStack(alignment: .leading, spacing: 4) {
                Text("Turn on Smarter Search").font(.retraceCalloutBold)
                Text("Find recordings by what you remember, beyond exact words. Runs entirely on your Mac.")
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
            }
            Spacer()
            Button("See more") { model.requestActivation() }
                .font(.retraceCaptionMedium)
                .buttonStyle(RetraceSecondaryButtonStyle())
            Button { model.dismissAnnouncementFromBanner() } label: {
                Image(systemName: "xmark").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain).foregroundColor(.retraceSecondary)
            .accessibilityLabel("Dismiss Smart Search announcement")
            .help("Dismiss announcement")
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
    @ObservedObject var model: SemanticSearchSettingsModel
    @State private var hoveredActivityIndex: Int?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Smarter Search", systemImage: "sparkle.magnifyingglass").font(.retraceCalloutBold)
                Spacer()
                Text(model.preparationTitle)
                    .font(.retraceCaption2).foregroundColor(.retraceAccent)
            }
            Divider().background(Color.retraceBorder)
            VStack(alignment: .leading, spacing: 14) {
                Text("1 · Model downloads").font(.retraceCallout)
                modelRow("EmbeddingGemma 2 · text model", state: model.modelDownloadState(.text),
                    progress: model.downloadProgress)
                modelRow("EmbeddingGemma 2 · screenshot encoder", state: model.modelDownloadState(.imageEncoder),
                    progress: model.downloadProgress)
                modelRow("Ettin 68M · text reranker", state: model.rerankerDownloadState,
                    progress: model.rerankerProgress)
            }
            if let coverage = model.coverage {
                coverageRow("2 · Text history", ready: coverage.historicalText ?? coverage.text, total: coverage.historicalTotal ?? coverage.total, estimate: model.textHistoryEstimate)
                coverageRow("3 · Screenshot history", ready: coverage.historicalImages ?? coverage.images, total: coverage.historicalTotal ?? coverage.total, estimate: model.imageHistoryEstimate)
                if let total = coverage.historicalTotal, total < coverage.total {
                    Text("New recordings: \(coverage.text + coverage.images - (coverage.historicalText ?? 0) - (coverage.historicalImages ?? 0)) / \((coverage.total - total) * 2) text and screenshot entries ready")
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
                if coverage.pendingIndexVectors > 0 {
                    Text("Search index upgrade · \(coverage.pendingIndexVectors.formatted()) saved embeddings remaining")
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
                if coverage.awaitingOCR > 0 {
                    Text("\(coverage.awaitingOCR.formatted()) frames await OCR or searchable text")
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
                if coverage.skippedText + coverage.skippedImages + coverage.pendingImages > 0 {
                    Text("\(coverage.skippedText + coverage.skippedImages) unavailable entries · \(coverage.pendingImages) screenshots waiting for final processing")
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                Text("Preparation uses extra power and may slow your Mac.")
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Performance & Power") { model.openPerformanceSettings() }
                    .font(.retraceCaption2)
                    .buttonStyle(RetraceSecondaryButtonStyle())
            }
            if let date = model.status?.currentRecordingDate, model.status?.state == .indexing {
                Label("Current batch: " + date.formatted(date: .abbreviated, time: .omitted) + " recordings", systemImage: "calendar")
                    .font(.retraceCaption).foregroundColor(.retraceSecondary)
            }
            if model.isWaitingForOCR {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.retraceWarning)
                    Text("History preparation is paused until OCR is turned on.")
                        .foregroundColor(.retraceWarning)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open OCR settings") { model.openOCRSettings() }
                        .buttonStyle(.plain).foregroundColor(.retraceAccent)
                }
                .font(.retraceCaption2)
            } else if let detail = model.status?.detail {
                Text(detail).font(.retraceCaption2).foregroundColor(.retraceSecondary)
            }
            if let error = model.errorMessage {
                Text(error).font(.retraceCaption2).foregroundColor(.orange)
                Button("Retry preparation") { model.retryPreparation() }.font(.retraceCaption)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Embeddings saved")
                        .font(.retraceCaption).foregroundColor(.retraceSecondary)
                    Text("·")
                        .font(.retraceCaption2).foregroundColor(.retraceSecondary.opacity(0.5))
                    Text("Last 30 min")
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
                Text("\(model.recentCompletions.reduce(0, +))")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundColor(.retraceAccent)
                Text("saved in the last 30 minutes")
                    .font(.retraceCaption2).foregroundColor(.retraceSecondary.opacity(0.7))
                Spacer()
            }
            HStack {
                Button(model.isPreparationPaused ? "Resume preparation" : "Pause preparation") {
                    model.setPreparationPaused(!model.isPreparationPaused)
                }.buttonStyle(.plain).foregroundColor(.retraceAccent)
                Spacer()
                DisclosureGroup("Details") {
                    Text("Progress updates with the rest of System Monitor, about once a second.")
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
        case .complete: return "Complete"
        case .downloading: return progress >= 1 ? "Verifying…" : "\(Int(progress * 100))%"
        case .paused: return "Paused"
        case .waiting: return "Waiting"
        case .checking: return "Checking…"
        case .failed: return "Needs attention"
        }
    }

    private func coverageRow(_ title: String, ready: Int, total: Int, estimate: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text(title); Spacer(); Text("\(ready.formatted()) / \(total.formatted())").monospacedDigit() }
                .font(.retraceCaption)
            ProgressView(value: Double(min(max(0, ready), max(1, total))), total: Double(max(1, total))).tint(.retraceAccent)
            Text(estimate)
                .font(.retraceCaption2).foregroundColor(.retraceSecondary)
                .help("Estimated from recent progress for this bar. Speed varies with workload and power settings.")
        }
    }
}
