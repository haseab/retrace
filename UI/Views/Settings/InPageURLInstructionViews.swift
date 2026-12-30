import SwiftUI

struct InPageURLInstructionsDisclosure<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                    isExpanded.toggle()
                }
            }) {
                HStack(spacing: 10) {
                    Text(title)
                        .font(.retraceCaption2Bold)
                        .foregroundColor(.retracePrimary)

                    Spacer()

                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.retraceSecondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    content()
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(Color.white.opacity(0.04))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct InPageURLSecurityWarning: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let showSafariSpecificLine: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundColor(.retraceWarning)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(L10n(.uiImportantSecurityWarning))
                    .font(.retraceCaption2Bold)
                    .foregroundColor(.retraceWarning)

                if showSafariSpecificLine {
                    Text(L10n(.uiSafariMayShowAVerySevereWarning))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                }

                Text(L10n(.uiAfterTurningThisOnBeVeryCareful))
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)

                Text(L10n(.uiRetraceOnlyUsesThisAccessToExtract))
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)
            }
        }
    }
}
