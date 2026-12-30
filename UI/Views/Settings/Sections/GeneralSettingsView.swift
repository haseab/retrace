import SwiftUI
import Shared
import AppKit
import App
import Database
import Carbon.HIToolbox
import ScreenCaptureKit
import SQLCipher
import ServiceManagement
import Darwin
import Carbon
import UniformTypeIdentifiers

extension SettingsView {
    var languageCard: some View {
        LanguageSettingsCard(record: recordLanguageAction)
    }

    func recordLanguageAction(_ action: String, _ outcome: String) {
        UIMetricsRecorder.recordDictionary(coordinator: coordinatorWrapper.coordinator, type: .interfaceLanguage,
            payload: ["action": action, "outcome": outcome])
    }

    var generalSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            updatesCard
            languageCard
            keyboardShortcutsCard
            startupCard
            appearanceCard
        }
    }

    // MARK: - General Cards (extracted for search)

    @ViewBuilder
    var keyboardShortcutsCard: some View {
        ModernSettingsCard(title: L10n(.uiKeyboardShortcutsGlobal), icon: "command") {
            VStack(spacing: 12) {
                settingsShortcutRecorderRow(
                    label: L10n(.uiOpenTimeline),
                    kind: .timeline,
                    shortcut: $timelineShortcut,
                    isRecording: $isRecordingTimelineShortcut,
                    otherShortcuts: [dashboardShortcut, recordingShortcut, systemMonitorShortcut, commentShortcut]
                )

                Divider()
                    .background(Color.retraceBorder)

                settingsShortcutRecorderRow(
                    label: L10n(.uiOpenDashboard),
                    kind: .dashboard,
                    shortcut: $dashboardShortcut,
                    isRecording: $isRecordingDashboardShortcut,
                    otherShortcuts: [timelineShortcut, recordingShortcut, systemMonitorShortcut, commentShortcut]
                )

                Divider()
                    .background(Color.retraceBorder)

                settingsShortcutRecorderRow(
                    label: L10n(.uiToggleRecording),
                    kind: .recording,
                    shortcut: $recordingShortcut,
                    isRecording: $isRecordingRecordingShortcut,
                    otherShortcuts: [timelineShortcut, dashboardShortcut, systemMonitorShortcut, commentShortcut]
                )

                Divider()
                    .background(Color.retraceBorder)

                settingsShortcutRecorderRow(
                    label: L10n(.uiSystemMonitor),
                    kind: .systemMonitor,
                    shortcut: $systemMonitorShortcut,
                    isRecording: $isRecordingSystemMonitorShortcut,
                    otherShortcuts: [timelineShortcut, dashboardShortcut, recordingShortcut, commentShortcut]
                )

                Divider()
                    .background(Color.retraceBorder)

                settingsShortcutRecorderRow(
                    label: L10n(.uiQuickComment),
                    kind: .comment,
                    shortcut: $commentShortcut,
                    isRecording: $isRecordingCommentShortcut,
                    otherShortcuts: [timelineShortcut, dashboardShortcut, recordingShortcut, systemMonitorShortcut]
                )

                if let error = shortcutError {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.retraceTiny)
                            .foregroundColor(.retraceWarning)
                        Text(error)
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceWarning)
                    }
                    .padding(.top, 4)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // Cancel recording if user clicks outside
            if isRecordingTimelineShortcut || isRecordingDashboardShortcut || isRecordingRecordingShortcut || isRecordingSystemMonitorShortcut || isRecordingCommentShortcut {
                isRecordingTimelineShortcut = false
                isRecordingDashboardShortcut = false
                isRecordingRecordingShortcut = false
                isRecordingSystemMonitorShortcut = false
                isRecordingCommentShortcut = false
                recordingTimeoutTask?.cancel()
            }
        }
        .task {
            // Load saved shortcuts on appear
            await loadSavedShortcuts()
        }
    }

    @ViewBuilder
    var updatesCard: some View {
        ModernSettingsCard(title: L10n(.uiUpdates), icon: "arrow.down.circle") {
            // Current version display
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n(.uiCurrentVersion))
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)
                    Group {
                        if let url = BuildInfo.commitURL {
                            Text(BuildInfo.fullVersion)
                                .onTapGesture { NSWorkspace.shared.open(url) }
                                .onHover { hovering in
                                    if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                                }
                        } else {
                            Text(BuildInfo.fullVersion)
                        }
                    }
                    .font(.retraceCalloutMedium)
                    .foregroundColor(.retracePrimary)
                    if BuildInfo.isDevBuild && BuildInfo.buildDate != "unknown" {
                        Text(L10n(.uiBuilt0, "\(BuildInfo.buildDate)"))
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary.opacity(0.7))
                    }
                }
                Spacer()
            }

            Divider()
                .padding(.vertical, 4)

            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n(.uiCheckForUpdates))
                        .font(.retraceCalloutMedium)
                        .foregroundColor(.retracePrimary)

                    if let lastCheck = UpdaterManager.shared.lastUpdateCheckDate {
                        Text(L10n(.uiDisplayLastChecked, String(describing: lastCheck.formatted(date: .abbreviated, time: .shortened))))
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                    } else {
                        Text(L10n(.uiAutomaticallyChecksForUpdates))
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                    }
                }

                Spacer()

                ModernButton(
                    title: UpdaterManager.shared.isCheckingForUpdates ? "Checking..." : "Check Now",
                    icon: "arrow.clockwise",
                    style: .secondary
                ) {
                    UpdaterManager.shared.checkForUpdates()
                }
                .disabled(UpdaterManager.shared.isCheckingForUpdates || !UpdaterManager.shared.canCheckForUpdates)
            }

            ModernToggleRow(
                title: L10n(.uiAutomaticallyCheckForUpdates),
                subtitle: L10n(.uiCheckForNewUpdatesInTheBackground),
                isOn: $updaterManager.automaticUpdateChecksEnabled
            )

            ModernToggleRow(
                title: L10n(.uiAutomaticallyDownloadAndInstallUpdates),
                subtitle: L10n(.uiDownloadAndInstallUpdatesInTheBackground),
                isOn: $updaterManager.automaticallyDownloadsUpdatesEnabled
            )
        }
    }

    @ViewBuilder
    var startupCard: some View {
        ModernSettingsCard(title: L10n(.uiStartup), icon: "power") {
            ModernToggleRow(
                title: L10n(.uiLaunchAtLogin),
                subtitle: L10n(.uiStartRetraceAutomaticallyWhenYouLogIn),
                isOn: $launchAtLogin
            )
            .onChange(of: launchAtLogin) { newValue in
                setLaunchAtLogin(enabled: newValue)
            }

            ModernToggleRow(
                title: L10n(.uiShowDockIcon),
                subtitle: L10n(.uiShowRetraceInTheDockAndApp),
                isOn: $showDockIcon
            )
            .onChange(of: showDockIcon) { newValue in
                setDockIconVisibility(visible: newValue)
            }

            ModernToggleRow(
                title: L10n(.uiShowMenuBarIcon),
                subtitle: L10n(.uiQuickAccessFromYourMenuBar),
                isOn: $showMenuBarIcon
            )
            .onChange(of: showMenuBarIcon) { newValue in
                setMenuBarIconVisibility(visible: newValue)
            }
        }
    }

    @ViewBuilder
    var appearanceCard: some View {
        ModernSettingsCard(title: L10n(.uiAppearance), icon: "paintbrush") {
            VStack(alignment: .leading, spacing: 24) {
                // Font Style Section
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L10n(.uiFontStyle))
                                .font(.retraceCalloutMedium)
                                .foregroundColor(.retracePrimary)

                            Text(L10n(.uiChooseYourPreferredFontStyle))
                                .font(.retraceCaption2)
                                .foregroundColor(.retraceSecondary)
                        }

                        Spacer()

                        // Reset to default button
                        if fontStyle != SettingsDefaults.fontStyle {
                            Button(action: {
                                fontStyle = SettingsDefaults.fontStyle
                                RetraceFont.currentStyle = SettingsDefaults.fontStyle
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: 10))
                                    Text(L10n(.uiResetToDefault))
                                        .font(.retraceCaption2)
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    FontStylePicker(selection: $fontStyle)
                        .onChange(of: fontStyle) { newStyle in
                            RetraceFont.currentStyle = newStyle
                        }
                }

                Divider()
                    .background(Color.retraceBorder)

                // Tier Theme Section
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L10n(.uiAccentColor))
                                .font(.retraceCalloutMedium)
                                .foregroundColor(.retracePrimary)

                            Text(L10n(.uiChooseYourPreferredColorTheme))
                                .font(.retraceCaption2)
                                .foregroundColor(.retraceSecondary)
                        }

                        Spacer()

                        // Reset to default button
                        if colorThemePreference != SettingsDefaults.colorTheme {
                            Button(action: {
                                colorThemePreference = SettingsDefaults.colorTheme
                                MilestoneCelebrationManager.setColorThemePreference(.blue)
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: 10))
                                    Text(L10n(.uiResetToDefault))
                                        .font(.retraceCaption2)
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    ColorThemePicker(
                        selection: Binding(
                            get: {
                                MilestoneCelebrationManager.ColorTheme(rawValue: colorThemePreference) ?? .blue
                            },
                            set: { newValue in
                                colorThemePreference = newValue.rawValue
                                MilestoneCelebrationManager.setColorThemePreference(newValue)
                            }
                        )
                    )
                }

                ModernToggleRow(
                    title: L10n(.uiTimelineColoredButtonBorders),
                    subtitle: L10n(.uiShowAccentColoredBordersOnTimelineControl),
                    isOn: $timelineColoredBorders
                )

                Divider()
                    .background(Color.retraceBorder)

                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(L10n(.uiDashboardAppUsageLayout))
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                        Spacer()
                        Text(dashboardAppUsageViewModeSelection.displayName)
                            .font(.retraceCalloutBold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.retraceAccent.opacity(0.3))
                            .cornerRadius(8)
                    }

                    ModernSegmentedPicker(
                        selection: dashboardAppUsageViewModeBinding,
                        options: DashboardAppUsageViewModeSetting.allCases
                    ) { option in
                        Text(option.shortLabel)
                    }

                    HStack {
                        Text(L10n(.uiChooseHowAppUsageAppearsInDashboard))
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary.opacity(0.7))

                        Spacer()

                        if dashboardAppUsageViewMode != SettingsDefaults.dashboardAppUsageViewMode {
                            Button(action: {
                                dashboardAppUsageViewMode = SettingsDefaults.dashboardAppUsageViewMode
                                DashboardViewModel.recordDeveloperSettingToggle(
                                    coordinator: coordinatorWrapper.coordinator,
                                    source: "settings.appearance",
                                    settingKey: "dashboardAppUsageViewMode",
                                    isEnabled: false
                                )
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: 10))
                                    Text(L10n(.uiResetToDefault))
                                        .font(.retraceCaption2)
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()
                    .background(Color.retraceBorder)

                // Scrubbing Animation Section
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(L10n(.uiScrubbingAnimation))
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                        Spacer()
                        Text(scrubbingAnimationDisplayText)
                            .font(.retraceCalloutBold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.retraceAccent.opacity(0.3))
                            .cornerRadius(8)
                    }

                    ModernSlider(value: $scrubbingAnimationDuration, range: 0...0.20, step: 0.01)
                        .onChange(of: scrubbingAnimationDuration) { _ in
                            showScrubbingAnimationUpdateFeedback()
                        }

                    HStack {
                        Text(scrubbingAnimationDescriptionText)
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary.opacity(0.7))

                        Spacer()

                        if scrubbingAnimationDuration != SettingsDefaults.scrubbingAnimationDuration {
                            Button(action: {
                                scrubbingAnimationDuration = SettingsDefaults.scrubbingAnimationDuration
                                showScrubbingAnimationUpdateFeedback()
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: 10))
                                    Text(L10n(.uiResetToDefault))
                                        .font(.retraceCaption2)
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                }

                Divider()
                    .background(Color.retraceBorder)

                // Scroll Sensitivity Section
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(L10n(.uiScrollSensitivity))
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                        Spacer()
                        Text(scrollSensitivityDisplayText)
                            .font(.retraceCalloutBold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.retraceAccent.opacity(0.3))
                            .cornerRadius(8)
                    }

                    ModernSlider(value: $scrollSensitivity, range: 0.1...1.0, step: 0.05)

                    HStack {
                        Text(scrollSensitivityDescriptionText)
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary.opacity(0.7))

                        Spacer()

                        if scrollSensitivity != SettingsDefaults.scrollSensitivity {
                            Button(action: {
                                scrollSensitivity = SettingsDefaults.scrollSensitivity
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: 10))
                                    Text(L10n(.uiResetToDefault))
                                        .font(.retraceCaption2)
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()
                    .background(Color.retraceBorder)

                // Scroll Orientation Section
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(L10n(.uiTimelineScrollOrientation))
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                        Spacer()
                        Text(timelineScrollOrientation.displayName)
                            .font(.retraceCalloutBold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.retraceAccent.opacity(0.3))
                            .cornerRadius(8)
                    }

                    ModernSegmentedPicker(
                        selection: $timelineScrollOrientation,
                        options: TimelineScrollOrientation.allCases
                    ) { option in
                        Text(option.shortLabel)
                    }

                    HStack {
                        Text(timelineScrollOrientation.description)
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary.opacity(0.7))

                        Spacer()

                        if timelineScrollOrientation != SettingsDefaults.timelineScrollOrientation {
                            Button(action: {
                                timelineScrollOrientation = SettingsDefaults.timelineScrollOrientation
                            }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .font(.system(size: 10))
                                    Text(L10n(.uiResetToDefault))
                                        .font(.retraceCaption2)
                                }
                                .foregroundColor(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .id(Self.timelineScrollOrientationAnchorID)
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(
                            shellViewModel.isTimelineScrollOrientationHighlighted
                                ? Color.retraceAccent.opacity(0.15)
                                : Color.clear
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(
                            Color.retraceAccent.opacity(shellViewModel.isTimelineScrollOrientationHighlighted ? 0.94 : 0),
                            lineWidth: shellViewModel.isTimelineScrollOrientationHighlighted ? 2.8 : 0
                        )
                        .shadow(
                            color: Color.retraceAccent.opacity(shellViewModel.isTimelineScrollOrientationHighlighted ? 0.55 : 0),
                            radius: 12
                        )
                )
                .animation(.easeInOut(duration: 0.2), value: shellViewModel.isTimelineScrollOrientationHighlighted)
            }
        }
    }

    // MARK: - Shortcut Recorder Row

    func settingsShortcutRecorderRow(
        label: String,
        kind: ManagedShortcutKind,
        shortcut: Binding<SettingsShortcutKey>,
        isRecording: Binding<Bool>,
        otherShortcuts: [SettingsShortcutKey]
    ) -> some View {
        let defaultShortcut = Self.defaultShortcut(for: kind)
        let isUsingDefaultShortcut = Self.usesDefaultShortcut(shortcut.wrappedValue, for: kind)
        let canClearShortcut = Self.canClearShortcut(shortcut.wrappedValue)

        return HStack {
            Text(label)
                .font(.retraceCaptionMedium)
                .foregroundColor(.retracePrimary)

            Spacer()

            // Shortcut display/recorder button
            Button(action: {
                // Cancel any other recording first
                isRecordingTimelineShortcut = false
                isRecordingDashboardShortcut = false
                isRecordingRecordingShortcut = false
                isRecordingSystemMonitorShortcut = false
                isRecordingCommentShortcut = false
                shortcutError = nil
                recordingTimeoutTask?.cancel()

                // Then start this one
                isRecording.wrappedValue = true

                // Start 10 second timeout
                recordingTimeoutTask = Task {
                    try? await Task.sleep(for: .nanoseconds(Int64(10_000_000_000)), clock: .continuous)
                    if !Task.isCancelled {
                        await MainActor.run {
                            isRecording.wrappedValue = false
                        }
                    }
                }
            }) {
                Group {
                    if isRecording.wrappedValue {
                        Text(L10n(.uiPressKeys))
                            .font(.retraceCaption2)
                            .foregroundColor(.white)
                            .frame(minWidth: 100, minHeight: 24)
                    } else if shortcut.wrappedValue.isEmpty {
                        Text(L10n(.uiNone))
                            .font(.retraceCaption2)
                            .foregroundColor(.white.opacity(0.5))
                            .frame(minWidth: 60, minHeight: 24)
                    } else {
                        HStack(spacing: 4) {
                            ForEach(shortcut.wrappedValue.modifierSymbols, id: \.self) { symbol in
                                Text(symbol)
                                    .font(.retraceCaptionMedium)
                                    .foregroundColor(.white.opacity(0.9))
                                    .frame(width: 22, height: 22)
                                    .background(Color.white.opacity(0.1))
                                    .cornerRadius(4)
                            }

                            if !shortcut.wrappedValue.modifierSymbols.isEmpty {
                                Text("+")
                                    .font(.retraceCaption2)
                                    .foregroundColor(.white.opacity(0.7))
                            }

                            Text(shortcut.wrappedValue.key)
                                .font(.retraceCaption2Bold)
                                .foregroundColor(.white)
                                .frame(minWidth: 28, minHeight: 22)
                                .padding(.horizontal, 6)
                                .background(Color.white.opacity(0.1))
                                .cornerRadius(4)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isRecording.wrappedValue ? Color.white.opacity(0.1) : Color.white.opacity(0.05))
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isRecording.wrappedValue ? Color.white : Color.white.opacity(0.2), lineWidth: isRecording.wrappedValue ? 1.5 : 1)
                )
            }
            .buttonStyle(.plain)
            .background(
                SettingsShortcutCaptureField(
                    isRecording: isRecording,
                    capturedShortcut: shortcut,
                    otherShortcuts: otherShortcuts,
                    onDuplicateAttempt: {
                        shortcutError = "This shortcut is already in use"
                    },
                    onShortcutCaptured: {
                        persistShortcutChange(kind)
                    }
                )
                .frame(width: 0, height: 0)
            )

            if !isRecording.wrappedValue {
                HStack(spacing: 6) {
                    shortcutControlButton(
                        systemName: "arrow.counterclockwise",
                        isEnabled: !isUsingDefaultShortcut,
                        helpText: isUsingDefaultShortcut ? "Already using default shortcut" : "Reset to default shortcut"
                    ) {
                        shortcut.wrappedValue = defaultShortcut
                        persistShortcutChange(kind)
                    }

                    shortcutControlButton(
                        systemName: "xmark",
                        isEnabled: canClearShortcut,
                        helpText: canClearShortcut ? "Clear shortcut" : "Shortcut is already cleared"
                    ) {
                        shortcut.wrappedValue = .empty
                        persistShortcutChange(kind)
                    }
                }
            }
        }
    }

    @ViewBuilder
    func shortcutControlButton(
        systemName: String,
        isEnabled: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white.opacity(isEnabled ? 0.5 : 0.22))
                .frame(width: 18, height: 18)
                .background(Color.white.opacity(isEnabled ? 0.1 : 0.04))
                .cornerRadius(4)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(helpText)
        .accessibilityLabel(helpText)
    }

    func loadSavedShortcuts() async {
        let timeline = await onboardingManager.timelineShortcut
        let dashboard = await onboardingManager.dashboardShortcut
        let recording = await onboardingManager.recordingShortcut
        let systemMonitor = await onboardingManager.systemMonitorShortcut
        let comment = await onboardingManager.commentShortcut

        let timelineValue = SettingsShortcutKey(from: timeline)
        let dashboardValue = SettingsShortcutKey(from: dashboard)
        let recordingValue = SettingsShortcutKey(from: recording)
        let systemMonitorValue = SettingsShortcutKey(from: systemMonitor)
        let commentValue = SettingsShortcutKey(from: comment)

        timelineShortcut = timelineValue
        dashboardShortcut = dashboardValue
        recordingShortcut = recordingValue
        systemMonitorShortcut = systemMonitorValue
        commentShortcut = commentValue
    }

    func saveShortcut(_ kind: ManagedShortcutKind) async {
        switch kind {
        case .timeline:
            await onboardingManager.setTimelineShortcut(timelineShortcut.toConfig)
        case .dashboard:
            await onboardingManager.setDashboardShortcut(dashboardShortcut.toConfig)
        case .recording:
            await onboardingManager.setRecordingShortcut(recordingShortcut.toConfig)
        case .systemMonitor:
            await onboardingManager.setSystemMonitorShortcut(systemMonitorShortcut.toConfig)
        case .comment:
            await onboardingManager.setCommentShortcut(commentShortcut.toConfig)
        }

        recordShortcutDefaultStateMetric(for: kind)
        MenuBarManager.shared?.reloadShortcuts()
    }

    func saveAllShortcuts() async {
        await onboardingManager.setTimelineShortcut(timelineShortcut.toConfig)
        await onboardingManager.setDashboardShortcut(dashboardShortcut.toConfig)
        await onboardingManager.setRecordingShortcut(recordingShortcut.toConfig)
        await onboardingManager.setSystemMonitorShortcut(systemMonitorShortcut.toConfig)
        await onboardingManager.setCommentShortcut(commentShortcut.toConfig)
        MenuBarManager.shared?.reloadShortcuts()
    }

    // MARK: - Capture Settings
}
