import SwiftUI
import App
import CrashRecoverySupport
import Shared
import Database
import SQLCipher
import Darwin
import IOKit.ps
import ObjectiveC.runtime
import UniformTypeIdentifiers

enum SingleInstanceLock {
    enum AcquireResult {
        case alreadyHeld(descriptor: CInt)
        case acquired(descriptor: CInt)
        case heldByAnotherProcess
        case error(code: Int32)
    }

    static func acquire(
        atPath path: String,
        existingDescriptor: CInt = -1,
        processID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> AcquireResult {
        if existingDescriptor >= 0 {
            return .alreadyHeld(descriptor: existingDescriptor)
        }

        let fd = open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        if fd == -1 {
            return .error(code: errno)
        }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let lockError = errno
            close(fd)

            if lockError == EWOULDBLOCK {
                return .heldByAnotherProcess
            }

            return .error(code: lockError)
        }

        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        let pidString = "\(processID)\n"
        pidString.withCString { pidCString in
            _ = write(fd, pidCString, strlen(pidCString))
        }

        return .acquired(descriptor: fd)
    }

    static func release(descriptor: inout CInt) {
        guard descriptor >= 0 else { return }

        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }
}
enum SingleInstanceLockRetryResult: Equatable {
    case acquired(descriptor: CInt, attempts: Int)
    case failedHeldByAnotherProcess(attempts: Int)
    case failedError(code: Int32, attempts: Int)
}

enum SingleInstanceLockRetrier {
    static func acquire(
        maxAttempts: Int,
        retryDelay: Duration,
        existingDescriptor: CInt = -1,
        acquire: (CInt) -> SingleInstanceLock.AcquireResult,
        sleep: (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration, clock: .continuous)
        }
    ) async -> SingleInstanceLockRetryResult {
        let attempts = max(maxAttempts, 1)

        for attempt in 1...attempts {
            switch acquire(existingDescriptor) {
            case .alreadyHeld(let descriptor), .acquired(let descriptor):
                return .acquired(descriptor: descriptor, attempts: attempt)

            case .heldByAnotherProcess:
                if attempt == attempts {
                    return .failedHeldByAnotherProcess(attempts: attempt)
                }

            case .error(let code):
                if attempt == attempts {
                    return .failedError(code: code, attempts: attempt)
                }
            }

            await sleep(retryDelay)
        }

        return .failedHeldByAnotherProcess(attempts: attempts)
    }
}

enum TextInputContextMenuAutofillFilter {
    private static var isInstalled = false
    private static let allowedActions: Set<Selector> = [
        #selector(NSText.cut(_:)),
        #selector(NSText.copy(_:)),
        #selector(NSText.paste(_:))
    ]

    static func install() {
        guard !isInstalled else { return }
        isInstalled = true

        swizzleMenuMethod(on: NSTextField.self, with: #selector(NSTextField.retrace_filteredContextMenu(for:)))
        swizzleMenuMethod(on: NSTextView.self, with: #selector(NSTextView.retrace_filteredContextMenu(for:)))
    }

    static func filteredMenu(from menu: NSMenu?) -> NSMenu? {
        guard let menu else { return nil }
        filterAllowedItems(from: menu)
        return menu
    }

    private static func swizzleMenuMethod(on cls: AnyClass, with swizzledSelector: Selector) {
        let originalSelector = #selector(NSView.menu(for:))
        guard let originalMethod = class_getInstanceMethod(cls, originalSelector),
              let swizzledMethod = class_getInstanceMethod(cls, swizzledSelector) else {
            return
        }

        let didAddMethod = class_addMethod(
            cls,
            originalSelector,
            method_getImplementation(swizzledMethod),
            method_getTypeEncoding(swizzledMethod)
        )

        if didAddMethod {
            class_replaceMethod(
                cls,
                swizzledSelector,
                method_getImplementation(originalMethod),
                method_getTypeEncoding(originalMethod)
            )
        } else {
            method_exchangeImplementations(originalMethod, swizzledMethod)
        }
    }

    static func filterAllowedItems(from menu: NSMenu) {
        for item in menu.items {
            if let submenu = item.submenu {
                filterAllowedItems(from: submenu)
            }
        }

        for index in menu.items.indices.reversed() where shouldRemove(menu.items[index]) {
            menu.removeItem(at: index)
        }

        collapseRedundantSeparators(in: menu)
    }

    private static func shouldRemove(_ item: NSMenuItem) -> Bool {
        guard !item.isSeparatorItem else {
            return false
        }

        guard let action = item.action else {
            return true
        }

        return !allowedActions.contains(action)
    }

    private static func collapseRedundantSeparators(in menu: NSMenu) {
        var previousWasSeparator = true
        var indexesToRemove: [Int] = []

        for (index, item) in menu.items.enumerated() {
            if item.isSeparatorItem {
                if previousWasSeparator {
                    indexesToRemove.append(index)
                }
                previousWasSeparator = true
            } else {
                previousWasSeparator = false
            }
        }

        if let lastIndex = menu.items.indices.last,
           menu.items[lastIndex].isSeparatorItem {
            indexesToRemove.append(lastIndex)
        }

        for index in Set(indexesToRemove).sorted(by: >) {
            menu.removeItem(at: index)
        }
    }
}

private extension NSTextField {
    @objc func retrace_filteredContextMenu(for event: NSEvent) -> NSMenu? {
        TextInputContextMenuAutofillFilter.filteredMenu(from: retrace_filteredContextMenu(for: event))
    }
}

private extension NSTextView {
    @objc func retrace_filteredContextMenu(for event: NSEvent) -> NSMenu? {
        TextInputContextMenuAutofillFilter.filteredMenu(from: retrace_filteredContextMenu(for: event))
    }
}

/// Main app entry point
@main
struct RetraceApp: App {

    // MARK: - Properties

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    // MARK: - Body

    var body: some Scene {
        // Windows are managed manually via window controllers.
        Settings {
            NativeSettingsRouteView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { LaunchMenuRouting.showSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                // Remove "New Window" because window creation is managed by dedicated controllers.
            }
        }
    }
}

// MARK: - App Delegate

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    @MainActor static private(set) var isApplicationTerminating = false
    nonisolated private static let watchdogRecoveryState = WatchdogRecoveryState()

    enum LaunchMode: Equatable {
        case fresh
        case relaunch
    }

    enum LaunchGateAction: Equatable {
        case continueLaunch
        case activateExistingInstanceAndExitDuplicate
        case exitDueToLockFailure
    }

    var menuBarManager: MenuBarManager?
    private var coordinatorWrapper: AppCoordinatorWrapper?
    private var sleepWakeObservers: [NSObjectProtocol] = []
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var powerSettingsApplyTask: Task<Void, Never>?
    private var powerSettingsObserver: NSObjectProtocol?
    private var lowPowerModeObserver: NSObjectProtocol?
    private var pendingPowerSettingsSnapshot: OCRPowerSettingsSnapshot?
    private var wasRecordingBeforeSleep = false
    private var lastKnownPowerSource: PowerStateMonitor.PowerSource?
    private var lastKnownLowPowerMode: Bool?
    private var isHandlingSystemSleep = false
    private var isHandlingSystemWake = false
    private var pendingDeeplinkURLs: [URL] = []
    private var shouldShowDashboardAfterInitialization = false
    private var pendingAutomaticDashboardRevealSource: String?
    private let dashboardRevealScheduler = DashboardRevealScheduler.shared
    private var isActivationRevealInFlight = false
    private var isInitialized = false
    private var isTerminationFlushInProgress = false
    private var isTerminationDecisionInProgress = false
    private var bypassQuitConfirmationPromptOnce = false
    private var singleInstanceLockFileDescriptor: CInt = -1
    private var hasConfiguredMigrationLaunchSurface = false
    private var hasConfiguredNormalLaunchInfrastructure = false
    private var shouldRecordRecoveryKeyRestoreMetricAfterInitialization = false
    private var aboutWindowController: NSWindowController?
    private let settingsStore = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
    private static let devDeeplinkEnvKey = "RETRACE_DEV_DEEPLINK_URL"
    private static let externalDashboardRevealNotification = Notification.Name("\(AppPaths.settingsSuiteName).externalDashboardReveal")
    private static let cliImageExportNotification = CLIImageExportIPC.requestNotification
    private static let showDockIconPreferenceKey = "showDockIcon"
    private static let encryptionPromptSnoozeUntilKey = "databaseEncryptionPromptSnoozeUntil"
    private static let encryptionPromptHasSnoozedKey = "databaseEncryptionPromptHasSnoozed"
    private static let dashboardShortcutDefaultsKey = "dashboardShortcutConfig"
    private static let recordingShortcutDefaultsKey = "recordingShortcutConfig"
    private static let systemMonitorShortcutDefaultsKey = "systemMonitorShortcutConfig"
    private static let canonicalBundleIdentifier = AppPaths.settingsSuiteName
    private static let singleInstanceLockPath = "/tmp/\(AppPaths.settingsSuiteName).instance.lock"
    private static let relaunchLockRetryAttempts = 30
    private static let singleInstanceLockRetryDelay: Duration = .milliseconds(100)
    nonisolated private static let watchdogSleepSuspensionSeconds: TimeInterval = 12 * 60 * 60
    nonisolated private static let watchdogWakeGracePeriodSeconds: TimeInterval = 60
    nonisolated private static let encryptionPromptSnoozeDuration: TimeInterval = 7 * 24 * 60 * 60

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Check if another instance is already running. Relaunches still need to
        // reacquire the lock during handoff, but fresh launches should decide immediately.
        let isRelaunch = UserDefaults.standard.bool(forKey: "isRelaunching")
        let restartDebuggingSession = CrashRecoverySupport.beginRestartDebuggingSession()
        let launchTargetDescription: String
        switch CrashRecoverySupport.currentLaunchTarget() {
        case .appBundle(let url):
            launchTargetDescription = "appBundle(\(url.path))"
        case .executable(let url):
            launchTargetDescription = "executable(\(url.path))"
        case nil:
            launchTargetDescription = "nil"
        }
        Log.info(
            CrashRecoverySupport.restartDebuggingTagged("[AppDelegate] applicationDidFinishLaunching mode=\(isRelaunch ? "relaunch" : "fresh") launchedFromCrashRecovery=\(CrashRecoveryManager.shared.launchedFromCrashRecovery) crashRecoverySource=\(CrashRecoveryManager.shared.recoveryLaunchSource?.rawValue ?? "nil") launchTarget=\(launchTargetDescription) uptimeS=\(Int(ProcessInfo.processInfo.systemUptime.rounded())) reusedPendingSession=\(restartDebuggingSession.reusedPendingSession)"),
            category: .app
        )
        if isRelaunch {
            Log.info(
                CrashRecoverySupport.restartDebuggingTagged("[AppDelegate] App relaunched successfully"),
                category: .app
            )
            UserDefaults.standard.removeObject(forKey: "isRelaunching")
            Task { @MainActor in
                let singleInstanceLockResult = await self.acquireSingleInstanceLock(
                    maxAttempts: Self.relaunchLockRetryAttempts,
                    reason: "relaunch handoff"
                )

                guard self.handleSingleInstanceLaunchDecision(
                    mode: .relaunch,
                    lockResult: singleInstanceLockResult
                ) else {
                    return
                }

                self.beginPostSingleInstanceLaunchSetup()
            }
            return
        }

        let singleInstanceLockResult = acquireSingleInstanceLockForFreshLaunch()
        guard handleSingleInstanceLaunchDecision(
            mode: .fresh,
            lockResult: singleInstanceLockResult
        ) else {
            return
        }

        beginPostSingleInstanceLaunchSetup()
    }

    private func beginPostSingleInstanceLaunchSetup() {
        TextInputContextMenuAutofillFilter.install()
        setupExternalDashboardRevealObserver()
        setupCLIImageExportObserver()
        setupGhostAppLoggingObservers()
        installMainMenuIfNeeded(force: true)
        applyDockIconVisibilityPreference()
        finishApplicationLaunch()
    }

    private func finishApplicationLaunch() {
        CrashRecoveryManager.shared.armAtLaunch()
        // Configure app appearance
        configureAppearance()

        // Initialize the Sparkle updater for automatic updates
        UpdaterManager.shared.initialize()
        UpdaterManager.shared.checkForUpdatesOnStartup()

        // Start main thread hang detection (writes emergency diagnostics if main thread freezes)
        MainThreadHangDetector.shared.start()

        // Initialize the app coordinator and UI
        Task { @MainActor in
            await initializeApp()

            // Record app launch metric
            if let coordinator = coordinatorWrapper?.coordinator {
                DashboardViewModel.recordAppLaunch(coordinator: coordinator)
                if let source = CrashRecoveryManager.shared.recoveryLaunchSource {
                    DashboardViewModel.recordCrashAutoRestart(
                        coordinator: coordinator,
                        source: source
                    )
                }
            }
        }

        // Note: Permissions are now handled in the onboarding flow
    }

    private func applyDockIconVisibilityPreference() {
        let showDockIcon = settingsStore.object(forKey: Self.showDockIconPreferenceKey) as? Bool ?? true
        let targetPolicy: NSApplication.ActivationPolicy = showDockIcon ? .regular : .accessory
        let changed = NSApp.setActivationPolicy(targetPolicy)
        let policyName = showDockIcon ? "regular" : "accessory"
        let missingBundleIdentifier = Bundle.main.bundleIdentifier == nil

        Log.info(
            "[LaunchSurface] Applied startup activation policy showDockIcon=\(showDockIcon) policy=\(policyName) changed=\(changed) missingBundleID=\(missingBundleIdentifier)",
            category: .app
        )

        if showDockIcon {
            installMainMenuIfNeeded(force: true)
        }
    }

    func installMainMenuIfNeeded(force: Bool = false) {
        let appName = Self.applicationMenuTitle()
        let menu = Self.makeMainMenu(appName: appName, target: self)

        if force || Self.mainMenuNeedsInstallation(existingMenu: NSApp.mainMenu, expectedTopLevelTitles: Self.topLevelMenuTitles(in: menu)) {
            NSApp.mainMenu = menu
            NSApp.windowsMenu = menu.item(withTitle: "Window")?.submenu
            NSApp.helpMenu = menu.item(withTitle: "Help")?.submenu
        }
    }

    static func applicationMenuTitle(bundle: Bundle = .main) -> String {
        if let appName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !appName.isEmpty {
            return appName
        }

        if let appName = bundle.object(forInfoDictionaryKey: kCFBundleNameKey as String) as? String, !appName.isEmpty {
            return appName
        }

        return "Retrace"
    }

    static func topLevelMenuTitles(in menu: NSMenu) -> [String] {
        menu.items.map(\.title)
    }

    static func mainMenuNeedsInstallation(existingMenu: NSMenu?, expectedTopLevelTitles: [String]) -> Bool {
        guard let existingMenu else { return true }
        return topLevelMenuTitles(in: existingMenu) != expectedTopLevelTitles
    }

    static func makeMainMenu(appName: String, target: AppDelegate) -> NSMenu {
        let mainMenu = NSMenu(title: appName)

        func makeTopLevelMenu(_ title: String, submenu: NSMenu) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            return item
        }

        func makeMenuItem(
            _ title: String,
            action: Selector,
            keyEquivalent: String = "",
            modifiers: NSEvent.ModifierFlags = [],
            systemImageName: String? = nil,
            target overrideTarget: AnyObject? = target
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
            item.target = overrideTarget
            item.keyEquivalentModifierMask = modifiers
            if let systemImageName,
               let symbol = NSImage(systemSymbolName: systemImageName, accessibilityDescription: nil) {
                symbol.isTemplate = true
                item.image = symbol
            }
            return item
        }

        let appMenu = NSMenu(title: appName)
        appMenu.delegate = target
        target.populateMainAppMenu(appMenu, appName: appName)
        mainMenu.addItem(makeTopLevelMenu(appName, submenu: appMenu))

        let recordingMenu = NSMenu(title: "Recording")
        recordingMenu.delegate = target
        target.populateMainMenuRecording(recordingMenu)
        mainMenu.addItem(makeTopLevelMenu("Recording", submenu: recordingMenu))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(
            makeMenuItem(
                "Minimize",
                action: #selector(NSWindow.performMiniaturize(_:)),
                keyEquivalent: "m",
                modifiers: [.command],
                target: nil
            )
        )
        windowMenu.addItem(
            makeMenuItem(
                "Zoom",
                action: #selector(NSWindow.performZoom(_:)),
                target: nil
            )
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            makeMenuItem(
                "Bring All to Front",
                action: #selector(NSApplication.arrangeInFront(_:)),
                target: nil
            )
        )
        mainMenu.addItem(makeTopLevelMenu("Window", submenu: windowMenu))

        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(
            makeMenuItem(
                "Get Help...",
                action: #selector(AppDelegate.handleMainMenuOpenFeedback),
                keyEquivalent: "h",
                modifiers: [.command, .shift],
                systemImageName: "exclamationmark.bubble"
            )
        )
        helpMenu.addItem(
            makeMenuItem(
                "Changelog",
                action: #selector(AppDelegate.handleMainMenuOpenChangelog),
                systemImageName: "text.book.closed"
            )
        )
        mainMenu.addItem(makeTopLevelMenu("Help", submenu: helpMenu))

        return mainMenu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        switch menu.title {
        case Self.applicationMenuTitle():
            populateMainAppMenu(menu, appName: Self.applicationMenuTitle())
        case "Recording":
            populateMainMenuRecording(menu)
        default:
            break
        }
    }

    private func populateMainAppMenu(_ menu: NSMenu, appName: String) {
        menu.removeAllItems()
        let dashboardShortcut = OnboardingManager.loadShortcutConfig(
            forKey: Self.dashboardShortcutDefaultsKey,
            fallback: .defaultDashboard
        )
        let systemMonitorShortcut = OnboardingManager.loadShortcutConfig(
            forKey: Self.systemMonitorShortcutDefaultsKey,
            fallback: .defaultSystemMonitor
        )

        menu.addItem(
            makeMainMenuItem(
                "About \(appName)",
                action: #selector(handleMainMenuOpenAbout),
                systemImageName: "info.circle"
            )
        )
        menu.addItem(.separator())
        menu.addItem(
            makeMainMenuItem(
                "Settings...",
                action: #selector(handleMainMenuOpenSettings),
                keyEquivalent: ",",
                modifiers: [.command],
                systemImageName: "gearshape"
            )
        )
        let checkForUpdatesItem = makeMainMenuItem(
            UpdaterManager.shared.isCheckingForUpdates ? "Checking for Updates..." : "Check for Updates...",
            action: #selector(handleMainMenuCheckForUpdates),
            systemImageName: "arrow.down.circle"
        )
        checkForUpdatesItem.isEnabled = !UpdaterManager.shared.isCheckingForUpdates && UpdaterManager.shared.canCheckForUpdates
        menu.addItem(checkForUpdatesItem)
        menu.addItem(.separator())
        menu.addItem(
            makeMainMenuItem(
                TimelineWindowController.shared.isVisible ? "Hide Timeline" : "Show Timeline",
                action: #selector(handleMainMenuToggleTimeline),
                systemImageName: "clock.arrow.circlepath"
            )
        )
        menu.addItem(
            makeMainMenuItem(
                "Search Screen History",
                action: #selector(handleMainMenuOpenSearch),
                systemImageName: "magnifyingglass"
            )
        )
        menu.addItem(.separator())
        menu.addItem(
            makeMainMenuItem(
                LaunchMenuRouting.dashboardIsFrontAndCenter() ? "Hide Dashboard" : "Show Dashboard",
                action: #selector(handleMainMenuToggleDashboard),
                shortcut: dashboardShortcut,
                systemImageName: "rectangle.3.group"
            )
        )
        menu.addItem(
            makeMainMenuItem(
                LaunchMenuRouting.systemMonitorIsFrontAndCenter() ? "Hide System Monitor" : "Show System Monitor",
                action: #selector(handleMainMenuToggleSystemMonitor),
                shortcut: systemMonitorShortcut,
                systemImageName: "waveform.path.ecg"
            )
        )
        menu.addItem(.separator())
        menu.addItem(
            makeMainMenuItem(
                "Quit \(appName)",
                action: #selector(handleMainMenuQuit),
                keyEquivalent: "q",
                modifiers: [.command],
                systemImageName: "xmark.square"
            )
        )
    }

    private func populateMainMenuRecording(_ menu: NSMenu) {
        menu.removeAllItems()
        let recordingShortcut = OnboardingManager.loadShortcutConfig(
            forKey: Self.recordingShortcutDefaultsKey,
            fallback: .defaultRecording
        )

        if recordingIsRunning {
            menu.addItem(
                makeMainMenuItem(
                    "Pause for 5 Minutes",
                    action: #selector(handleMainMenuPauseRecordingFor5Minutes),
                    systemImageName: "timer"
                )
            )
            menu.addItem(
                makeMainMenuItem(
                    "Pause for 30 Minutes",
                    action: #selector(handleMainMenuPauseRecordingFor30Minutes),
                    systemImageName: "timer"
                )
            )
            menu.addItem(
                makeMainMenuItem(
                    "Pause for 60 Minutes",
                    action: #selector(handleMainMenuPauseRecordingFor60Minutes),
                    systemImageName: "timer"
                )
            )
            menu.addItem(.separator())
            menu.addItem(
                makeMainMenuItem(
                    "Stop Recording",
                    action: #selector(handleMainMenuStopRecording),
                    shortcut: recordingShortcut,
                    systemImageName: "stop.circle"
                )
            )
            return
        }

        if timedPauseIsActive, let subtitle = timedPauseSubtitle() {
            let subtitleItem = NSMenuItem(title: subtitle, action: nil, keyEquivalent: "")
            subtitleItem.isEnabled = false
            subtitleItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
            menu.addItem(subtitleItem)
            menu.addItem(
                makeMainMenuItem(
                    "Resume Recording Now",
                    action: #selector(handleMainMenuResumeRecordingNow),
                    shortcut: recordingShortcut,
                    systemImageName: "play.circle"
                )
            )
            menu.addItem(
                makeMainMenuItem(
                    "Turn Off Recording",
                    action: #selector(handleMainMenuStopRecording),
                    systemImageName: "stop.circle"
                )
            )
            return
        }

        menu.addItem(
            makeMainMenuItem(
                "Start Recording",
                action: #selector(handleMainMenuResumeRecordingNow),
                shortcut: recordingShortcut,
                systemImageName: "record.circle"
            )
        )
    }

    private func makeMainMenuItem(
        _ title: String,
        action: Selector,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        shortcut: ShortcutConfig? = nil,
        systemImageName: String? = nil
    ) -> NSMenuItem {
        let resolvedKeyEquivalent = shortcut?.menuKeyEquivalent ?? keyEquivalent
        let resolvedModifiers = shortcut?.modifiers.nsModifiers ?? modifiers
        let item = NSMenuItem(title: title, action: action, keyEquivalent: resolvedKeyEquivalent)
        item.target = self
        item.keyEquivalentModifierMask = resolvedModifiers
        if let systemImageName,
           let symbol = NSImage(systemSymbolName: systemImageName, accessibilityDescription: nil) {
            symbol.isTemplate = true
            item.image = symbol
        }
        return item
    }

    @MainActor
    private func initializeApp() async {
        // Pre-flight check: Ensure custom storage path is accessible (if set)
        let storagePathAvailable = await checkStoragePathAvailable()
        if !storagePathAvailable {
            return // User chose to quit or we're waiting for them to reconnect
        }

        var databaseEncryptionState = await synchronizeEncryptionPreferenceWithOnDiskState()

        if !(await ensureDatabaseKeyAvailableForStartup(databaseEncryptionState: databaseEncryptionState)) {
            return
        }

        do {
            let preparedVaultPath = try await Task.detached(priority: .utility) { try RetraceVaultLayoutManager.prepareActiveVaultIfNeeded() }.value
            Log.info("[AppDelegate] Prepared active Retrace vault at \(preparedVaultPath)", category: .app)
            databaseEncryptionState = await synchronizeEncryptionPreferenceWithOnDiskState()
        } catch let error as RetraceVaultLayoutError {
            if await recoverFromVaultLayoutIssue(error: error) {
                await initializeApp()
            }
            return
        } catch {
            presentVaultPreparationFailureAlert(error: error)
            return
        }

        do {
            let wrapper = AppCoordinatorWrapper()
            self.coordinatorWrapper = wrapper
            var bootstrappedMigration = false
            var startupMigrationError: Error?
            do {
                bootstrappedMigration = try await runStartupDatabaseMigrationIfNeeded(using: wrapper)
            } catch {
                startupMigrationError = error
                Log.error("[AppDelegate] Startup migration failed, attempting normal initialization", category: .app, error: error)
            }

            try await wrapper.initialize(autoStartRecording: false)
            Log.info("[AppDelegate] Coordinator initialized successfully", category: .app)
            databaseEncryptionState = await synchronizeEncryptionPreferenceWithOnDiskState()

            configureNormalLaunchInfrastructure(with: wrapper)

            if databaseEncryptionState == .encrypted {
                try await ensureEncryptedLibraryRecoveryBackup(coordinator: wrapper.coordinator)
            }

            let launchRequestedAutoStart = AppCoordinator.shouldAutoStartRecording()
            let shouldAllowLaunchAutoStart = await handleMissingMasterKeyRedactionIfNeeded(
                coordinator: wrapper.coordinator,
                autoStartRequested: launchRequestedAutoStart
            )
            if launchRequestedAutoStart && shouldAllowLaunchAutoStart {
                await wrapper.autoStartRecordingIfNeeded()
            } else if launchRequestedAutoStart {
                Log.warning(
                    "[AppDelegate] Skipping launch auto-start because the missing master key flow was deferred",
                    category: .app
                )
            }

            // Mark as initialized before processing pending deeplinks
            isInitialized = true

            if shouldRecordRecoveryKeyRestoreMetricAfterInitialization {
                shouldRecordRecoveryKeyRestoreMetricAfterInitialization = false
                try? await wrapper.coordinator.recordMetricEvent(
                    metricType: .recoveryKeyRestored,
                    metadata: "source=startup_recovery"
                )
            }

            // Process any deeplinks that arrived before initialization completed
            var didHandleInitialDeeplink = false
            let pendingDeeplinkCount = pendingDeeplinkURLs.count
            if pendingDeeplinkCount > 0 {
                Log.info("[AppDelegate] Processing \(pendingDeeplinkCount) pending deeplink(s)", category: .app)
                for url in pendingDeeplinkURLs {
                    handleDeeplink(url)
                }
                pendingDeeplinkURLs.removeAll()
                didHandleInitialDeeplink = true
            }

            // Dev-only startup deeplink simulation from terminal:
            // RETRACE_DEV_DEEPLINK_URL='retrace://search?...' swift run Retrace
            let didHandleDevDeeplink = processDevDeeplinkFromEnvironment()
            if didHandleDevDeeplink {
                didHandleInitialDeeplink = true
            }

            if shouldShowDashboardAfterInitialization {
                requestDashboardReveal(source: "pendingExternalDashboardReveal")
                shouldShowDashboardAfterInitialization = false
            } else if !didHandleInitialDeeplink, !(bootstrappedMigration && DashboardWindowController.shared.isVisible) {
                // A launch URL can arrive just after initialization completes.
                // Give it the same precedence as a URL opening a running app.
                scheduleAutomaticDashboardReveal(
                    source: pendingAutomaticDashboardRevealSource ?? "initialLaunch"
                )
            }
            pendingAutomaticDashboardRevealSource = nil

            await presentEncryptionPromptIfNeeded(
                coordinator: wrapper.coordinator,
                databaseEncryptionState: databaseEncryptionState
            )

            if let startupMigrationError {
                presentStartupMigrationFailureAlert(error: startupMigrationError)
            }

        } catch {
            Log.error("[AppDelegate] Failed to initialize: \(error)", category: .app)
        }
    }

    @MainActor
    private func configureMigrationLaunchSurface(with coordinator: AppCoordinator) {
        guard !hasConfiguredMigrationLaunchSurface else { return }

        TimelineWindowController.shared.configure(coordinator: coordinator)
        DashboardWindowController.shared.configure(coordinator: coordinator)
        PauseReminderWindowController.shared.configure(coordinator: coordinator)
        ProcessCPUMonitor.shared.start()

        hasConfiguredMigrationLaunchSurface = true
        Log.info("[AppDelegate] Migration launch surface configured", category: .app)
    }

    @MainActor
    private func configureNormalLaunchInfrastructure(with wrapper: AppCoordinatorWrapper) {
        configureMigrationLaunchSurface(with: wrapper.coordinator)
        guard !hasConfiguredNormalLaunchInfrastructure else { return }

        configureWatchdogAutoQuit()
        MainThreadWatchdog.shared.start()

        let menuBar = MenuBarManager(
            coordinator: wrapper.coordinator,
            onboardingManager: wrapper.coordinator.onboardingManager
        )
        menuBar.setup()
        self.menuBarManager = menuBar

        setupSleepWakeObservers()
        setupPowerSettingsObserver()

        hasConfiguredNormalLaunchInfrastructure = true
        Log.info("[AppDelegate] Menu bar and observers initialized", category: .app)
    }

    @MainActor
    private func runStartupDatabaseMigrationIfNeeded(using wrapper: AppCoordinatorWrapper) async throws -> Bool {
        guard let job = await wrapper.coordinator.prepareDatabaseMigrationJobIfNeeded() else {
            return false
        }

        configureMigrationLaunchSurface(with: wrapper.coordinator)
        DashboardWindowController.shared.show()
        NotificationCenter.default.post(name: .openSystemMonitor, object: nil)
        _ = try await wrapper.coordinator.runDatabaseMigration(job: job)
        return true
    }

    @MainActor
    private func synchronizeEncryptionPreferenceWithOnDiskState() async -> DatabaseFileEncryptionState {
        let encryptionState = await Task.detached(priority: .utility) { DatabaseManager.databaseFileEncryptionState(at: AppPaths.databasePath) }.value
        switch encryptionState {
        case .encrypted:
            settingsStore.set(true, forKey: "encryptionEnabled")
        case .plaintext:
            settingsStore.set(false, forKey: "encryptionEnabled")
        case .missing, .empty:
            // A fresh vault is encrypted even when an old installation opted out.
            settingsStore.set(true, forKey: "encryptionEnabled")
        }
        return encryptionState
    }

    @MainActor
    private func ensureDatabaseKeyAvailableForStartup(
        databaseEncryptionState: DatabaseFileEncryptionState
    ) async -> Bool {
        guard databaseEncryptionState.isEncrypted else { return true }
        let canOpen = await Task.detached(priority: .utility) {
            (try? DatabaseManager.resolveDatabaseConnection(at: AppPaths.databasePath, preferredEncrypted: true))?.mode == .encrypted
        }.value
        guard !canOpen else { return true }
        if await recoverPendingMigrationKeyIfNeeded(databaseEncryptionState: databaseEncryptionState) {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Encrypted Database Key Missing"
        alert.informativeText = """
        Retrace found an encrypted database, but the key needed to open it is missing.

        Normal startup is blocked until you restore the 22-word master recovery phrase or `.txt` backup. Older encrypted libraries can also restore from the legacy 24-word database recovery key. Retrace will never auto-generate a replacement key for an existing encrypted database.
        """
        alert.addButton(withTitle: "Restore Key")
        alert.addButton(withTitle: "Quit")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            requestImmediateTermination(skipQuitConfirmation: true)
            return false
        }

        let restored = await presentStartupRecoveryKeyRestoreWindow()
        guard restored else {
            requestImmediateTermination(skipQuitConfirmation: true)
            return false
        }

        shouldRecordRecoveryKeyRestoreMetricAfterInitialization = true
        return true
    }

    @MainActor
    private func recoverPendingMigrationKeyIfNeeded(
        databaseEncryptionState: DatabaseFileEncryptionState
    ) async -> Bool {
        guard databaseEncryptionState.isEncrypted else { return false }

        let engine = DatabaseMigrationEngine()
        guard let pendingJob = try? await engine.loadPendingJob(),
              pendingJob.kind == .encrypt,
              let pendingAccount = pendingJob.keychainAccount,
              pendingAccount != AppPaths.keychainAccount else {
            return false
        }

        return await Task.detached(priority: .utility) {
        do {
            let resolution = try DatabaseManager.resolveDatabaseConnection(
                at: AppPaths.databasePath,
                preferredEncrypted: true,
                encryptedKeyAccounts: [pendingAccount]
            )
            guard resolution.mode == .encrypted,
                  resolution.keychainAccount == pendingAccount,
                  let keyData = try? DatabaseManager.loadDatabaseKeyFromKeychain(account: pendingAccount, source: resolution.keyMaterialSource) else {
                return false
            }
            try DatabaseManager.restoreLegacyDatabaseKey(keyData)
            Log.warning(
                "[AppDelegate] Promoted pending migration key into the canonical keychain account during startup recovery",
                category: .app
            )
            return true
        } catch {
            Log.error("[AppDelegate] Failed to promote pending migration key during startup recovery", category: .app, error: error)
            return false
        }
        }.value
    }

    @MainActor
    private func presentStartupRecoveryKeyRestoreWindow() async -> Bool {
        await withCheckedContinuation { continuation in
            let panel = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 420),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            panel.title = "Restore Key"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isReleasedWhenClosed = false
            panel.center()

            var closeObserver: NSObjectProtocol?
            var didResume = false

            let finish: (Bool) -> Void = { restored in
                guard !didResume else { return }
                didResume = true
                if let closeObserver {
                    NotificationCenter.default.removeObserver(closeObserver)
                }
                panel.orderOut(nil)
                panel.close()
                continuation.resume(returning: restored)
            }

            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: panel,
                queue: .main
            ) { _ in
                finish(false)
            }

            panel.contentView = NSHostingView(
                rootView: StartupRecoveryKeyRestoreView(
                    onRestoreSuccess: { finish(true) },
                    onQuit: { finish(false) }
                )
            )

            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    @MainActor
    private func presentEncryptionPromptIfNeeded(
        coordinator: AppCoordinator,
        databaseEncryptionState: DatabaseFileEncryptionState
    ) async {
        guard databaseEncryptionState == .plaintext else { return }
        guard await coordinator.onboardingManager.hasCompletedOnboarding else { return }

        if let snoozeUntil = settingsStore.object(forKey: Self.encryptionPromptSnoozeUntilKey) as? Date,
           snoozeUntil > Date() {
            return
        }

        let hasUsedSnooze = settingsStore.bool(forKey: Self.encryptionPromptHasSnoozedKey)
        try? await coordinator.recordMetricEvent(
            metricType: .encryptionPromptShown,
            metadata: "source=launch_prompt;snooze_used=\(hasUsedSnooze)"
        )

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Encrypt Your Retrace Database"
        if hasUsedSnooze {
            alert.informativeText = """
            Your Retrace database is still plaintext. Encrypting it runs a verified dual-shadow migration and uses your Retrace master key, including the recovery-phrase backup flow.

            If you choose Not Now, Retrace will ask again on a future launch until encryption is enabled.
            """
        } else {
            alert.informativeText = """
            Your Retrace database is still plaintext. Encrypting it runs a verified dual-shadow migration and uses your Retrace master key, including the recovery-phrase backup flow.

            You can choose Not Now once. Retrace will snooze this reminder for 7 days, then show it again on launch until encryption is enabled.
            """
        }
        alert.addButton(withTitle: "Encrypt Database")
        alert.addButton(withTitle: "Not Now")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            try? await coordinator.recordMetricEvent(
                metricType: .encryptionPromptCTA,
                metadata: "source=launch_prompt"
            )
            DashboardWindowController.shared.show()
            NotificationCenter.default.post(name: .openSettingsDatabaseEncryption, object: nil)
            return
        }

        guard !hasUsedSnooze else { return }

        let snoozeUntil = Date().addingTimeInterval(Self.encryptionPromptSnoozeDuration)
        settingsStore.set(snoozeUntil, forKey: Self.encryptionPromptSnoozeUntilKey)
        settingsStore.set(true, forKey: Self.encryptionPromptHasSnoozedKey)
        try? await coordinator.recordMetricEvent(
            metricType: .encryptionPromptSnoozed,
            metadata: "source=launch_prompt;until=\(ISO8601DateFormatter().string(from: snoozeUntil))"
        )
    }

    @MainActor
    private func presentStartupMigrationFailureAlert(error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Database Migration Failed"
        alert.informativeText = """
        Retrace reopened using the last readable database state, but the startup migration did not complete.

        \(error.localizedDescription)
        """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func configureWatchdogAutoQuit() {
        MainThreadWatchdog.shared.setAutoQuitHandler { blockedSeconds in
            guard Self.watchdogRecoveryState.isRecoveryAllowed else { return }
            Task.detached(priority: .userInitiated) {
                guard Self.watchdogRecoveryState.isRecoveryAllowed else { return }
                let blockedFor = String(format: "%.1f", blockedSeconds)

                let displayCount = Self.activeDisplayCount()
                if displayCount <= 0 {
                    let displayStateDescription = displayCount == 0 ? "0 active displays" : "display probe failed"
                    Log.warning(
                        "[Watchdog] Auto-quit suppressed: \(displayStateDescription) (darkwake/sleep transition). blocked=\(blockedFor)s",
                        category: .ui
                    )
                    MainThreadWatchdog.shared.suspendAutoQuit(
                        for: Self.watchdogWakeGracePeriodSeconds,
                        reason: "\(displayStateDescription) (darkwake/sleep transition)"
                    )
                    EmergencyDiagnostics.capture(trigger: "watchdog_auto_quit_suppressed_no_display")
                    return
                }

                Log.critical(
                    "[Watchdog] Auto-quit threshold reached (\(blockedFor)s). Capturing diagnostics and attempting automatic relaunch.",
                    category: .ui
                )

                await Self.watchdogRecoveryState.recoverAfterDiagnostics {
                    await CrashRecoveryManager.captureWatchdogHangSample(trigger: "watchdog_auto_quit")
                } recover: { hangSamplePath in
                    if hangSamplePath != nil {
                        Log.info("[Watchdog] Helper captured watchdog hang sample for watchdog report merge", category: .ui)
                    } else {
                        Log.warning("[Watchdog] Helper hang sample was unavailable before auto-quit", category: .ui)
                    }

                    EmergencyDiagnostics.capture(
                        trigger: "watchdog_auto_quit",
                        supplementalReportPaths: hangSamplePath.map { [$0] } ?? [],
                        cleanupSupplementalReports: true
                    )

                    guard Self.watchdogRecoveryState.isRecoveryAllowed else { return }
                    let relaunchDecision = CrashRecoverySupport.evaluateAndRecordCrashAutoRestart()
                    guard relaunchDecision.shouldRelaunch else {
                        Log.critical(
                            "[Watchdog] Auto-relaunch suppressed to prevent restart loop (\(relaunchDecision.recentCount) relaunches in last 5 minutes). Exiting without relaunch.",
                            category: .ui
                        )
                        Self.watchdogRecoveryState.performRecoveryIfAllowed { Darwin.exit(0) }
                        return
                    }

                    // Ensure we still terminate if relaunch scheduling fails unexpectedly.
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3.0) {
                        guard Self.watchdogRecoveryState.isRecoveryAllowed else { return }
                        Log.critical("[Watchdog] Relaunch did not complete after auto-quit trigger. Force exiting.", category: .ui)
                        Self.watchdogRecoveryState.performRecoveryIfAllowed { Darwin.exit(0) }
                    }

                    guard Self.watchdogRecoveryState.isRecoveryAllowed else { return }
                    AppRelaunch.relaunchForCrashRecovery(recoveryState: Self.watchdogRecoveryState)
                }
            }
        }
    }

    nonisolated private static func activeDisplayCount() -> Int {
        var displayCount: UInt32 = 0
        let result = CGGetActiveDisplayList(0, nil, &displayCount)
        guard result == .success else {
            return -1
        }
        return Int(displayCount)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep app running in menu bar even when window is closed
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "Retrace")
        let isDashboardFrontAndCenter = LaunchMenuRouting.dashboardIsFrontAndCenter()
        let isSettingsFrontAndCenter = LaunchMenuRouting.settingsIsFrontAndCenter()

        menu.addItem(
            makeDockMenuItem(
                isDashboardFrontAndCenter ? "Hide Dashboard" : "Open Dashboard",
                systemImageName: "rectangle.3.group",
                action: #selector(handleDockToggleDashboard)
            )
        )
        menu.addItem(
            makeDockMenuItem(
                "Open Timeline",
                systemImageName: "clock",
                action: #selector(handleDockOpenTimeline)
            )
        )
        menu.addItem(
            makeDockMenuItem(
                isSettingsFrontAndCenter ? "Hide Settings" : "Open Settings",
                systemImageName: "gearshape",
                action: #selector(handleDockOpenSettings)
            )
        )
        menu.addItem(
            makeDockMenuItem(
                "Get Help...",
                systemImageName: "exclamationmark.bubble",
                action: #selector(handleDockOpenFeedback)
            )
        )
        menu.addItem(.separator())
        menu.addItem(
            makeDockMenuItem(
                dockRecordingMenuTitle(),
                systemImageName: dockRecordingMenuSymbolName(),
                action: #selector(handleDockToggleRecording)
            )
        )

        return menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Log.info("[LaunchSurface] applicationShouldHandleReopen hasVisibleWindows=\(flag) state=\(launchSurfaceStateSnapshot())", category: .app)
        logGhostAppCheck("applicationShouldHandleReopen hasVisibleWindows=\(flag)")
        scheduleAutomaticDashboardReveal(source: "applicationShouldHandleReopen")
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        self.installMainMenuIfNeeded()
        CrashRecoveryManager.shared.refreshUserFacingStatus()
        let shouldReveal = shouldRevealDashboardForActivation()
        Log.info("[LaunchSurface] applicationDidBecomeActive shouldReveal=\(shouldReveal) state=\(launchSurfaceStateSnapshot())", category: .app)
        logGhostAppCheck("applicationDidBecomeActive shouldReveal=\(shouldReveal)")

        guard shouldReveal, !isActivationRevealInFlight else { return }

        isActivationRevealInFlight = true
        scheduleAutomaticDashboardReveal(source: "applicationDidBecomeActive")
        isActivationRevealInFlight = false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminationFlushInProgress {
            return .terminateNow
        }

        if isTerminationDecisionInProgress {
            return .terminateLater
        }

        if coordinatorWrapper?.coordinator.migrationStatusHolder.status.isActive == true {
            isTerminationDecisionInProgress = true
            presentMigrationQuitConfirmationAlert()
            return .terminateLater
        }

        if bypassQuitConfirmationPromptOnce {
            bypassQuitConfirmationPromptOnce = false
            beginTerminationFlush()
            return .terminateLater
        }

        isTerminationDecisionInProgress = true
        presentQuitConfirmationAlert()

        return .terminateLater
    }

    private func requestImmediateTermination(skipQuitConfirmation: Bool) {
        if skipQuitConfirmation {
            bypassQuitConfirmationPromptOnce = true
        }
        NSApp.terminate(nil)
    }

    private func exitDuplicatePrelaunchProcess() -> Never {
        // Duplicate-prelaunch exits should not wait on normal AppKit termination flushes.
        Darwin.exit(EXIT_SUCCESS)
    }

    private func beginTerminationFlush() {
        guard !isTerminationFlushInProgress else { return }

        // Shut down recovery synchronously before saving state or awaiting the helper.
        // The recovery state also cancels work already waiting on diagnostics.
        Self.watchdogRecoveryState.beginExpectedExit()
        MainThreadWatchdog.shared.suspendAutoQuit(reason: "user-confirmed quit")
        MainThreadWatchdog.shared.stop()
        isTerminationFlushInProgress = true
        Self.isApplicationTerminating = true
        let pendingRestartDebuggingSession = CrashRecoverySupport.markRestartDebuggingPendingForNextLaunch()
        Log.info(
            CrashRecoverySupport.restartDebuggingTagged("[AppDelegate] Beginning termination flush launchedFromCrashRecovery=\(CrashRecoveryManager.shared.launchedFromCrashRecovery) crashRecoverySource=\(CrashRecoveryManager.shared.recoveryLaunchSource?.rawValue ?? "nil") pendingSession=\(pendingRestartDebuggingSession)"),
            category: .app
        )

        // Save timeline state (filters, search) for cross-session persistence.
        TimelineWindowController.shared.saveStateForTermination()

        // Flush active timeline metrics asynchronously with a bounded timeout.
        // Use terminateLater to avoid blocking the main thread during shutdown.
        Task { @MainActor [weak self] in
            await CrashRecoveryManager.shared.prepareForExpectedExit()
            await ProcessCPUMonitor.shared.stopAndFlush()
            _ = await TimelineWindowController.shared.forceRecordSessionMetrics(timeoutMs: 350)
            Log.info("[AppDelegate] Application terminating", category: .app)
            await Log.flush()
            self?.isTerminationFlushInProgress = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    private func presentQuitConfirmationAlert() {
        Log.info("[AppDelegate] Presenting standard quit confirmation alert", category: .app)

        let alert = Self.makeQuitConfirmationAlert(applicationIcon: NSApp.applicationIconImage)
        styleQuitAlertPrimaryButton(alert, context: "initial")
        scheduleQuitButtonStyleEnforcement(for: alert, context: "quit-confirmation")

        if let anchorWindow = currentTerminationAnchorWindow() {
            alert.beginSheetModal(for: anchorWindow) { [weak self] response in
                Task { @MainActor in
                    guard let self else { return }
                    self.handleQuitAlertResponse(response)
                }
            }
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        handleQuitAlertResponse(response)
    }

    private func presentMigrationQuitConfirmationAlert() {
        Log.info("[AppDelegate] Presenting migration quit confirmation alert", category: .app)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Database Migration In Progress"
        alert.informativeText = "Quitting now will interrupt the database migration. Retrace will auto-resume the migration on the next launch, but the app will remain unusable until that migration completes."
        alert.addButton(withTitle: "Quit and Resume Next Launch")
        alert.addButton(withTitle: "Cancel")
        styleQuitAlertPrimaryButton(alert, context: "migration-initial")
        scheduleQuitButtonStyleEnforcement(for: alert, context: "migration-sheet")

        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }

            Task { @MainActor in
                if response == .alertFirstButtonReturn {
                    if let coordinator = self.coordinatorWrapper?.coordinator {
                        await coordinator.markDatabaseMigrationInterrupted(reason: "user_requested_quit")
                    }
                    self.isTerminationDecisionInProgress = false
                    NSApp.reply(toApplicationShouldTerminate: true)
                } else {
                    self.isTerminationDecisionInProgress = false
                    NSApp.reply(toApplicationShouldTerminate: false)
                }
            }
        }

        if let anchorWindow = currentTerminationAnchorWindow() {
            alert.beginSheetModal(for: anchorWindow) { response in
                Task { @MainActor in
                    handleResponse(response)
                }
            }
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        handleResponse(response)
    }

    static func makeQuitConfirmationAlert(applicationIcon: NSImage?) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = applicationIcon
        alert.messageText = "Are you sure you want to quit Retrace?"
        alert.informativeText = "Quitting Retrace will stop any active capture and end ongoing recording. You can keep Retrace running in the background without interruption."
        alert.addButton(withTitle: "Quit Retrace")
        alert.addButton(withTitle: "Run Retrace in Background")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    private func handleQuitAlertResponse(_ response: NSApplication.ModalResponse) {
        let result: QuitConfirmationResult
        switch response {
        case .alertFirstButtonReturn:
            result = QuitConfirmationResult(action: .quit)
        case .alertSecondButtonReturn:
            result = QuitConfirmationResult(action: .runInBackground)
        default:
            result = QuitConfirmationResult(action: .cancel)
        }
        handleQuitConfirmationResult(result)
    }

    private func currentTerminationAnchorWindow() -> NSWindow? {
        Self.preferredQuitConfirmationAnchorWindow(
            keyWindow: NSApp.keyWindow,
            mainWindow: NSApp.mainWindow
        )
    }

    static func preferredQuitConfirmationAnchorWindow(
        keyWindow: NSWindow?,
        mainWindow: NSWindow?
    ) -> NSWindow? {
        if let keyWindow, canPresentQuitConfirmationSheet(on: keyWindow) {
            return keyWindow
        }
        if let mainWindow, canPresentQuitConfirmationSheet(on: mainWindow) {
            return mainWindow
        }
        return nil
    }

    static func canPresentQuitConfirmationSheet(on window: NSWindow) -> Bool {
        window.isVisible && !window.isMiniaturized
    }

    private func scheduleQuitButtonStyleEnforcement(for alert: NSAlert, context: String) {
        // AppKit may restyle alert buttons after presentation; re-apply a few times.
        let delays: [TimeInterval] = [0.0, 0.04, 0.10, 0.20]
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.styleQuitAlertPrimaryButton(alert, context: "\(context)-t+\(String(format: "%.2f", delay))")
            }
        }
    }

    private func styleQuitAlertPrimaryButton(_ alert: NSAlert, context: String) {
        guard let quitButton = alert.buttons.first else { return }

        let retraceQuitBlue = NSColor(
            calibratedRed: 11.0 / 255.0,
            green: 51.0 / 255.0,
            blue: 108.0 / 255.0,
            alpha: 1.0
        )

        quitButton.appearance = NSAppearance(named: .darkAqua)
        quitButton.bezelColor = retraceQuitBlue
        quitButton.contentTintColor = .white
        quitButton.attributedTitle = NSAttributedString(
            string: quitButton.title,
            attributes: [
                .foregroundColor: NSColor.white,
                .font: NSFont.systemFont(ofSize: quitButton.font?.pointSize ?? 15, weight: .semibold)
            ]
        )
        quitButton.needsDisplay = true

        if let appliedColor = quitButton.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor {
            Log.debug("[QUIT_ALERT] Applied style context=\(context) fg=\(appliedColor) bezel=\(retraceQuitBlue)", category: .ui)
        } else {
            Log.warning("[QUIT_ALERT] Failed to read attributed foreground color context=\(context)", category: .ui)
        }
    }

    private func handleQuitConfirmationResult(_ result: QuitConfirmationResult) {
        isTerminationDecisionInProgress = false

        switch result.action {
        case .quit:
            Log.info("[AppDelegate] User confirmed quit", category: .app)
            beginTerminationFlush()
        case .runInBackground:
            Log.info("[AppDelegate] User chose to keep Retrace running in background", category: .app)
            runInBackgroundInsteadOfQuitting()
            NSApp.reply(toApplicationShouldTerminate: false)
        case .cancel:
            Log.info("[AppDelegate] User cancelled quit", category: .app)
            NSApp.reply(toApplicationShouldTerminate: false)
        }
    }

    private func runInBackgroundInsteadOfQuitting() {
        TimelineWindowController.shared.hide()
        DashboardWindowController.shared.hide()
        NSApp.hide(nil)
    }

    private func handleMissingMasterKeyRedactionIfNeeded(
        coordinator: AppCoordinator,
        autoStartRequested: Bool
    ) async -> Bool {
        let state = await coordinator.missingMasterKeyRedactionState()
        guard state.requiresRecoveryPrompt else {
            return await unlockMasterKeyForStartupIfNeeded(
                coordinator: coordinator,
                state: state,
                autoStartRequested: autoStartRequested
            )
        }

        let outcome = await MasterKeyRedactionFlowCoordinator.resolveMissingKey(
            coordinator: coordinator,
            state: state,
            defaults: settingsStore,
            configuration: .startup,
            recordMetric: { action, metadata in
                Task {
                    await self.recordMasterKeyLaunchMetric(
                        coordinator: coordinator,
                        action: action,
                        metadata: metadata
                    )
                }
            }
        )

        switch outcome {
        case .recoveredExistingKey, .keyAlreadyAvailable:
            MasterKeyPromptUI.showRecoveredAlert(hasPendingRewrites: state.hasPendingRedactionRewrites)
            return true
        case .createdFreshKey(let recoveryPhrase, let storagePolicy, let abandonedRewriteCount):
            await presentRecoveryPhraseSavePrompt(
                coordinator: coordinator,
                recoveryPhrase: recoveryPhrase,
                storagePolicy: storagePolicy,
                abandonedRewriteCount: abandonedRewriteCount
            )
            return true
        case .deferred:
            if autoStartRequested {
                await recordMasterKeyLaunchMetric(
                    coordinator: coordinator,
                    action: "startup_missing_key_autostart_blocked"
                )
                return false
            }
            return true
        }
    }

    private func unlockMasterKeyForStartupIfNeeded(
        coordinator: AppCoordinator,
        state: AppCoordinator.MissingMasterKeyRedactionState,
        autoStartRequested: Bool
    ) async -> Bool {
        let requiresStartupUnlock =
            state.hasMasterKey
            && (
                state.phraseLevelRedactionEnabled
                    || state.hasProtectedRedactionData
                    || state.hasPendingRedactionRewrites
            )

        guard requiresStartupUnlock else { return true }

        do {
            _ = try await MasterKeyManager.loadMasterKeyAsync()
            return true
        } catch {
            Log.warning(
                "[AppDelegate] Failed to unlock master key during startup: \(error.localizedDescription)",
                category: .app
            )
            await recordMasterKeyLaunchMetric(
                coordinator: coordinator,
                action: "startup_unlock_failed",
                metadata: ["error": error.localizedDescription]
            )

            if autoStartRequested && state.phraseLevelRedactionEnabled {
                await recordMasterKeyLaunchMetric(
                    coordinator: coordinator,
                    action: "startup_unlock_autostart_blocked"
                )
                return false
            }

            return true
        }
    }

    private func ensureEncryptedLibraryRecoveryBackup(coordinator: AppCoordinator) async throws {
        let resolution = try await Task.detached(priority: .utility) {
            try DatabaseManager.resolveDatabaseConnection(at: AppPaths.databasePath, preferredEncrypted: true)
        }.value
        guard resolution.keyMaterialSource == .masterKeyDerived else { return }
        let key = try await MasterKeyManager.loadMasterKeyAsync()
        guard !MasterKeyManager.hasAcknowledgedRecoveryBackup(for: key, defaults: settingsStore) else { return }
        await presentRecoveryPhraseSavePrompt(coordinator: coordinator,
            recoveryPhrase: MasterKeyManager.recoveryPhrase(for: key), storagePolicy: .iCloudKeychain,
            abandonedRewriteCount: 0)
    }

    private func presentRecoveryPhraseSavePrompt(
        coordinator: AppCoordinator,
        recoveryPhrase: String,
        storagePolicy: MasterKeyStoragePolicy,
        abandonedRewriteCount: Int
    ) async {
        let storageMessage = storagePolicy == .iCloudKeychain
            ? "iCloud Keychain synchronization is enabled, but Retrace cannot confirm that another device has received this key. Save this phrase separately from your library before recording. Retrace cannot reset a lost phrase or recover data after all usable key copies are lost."
            : "Anyone with this phrase can recover your protected data. If you lose both this phrase and the Keychain copy on this Mac, that data is gone."
        let abandonmentMessage: String
        if abandonedRewriteCount > 0 {
            abandonmentMessage = "\n\n\(abandonedRewriteCount) pending redaction rewrite job(s) tied to the missing key were marked failed."
        } else {
            abandonmentMessage = ""
        }

        while true {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.icon = NSApp.applicationIconImage
            alert.messageText = "Save Your Recovery Phrase"
            alert.informativeText = """
                Store this offline and keep it private.

                \(storageMessage)\(abandonmentMessage)

                Recovery Phrase:
                \(recoveryPhrase)
                """
            alert.addButton(withTitle: "I Saved It")
            alert.addButton(withTitle: "Copy Phrase")
            alert.addButton(withTitle: "Save TXT")

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                do {
                    try MasterKeyManager.acknowledgeRecoveryBackup(fromRecoveryPhrase: recoveryPhrase, defaults: settingsStore)
                } catch {
                    MasterKeyPromptUI.showRecoveryErrorAlert("Couldn't verify the recovery phrase. Keep the original key and try again.")
                    continue
                }
                await recordMasterKeyLaunchMetric(
                    coordinator: coordinator,
                    action: "startup_missing_key_recovery_acknowledged"
                )
                return
            case .alertSecondButtonReturn:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(recoveryPhrase, forType: .string)
                await recordMasterKeyLaunchMetric(
                    coordinator: coordinator,
                    action: "startup_missing_key_recovery_copied"
                )
            default:
                switch await MasterKeyPromptUI.saveRecoveryPhraseDocument(recoveryPhrase) {
                case .saved:
                    await recordMasterKeyLaunchMetric(
                        coordinator: coordinator,
                        action: "startup_missing_key_recovery_downloaded"
                    )
                case .cancelled:
                    await recordMasterKeyLaunchMetric(
                        coordinator: coordinator,
                        action: "startup_missing_key_recovery_download_cancelled"
                    )
                case .failed:
                    await recordMasterKeyLaunchMetric(
                        coordinator: coordinator,
                        action: "startup_missing_key_recovery_download_failed"
                    )
                }
            }
        }
    }

    private func recordMasterKeyLaunchMetric(
        coordinator: AppCoordinator,
        action: String,
        metadata: [String: Any] = [:]
    ) async {
        var payload = metadata
        payload["action"] = action
        payload["source"] = "startup_missing_key_redaction"

        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }

        try? await coordinator.recordMetricEvent(
            metricType: .masterKeyFlow,
            metadata: json
        )
    }

    @MainActor
    private func presentVaultPreparationFailureAlert(error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Failed to Prepare Retrace Vault"
        alert.informativeText = """
        Retrace could not prepare the selected vault layout.

        \(error.localizedDescription)
        """
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        requestImmediateTermination(skipQuitConfirmation: true)
    }

    @MainActor
    private func recoverFromVaultLayoutIssue(error: RetraceVaultLayoutError) async -> Bool {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        let rootPath: String

        switch error {
        case .recoveryRequired(let path):
            rootPath = path
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "Retrace Vault Recovery Needed"
        alert.informativeText = """
        Retrace found a partial or ambiguous vault layout at:
        \(rootPath)

        Choose an existing vault or create a new default vault.
        """
        alert.addButton(withTitle: "Browse for Vault")
        alert.addButton(withTitle: "Create New Default Vault")
        alert.addButton(withTitle: "Quit")

        NSApp.activate(ignoringOtherApps: true)

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let newPath = await browseForDatabaseFolder(startingAt: browseStartDirectory(for: rootPath)) {
                applySelectedVaultPath(newPath, defaults: defaults)
                Log.info("[AppDelegate] Recovered vault layout by selecting \(newPath)", category: .app)
                return true
            }
            return await recoverFromVaultLayoutIssue(error: error)

        case .alertSecondButtonReturn:
            do {
                try createAndActivateNewDefaultVault(defaults: defaults)
                Log.info("[AppDelegate] Recovered vault layout by creating a new default vault", category: .app)
                return true
            } catch {
                presentVaultPreparationFailureAlert(error: error)
                return false
            }

        default:
            Log.info("[AppDelegate] User chose to quit during vault recovery", category: .app)
            requestImmediateTermination(skipQuitConfirmation: true)
            return false
        }
    }

    private func applySelectedVaultPath(_ newPath: String, defaults: UserDefaults) {
        let defaultVaultPrefix = AppPaths.expandedDefaultVaultsRoot + "/"
        if newPath.hasPrefix(defaultVaultPrefix) {
            defaults.removeObject(forKey: AppPaths.customRetraceVaultLocationDefaultsKey)
            defaults.set(newPath, forKey: AppPaths.defaultRetraceVaultLocationDefaultsKey)
        } else {
            defaults.set(newPath, forKey: AppPaths.customRetraceVaultLocationDefaultsKey)
        }
        defaults.synchronize()
    }

    private func createAndActivateNewDefaultVault(defaults: UserDefaults) throws {
        let newDefaultVaultPath = try RetraceVaultLayoutManager.forceCreateDefaultVault()
        defaults.removeObject(forKey: AppPaths.customRetraceVaultLocationDefaultsKey)
        defaults.set(newDefaultVaultPath, forKey: AppPaths.defaultRetraceVaultLocationDefaultsKey)
        defaults.synchronize()
    }

    private func browseStartDirectory(for rootPath: String) -> String {
        let expandedRoot = NSString(string: rootPath).expandingTildeInPath
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: expandedRoot) {
            return expandedRoot
        }

        let parentDirectory = (expandedRoot as NSString).deletingLastPathComponent
        if fileManager.fileExists(atPath: parentDirectory) {
            return parentDirectory
        }

        return AppPaths.expandedAppSupportRoot
    }

    // MARK: - Storage Path Validation

    /// Pre-flight check to ensure custom storage path is accessible
    /// Returns true if app should continue, false if user chose to quit
    @MainActor
    private func checkStoragePathAvailable() async -> Bool {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard

        // Only check if user has set a custom path (not new users)
        guard let customPath = defaults.string(forKey: "customRetraceDBLocation") else {
            return true // Using default path, always available
        }

        let fm = FileManager.default
        let expandedPath = NSString(string: customPath).expandingTildeInPath

        // Check if the custom path itself exists
        // User explicitly set this path, so we should verify it's there
        if fm.fileExists(atPath: expandedPath) {
            return true // Custom path exists
        }

        // Custom path doesn't exist - determine the appropriate message
        let parentDir = (expandedPath as NSString).deletingLastPathComponent
        let isDriveDisconnected = !fm.fileExists(atPath: parentDir)

        Log.warning("[AppDelegate] Custom storage path not found: \(expandedPath) (drive disconnected: \(isDriveDisconnected))", category: .app)

        let alert = NSAlert()
        if isDriveDisconnected {
            alert.messageText = "Storage Drive Not Found"
            alert.informativeText = """
                Retrace is configured to use the vault at:
                \(customPath)

                This location is not accessible. The drive may be disconnected.

                What would you like to do?
                """
        } else {
            alert.messageText = "Retrace Vault Not Found"
            alert.informativeText = """
                Retrace is configured to use the vault at:
                \(customPath)

                This folder no longer exists. It may have been moved or deleted.

                What would you like to do?
                """
        }
        alert.alertStyle = .warning

        alert.addButton(withTitle: "Browse for Vault")
        alert.addButton(withTitle: "Reset to Default Location")
        alert.addButton(withTitle: "Quit")

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:
            // Browse for vault - open at parent of the missing path
            if let newPath = await browseForDatabaseFolder(startingAt: parentDir) {
                let defaultVaultPrefix = AppPaths.expandedDefaultVaultsRoot + "/"
                if newPath.hasPrefix(defaultVaultPrefix) {
                    defaults.removeObject(forKey: "customRetraceDBLocation")
                } else {
                    defaults.set(newPath, forKey: "customRetraceDBLocation")
                }
                defaults.synchronize()
                Log.info("[AppDelegate] User selected new vault location: \(newPath)", category: .app)
                return true
            } else {
                // User cancelled - show dialog again
                return await checkStoragePathAvailable()
            }

        case .alertSecondButtonReturn:
            // Reset to default location
            defaults.removeObject(forKey: "customRetraceDBLocation")
            defaults.synchronize()
            Log.info("[AppDelegate] Reset to default vault location", category: .app)
            return true

        default:
            // Quit
            Log.info("[AppDelegate] User chose to quit", category: .app)
            requestImmediateTermination(skipQuitConfirmation: true)
            return false
        }
    }

    /// Shows folder picker for selecting vault location
    /// Returns the selected path if valid, nil if cancelled or invalid
    @MainActor
    private func browseForDatabaseFolder(startingAt directory: String?) async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Retrace vault folder"
        panel.prompt = "Select"

        // Open at the specified directory if it exists
        if let dir = directory, FileManager.default.fileExists(atPath: dir) {
            panel.directoryURL = URL(fileURLWithPath: dir)
        }

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        let selectedPath = url.path
        let validationResult = await validateRetraceFolderSelection(at: selectedPath)

        switch validationResult {
        case .valid:
            return try? RetraceVaultLayoutManager.canonicalizeSelectedVaultPath(selectedPath)

        case .missingChunks:
            let alert = NSAlert()
            alert.messageText = "Missing Chunks Folder"
            alert.informativeText = "The selected vault has retrace.db but is missing the 'chunks' folder with video files.\n\nRetrace may not be able to load existing video frames.\n\nDo you want to continue anyway?"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Continue Anyway")
            alert.addButton(withTitle: "Cancel")

            if alert.runModal() != .alertFirstButtonReturn {
                // User cancelled - let them pick again
                return await browseForDatabaseFolder(startingAt: directory)
            }
            return try? RetraceVaultLayoutManager.canonicalizeSelectedVaultPath(selectedPath)

        case .invalidFolder:
            let alert = NSAlert()
            alert.messageText = "Invalid Vault Selection"
            alert.informativeText = "Select a specific Retrace vault folder.\n\nChoose a folder named `vault-xxxxxx`, or a legacy Retrace folder that still contains retrace.db and chunks directly inside it."
            alert.alertStyle = .critical
            alert.addButton(withTitle: "OK")
            alert.runModal()

            // Let them pick again
            return await browseForDatabaseFolder(startingAt: directory)

        case .unwritableFolder(let error):
            let alert = NSAlert()
            alert.messageText = "Folder Not Writable"
            alert.informativeText = error
            alert.alertStyle = .critical
            alert.addButton(withTitle: "OK")
            alert.runModal()

            // Let them pick again
            return await browseForDatabaseFolder(startingAt: directory)

        case .invalidDatabase(let error):
            let alert = NSAlert()
            alert.messageText = "Invalid Retrace Database"
            alert.informativeText = error
            alert.alertStyle = .critical
            alert.addButton(withTitle: "OK")
            alert.runModal()

            // Let them pick again
            return await browseForDatabaseFolder(startingAt: directory)
        }
    }

    private enum RetraceFolderValidationResult: Sendable {
        case valid
        case missingChunks
        case invalidFolder
        case unwritableFolder(error: String)
        case invalidDatabase(error: String)
    }

    private func validateRetraceFolderSelection(at selectedPath: String) async -> RetraceFolderValidationResult {
        await Task.detached(priority: .userInitiated) {
            Self.validateRetraceFolderSelectionSync(at: selectedPath)
        }.value
    }

    nonisolated private static func validateRetraceFolderSelectionSync(at selectedPath: String) -> RetraceFolderValidationResult {
        let fm = FileManager.default
        let dbPath = "\(selectedPath)/retrace.db"
        let chunksPath = "\(selectedPath)/chunks"
        let walPath = "\(selectedPath)/wal"
        let vaultMetadataPath = "\(selectedPath)/.retrace-vault.json"
        let hasDatabase = fm.fileExists(atPath: dbPath)
        let hasChunks = fm.fileExists(atPath: chunksPath)
        let hasCaptureWAL = fm.fileExists(atPath: walPath)
        let hasVaultMetadata = fm.fileExists(atPath: vaultMetadataPath)
        let lastComponent = (selectedPath as NSString).lastPathComponent
        let isExplicitVaultFolder = hasVaultMetadata || lastComponent.hasPrefix(AppPaths.vaultFolderPrefix)

        if hasDatabase {
            let verification = verifyRetraceDatabase(at: dbPath)
            guard verification.isValid else {
                return .invalidDatabase(error: verification.error ?? "The selected folder contains a retrace.db file that is not a valid Retrace database.")
            }

            if let writeProbeFailure = probeRetraceFolderWriteAccess(at: selectedPath) {
                return .unwritableFolder(error: writeProbeFailure)
            }
            return hasChunks ? .valid : .missingChunks
        }

        if isExplicitVaultFolder {
            if let writeProbeFailure = probeRetraceFolderWriteAccess(at: selectedPath) {
                return .unwritableFolder(error: writeProbeFailure)
            }
            return .valid
        }

        if hasChunks || hasCaptureWAL {
            if let writeProbeFailure = probeRetraceFolderWriteAccess(at: selectedPath) {
                return .unwritableFolder(error: writeProbeFailure)
            }
            return .valid
        }

        return .invalidFolder
    }

    nonisolated private static func probeRetraceFolderWriteAccess(at selectedPath: String) -> String? {
        let probeURL = URL(fileURLWithPath: selectedPath, isDirectory: true)
            .appendingPathComponent(".retrace-write-probe-\(UUID().uuidString)")
        let probeData = Data("retrace-write-probe".utf8)

        do {
            try probeData.write(to: probeURL, options: .atomic)
            try FileManager.default.removeItem(at: probeURL)
            return nil
        } catch {
            try? FileManager.default.removeItem(at: probeURL)
            return "The selected folder is not writable by Retrace.\n\nChoose a folder where Retrace can create and remove files.\n\nUnderlying error: \(error.localizedDescription)"
        }
    }

    /// Verifies that a file is a valid Retrace database (unencrypted SQLite with expected tables)
    nonisolated private static func verifyRetraceDatabase(at path: String) -> (isValid: Bool, error: String?) {
        var db: OpaquePointer?

        // Try to open the database
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            let errorMsg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(db)
            return (false, "Failed to open database: \(errorMsg)")
        }

        // Verify we can read from sqlite_master (confirms it's a valid SQLite database)
        var testStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master", -1, &testStmt, nil) == SQLITE_OK,
              sqlite3_step(testStmt) == SQLITE_ROW else {
            sqlite3_finalize(testStmt)
            sqlite3_close(db)
            return (false, "File is not a valid SQLite database.")
        }
        sqlite3_finalize(testStmt)

        // Check for Retrace-specific tables (frame, segment, video)
        let requiredTables = ["frame", "segment", "video"]
        for table in requiredTables {
            var stmt: OpaquePointer?
            let query = "SELECT name FROM sqlite_master WHERE type='table' AND name='\(table)'"
            guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW else {
                sqlite3_finalize(stmt)
                sqlite3_close(db)
                return (false, "Database is missing required '\(table)' table. This may not be a Retrace database.")
            }
            sqlite3_finalize(stmt)
        }

        sqlite3_close(db)
        return (true, nil)
    }

    // MARK: - Sleep/Wake Handling

    private func setupSleepWakeObservers() {
        guard sleepWakeObservers.isEmpty else {
            return
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter

        let sleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleSystemSleep()
            }
        }
        sleepWakeObservers.append(sleepObserver)

        let screensSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleScreensSleep()
            }
        }
        sleepWakeObservers.append(screensSleepObserver)

        let wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleSystemWake()
            }
        }
        sleepWakeObservers.append(wakeObserver)

        let screensWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleScreensWake()
            }
        }
        sleepWakeObservers.append(screensWakeObserver)

        // Power source change detection - coalesced with sleep/wake observers
        // NSWorkspace doesn't have a direct power change notification, but we can:
        // 1. Check power state on wake (covers most plug/unplug during sleep)
        // 2. Use IOKit's power source notification for real-time detection
        setupPowerSourceMonitoring()
        setupLowPowerModeObserver()

        Log.info("[AppDelegate] Sleep/wake observers registered", category: .app)
    }

    /// Setup IOKit-based power source monitoring for AC/battery changes
    private func setupPowerSourceMonitoring() {
        guard powerSourceRunLoopSource == nil else {
            return
        }

        // Create a run loop source for power source notifications
        let context = Unmanaged.passUnretained(self).toOpaque()

        if let runLoopSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context = context else { return }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                await delegate.handlePowerSourceChange()
            }
        }, context)?.takeRetainedValue() {
            powerSourceRunLoopSource = runLoopSource
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
            let initialSource = PowerStateMonitor.shared.getCurrentPowerSource()
            lastKnownPowerSource = initialSource
            Log.info("[AppDelegate] Power source monitoring registered (initial: \(initialSource))", category: .app)
        }
    }

    private func setupLowPowerModeObserver() {
        guard lowPowerModeObserver == nil else {
            return
        }

        lastKnownLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        lowPowerModeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.handleLowPowerModeChange()
            }
        }
    }

    @MainActor
    private func handlePowerSourceChange() async {
        guard coordinatorWrapper != nil else { return }

        let newSource = PowerStateMonitor.shared.getCurrentPowerSource()
        if let lastKnownPowerSource, lastKnownPowerSource == newSource {
            return
        }
        lastKnownPowerSource = newSource

        Log.info("[AppDelegate] Power source changed to: \(newSource)", category: .app)
        schedulePowerSettingsApply()

        // Notify UI to update power status display
        NotificationCenter.default.post(name: NSNotification.Name("PowerSourceDidChange"), object: newSource)
    }

    @MainActor
    private func handleLowPowerModeChange() async {
        guard coordinatorWrapper != nil else { return }

        let isLowPowerEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        if let lastKnownLowPowerMode, lastKnownLowPowerMode == isLowPowerEnabled {
            return
        }
        lastKnownLowPowerMode = isLowPowerEnabled

        Log.info("[AppDelegate] Low Power Mode changed: \(isLowPowerEnabled)", category: .app)
        schedulePowerSettingsApply()
    }

    @MainActor
    private func schedulePowerSettingsApply(snapshot: OCRPowerSettingsSnapshot? = nil) {
        if let snapshot {
            pendingPowerSettingsSnapshot = snapshot
        }

        powerSettingsApplyTask?.cancel()
        powerSettingsApplyTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .nanoseconds(Int64(250_000_000)), clock: .continuous)
            } catch {
                return
            }

            guard let self, let wrapper = self.coordinatorWrapper else { return }
            if let snapshot = self.pendingPowerSettingsSnapshot {
                await wrapper.coordinator.applyPowerSettings(snapshot: snapshot)
                self.pendingPowerSettingsSnapshot = nil
            } else {
                await wrapper.coordinator.applyPowerSettings()
            }
            self.powerSettingsApplyTask = nil
        }
    }

    /// Setup observer for power settings changes from Settings UI
    private func setupPowerSettingsObserver() {
        guard powerSettingsObserver == nil else {
            return
        }

        powerSettingsObserver = NotificationCenter.default.addObserver(
            forName: OCRPowerSettingsNotification.didChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                guard let self else { return }
                guard self.coordinatorWrapper != nil else { return }
                Log.info("[AppDelegate] Power settings changed, applying...", category: .app)

                if let snapshot = notification.object as? OCRPowerSettingsSnapshot {
                    self.schedulePowerSettingsApply(snapshot: snapshot)
                } else {
                    self.schedulePowerSettingsApply()
                }
            }
        }
    }

    @MainActor
    private func handleSystemSleep() async {
        MainThreadWatchdog.shared.suspendAutoQuit(
            for: Self.watchdogSleepSuspensionSeconds,
            reason: "system will sleep"
        )

        guard let wrapper = coordinatorWrapper else { return }
        guard !isHandlingSystemSleep else { return }
        isHandlingSystemSleep = true
        defer { isHandlingSystemSleep = false }

        wasRecordingBeforeSleep = await wrapper.coordinator.isCapturing()

        if wasRecordingBeforeSleep {
            Log.info("[AppDelegate] System going to sleep - stopping pipeline to finalize current segment", category: .app)
            do {
                try await wrapper.coordinator.stopPipeline(persistState: false)
            } catch {
                Log.error("[AppDelegate] Failed to stop pipeline on sleep: \(error)", category: .app)
            }
        }
    }

    @MainActor
    private func handleSystemWake() async {
        MainThreadWatchdog.shared.resumeAutoQuit(
            after: Self.watchdogWakeGracePeriodSeconds,
            reason: "system did wake"
        )

        guard let wrapper = coordinatorWrapper else { return }
        guard !isHandlingSystemWake else { return }
        guard wasRecordingBeforeSleep else { return }
        isHandlingSystemWake = true
        wasRecordingBeforeSleep = false
        defer { isHandlingSystemWake = false }
        schedulePowerSettingsApply()

        if await wrapper.coordinator.isCapturing() {
            await wrapper.refreshStatus()
            return
        }

        Log.info("[AppDelegate] System woke from sleep - resuming pipeline", category: .app)
        do {
            try await wrapper.coordinator.startPipeline()
            await wrapper.refreshStatus()
        } catch {
            Log.error("[AppDelegate] Failed to resume pipeline on wake: \(error)", category: .app)
        }
    }

    @MainActor
    private func handleScreensSleep() async {
        MainThreadWatchdog.shared.suspendAutoQuit(
            for: Self.watchdogSleepSuspensionSeconds,
            reason: "screens did sleep"
        )
    }

    @MainActor
    private func handleScreensWake() async {
        MainThreadWatchdog.shared.resumeAutoQuit(
            after: Self.watchdogWakeGracePeriodSeconds,
            reason: "screens did wake"
        )
    }

    // MARK: - Recording Control

    func toggleRecording() async throws {
        guard let wrapper = coordinatorWrapper else { return }
        let isCapturing = await wrapper.coordinator.isCapturing()
        if isCapturing {
            try await wrapper.stopPipeline()
        } else {
            try await wrapper.startPipeline()
        }
    }

    @objc private func handleDockToggleDashboard() {
        if LaunchMenuRouting.dashboardIsFrontAndCenter() {
            DashboardWindowController.shared.hide()
            return
        }

        LaunchMenuRouting.showDashboard()
    }

    @objc private func handleDockOpenTimeline() {
        LaunchMenuRouting.showTimeline()
    }

    @objc private func handleDockOpenSettings() {
        if LaunchMenuRouting.settingsIsFrontAndCenter() {
            DashboardWindowController.shared.hide()
            return
        }

        LaunchMenuRouting.showSettings()
    }

    @objc private func handleDockToggleRecording() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.toggleRecording()
            } catch {
                Log.error("[DockMenu] Failed to toggle recording: \(error)", category: .ui)
            }
        }
    }

    @objc private func handleDockOpenFeedback() {
        openHelpFromMenu(source: "dock_menu")
    }

    @objc private func handleMainMenuOpenAbout() {
        presentAboutWindow()
    }

    @objc private func handleMainMenuOpenChangelog() {
        LaunchMenuRouting.showChangelog()
    }

    @objc private func handleMainMenuOpenSettings() {
        LaunchMenuRouting.showSettings()
    }

    @objc private func handleMainMenuCheckForUpdates() {
        UpdaterManager.shared.checkForUpdates()
        installMainMenuIfNeeded(force: true)
    }

    @objc private func handleMainMenuToggleTimeline() {
        if TimelineWindowController.shared.isVisible {
            LaunchMenuRouting.hideTimeline()
        } else {
            LaunchMenuRouting.showTimeline()
        }
    }

    @objc private func handleMainMenuOpenSearch() {
        LaunchMenuRouting.showSearch(source: "main_menu")
    }

    @objc private func handleMainMenuToggleDashboard() {
        if LaunchMenuRouting.dashboardIsFrontAndCenter() {
            DashboardWindowController.shared.hide()
        } else {
            LaunchMenuRouting.showDashboard()
        }
    }

    @objc private func handleMainMenuToggleSystemMonitor() {
        if LaunchMenuRouting.systemMonitorIsFrontAndCenter() {
            LaunchMenuRouting.toggleSystemMonitor()
        } else {
            LaunchMenuRouting.showSystemMonitor()
        }
    }

    @objc private func handleMainMenuPauseRecordingFor5Minutes() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.pauseRecordingFromMainMenu(duration: 5 * 60)
        }
    }

    @objc private func handleMainMenuPauseRecordingFor30Minutes() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.pauseRecordingFromMainMenu(duration: 30 * 60)
        }
    }

    @objc private func handleMainMenuPauseRecordingFor60Minutes() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.pauseRecordingFromMainMenu(duration: 60 * 60)
        }
    }

    @objc private func handleMainMenuResumeRecordingNow() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.startRecordingFromMainMenu()
        }
    }

    @objc private func handleMainMenuStopRecording() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.pauseRecordingFromMainMenu(duration: nil)
        }
    }

    @objc private func handleMainMenuOpenFeedback() {
        openHelpFromMenu(source: "main_menu")
    }

    @objc private func handleMainMenuQuit() {
        NSApplication.shared.terminate(nil)
    }

    private func openHelpFromMenu(source: String) {
        if let coordinator = coordinatorWrapper?.coordinator {
            Task { @MainActor in
                DashboardViewModel.recordHelpOpened(coordinator: coordinator, source: source)
            }
        }
        NotificationCenter.default.post(name: .openFeedback, object: nil)
    }

    private func startRecordingFromMainMenu() async {
        if let menuBarManager {
            await menuBarManager.startRecordingNow(source: "main_menu")
            installMainMenuIfNeeded(force: true)
            return
        }

        guard let wrapper = coordinatorWrapper else { return }

        do {
            try await wrapper.coordinator.startPipeline()
            DashboardViewModel.recordRecordingStartedFromMenu(
                coordinator: wrapper.coordinator,
                source: "main_menu"
            )
        } catch {
            Log.error("[MainMenu] Failed to start recording: \(error)", category: .ui)
        }

        installMainMenuIfNeeded(force: true)
    }

    private func pauseRecordingFromMainMenu(duration: TimeInterval?) async {
        if let menuBarManager {
            await menuBarManager.pauseRecording(for: duration, source: "main_menu")
            installMainMenuIfNeeded(force: true)
            return
        }

        guard let wrapper = coordinatorWrapper else { return }
        let wasRecording = await wrapper.coordinator.isCapturing()
        let isTimedPause = (duration ?? 0) > 0

        guard wasRecording else {
            installMainMenuIfNeeded(force: true)
            return
        }

        do {
            try await wrapper.coordinator.stopPipeline(persistState: !isTimedPause)
            if isTimedPause, let duration {
                DashboardViewModel.recordRecordingPauseSelected(
                    coordinator: wrapper.coordinator,
                    source: "main_menu",
                    durationSeconds: Int(duration)
                )
            } else {
                DashboardViewModel.recordRecordingTurnedOff(
                    coordinator: wrapper.coordinator,
                    source: "main_menu"
                )
            }
        } catch {
            Log.error("[MainMenu] Failed to stop recording: \(error)", category: .ui)
        }

        installMainMenuIfNeeded(force: true)
    }

    private func makeDockMenuItem(
        _ title: String,
        systemImageName: String? = nil,
        action: Selector
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let systemImageName,
           let symbol = NSImage(systemSymbolName: systemImageName, accessibilityDescription: nil) {
            symbol.isTemplate = true
            item.image = symbol
        }
        return item
    }

    private func dockRecordingMenuTitle() -> String {
        if menuBarManager?.isRecording == true {
            return "Stop Recording"
        }
        return "Start Recording"
    }

    private var recordingIsRunning: Bool {
        if let menuBarManager {
            return menuBarManager.isRecording
        }
        return coordinatorWrapper?.coordinator.statusHolder.status.isRunning ?? false
    }

    private var timedPauseIsActive: Bool {
        guard let menuBarManager else { return false }
        return menuBarManager.isPausedState
    }

    private func timedPauseSubtitle() -> String? {
        guard let remainingSeconds = menuBarManager?.timedPauseRemainingSeconds else { return nil }
        let hours = remainingSeconds / 3600
        let minutes = (remainingSeconds % 3600) / 60
        let seconds = remainingSeconds % 60

        if hours > 0 {
            return String(format: "Resumes in %d:%02d:%02d", hours, minutes, seconds)
        }

        return String(format: "Resumes in %02d:%02d", minutes, seconds)
    }

    private func dockRecordingMenuSymbolName() -> String {
        if menuBarManager?.isRecording == true {
            return "stop.circle"
        }
        return "record.circle"
    }

    private func presentAboutWindow() {
        let appName = Self.applicationMenuTitle()
        let controller: NSWindowController

        if let aboutWindowController {
            controller = aboutWindowController
        } else {
            let window = RetraceAboutPanel.makeWindow(appName: appName)
            let newController = NSWindowController(window: window)
            aboutWindowController = newController
            controller = newController
        }

        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Single Instance Check

    private func singleInstanceBundleIdentifier() -> String {
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            return bundleID
        }

        if let infoBundleID = Bundle.main.object(forInfoDictionaryKey: "CFBundleIdentifier") as? String,
           !infoBundleID.isEmpty {
            return infoBundleID
        }

        Log.warning(
            "[AppDelegate] Missing runtime bundle identifier; using canonical identifier \(Self.canonicalBundleIdentifier) for single-instance coordination",
            category: .app
        )
        return Self.canonicalBundleIdentifier
    }

    private func acquireSingleInstanceLock(
        maxAttempts: Int,
        reason: String
    ) async -> SingleInstanceLockRetryResult {
        let result = await SingleInstanceLockRetrier.acquire(
            maxAttempts: maxAttempts,
            retryDelay: Self.singleInstanceLockRetryDelay,
            existingDescriptor: singleInstanceLockFileDescriptor
        ) { descriptor in
            SingleInstanceLock.acquire(
                atPath: Self.singleInstanceLockPath,
                existingDescriptor: descriptor
            )
        }

        return finalizeSingleInstanceLockAcquisition(result, reason: reason)
    }

    private func acquireSingleInstanceLockForFreshLaunch() -> SingleInstanceLockRetryResult {
        let result: SingleInstanceLockRetryResult
        switch SingleInstanceLock.acquire(
            atPath: Self.singleInstanceLockPath,
            existingDescriptor: singleInstanceLockFileDescriptor
        ) {
        case .alreadyHeld(let descriptor), .acquired(let descriptor):
            result = .acquired(descriptor: descriptor, attempts: 1)
        case .heldByAnotherProcess:
            result = .failedHeldByAnotherProcess(attempts: 1)
        case .error(let code):
            result = .failedError(code: code, attempts: 1)
        }

        return finalizeSingleInstanceLockAcquisition(result, reason: "launch")
    }

    private func finalizeSingleInstanceLockAcquisition(
        _ result: SingleInstanceLockRetryResult,
        reason: String
    ) -> SingleInstanceLockRetryResult {
        switch result {
        case .acquired(let descriptor, let attempts):
            singleInstanceLockFileDescriptor = descriptor

            if attempts > 1 {
                Log.info(
                    "[AppDelegate] Acquired single-instance lock for \(reason) after \(attempts) attempts",
                    category: .app
                )
            }

            return .acquired(descriptor: descriptor, attempts: attempts)

        case .failedHeldByAnotherProcess(let attempts):
            let holder = lockFileInstancePID().map { String($0) } ?? "unknown"
            Log.warning(
                "[AppDelegate] Could not acquire single-instance lock for \(reason) after \(attempts) attempts because another process still holds it; holder pid=\(holder)",
                category: .app
            )
            return .failedHeldByAnotherProcess(attempts: attempts)

        case .failedError(let lockError, let attempts):
            Log.error(
                "[AppDelegate] Failed to acquire single-instance lock for \(reason) at \(Self.singleInstanceLockPath) after \(attempts) attempts: \(String(cString: strerror(lockError)))",
                category: .app
            )
            return .failedError(code: lockError, attempts: attempts)
        }
    }

    private func releaseSingleInstanceLock() {
        SingleInstanceLock.release(descriptor: &singleInstanceLockFileDescriptor)
    }

    static func launchGateAction(
        mode: LaunchMode,
        lockResult: SingleInstanceLockRetryResult,
        matchingRunningAppDetected: Bool
    ) -> LaunchGateAction {
        switch lockResult {
        case .acquired:
            if mode == .fresh, matchingRunningAppDetected {
                return .activateExistingInstanceAndExitDuplicate
            }
            return .continueLaunch

        case .failedHeldByAnotherProcess:
            return .activateExistingInstanceAndExitDuplicate

        case .failedError:
            if mode == .relaunch {
                return .continueLaunch
            }
            return matchingRunningAppDetected ? .activateExistingInstanceAndExitDuplicate : .exitDueToLockFailure
        }
    }

    private func handleSingleInstanceLaunchDecision(
        mode: LaunchMode,
        lockResult: SingleInstanceLockRetryResult
    ) -> Bool {
        let matchingRunningAppDetected: Bool
        switch lockResult {
        case .acquired, .failedError:
            matchingRunningAppDetected = mode == .fresh ? isAnotherInstanceRunning() : false
        case .failedHeldByAnotherProcess:
            matchingRunningAppDetected = false
        }

        let action = Self.launchGateAction(
            mode: mode,
            lockResult: lockResult,
            matchingRunningAppDetected: matchingRunningAppDetected
        )

        switch action {
        case .continueLaunch:
            if mode == .relaunch, case .failedError = lockResult {
                Log.warning(
                    "[AppDelegate] Continuing relaunch after single-instance lock error because relaunch handoff is authoritative.",
                    category: .app
                )
            } else if mode == .fresh, case .failedError = lockResult {
                Log.warning(
                    "[AppDelegate] Continuing launch after single-instance lock error because no matching running instance was detected.",
                    category: .app
                )
            }
            return true

        case .activateExistingInstanceAndExitDuplicate:
            switch (mode, lockResult) {
            case (.fresh, .acquired):
                Log.warning(
                    "[AppDelegate] Matching running application detected during fresh launch even though the single-instance lock was acquired; activating existing instance and exiting duplicate prelaunch.",
                    category: .app
                )

            case (.relaunch, .failedHeldByAnotherProcess):
                Log.warning(
                    "[AppDelegate] Relaunch could not reacquire the single-instance lock after handoff window; activating existing instance and exiting duplicate prelaunch.",
                    category: .app
                )

            case (.fresh, .failedHeldByAnotherProcess):
                Log.info(
                    "[AppDelegate] Could not acquire the single-instance lock for launch; activating existing instance if available and exiting duplicate prelaunch.",
                    category: .app
                )

            case (.fresh, .failedError):
                Log.warning(
                    "[AppDelegate] Single-instance lock failed during launch and a matching running instance was detected; activating existing instance and exiting duplicate prelaunch.",
                    category: .app
                )

            default:
                break
            }

            activateExistingInstance()
            exitDuplicatePrelaunchProcess()

        case .exitDueToLockFailure:
            Log.error(
                "[AppDelegate] Single-instance lock failed during fresh launch and no matching running instance was detected; exiting duplicate prelaunch to keep launch enforcement fail-closed.",
                category: .app
            )
            exitDuplicatePrelaunchProcess()
        }
    }

    private func lockFileInstancePID() -> pid_t? {
        guard let data = FileManager.default.contents(atPath: Self.singleInstanceLockPath),
              let lockContents = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let lockPID = Int32(lockContents) else {
            return nil
        }
        return pid_t(lockPID)
    }

    private func postExternalDashboardRevealNotification() {
        DistributedNotificationCenter.default().postNotificationName(
            Self.externalDashboardRevealNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        Log.info("[LaunchSurface] Posted external dashboard reveal notification", category: .app)
    }

    private func isAnotherInstanceRunning() -> Bool {
        let retraceBundleID = singleInstanceBundleIdentifier()
        let runningApps = NSWorkspace.shared.runningApplications
        let myPID = ProcessInfo.processInfo.processIdentifier

        return runningApps.contains { app in
            app.processIdentifier != myPID && app.bundleIdentifier == retraceBundleID
        }
    }

    private func activateExistingInstance() {
        let retraceBundleID = singleInstanceBundleIdentifier()
        let myPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications

        if let existingApp = runningApps.first(where: { app in
            app.bundleIdentifier == retraceBundleID &&
                app.processIdentifier != myPID
        }) {
            Log.info("[LaunchSurface] Forwarding duplicate launch to existing instance pid=\(existingApp.processIdentifier) hidden=\(existingApp.isHidden) active=\(existingApp.isActive)", category: .app)
            existingApp.activate(options: .activateIgnoringOtherApps)
            postExternalDashboardRevealNotification()
            return
        }

        if let lockPID = lockFileInstancePID(),
           lockPID != myPID,
           let lockedApp = NSRunningApplication(processIdentifier: lockPID) {
            Log.info("[LaunchSurface] Forwarding duplicate launch to locked instance pid=\(lockPID) hidden=\(lockedApp.isHidden) active=\(lockedApp.isActive)", category: .app)
            lockedApp.activate(options: .activateIgnoringOtherApps)
            postExternalDashboardRevealNotification()
        } else {
            Log.warning("[LaunchSurface] Duplicate launch detected but no existing instance was found", category: .app)
        }
    }

    @MainActor
    private func scheduleAutomaticDashboardReveal(source: String) {
        dashboardRevealScheduler.schedule { [weak self] in
            guard let self else { return }
            // URL delivery and timeline presentation may have changed the state
            // since the activation callback. Recheck before revealing anything.
            if source == "applicationDidBecomeActive", !self.shouldRevealDashboardForActivation() {
                return
            }
            if self.isInitialized {
                self.requestDashboardReveal(source: source)
            } else {
                self.pendingAutomaticDashboardRevealSource = source
            }
        }
    }

    @MainActor
    private func requestDashboardReveal(source: String) {
        dashboardRevealScheduler.cancelPendingReveal()
        dashboardRevealScheduler.finishDeeplinkPresentation()
        logGhostAppCheck("requestDashboardReveal start source=\(source)")
        if isInitialized {
            Log.info("[LaunchSurface] requestDashboardReveal source=\(source) before state=\(launchSurfaceStateSnapshot())", category: .app)

            let wasHidden = NSApp.isHidden
            if wasHidden {
                Log.info("[LaunchSurface] Unhiding app before reveal source=\(source)", category: .app)
                NSApp.unhide(nil)
            }

            let dashboard = DashboardWindowController.shared
            let dashboardWasVisible = dashboard.isVisible
            if dashboard.isVisible {
                dashboard.bringToFront()
                Log.info("[LaunchSurface] Brought dashboard to front source=\(source) appWasHidden=\(wasHidden) after state=\(launchSurfaceStateSnapshot())", category: .app)
                logGhostAppCheck("requestDashboardReveal bringToFront source=\(source)")
                recordLaunchSurfaceRevealMetric(
                    source: source,
                    action: "bring_to_front",
                    appWasHidden: wasHidden,
                    dashboardWasVisible: dashboardWasVisible
                )
            } else {
                dashboard.show()
                Log.info("[LaunchSurface] Called dashboard.show source=\(source) appWasHidden=\(wasHidden) after state=\(launchSurfaceStateSnapshot())", category: .app)
                logGhostAppCheck("requestDashboardReveal show source=\(source)")
                recordLaunchSurfaceRevealMetric(
                    source: source,
                    action: "show_dashboard",
                    appWasHidden: wasHidden,
                    dashboardWasVisible: dashboardWasVisible
                )
            }
        } else {
            shouldShowDashboardAfterInitialization = true
            Log.info("[LaunchSurface] Queued dashboard reveal until initialization source=\(source) state=\(launchSurfaceStateSnapshot())", category: .app)
            logGhostAppCheck("requestDashboardReveal queued source=\(source)")
            recordLaunchSurfaceRevealMetric(
                source: source,
                action: "queued_until_initialized",
                appWasHidden: NSApp.isHidden,
                dashboardWasVisible: DashboardWindowController.shared.isVisible
            )
        }
    }

    @MainActor
    private func recordLaunchSurfaceRevealMetric(
        source: String,
        action: String,
        appWasHidden: Bool,
        dashboardWasVisible: Bool
    ) {
        guard let coordinator = coordinatorWrapper?.coordinator else { return }

        let metadata = Self.launchSurfaceRevealMetadata(
            source: source,
            action: action,
            appWasHidden: appWasHidden,
            dashboardWasVisible: dashboardWasVisible,
            isInitialized: isInitialized
        )

        Task {
            try? await coordinator.recordMetricEvent(
                metricType: .launchSurfaceReveal,
                metadata: metadata
            )
        }
    }

    private static func launchSurfaceRevealMetadata(
        source: String,
        action: String,
        appWasHidden: Bool,
        dashboardWasVisible: Bool,
        isInitialized: Bool
    ) -> String? {
        let payload: [String: Any] = [
            "source": source,
            "action": action,
            "appWasHidden": appWasHidden,
            "dashboardWasVisible": dashboardWasVisible,
            "isInitialized": isInitialized
        ]

        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }

        return json
    }

    private func setupExternalDashboardRevealObserver() {
        Log.info("[LaunchSurface] Registering external dashboard reveal observer", category: .app)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleExternalDashboardRevealNotification(_:)),
            name: Self.externalDashboardRevealNotification,
            object: nil
        )
    }

    private func setupCLIImageExportObserver() {
        Log.info("[CLIImageExport] Registering app-hosted export observer", category: .app)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleCLIImageExportNotification(_:)),
            name: Self.cliImageExportNotification,
            object: nil
        )
    }

    private func setupGhostAppLoggingObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTimelineDeeplinkDidOpen(_:)),
            name: .timelineDidOpen,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGhostAppDashboardDidClose(_:)),
            name: .dashboardDidClose,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGhostAppTimelineDidClose(_:)),
            name: .timelineDidClose,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGhostAppApplicationDidHide(_:)),
            name: NSApplication.didHideNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGhostAppApplicationDidUnhide(_:)),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGhostAppWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleGhostAppWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    @objc private func handleExternalDashboardRevealNotification(_ notification: Notification) {
        Task { @MainActor in
            Log.info("[LaunchSurface] Received external dashboard reveal notification state=\(launchSurfaceStateSnapshot())", category: .app)
            logGhostAppCheck("external dashboard reveal notification")
            requestDashboardReveal(source: "externalDashboardRevealNotification")
        }
    }

    @objc private func handleCLIImageExportNotification(_ notification: Notification) {
        guard let requestPath = CLIImageExportIPC.requestPath(from: notification) else {
            Log.warning("[CLIImageExport] Ignoring request without requestPath", category: .app)
            return
        }

        guard let notificationRequestID = CLIImageExportIPC.requestID(from: notification) else { return }

        Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.processCLIImageExportRequest(
                requestPath: requestPath,
                notificationRequestID: notificationRequestID
            )
        }
    }

    private func processCLIImageExportRequest(
        requestPath: String,
        notificationRequestID: String
    ) async {
        let requestURL = URL(fileURLWithPath: requestPath)
        let request: CLIImageExportRequest

        do {
            request = try await Task.detached(priority: .userInitiated) {
                try CLIImageExportIPC.loadRequest(from: requestURL, expectedRequestID: notificationRequestID)
            }.value
        } catch {
            Log.warning("[CLIImageExport] Ignoring invalid export request", category: .app)
            return
        }

        let coordinator = await MainActor.run { coordinatorWrapper?.coordinator }
        guard let coordinator else {
            await writeCLIImageExportResponse(
                CLIImageExportResponse(
                    requestID: request.requestID,
                    outputPath: request.outputPath,
                    byteCount: nil,
                    errorMessage: "Retrace.app is not ready to export images yet."
                )
            )
            return
        }

        do {
            let byteCount = try await coordinator.exportFrameImage(
                frameID: FrameID(value: request.frameID),
                source: request.source,
                outputPath: request.outputPath,
                overwrite: request.overwrite
            )

            await writeCLIImageExportResponse(
                CLIImageExportResponse(
                    requestID: request.requestID,
                    outputPath: request.outputPath,
                    byteCount: byteCount,
                    errorMessage: nil
                )
            )
        } catch {
            await writeCLIImageExportResponse(
                CLIImageExportResponse(
                    requestID: request.requestID,
                    outputPath: request.outputPath,
                    byteCount: nil,
                    errorMessage: error.localizedDescription
                )
            )
        }
    }

    private func writeCLIImageExportResponse(_ response: CLIImageExportResponse) async {
        do {
            _ = try await Task.detached { try CLIImageExportIPC.writeResponse(response) }.value
        } catch {
            Log.error(
                "[CLIImageExport] Failed to write response for request \(response.requestID): \(error)",
                category: .app
            )
        }
    }

    @objc private func handleGhostAppDashboardDidClose(_ notification: Notification) {
        Task { @MainActor in
            logGhostAppCheck("notification dashboardDidClose")
        }
    }

    @objc private func handleTimelineDeeplinkDidOpen(_ notification: Notification) {
        dashboardRevealScheduler.finishDeeplinkPresentation()
    }

    @objc private func handleGhostAppTimelineDidClose(_ notification: Notification) {
        dashboardRevealScheduler.finishDeeplinkPresentation()
        Task { @MainActor in
            logGhostAppCheck("notification timelineDidClose")
        }
    }

    @objc private func handleGhostAppApplicationDidHide(_ notification: Notification) {
        Task { @MainActor in
            logGhostAppCheck("notification applicationDidHide")
        }
    }

    @objc private func handleGhostAppApplicationDidUnhide(_ notification: Notification) {
        Task { @MainActor in
            logGhostAppCheck("notification applicationDidUnhide")
        }
    }

    @objc private func handleGhostAppWindowDidBecomeKey(_ notification: Notification) {
        Task { @MainActor in
            logGhostAppCheck(
                "notification windowDidBecomeKey window=\(ghostAppWindowDescription(notification.object as? NSWindow))"
            )
        }
    }

    @objc private func handleGhostAppWindowWillClose(_ notification: Notification) {
        Task { @MainActor in
            logGhostAppCheck(
                "notification windowWillClose window=\(ghostAppWindowDescription(notification.object as? NSWindow))"
            )
        }
    }

    @MainActor
    private func launchSurfaceStateSnapshot() -> String {
        let dashboard = DashboardWindowController.shared
        let window = dashboard.window
        let windowVisible = window?.isVisible ?? false
        let windowKey = window?.isKeyWindow ?? false
        let windowMini = window?.isMiniaturized ?? false
        let windowMain = window?.isMainWindow ?? false

        return "initialized=\(isInitialized) appHidden=\(NSApp.isHidden) appActive=\(NSApp.isActive) dashboardVisible=\(dashboard.isVisible) windowVisible=\(windowVisible) windowKey=\(windowKey) windowMain=\(windowMain) windowMini=\(windowMini)"
    }

    @MainActor
    private func ghostAppStateSnapshot() -> String {
        let menuBarSummary = menuBarManager?.ghostAppDebugSummary ?? MenuBarManager.shared?.ghostAppDebugSummary ?? "menuBarManager=nil"
        let visibleWindows = NSApp.windows.filter(\.isVisible).map { ghostAppWindowDescription($0) }
        return "initialized=\(isInitialized) appHidden=\(NSApp.isHidden) appActive=\(NSApp.isActive) terminationDecision=\(isTerminationDecisionInProgress) terminationFlush=\(isTerminationFlushInProgress) dashboardVisible=\(DashboardWindowController.shared.isVisible) timelineVisible=\(TimelineWindowController.shared.isVisible) pauseReminderVisible=\(PauseReminderWindowController.shared.isVisible) quickCommentVisible=\(StandaloneCommentComposerWindowController.shared.isVisible) quickCommentPending=\(StandaloneCommentComposerWindowController.shared.isPresentationPending) systemMonitorVisible=\(SystemMonitorWindowController.shared.isVisible) keyWindow=\(ghostAppWindowDescription(NSApp.keyWindow)) mainWindow=\(ghostAppWindowDescription(NSApp.mainWindow)) visibleWindows=\(visibleWindows) \(menuBarSummary)"
    }

    @MainActor
    private func ghostAppWindowDescription(_ window: NSWindow?) -> String {
        guard let window else { return "nil" }
        let title = window.title.isEmpty ? "<untitled>" : window.title
        return "\(type(of: window))(title=\(title),visible=\(window.isVisible),mini=\(window.isMiniaturized),key=\(window.isKeyWindow),main=\(window.isMainWindow),level=\(window.level.rawValue),alpha=\(String(format: "%.2f", window.alphaValue)))"
    }

    @MainActor
    private func logGhostAppCheck(_ event: String) {
        Log.info("[GhostAppCheck] \(event) state=\(ghostAppStateSnapshot())", category: .app)
    }

    @MainActor
    private func shouldRevealDashboardForActivation() -> Bool {
        guard !dashboardRevealScheduler.isPresentingDeeplink else { return false }
        guard isInitialized else { return false }
        guard !isTerminationDecisionInProgress else { return false }
        guard !isTerminationFlushInProgress else { return false }
        guard !TimelineWindowController.shared.isVisible else { return false }
        guard !StandaloneCommentComposerWindowController.shared.isVisible else { return false }
        guard !StandaloneCommentComposerWindowController.shared.isPresentationPending else { return false }
        guard !DashboardWindowController.shared.isVisible else { return false }
        guard !PauseReminderWindowController.shared.isVisible else { return false }

        let hasVisibleForegroundWindow = NSApp.windows.contains { window in
            window.level.rawValue == 0 && window.isVisible
        }
        return !hasVisibleForegroundWindow
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.isApplicationTerminating = true
        dashboardRevealScheduler.cancelPendingReveal()
        // Keep the single-instance lock until the process actually exits.
        // Releasing it here lets a fresh launch race against a half-dead instance
        // that still appears in NSWorkspace.runningApplications.

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in sleepWakeObservers {
            workspaceCenter.removeObserver(observer)
        }
        sleepWakeObservers.removeAll()
        powerSettingsApplyTask?.cancel()
        powerSettingsApplyTask = nil
        pendingPowerSettingsSnapshot = nil
        if let powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSourceRunLoopSource, .defaultMode)
            self.powerSourceRunLoopSource = nil
        }
        if let powerSettingsObserver {
            NotificationCenter.default.removeObserver(powerSettingsObserver)
            self.powerSettingsObserver = nil
        }
        if let lowPowerModeObserver {
            NotificationCenter.default.removeObserver(lowPowerModeObserver)
            self.lowPowerModeObserver = nil
        }
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        ProcessCPUMonitor.shared.stop()
        HotkeyManager.shared.shutdown()
    }
    // MARK: - URL Handling

    func application(_ application: NSApplication, open urls: [URL]) {
        Log.info("[AppDelegate] Received URLs: \(urls), isInitialized: \(isInitialized)", category: .app)
        for url in urls {
            // Cancel the automatic fallback synchronously, before hopping to a
            // Task or waiting for initialization. Explicit dashboard links still
            // open through their normal route below.
            if DeeplinkHandler.route(for: url) != nil {
                dashboardRevealScheduler.beginDeeplinkPresentation()
                pendingAutomaticDashboardRevealSource = nil
            }
            if isInitialized {
                Task { @MainActor in
                    self.handleDeeplink(url)
                }
            } else {
                // Queue the URL to be processed after initialization
                Log.info("[AppDelegate] Queuing deeplink for later: \(url)", category: .app)
                pendingDeeplinkURLs.append(url)
            }
        }
    }

    @MainActor
    private func handleDeeplink(_ url: URL) {
        guard let route = DeeplinkHandler.route(for: url) else {
            return
        }
        dashboardRevealScheduler.beginDeeplinkPresentation()
        pendingAutomaticDashboardRevealSource = nil

        switch route {
        case let .dashboard(dateRange):
            DashboardWindowController.shared.openDeeplink(dateRange: dateRange)
            dashboardRevealScheduler.finishDeeplinkPresentation()

        case let .timeline(state):
            Log.info("[AppDelegate] Opening timeline deeplink at timestamp: \(String(describing: state.timestamp)) frameID=\(state.frameID.map(String.init) ?? "nil")", category: .app)
            if let frameID = state.frameID {
                TimelineWindowController.shared.showAndNavigate(toFrameID: frameID, source: state.source, fallbackTimestamp: state.timestamp)
            } else if let timestamp = state.timestamp {
                TimelineWindowController.shared.showAndNavigate(to: timestamp)
            } else {
                TimelineWindowController.shared.show()
            }

        case let .search(state):
            Log.info("[AppDelegate] Opening search deeplink: query=\(state.queryText ?? "nil"), timestamp=\(String(describing: state.timestamp)), apps=\(state.appBundleIDs.joined(separator: ","))", category: .app)
            TimelineWindowController.shared.showSearch(
                state: state,
                source: "AppDelegate.openURLs"
            )
        }
        // An already-open timeline does not emit another didOpen notification.
        if TimelineWindowController.shared.isVisible {
            dashboardRevealScheduler.finishDeeplinkPresentation()
        }
    }

    /// Process a dev deeplink URL from environment for local interactive testing.
    /// Example:
    /// RETRACE_DEV_DEEPLINK_URL='retrace://search?q=test&app=com.google.Chrome&t=1704067200000' swift run Retrace
    @MainActor
    private func processDevDeeplinkFromEnvironment() -> Bool {
        guard let rawValue = ProcessInfo.processInfo.environment[Self.devDeeplinkEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty else {
            return false
        }

        guard let url = URL(string: rawValue) else {
            Log.warning("[AppDelegate] Ignoring invalid \(Self.devDeeplinkEnvKey): \(rawValue)", category: .app)
            return false
        }

        Log.info("[AppDelegate] Processing dev deeplink from env: \(url)", category: .app)
        handleDeeplink(url)
        return true
    }

    // MARK: - Permissions

    private func requestPermissions() {
        // Request screen recording permission
        // This will show a system dialog on first run
        CGRequestScreenCaptureAccess()

        // Request accessibility permission
        let options: NSDictionary = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ]
        AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Appearance

    private func configureAppearance() {
        // Force dark mode - the app UI is designed for dark theme
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }
}

private enum QuitConfirmationAction {
    case quit
    case runInBackground
    case cancel
}

private struct QuitConfirmationResult {
    let action: QuitConfirmationAction
}

private struct StartupRecoveryKeyRestoreView: View {
    let onRestoreSuccess: () -> Void
    let onQuit: () -> Void

    @State private var recoveryPhraseText = ""
    @State private var isRestoring = false
    @State private var recoveryError: String?
    @State private var storagePolicy: MasterKeyStoragePolicy = .iCloudKeychain

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore Key")
                .font(.title2.weight(.semibold))

            Text("Paste the 22-word master recovery phrase or load the exported `.txt` file. Older encrypted libraries can also restore from the legacy 24-word database recovery key.")
                .font(.body)
                .foregroundStyle(.secondary)

            Text("The restored key will use iCloud Keychain synchronization.")
                .font(.body)

            TextEditor(text: $recoveryPhraseText)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.15))
                )
                .frame(minHeight: 180)

            if let recoveryError {
                Text(recoveryError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Load TXT") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.plainText]
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        Task { @MainActor in
                            do {
                                recoveryPhraseText = try await Task.detached(priority: .userInitiated) {
                                    try MasterKeyManager.readRecoveryDocument(at: url)
                                }.value
                            } catch { recoveryError = error.localizedDescription }
                        }
                    }
                }

                Spacer()

                Button("Quit") {
                    onQuit()
                }

                Button("Restore Key") {
                    restoreKey()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isRestoring)
            }
        }
        .padding(24)
        .frame(width: 620, height: 420)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private func restoreKey() {
        guard !isRestoring else { return }
        isRestoring = true
        let text = recoveryPhraseText
        let policy = storagePolicy
        Task { @MainActor in
            defer { isRestoring = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    guard DatabaseManager.databaseFileEncryptionState(at: AppPaths.databasePath).isEncrypted else {
                        throw DatabaseError.connectionFailed(
                            underlying: "Key restore is only available for an encrypted database."
                        )
                    }

                    if let masterPhrase = try? MasterKeyManager.recoveryPhrase(fromRecoveryText: text) {
                        let masterKeyData = try MasterKeyManager.keyData(fromRecoveryPhrase: masterPhrase)
                        let databaseKeyData = MasterKeyManager.derivedKeyData(
                            from: masterKeyData,
                            purpose: .databaseEncryption
                        )
                        try DatabaseManager.verifyDatabaseAccess(
                            at: AppPaths.databasePath,
                            keyData: databaseKeyData
                        )
                        _ = try MasterKeyManager.restoreMasterKey(
                            fromRecoveryPhrase: masterPhrase,
                            defaults: UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard,
                            storagePolicy: policy
                        )
                        return
                    }

                    let phrase = try DatabaseRecoveryPhrase.parse(text)
                    try DatabaseManager.verifyDatabaseAccess(
                        at: AppPaths.databasePath,
                        keyData: phrase.derivedKeyData
                    )
                    try DatabaseManager.restoreLegacyDatabaseKey(phrase.derivedKeyData)
                }.value
                recoveryError = nil
                onRestoreSuccess()
            } catch {
                recoveryError = error.localizedDescription
            }
        }
    }
}


// MARK: - URL Handling

extension RetraceApp {
    /// Handle URL scheme: retrace://
    func onOpenURL(_ url: URL) {
        Log.info("[RetraceApp] Handling URL: \(url)", category: .app)
        // URL handling is done in ContentView via .onOpenURL
    }
}
