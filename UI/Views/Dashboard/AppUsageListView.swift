import SwiftUI
import AppKit
import Shared

// MARK: - App Usage Layout Size

/// Fixed layout size for app usage list
/// Content stays at a consistent size; the dashboard centers when the window is wide
enum AppUsageLayoutSize {
    case normal

    static func from(width: CGFloat) -> AppUsageLayoutSize {
        return .normal
    }

    // MARK: - Icon Sizes

    var appIconSize: CGFloat { 32 }

    // MARK: - Text Fonts

    var rankFont: Font { .retraceCaption2Bold }
    var appNameFont: Font { .retraceCalloutMedium }
    var sessionFont: Font { .retraceCaption2 }
    var durationFont: Font { .retraceCalloutBold }
    var percentageFont: Font { .retraceCaption2Medium }

    // MARK: - Window Row Fonts (slightly smaller than app fonts)

    var windowNameFont: Font { .retraceCaptionMedium }
    var windowDurationFont: Font { .retraceCaptionBold }

    // MARK: - Spacing & Padding

    var rowSpacing: CGFloat { 12 }
    var rankWidth: CGFloat { 20 }
    var progressBarWidth: CGFloat { 120 }
    var progressBarHeight: CGFloat { 6 }
    var durationWidth: CGFloat { 75 }
    var horizontalPadding: CGFloat { 12 }
    var verticalPadding: CGFloat { 10 }
    var windowRowIndent: CGFloat { 52 }
    var websiteTabRowIndent: CGFloat { windowRowIndent + 30 }
    var websiteTabSectionLeading: CGFloat { websiteTabRowIndent + 14 }
}

// MARK: - Scroll Affordance

/// A subtle inner shadow at the bottom of a container that suggests scrollable content continues
private struct ScrollAffordance: View {
    var height: CGFloat = 24
    var color: Color = .black

    var body: some View {
        VStack {
            Spacer()
            LinearGradient(
                colors: [
                    color.opacity(0),
                    color.opacity(0.6),
                    color.opacity(0.85)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: height)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Window Title Formatting

/// Cleans noisy Chrome PWA prefixes from dashboard window titles.
enum DashboardWindowTitleFormatter {
    private static let chromePWABundlePrefixes = [
        "com.google.Chrome.app.",
        "com.google.Chrome.canary.app."
    ]

    private static let chromeBrowserBundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary"
    ]

    static func displayTitle(for rawTitle: String, appBundleID: String) -> String {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return rawTitle }

        if isChromePWABundleID(appBundleID) {
            return stripChromePWAPrefix(from: title)
        }

        if chromeBrowserBundleIDs.contains(appBundleID),
           title.localizedCaseInsensitiveContains(" web - ") {
            return stripChromePWAPrefix(from: title)
        }

        return title
    }

    /// Strip the enclosing prefix for display without changing the original window target.
    static func childDisplayTitle(for rawTitle: String, appBundleID: String, groupPrefix: String? = nil) -> String {
        let title = displayTitle(for: rawTitle, appBundleID: appBundleID)
        guard let groupPrefix, let separator = title.range(of: " - "),
              title[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) == groupPrefix else {
            return title
        }
        let childTitle = String(title[separator.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return childTitle.isEmpty ? title : childTitle
    }

    private static func isChromePWABundleID(_ bundleID: String) -> Bool {
        chromePWABundlePrefixes.contains { bundleID.hasPrefix($0) }
    }

    private static func stripChromePWAPrefix(from title: String) -> String {
        guard let separatorRange = title.range(of: " - ") else {
            return title
        }

        var stripped = String(title[separatorRange.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Drop leading unread-count badges (for example "(4) ").
        stripped = stripped.replacingOccurrences(
            of: #"^\(\d+\)\s*"#,
            with: "",
            options: .regularExpression
        )

        return stripped.isEmpty ? title : stripped
    }
}

/// Groups already aggregated windows without changing their original action targets.
enum DashboardWindowGrouping {
    struct Group: Identifiable, Sendable {
        var id: String { title }
        let title: String
        let windows: [WindowUsageData]
        let duration: TimeInterval
        let percentage: Double
        let isExpandable: Bool

        var summary: WindowUsageData {
            WindowUsageData(windowName: title, isWebsite: false, duration: duration,
                            percentage: percentage, tabCount: windows.count)
        }
    }

    static func prefix(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Untitled Window" }
        guard let separator = trimmed.range(of: " - ") else { return trimmed }
        let prefix = String(trimmed[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix.isEmpty ? trimmed : prefix
    }

    static func groups(_ windows: [WindowUsageData], appBundleID: String) -> [Group] {
        let grouped = Dictionary(grouping: windows) { window in
            prefix(DashboardWindowTitleFormatter.displayTitle(for: window.displayName, appBundleID: appBundleID))
        }
        return grouped.map { title, windows in
            Group(title: title, windows: windows,
                  duration: windows.reduce(0) { $0 + $1.duration },
                  percentage: windows.reduce(0) { $0 + $1.percentage },
                  isExpandable: windows.count > 1 || title != DashboardWindowTitleFormatter.displayTitle(
                    for: windows[0].displayName, appBundleID: appBundleID))
        }.sorted {
            $0.duration == $1.duration ? $0.title < $1.title : $0.duration > $1.duration
        }
    }
}

/// List-style view for app usage data with expandable window details
struct AppUsageListView: View {
    @ObservedObject private var interfaceLanguage = InterfaceLanguage.shared
    let apps: [AppUsageData]
    let totalTime: TimeInterval
    var layoutSize: AppUsageLayoutSize = .normal
    var scrollAffordanceColor: Color = .retraceBackground
    var loadWindowUsage: ((String, Int) async -> WindowUsagePage)? = nil  // For websites (domain aggregation)
    var loadTabsForDomain: ((String, String) async -> [WindowUsageData])? = nil  // (bundleID, domain) -> tabs for that domain
    var onWindowTapped: ((AppUsageData, WindowUsageData) -> Void)? = nil
    var onUsageAction: ((DashboardUsageTarget, DashboardUsageAction) -> Void)? = nil

    var onGroupingAction: ((String, Bool) -> Void)? = nil

    @State private var prefixGroups: [String: [DashboardWindowGrouping.Group]] = [:]
    @State private var hoveredAppIndex: Int? = nil
    @State private var hoveredWindowKey: String? = nil
    @State private var displayedCount: Int = 20
    @State private var isHoveringLoadMore: Bool = false
    @State private var expandedAppBundleID: String? = nil
    @State private var windowUsageCache: [String: [WindowUsageData]] = [:]  // Website/domain data
    @State private var windowUsageTotalCounts: [String: Int] = [:]
    @State private var domainTabsCache: [String: [WindowUsageData]] = [:]   // Domain-specific tabs (key: "bundleID_domain")
    @State private var loadingWindows: Set<String> = []
    @State private var loadingDomainTabs: Set<String> = []  // Loading state for domain tabs
    @State private var displayedWindowCounts: [String: Int] = [:]
    @State private var displayedDomainTabCounts: [String: Int] = [:]  // Display count for domain tabs
    @State private var isHoveringWindowLoadMore: String? = nil
    @State private var expandedDomainKey: String? = nil  // Track which domain is expanded (key: "bundleID_domain")

    private let loadMoreIncrement: Int = 10
    private let windowLoadIncrement: Int = 10
    private let initialWindowCount: Int = 10
    private let initialDomainTabCount: Int = 5

    var body: some View {
        ZStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(Array(apps.prefix(displayedCount).enumerated()), id: \.element.appBundleID) { index, app in
                        VStack(spacing: 0) {
                            appUsageRow(index: index, app: app, layoutSize: layoutSize)

                            // Expandable window rows - content clips within its container
                            if expandedAppBundleID == app.appBundleID {
                                windowRowsSection(for: app, layoutSize: layoutSize, isBrowser: app.isBrowser)
                                    .transition(.opacity.animation(.easeInOut(duration: 0.15)))
                            }
                        }
                        .clipped()
                    }

                    // Load More button (only show if there are more apps to display)
                    if displayedCount < apps.count {
                        loadMoreButton
                    }
                }
                .padding(16)
                .padding(.bottom, 16) // Extra padding for scroll affordance
            }

            // Inner shadow scroll affordance
            ScrollAffordance(height: 40, color: scrollAffordanceColor)
        }
    }

    // MARK: - Window Rows Section

    /// Get the appropriate data source for browser breakdown (always websites view for browsers)
    private func getWindowData(for app: AppUsageData) -> (windows: [WindowUsageData], isLoading: Bool, showAsTab: Bool) {
        return (
            windows: windowUsageCache[app.appBundleID] ?? [],
            isLoading: loadingWindows.contains(app.appBundleID),
            showAsTab: false
        )
    }

    @ViewBuilder
    private func windowRowsSection(for app: AppUsageData, layoutSize: AppUsageLayoutSize, isBrowser: Bool = false) -> some View {
        let data = getWindowData(for: app)
        let windows = data.windows
        let isLoading = data.isLoading
        let showAsTab = data.showAsTab

        let appColor = Color.segmentColor(for: app.appBundleID)
        let displayedWindowCount = displayedWindowCounts[app.appBundleID] ?? initialWindowCount
        let displayedWindows = Array(windows.prefix(displayedWindowCount))
        let totalWindowCount = windowUsageTotalCounts[app.appBundleID] ?? windows.count
        let hasMoreWindows = totalWindowCount > displayedWindowCount
        let isLoadingMore = isLoading && !windows.isEmpty

        VStack(spacing: 4) {
            if isLoading && (windows.isEmpty || !isBrowser) {
                HStack {
                    Spacer()
                    SpinnerView(size: 14, lineWidth: 2, color: .retraceSecondary)
                    Spacer()
                }
                .padding(.vertical, 8)
                .padding(.leading, layoutSize.windowRowIndent)
            } else if windows.isEmpty {
                HStack {
                    Text(L10n(.uiNoWindowDataAvailable))
                        .font(layoutSize.windowNameFont)
                        .foregroundColor(.retraceSecondary.opacity(0.6))
                        .italic()
                }
                .padding(.vertical, 8)
                .padding(.leading, layoutSize.windowRowIndent)
            } else if !isBrowser {
                prefixRows(for: app, layoutSize: layoutSize)
            } else {
                ForEach(Array(displayedWindows.enumerated()), id: \.element.id) { index, window in
                    // For browsers, show websites view with expandable rows for domain tabs
                    if isBrowser {
                        VStack(spacing: 0) {
                            websiteRow(
                                window: window,
                                app: app,
                                appColor: appColor,
                                layoutSize: layoutSize,
                                rowIndex: index
                            )

                            // Nested tabs for this domain (only for actual websites, not window fallbacks)
                            if window.isWebsite {
                                let domainKey = "\(app.appBundleID)_\(window.displayName)"
                                if expandedDomainKey == domainKey {
                                    domainTabsSection(for: app, domain: window.displayName, appColor: appColor, layoutSize: layoutSize)
                                        .transition(.opacity.animation(.easeInOut(duration: 0.15)))
                                }
                            }
                        }
                    } else {
                        windowRow(
                            window: window,
                            app: app,
                            appColor: appColor,
                            layoutSize: layoutSize,
                            rowIndex: index,
                            isBrowser: isBrowser,
                            showAsTab: showAsTab
                        )
                    }
                }

                // Load More Windows button
                if hasMoreWindows {
                    if isLoadingMore {
                        windowLoadingFooter(layoutSize: layoutSize)
                    } else {
                        windowLoadMoreButton(
                            for: app,
                            remainingCount: max(totalWindowCount - displayedWindowCount, 0),
                            layoutSize: layoutSize
                        )
                    }
                }
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
        .clipped()
    }


    private func prefixRows(for app: AppUsageData, layoutSize: AppUsageLayoutSize) -> some View {
        let groups = prefixGroups[app.appBundleID] ?? []
        let count = displayedWindowCounts[app.appBundleID] ?? initialWindowCount
        let color = Color.segmentColor(for: app.appBundleID)
        return VStack(spacing: 4) {
            ForEach(Array(groups.prefix(count).enumerated()), id: \.element.id) { index, group in
                let groupKey = "\(app.appBundleID)_prefix_\(group.id)"
                VStack(spacing: 0) {
                    websiteRow(window: group.isExpandable ? group.summary : group.windows[0],
                               app: app, appColor: color, layoutSize: layoutSize,
                               rowIndex: index, prefixGroup: group)
                    if group.isExpandable && expandedDomainKey == groupKey {
                        let visibleCount = displayedDomainTabCounts[groupKey] ?? initialDomainTabCount
                        VStack(spacing: 2) {
                            ForEach(group.windows.prefix(visibleCount)) { window in
                                domainTabRow(tab: window, app: app, appColor: color, layoutSize: layoutSize, groupPrefix: group.title)
                            }
                            if group.windows.count > visibleCount {
                                domainTabLoadMoreButton(domainKey: groupKey,
                                    remainingCount: group.windows.count - visibleCount,
                                    layoutSize: layoutSize, isPrefixGroup: true)
                            }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                        .transition(.opacity.animation(.easeInOut(duration: 0.15)))
                    }
                }
            }
            if groups.count > count {
                windowLoadMoreButton(for: app, remainingCount: groups.count - count, layoutSize: layoutSize)
            }
        }
    }

    // MARK: - Window Load More Button

    private func windowLoadMoreButton(for app: AppUsageData, remainingCount: Int, layoutSize: AppUsageLayoutSize) -> some View {
        let isHovering = isHoveringWindowLoadMore == app.appBundleID
        let isLoading = loadingWindows.contains(app.appBundleID)

        return Button(action: {
            if !app.isBrowser { onGroupingAction?("more_groups", true) }
            let currentCount = displayedWindowCounts[app.appBundleID] ?? initialWindowCount
            let desiredCount = currentCount + windowLoadIncrement
            let cachedCount = windowUsageCache[app.appBundleID]?.count ?? 0
            let totalCount = windowUsageTotalCounts[app.appBundleID] ?? cachedCount

            if cachedCount >= desiredCount || cachedCount >= totalCount {
                withAnimation(.easeInOut(duration: 0.2)) {
                    displayedWindowCounts[app.appBundleID] = min(desiredCount, totalCount)
                }
            } else {
                displayedWindowCounts[app.appBundleID] = desiredCount
                loadWindowData(for: app, desiredVisibleCount: desiredCount)
            }
        }) {
            HStack(spacing: 4) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 10, weight: .medium))
                Text(L10n(.uiLoadMore))
                    .font(layoutSize.windowNameFont)
                if !isLoading {
                    Text("(\(min(windowLoadIncrement, remainingCount)) more)")
                        .font(.system(size: 10))
                        .foregroundColor(.retraceSecondary.opacity(0.7))
                } else {
                    Text(L10n(.uiLoading))
                        .font(.system(size: 10))
                        .foregroundColor(.retraceSecondary.opacity(0.7))
                }
            }
            .foregroundColor(.retraceSecondary)
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHovering ? Color.white.opacity(0.06) : Color.white.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .padding(.leading, layoutSize.windowRowIndent)
        .padding(.top, 4)
        .onHover { hovering in
            isHoveringWindowLoadMore = hovering ? app.appBundleID : nil
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }

    private func windowLoadingFooter(layoutSize: AppUsageLayoutSize) -> some View {
        HStack(spacing: 6) {
            SpinnerView(size: 12, lineWidth: 2, color: .retraceSecondary)
            Text(L10n(.uiLoadingMore2))
                .font(layoutSize.windowNameFont)
                .foregroundColor(.retraceSecondary.opacity(0.8))
        }
        .padding(.vertical, 6)
        .padding(.leading, layoutSize.windowRowIndent)
        .padding(.top, 4)
    }

    // MARK: - Window Row

    private func windowRow(window: WindowUsageData, app: AppUsageData, appColor: Color, layoutSize: AppUsageLayoutSize, rowIndex: Int, isBrowser: Bool = false, showAsTab: Bool = false) -> some View {
        let windowKey = "\(app.appBundleID)_\(window.id)"
        let isHovered = hoveredWindowKey == windowKey
        let displayTitle = DashboardWindowTitleFormatter.displayTitle(
            for: window.displayName,
            appBundleID: app.appBundleID
        )

        // For tabs view, extract domain from browserUrl for favicon
        let faviconDomain: String = {
            if showAsTab, let url = window.browserUrl, !url.isEmpty {
                // Extract domain from URL
                if let urlObj = URL(string: url), let host = urlObj.host {
                    return host
                }
            }
            return window.displayName
        }()

        return HStack(spacing: layoutSize.rowSpacing) {
            // Indent spacer + favicon/app icon indicator
            HStack(spacing: 8) {
                Spacer()
                    .frame(width: layoutSize.rankWidth)

                // Favicon for browser URLs, app icon for regular windows
                if isBrowser {
                    FaviconView(domain: faviconDomain, size: 20, fallbackColor: appColor)
                } else {
                    AppIconView(bundleID: app.appBundleID, size: 20)
                }
            }

            // Window/tab name with optional URL subtitle for tabs
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(layoutSize.windowNameFont)
                    .foregroundColor(.retracePrimary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)

                // Show URL as subtitle in tabs view
                if showAsTab, let url = window.browserUrl, !url.isEmpty {
                    Text(url)
                        .font(.system(size: 10))
                        .foregroundColor(.retraceSecondary.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

            // Mini progress bar
            GeometryReader { geometry in
                ZStack(alignment: .trailing) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white.opacity(0.03))

                    RoundedRectangle(cornerRadius: 3)
                        .fill(appColor.opacity(0.5))
                        .frame(width: max(geometry.size.width * window.percentage, 4))
                }
            }
            .frame(width: layoutSize.progressBarWidth * 0.6, height: layoutSize.progressBarHeight - 1)

            // Duration and percentage
            VStack(alignment: .trailing, spacing: 1) {
                Text(formatDuration(window.duration))
                    .font(layoutSize.windowDurationFont)
                    .foregroundColor(.retracePrimary.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)

                Text(String(format: "%.1f%%", window.percentage * 100))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundColor(.retraceSecondary.opacity(0.7))
            }
            .frame(width: layoutSize.durationWidth, alignment: .trailing)
        }
        .padding(.horizontal, layoutSize.horizontalPadding)
        .padding(.vertical, layoutSize.verticalPadding * (showAsTab ? 0.7 : 0.6))
        .padding(.leading, layoutSize.windowRowIndent - layoutSize.rankWidth - 14)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.white.opacity(0.03) : Color.clear)
        )
        .scaleEffect(isHovered ? 1.01 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: isHovered)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                hoveredWindowKey = hovering ? windowKey : nil
            }
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .onTapGesture {
            onWindowTapped?(app, window)
        }
        .contextMenu {
            DashboardUsageMenu(target: .window(app: app, window: window), onAction: onUsageAction)
        }
    }

    // MARK: - Website Row (Expandable) or Window Fallback Row

    /// Shared expandable row for website domains and window-title prefixes.
    /// Plain window fallbacks keep their app icon and open directly.
    private func websiteRow(window: WindowUsageData, app: AppUsageData, appColor: Color, layoutSize: AppUsageLayoutSize, rowIndex: Int, prefixGroup: DashboardWindowGrouping.Group? = nil) -> some View {
        let domainKey = prefixGroup.map { "\(app.appBundleID)_prefix_\($0.id)" }
            ?? "\(app.appBundleID)_\(window.displayName)"
        let isExpandable = prefixGroup?.isExpandable ?? window.isWebsite
        let isExpanded = isExpandable && expandedDomainKey == domainKey
        let isHovered = hoveredWindowKey == domainKey
        let displayTitle = prefixGroup?.title ?? DashboardWindowTitleFormatter.displayTitle(
            for: window.displayName,
            appBundleID: app.appBundleID
        )

        return Button {
            if let group = prefixGroup, group.isExpandable {
                let expanding = expandedDomainKey != domainKey
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandedDomainKey = expanding ? domainKey : nil
                }
                onGroupingAction?(expanding ? "expanded" : "collapsed", true)
            } else if window.isWebsite {
                // Websites expand to show tabs
                withAnimation(.easeInOut(duration: 0.2)) {
                    if expandedDomainKey == domainKey {
                        expandedDomainKey = nil
                    } else {
                        expandedDomainKey = domainKey
                        // Load domain tabs if not cached
                        if domainTabsCache[domainKey] == nil && !loadingDomainTabs.contains(domainKey) {
                            loadDomainTabs(for: app, domain: window.displayName)
                        }
                    }
                }
            } else {
                // Window fallbacks: trigger tap action to open timeline
                onWindowTapped?(app, window)
            }
        } label: {
            HStack(spacing: layoutSize.rowSpacing) {
                // The same hierarchy for websites and title-prefix groups.
                if isExpandable {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(.retraceSecondary.opacity(0.5))
                        .frame(width: 10)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(.easeInOut(duration: 0.2), value: isExpanded)
                } else {
                    // Spacer for alignment when no chevron
                    Spacer()
                        .frame(width: 10)
                }

                // Indent spacer + icon (favicon for websites, app icon for window fallbacks)
                HStack(spacing: 8) {
                    Spacer()
                        .frame(width: layoutSize.rankWidth - 14)

                    if window.isWebsite {
                        FaviconView(domain: window.displayName, size: 20, fallbackColor: appColor)
                    } else {
                        // Window fallback: use app icon
                        AppIconView(bundleID: app.appBundleID, size: 20)
                    }
                }

                // Domain name or window name with tab count metadata for websites
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(layoutSize.windowNameFont)
                        .foregroundColor(.retracePrimary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isExpandable {
                        if let tabCount = window.tabCount {
                            Text(tabCountLabel(tabCount))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.retraceSecondary.opacity(0.65))
                        }
                    }
                }

                Spacer()

                // Use a fixed slot width here instead of GeometryReader to avoid
                // geometry-driven relayout churn in the animated browser expansion.
                let progressBarSlotWidth = layoutSize.progressBarWidth * 0.6
                let progressBarSlotHeight = layoutSize.progressBarHeight - 1
                let progressBarFillWidth = max(progressBarSlotWidth * window.percentage, 4)
                ZStack(alignment: .trailing) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white.opacity(0.03))

                    RoundedRectangle(cornerRadius: 3)
                        .fill(appColor.opacity(0.5))
                        .frame(width: progressBarFillWidth)
                }
                .frame(width: progressBarSlotWidth, height: progressBarSlotHeight)

                // Duration and percentage
                VStack(alignment: .trailing, spacing: 1) {
                    Text(formatDuration(window.duration))
                        .font(layoutSize.windowDurationFont)
                        .foregroundColor(.retracePrimary.opacity(0.85))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)

                    Text(String(format: "%.1f%%", window.percentage * 100))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.retraceSecondary.opacity(0.7))
                }
                .frame(width: layoutSize.durationWidth, alignment: .trailing)
            }
            .padding(.horizontal, layoutSize.horizontalPadding)
            .padding(.vertical, layoutSize.verticalPadding * 0.6)
            .padding(.leading, layoutSize.windowRowIndent - layoutSize.rankWidth - 14)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHovered || isExpanded ? Color.white.opacity(0.03) : Color.clear)
            )
            .scaleEffect(isHovered ? 1.01 : 1.0)
            .animation(.easeInOut(duration: 0.15), value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpandable ? (isExpanded ? "Expanded" : "Collapsed") : "")
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                hoveredWindowKey = hovering ? domainKey : nil
            }
            if hovering {
                NSCursor.pointingHand.push()
                // Preload domain tabs on hover (only for websites)
                if window.isWebsite && domainTabsCache[domainKey] == nil && !loadingDomainTabs.contains(domainKey) {
                    loadDomainTabs(for: app, domain: window.displayName)
                }
            } else {
                NSCursor.pop()
            }
        }
        .contextMenu {
            // A prefix is a navigation folder; actions keep their original window targets.
            if prefixGroup?.isExpandable != true {
                DashboardUsageMenu(
                    target: window.isWebsite ? .website(app: app, domain: window.displayName) : .window(app: app, window: window),
                    onAction: onUsageAction
                )
            }
        }
    }

    // MARK: - Domain Tabs Section

    /// Shows tabs for a specific domain when expanded
    @ViewBuilder
    private func domainTabsSection(for app: AppUsageData, domain: String, appColor: Color, layoutSize: AppUsageLayoutSize) -> some View {
        let domainKey = "\(app.appBundleID)_\(domain)"
        let tabs = domainTabsCache[domainKey] ?? []
        let isLoading = loadingDomainTabs.contains(domainKey)
        let displayedCount = displayedDomainTabCounts[domainKey] ?? initialDomainTabCount
        let displayedTabs = Array(tabs.prefix(displayedCount))
        let hasMoreTabs = tabs.count > displayedCount

        VStack(spacing: 2) {
            if isLoading && tabs.isEmpty {
                HStack {
                    Spacer()
                    SpinnerView(size: 12, lineWidth: 2, color: .retraceSecondary)
                    Spacer()
                }
                .padding(.vertical, 6)
                .padding(.leading, layoutSize.websiteTabSectionLeading)
            } else if tabs.isEmpty {
                HStack {
                    Text(L10n(.uiNoTabDataForThisSite))
                        .font(.system(size: 10))
                        .foregroundColor(.retraceSecondary.opacity(0.5))
                        .italic()
                }
                .padding(.vertical, 6)
                .padding(.leading, layoutSize.websiteTabSectionLeading)
            } else {
                ForEach(Array(displayedTabs.enumerated()), id: \.element.id) { index, tab in
                    domainTabRow(tab: tab, app: app, appColor: appColor, layoutSize: layoutSize)
                }

                // Load more tabs button
                if hasMoreTabs {
                    domainTabLoadMoreButton(domainKey: domainKey, remainingCount: tabs.count - displayedCount, layoutSize: layoutSize)
                }
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    /// Single tab row within the domain expansion
    private func domainTabRow(tab: WindowUsageData, app: AppUsageData, appColor: Color, layoutSize: AppUsageLayoutSize, groupPrefix: String? = nil) -> some View {
        let tabKey = "\(app.appBundleID)_domain_\(tab.id)"
        let isHovered = hoveredWindowKey == tabKey
        let displayTitle = DashboardWindowTitleFormatter.childDisplayTitle(
            for: tab.displayName,
            appBundleID: app.appBundleID,
            groupPrefix: groupPrefix
        )

        return Button {
            onWindowTapped?(app, tab)
        } label: {
            HStack(spacing: 8) {
                Spacer()
                    .frame(width: layoutSize.websiteTabRowIndent)

                // Sub-row marker to keep nested/tabbed hierarchy visible without a heavy card
                Capsule()
                    .fill(appColor.opacity(isHovered ? 0.75 : 0.35))
                    .frame(width: 2, height: 18)

                // Tab title with URL subtitle
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(layoutSize.windowNameFont)
                        .foregroundColor(.retracePrimary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let url = tab.browserUrl, !url.isEmpty {
                        Text(url)
                            .font(.system(size: 10))
                            .foregroundColor(.retraceSecondary.opacity(0.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer()

                HStack(spacing: 5) {
                    Text(formatDuration(tab.duration))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.retraceSecondary.opacity(0.7))

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(.retraceSecondary.opacity(isHovered ? 0.7 : 0.32))
                }
                .frame(width: 60, alignment: .trailing)
            }
            .padding(.trailing, layoutSize.horizontalPadding)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isHovered ? Color.white.opacity(0.025) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n(.uiOpenDetails))
        .contextMenu {
            DashboardUsageMenu(target: app.isBrowser ? .tab(app: app, window: tab) : .window(app: app, window: tab),
                               onAction: onUsageAction)
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                hoveredWindowKey = hovering ? tabKey : nil
            }
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }

    /// Load more button for domain tabs
    private func domainTabLoadMoreButton(domainKey: String, remainingCount: Int, layoutSize: AppUsageLayoutSize, isPrefixGroup: Bool = false) -> some View {
        Button(action: {
            if isPrefixGroup { onGroupingAction?("more_windows", true) }
            withAnimation(.easeInOut(duration: 0.2)) {
                let currentCount = displayedDomainTabCounts[domainKey] ?? initialDomainTabCount
                displayedDomainTabCounts[domainKey] = currentCount + 5
            }
        }) {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 11, weight: .medium))
                Text(L10n(.uiShowMore))
                    .font(.system(size: 11, weight: .medium))
                Text("(\(min(5, remainingCount)))")
                    .font(.system(size: 11))
                    .foregroundColor(.retraceSecondary.opacity(0.6))
            }
            .foregroundColor(.retraceSecondary.opacity(0.7))
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
        }
        .buttonStyle(.plain)
        .padding(.leading, layoutSize.websiteTabSectionLeading)
        .padding(.top, 4)
    }

    /// Load tabs for a specific domain
    private func loadDomainTabs(for app: AppUsageData, domain: String) {
        guard let loader = loadTabsForDomain else { return }

        let domainKey = "\(app.appBundleID)_\(domain)"
        loadingDomainTabs.insert(domainKey)

        Task {
            let tabs = await loader(app.appBundleID, domain)
            await MainActor.run {
                domainTabsCache[domainKey] = tabs
                loadingDomainTabs.remove(domainKey)
            }
        }
    }

    private func tabCountLabel(_ count: Int) -> String {
        "\(count) tab\(count == 1 ? "" : "s")"
    }

    private var loadMoreButton: some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.2)) {
                displayedCount = min(displayedCount + loadMoreIncrement, apps.count)
            }
        }) {
            HStack(spacing: 6) {
                Image(systemName: "plus.circle")
                    .font(.retraceCaption2Medium)
                Text(L10n(.uiLoadMore))
                    .font(.retraceCaption2Medium)
                Text("(\(min(loadMoreIncrement, apps.count - displayedCount)) more)")
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary.opacity(0.7))
            }
            .foregroundColor(.retraceSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isHoveringLoadMore ? Color.white.opacity(0.08) : Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHoveringLoadMore = hovering
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .padding(.top, 8)
    }

    private func appUsageRow(index: Int, app: AppUsageData, layoutSize: AppUsageLayoutSize) -> some View {
        let isHovered = hoveredAppIndex == index
        let isExpanded = expandedAppBundleID == app.appBundleID
        let appColor = Color.segmentColor(for: app.appBundleID)

        return HStack(spacing: layoutSize.rowSpacing) {
            // Expand/collapse chevron
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.retraceSecondary.opacity(0.6))
                .frame(width: 12)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .animation(.easeInOut(duration: 0.2), value: isExpanded)

            // App icon
            AppIconView(bundleID: app.appBundleID, size: layoutSize.appIconSize)

            // App info
            VStack(alignment: .leading, spacing: 2) {
                Text(app.appName)
                    .font(layoutSize.appNameFont)
                    .foregroundColor(.retracePrimary)
                    .lineLimit(1)

                Text(app.uniqueItemLabel)
                    .font(layoutSize.sessionFont)
                    .foregroundColor(.retraceSecondary)
            }

            Spacer()

            // Progress bar
            GeometryReader { geometry in
                ZStack(alignment: .trailing) {
                    // Background
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.05))

                    // Progress
                    RoundedRectangle(cornerRadius: 4)
                        .fill(
                            LinearGradient(
                                colors: [appColor.opacity(0.8), appColor.opacity(0.4)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(geometry.size.width * app.percentage, 8))
                }
            }
            .frame(width: layoutSize.progressBarWidth, height: layoutSize.progressBarHeight)

            // Duration and percentage
            VStack(alignment: .trailing, spacing: 2) {
                Text(formatDuration(app.duration))
                    .font(layoutSize.durationFont)
                    .foregroundColor(.retracePrimary)

                Text(String(format: "%.1f%%", app.percentage * 100))
                    .font(layoutSize.percentageFont)
                    .foregroundColor(.retraceSecondary)
            }
            .frame(width: layoutSize.durationWidth, alignment: .trailing)
        }
        .padding(.horizontal, layoutSize.horizontalPadding)
        .padding(.vertical, layoutSize.verticalPadding)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHovered || isExpanded ? Color.white.opacity(0.05) : Color.clear)
        )
        .scaleEffect(isHovered ? 1.01 : 1.0)
        .animation(.easeInOut(duration: 0.15), value: isHovered)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                NSCursor.pointingHand.set()
                // Preload window/website data on hover so it's ready when user clicks
                if windowUsageCache[app.appBundleID] == nil,
                   !loadingWindows.contains(app.appBundleID) {
                    loadWindowData(for: app, desiredVisibleCount: initialWindowCount)
                }
            } else {
                NSCursor.arrow.set()
            }
            withAnimation(.easeInOut(duration: 0.15)) {
                hoveredAppIndex = hovering ? index : nil
            }
        }
        .onTapGesture {
            toggleExpansion(for: app)
        }
        .contextMenu {
            DashboardUsageMenu(target: .app(app), onAction: onUsageAction)
        }
    }

    // MARK: - Expansion Logic

    private func toggleExpansion(for app: AppUsageData) {
        let isExpanded = expandedAppBundleID == app.appBundleID
        let cachedRows = windowUsageCache[app.appBundleID]
        let isLoading = loadingWindows.contains(app.appBundleID)
        let shouldStartLoad = !isExpanded && !isLoading && cachedRows == nil

        let applyExpansionChange = {
            if isExpanded {
                // Collapse
                expandedAppBundleID = nil
                // Reset displayed window count for next expansion
                displayedWindowCounts[app.appBundleID] = nil
            } else {
                // Expand
                expandedAppBundleID = app.appBundleID
                // Initialize displayed window count
                displayedWindowCounts[app.appBundleID] = initialWindowCount

                // Load window data if not cached
                if shouldStartLoad {
                    loadWindowData(for: app, desiredVisibleCount: initialWindowCount)
                }
            }
        }

        withAnimation(.easeInOut(duration: 0.2)) {
            applyExpansionChange()
        }
    }

    private func loadWindowData(for app: AppUsageData, desiredVisibleCount: Int) {
        guard let loader = loadWindowUsage, !loadingWindows.contains(app.appBundleID) else { return }

        loadingWindows.insert(app.appBundleID)
        // Non-browser groups need all titles for accurate totals, regardless of visible row count.
        let requestedCount = app.isBrowser ? max(desiredVisibleCount, initialWindowCount) : Int.max
        Log.info(
            "[Dashboard] Loading paged window usage bundleID=\(app.appBundleID) desiredVisibleCount=\(desiredVisibleCount) requestedCount=\(requestedCount)",
            category: .ui
        )

        Task {
            let page = await loader(app.appBundleID, requestedCount)
            let rows = page.rows
            let bundleID = app.appBundleID
            let groups = await Task.detached(priority: .userInitiated) {
                DashboardWindowGrouping.groups(rows, appBundleID: bundleID)
            }.value
            await MainActor.run {
                if page.rows.count >= page.totalCount {
                    prefixGroups[app.appBundleID] = groups
                }
                windowUsageCache[app.appBundleID] = page.rows
                windowUsageTotalCounts[app.appBundleID] = page.totalCount
                loadingWindows.remove(app.appBundleID)
                Log.info(
                    "[Dashboard] Loaded paged window usage bundleID=\(app.appBundleID) cachedRows=\(page.rows.count) totalCount=\(page.totalCount) requestedCount=\(requestedCount)",
                    category: .ui
                )

                // Preload favicons for browser URLs
                if app.isBrowser {
                    for window in page.rows {
                        FaviconProvider.shared.fetchFaviconIfNeeded(for: window.displayName) { _ in }
                    }
                }
            }
        }
    }

    private var totalRow: some View {
        HStack(spacing: 12) {
            // Clock icon instead of rank
            Image(systemName: "clock.fill")
                .font(.system(size: 14))
                .foregroundColor(.retraceSecondary)
                .frame(width: 20)

            // Total icon placeholder (same size as app icons)
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.1))
                    .frame(width: 32, height: 32)
                Image(systemName: "sum")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.retraceSecondary)
            }

            // Label
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n(.uiTotalScreenTime))
                    .font(.retraceCalloutMedium)
                    .foregroundColor(.retracePrimary)
                    .lineLimit(1)

                Text(L10n(.uiSelectedRange))
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary)
            }

            Spacer()

            // Total duration
            Text(formatDuration(totalTime))
                .font(.retraceCalloutBold)
                .foregroundColor(.retracePrimary)
                .frame(width: 70, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.white.opacity(0.03))
        )
        .padding(.top, 8)
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }
}
