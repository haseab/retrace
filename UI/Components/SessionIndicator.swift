import SwiftUI
import Shared

/// Visual indicator for an app segment in the timeline
/// Shows app icon, name, and duration with consistent color coding
public struct SessionIndicator: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared

    // MARK: - Properties

    let segment: Segment
    let width: CGFloat
    let isSelected: Bool
    let onTap: () -> Void

    @State private var isHovered = false

    // MARK: - Initialization

    public init(
        segment: Segment,
        width: CGFloat,
        isSelected: Bool = false,
        onTap: @escaping () -> Void = {}
    ) {
        self.segment = segment
        self.width = width
        self.isSelected = isSelected
        self.onTap = onTap
    }

    // MARK: - Body

    public var body: some View {
        VStack(spacing: 0) {
            // Session bar
            Rectangle()
                .fill(segmentColor)
                .frame(width: width, height: 24)
                .overlay(
                    HStack(spacing: 4) {
                        // App icon (if available)
                        if let icon = appIcon {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: 16, height: 16)
                        }

                        // App name
                        if width > 60 {
                            Text(segment.bundleID)
                                .font(.retraceCaption2)
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 4)
                )
                .cornerRadius(4)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(
                            borderColor,
                            lineWidth: isSelected ? 2 : (isHovered ? 1.5 : 0)
                        )
                )
                .shadow(
                    color: isSelected ? segmentColor.opacity(0.5) : .clear,
                    radius: 4,
                    x: 0,
                    y: 2
                )
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture {
            onTap()
        }
        .popover(isPresented: .constant(isHovered && !isSelected)) {
            segmentTooltip
        }
    }

    // MARK: - Tooltip

    private var segmentTooltip: some View {
        VStack(alignment: .leading, spacing: .spacingS) {
            // App name and icon
            HStack(spacing: .spacingS) {
                if let icon = appIcon {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 32, height: 32)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(segment.bundleID)
                        .font(.retraceHeadline)
                        .foregroundColor(.retracePrimary)

                    Text(segment.bundleID)
                        .font(.retraceCaption)
                        .foregroundColor(.retraceSecondary)
                        .lineLimit(1)
                }
            }

            Divider()

            // Session details
            DetailRow(label: L10n(.uiStart), value: formatTime(segment.startDate))
            DetailRow(label: L10n(.uiEnd), value: formatTime(segment.endDate))
            DetailRow(label: L10n(.uiDuration), value: formatDuration(segment.duration))

            // Window title (if available)
            if let windowName = segment.windowName, !windowName.isEmpty {
                Divider()
                DetailRow(label: L10n(.uiWindow), value: windowName)
            }

            // URL (if browser)
            if let url = segment.browserUrl, !url.isEmpty {
                DetailRow(label: "URL", value: url)
            }
        }
        .padding(.spacingM)
        .frame(maxWidth: 300)
    }

    // MARK: - Helpers

    private var segmentColor: Color {
        Color.segmentColor(for: segment.bundleID)
    }

    private var borderColor: Color {
        if isSelected {
            return .retraceAccent
        } else if isHovered {
            return .white.opacity(0.5)
        } else {
            return .clear
        }
    }

    private var appIcon: NSImage? {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: segment.bundleID) else {
            return nil
        }
        return NSWorkspace.shared.icon(forFile: appURL.path)
    }

    private func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let hours = Int(duration) / 3600
        let minutes = Int(duration) / 60 % 60
        let seconds = Int(duration) % 60

        if hours > 0 {
            return String(format: "%dh %dm", hours, minutes)
        } else if minutes > 0 {
            return String(format: "%dm %ds", minutes, seconds)
        } else {
            return String(format: "%ds", seconds)
        }
    }
}

// MARK: - Detail Row

private struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label + ":")
                .font(.retraceCaption)
                .foregroundColor(.retraceSecondary)
                .frame(width: 70, alignment: .leading)

            Text(value)
                .font(.retraceCaption)
                .foregroundColor(.retracePrimary)
                .lineLimit(2)

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Preview

#if DEBUG
struct SessionIndicator_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: .spacingM) {
            // Normal segment
            SessionIndicator(
                segment: Segment(
                    id: SegmentID(value: 1),
                    bundleID: "com.google.Chrome",
                    startDate: Date().addingTimeInterval(-3600),
                    endDate: Date().addingTimeInterval(-1800),
                    windowName: "GitHub - retrace/main",
                    browserUrl: "https://github.com/haseab/retrace"
                ),
                width: 150,
                isSelected: false
            )

            // Selected segment
            SessionIndicator(
                segment: Segment(
                    id: SegmentID(value: 1),
                    bundleID: "com.apple.dt.Xcode",
                    startDate: Date().addingTimeInterval(-1800),
                    endDate: Date(),
                    windowName: nil,
                    browserUrl: nil
                ),
                width: 200,
                isSelected: true
            )

            // Short segment
            SessionIndicator(
                segment: Segment(
                    id: SegmentID(value: 1),
                    bundleID: "com.tinyspeck.slackmacgap",
                    startDate: Date().addingTimeInterval(-300),
                    endDate: Date(),
                    windowName: nil,
                    browserUrl: nil
                ),
                width: 50,
                isSelected: false
            )
        }
        .padding()
        .frame(width: 400, height: 300)
        .background(Color.retraceBackground)
        .preferredColorScheme(.dark)
    }
}
#endif
