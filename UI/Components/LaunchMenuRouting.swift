import AppKit
import SwiftUI
import Shared

enum LaunchMenuRouting {
    enum VisibleDashboardContent {
        case dashboard
        case monitor
        case other
    }

    static func visibleDashboardContent() -> VisibleDashboardContent {
        guard NSApp.isActive else { return .other }

        let titles = [NSApp.keyWindow?.title, NSApp.mainWindow?.title]
        if titles.contains("Dashboard") {
            return .dashboard
        }
        if titles.contains("System Monitor") {
            return .monitor
        }
        return .other
    }

    static func dashboardIsFrontAndCenter() -> Bool {
        visibleDashboardContent() == .dashboard
    }

    static func systemMonitorIsFrontAndCenter() -> Bool {
        visibleDashboardContent() == .monitor
    }

    static func settingsIsFrontAndCenter() -> Bool {
        guard NSApp.isActive else { return false }

        let titles = [NSApp.keyWindow?.title, NSApp.mainWindow?.title]
        return titles.contains { title in
            guard let title else { return false }
            return title.hasPrefix("Settings")
        }
    }

    @MainActor
    static func showDashboard() {
        if TimelineWindowController.shared.isVisible {
            TimelineWindowController.shared.hideToShowDashboard()
        }
        DashboardWindowController.shared.showDashboard()
    }

    @MainActor
    static func showChangelog() {
        DashboardWindowController.shared.showChangelog()
    }

    @MainActor
    static func showTimeline() {
        TimelineWindowController.shared.show()
    }

    @MainActor
    static func hideTimeline() {
        TimelineWindowController.shared.hide()
    }

    @MainActor
    static func showSearch(source: String) {
        TimelineWindowController.shared.showSearchOverlay(source: source)
    }

    @MainActor
    static func showSettings() {
        if TimelineWindowController.shared.isVisible {
            TimelineWindowController.shared.hideToShowDashboard()
        }
        DashboardWindowController.shared.showSettings()
    }

    @MainActor
    static func showSystemMonitor() {
        NotificationCenter.default.post(name: .openSystemMonitor, object: nil)
    }

    @MainActor
    static func toggleSystemMonitor() {
        NotificationCenter.default.post(name: .toggleSystemMonitor, object: nil)
    }
}

/// Native Settings commands and restored scenes share the manually managed settings page.
struct NativeSettingsRouteView: NSViewRepresentable {
    func makeNSView(context: Context) -> NativeSettingsRouteHost {
        NativeSettingsRouteHost { LaunchMenuRouting.showSettings() }
    }

    func updateNSView(_ nsView: NativeSettingsRouteHost, context: Context) {}
}

@MainActor
final class NativeSettingsRouteHost: NSView {
    private let openSettings: @MainActor () -> Void
    private var activationObservation: NSObjectProtocol?
    private var redirectScheduled = false

    init(openSettings: @escaping @MainActor () -> Void) {
        self.openSettings = openSettings
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { return nil }

    deinit {
        if let activationObservation { NotificationCenter.default.removeObserver(activationObservation) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let activationObservation { NotificationCenter.default.removeObserver(activationObservation) }
        activationObservation = nil
        guard let window else { return }
        window.isRestorable = false
        // SwiftUI may reuse the same scene/window after it has been closed.
        activationObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor in
                if let window, window.isKeyWindow { self?.scheduleRedirect(from: window) }
            }
        }
        scheduleRedirect(from: window)
    }

    private func scheduleRedirect(from window: NSWindow) {
        guard !redirectScheduled else { return }
        redirectScheduled = true
        // Finish SwiftUI's attachment before closing its window or opening another one.
        Task { @MainActor [weak self, weak window] in
            guard let self else { return }
            defer { self.redirectScheduled = false }
            guard let window, self.window === window else { return }
            Log.debug("[Settings] Redirecting native Settings scene to dashboard settings", category: .ui)
            window.orderOut(nil)
            window.close()
            self.openSettings()
        }
    }
}
