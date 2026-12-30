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
    var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            semanticSearchCard
            multiMonitorRecordingCard
            cacheCard
            timelineCard
            developerCard
            dangerZoneCard
        }
    }

    // MARK: - Advanced Cards (extracted for search)

    @ViewBuilder
    var semanticSearchCard: some View {
        SemanticSearchSettingsCard(coordinator: coordinatorWrapper.coordinator)
    }

    var multiMonitorRecordingCard: some View {
        ModernSettingsCard(title: L10n(.uiMultiMonitorRecording), icon: "display.2") {
            ModernToggleRow(
                title: L10n(.uiRecordMultipleMonitorsSimultaneously),
                subtitle: L10n(.uiCaptureEveryConnectedMonitorAtTheSame),
                isOn: $recordAllDisplays
            )
            .onChange(of: recordAllDisplays) { enabled in
                updateRecordAllDisplaysSetting(enabled: enabled)
            }
        }
    }

    @ViewBuilder
    var cacheCard: some View {
        // Placeholder for commented-out Database/Encoding cards
        // TODO: Add Database settings later
//            ModernSettingsCard(title: "Database", icon: "cylinder") {
//                HStack(spacing: 12) {
//                    ModernButton(title: "Vacuum Database", icon: "arrow.triangle.2.circlepath", style: .secondary) {}
//                    ModernButton(title: "Rebuild FTS Index", icon: "magnifyingglass", style: .secondary) {}
//                }
//            }

            // TODO: Add Encoding settings later
//            ModernSettingsCard(title: "Encoding", icon: "cpu") {
//                ModernToggleRow(
//                    title: "Hardware Acceleration",
//                    subtitle: "Use VideoToolbox for faster encoding",
//                    isOn: .constant(true)
//                )
//
//                VStack(alignment: .leading, spacing: 12) {
//                    Text("Encoder Preset")
//                        .font(.retraceCalloutMedium)
//                        .foregroundColor(.retracePrimary)
//
//                    ModernSegmentedPicker(
//                        selection: .constant("balanced"),
//                        options: ["fast", "balanced", "quality"]
//                    ) { option in
//                        Text(option.capitalized)
//                    }
//                }
//            }

        ModernSettingsCard(title: L10n(.uiCache), icon: "externaldrive") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n(.uiClearAppNameCache))
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)

                        Text(L10n(.uiRefreshCachedAppNamesIfTheyAppear))
                            .font(.retraceCaption2)
                            .foregroundColor(.retraceSecondary)
                    }

                    Spacer()

                    ModernButton(title: L10n(.uiClearCache), icon: "arrow.clockwise", style: .secondary) {
                        clearAppNameCache()
                    }
                }

            }
        }
    }

    @ViewBuilder
    var timelineCard: some View {
        ModernSettingsCard(title: L10n(.uiTimeline), icon: "play.rectangle") {
            ModernToggleRow(
                title: L10n(.uiShowVideoControls),
                subtitle: L10n(.uiDisplayPlayPauseButtonInTheTimeline),
                isOn: $showVideoControls
            )
        }
    }

    @ViewBuilder
    var developerCard: some View {
        ModernSettingsCard(title: L10n(.uiDeveloper), icon: "hammer") {
            // Build info section
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n(.uiBuildInfo))
                    .font(.retraceCaption2Medium)
                    .foregroundColor(.retraceSecondary)

                buildInfoRow(label: L10n(.uiVersion), value: BuildInfo.fullVersion)
                buildInfoRow(label: L10n(.uiBuildType), value: AdvancedSettingsViewModel.buildTypeText(isDevBuild: BuildInfo.isDevBuild))
                if AdvancedSettingsViewModel.shouldShowForkRow(isDevBuild: BuildInfo.isDevBuild, forkName: BuildInfo.forkName) {
                    buildInfoRow(label: L10n(.uiFork), value: BuildInfo.forkName)
                }
                buildInfoRow(label: L10n(.uiGitCommit), value: BuildInfo.gitCommit, fullValue: BuildInfo.gitCommitFull, url: BuildInfo.commitURL)
                buildInfoRow(label: L10n(.uiBranch), value: BuildInfo.gitBranch)
                buildInfoRow(label: L10n(.uiBuildDate), value: BuildInfo.buildDate)
                buildInfoRow(label: L10n(.uiConfig), value: BuildInfo.buildConfig)
            }

            Divider()
                .padding(.vertical, 8)

            ModernToggleRow(
                title: L10n(.uiShowFrameCardInUI),
                subtitle: L10n(.uiDisplayTheDebugFrameCardWithFrame),
                isOn: $showFrameIDs
            )

            ModernToggleRow(
                title: L10n(.uiEnableFrameIDSearch),
                subtitle: L10n(.uiAllowJumpingToFramesByIDIn),
                isOn: $enableFrameIDSearch
            )

            Divider()
                .padding(.vertical, 8)

            VStack(alignment: .leading, spacing: 12) {
                Text(L10n(.uiTerminal))
                    .font(.retraceCaption2Medium)
                    .foregroundColor(.retraceSecondary)

                ModernToggleRow(
                    title: L10n(.uiShowCLIInstallationControls),
                    subtitle: L10n(.uiInstallOrRepairTheTerminalCommandBelow),
                    isOn: $enableRetraceCLI
                )
                .onChange(of: enableRetraceCLI) { enabled in
                    handleRetraceCLIToggleChanged(enabled)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(retraceCLIStatusColor)
                            .frame(width: 8, height: 8)

                        Text(retraceCLIStatusTitle)
                            .font(.retraceCalloutMedium)
                            .foregroundColor(.retracePrimary)
                    }

                    Text(retraceCLIStatus.detail)
                        .font(.retraceCaption2)
                        .foregroundColor(.retraceSecondary)

                    buildInfoRow(label: "Command", value: retraceCLIStatus.launcherPath)
                    buildInfoRow(label: L10n(.uiBundledCLI), value: retraceCLIStatus.bundledCLIExecutablePath)
                }

                HStack(spacing: 10) {
                    ModernButton(
                        title: isPerformingRetraceCLILauncherOperation ? "Installing..." : "Install",
                        icon: "terminal",
                        style: .secondary
                    ) {
                        installRetraceCLILauncher()
                    }
                    .disabled(!canInstallRetraceCLI)

                    ModernButton(
                        title: isPerformingRetraceCLILauncherOperation ? "Repairing..." : "Repair",
                        icon: "wrench.and.screwdriver",
                        style: .secondary
                    ) {
                        repairRetraceCLILauncher()
                    }
                    .disabled(!canRepairRetraceCLI)

                    ModernButton(
                        title: isPerformingRetraceCLILauncherOperation ? "Removing..." : "Remove",
                        icon: "trash",
                        style: .secondary
                    ) {
                        removeRetraceCLILauncher()
                    }
                    .disabled(!canRemoveRetraceCLI)
                }

                Text(L10n(.uiAfterInstallationRun0HelpInTerminal, "\(CLILauncherManager.defaultCommandName)", "\(CLILauncherManager.defaultSupportedAppBundlePath)"))
                    .font(.retraceCaption2)
                    .foregroundColor(.retraceSecondary.opacity(0.75))
            }

            // Temporarily disabled while overlay diffing behavior is under investigation.

            ModernButton(title: L10n(.uiShowDatabaseSchema), icon: "doc.text", style: .secondary) {
                loadDatabaseSchema()
                showingDatabaseSchema = true
            }
            .sheet(isPresented: $showingDatabaseSchema) {
                DatabaseSchemaView(schemaText: databaseSchemaText, isPresented: $showingDatabaseSchema)
            }

            if BuildInfo.isDevBuild {
                Divider()
                    .padding(.vertical, 8)

                ModernButton(title: L10n(.uiResetMasterKey), icon: "key.horizontal", style: .danger) {
                    resetMasterKeyForDebug()
                }
            }
        }
        .task {
            refreshRetraceCLIStatus()
        }
    }

    @ViewBuilder
    func buildInfoRow(label: String, value: String, fullValue: String? = nil, url: URL? = nil) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.retraceCaption2)
                .foregroundColor(.retraceSecondary)
                .frame(width: 80, alignment: .trailing)
            if let url {
                Text(value)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.blue.opacity(0.8))
                    .textSelection(.enabled)
                    .help(fullValue ?? value)
                    .onTapGesture { NSWorkspace.shared.open(url) }
                    .onHover { hovering in
                        if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                    }
            } else {
                Text(value)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.retracePrimary)
                    .textSelection(.enabled)
                    .help(fullValue ?? value)
            }
        }
    }

    @ViewBuilder
    var dangerZoneCard: some View {
        ModernSettingsCard(title: L10n(.uiDangerZone), icon: "exclamationmark.triangle", dangerous: true) {
            HStack(spacing: 12) {
                ModernButton(title: L10n(.uiResetAllSettings), icon: "arrow.counterclockwise", style: .danger) {
                    showingResetConfirmation = true
                }
                ModernButton(title: L10n(.uiDeleteAllData), icon: "trash", style: .danger) {
                    showingDeleteConfirmation = true
                }
            }
        }
        .alert(L10n(.uiResetAllSettings2), isPresented: $showingResetConfirmation) {
            Button(L10n(.uiCancel), role: .cancel) {}
            Button(L10n(.uiReset), role: .destructive) {
                resetAllSettings()
            }
        } message: {
            Text(L10n(.uiThisWillResetAllSettingsToTheir))
        }
        .alert(L10n(.uiDeleteAllData2), isPresented: $showingDeleteConfirmation) {
            Button(L10n(.uiCancel), role: .cancel) {}
            Button(L10n(.uiDelete), role: .destructive) {
                deleteAllData()
            }
        } message: {
            Text(L10n(.uiThisWillPermanentlyDeleteAllYourRecordings))
        }
    }

    // MARK: - Settings Search Card Resolution
}
