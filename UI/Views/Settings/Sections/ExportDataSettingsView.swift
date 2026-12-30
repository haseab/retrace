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
    var exportDataSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            comingSoonCard
        }
    }

    // MARK: - Export & Data Cards (extracted for search)

    @ViewBuilder
    var comingSoonCard: some View {
        ModernSettingsCard(title: L10n(.uiComingSoon), icon: "clock") {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n(.uiTheseSettingsWillBeProvidedInThe))
                    .font(.retraceCalloutMedium)
                    .foregroundColor(.retracePrimary)

                Text(L10n(.uiMajorExportingAndImportingFlexibility))
                    .font(.retraceCaption)
                    .foregroundColor(.retraceSecondary.opacity(0.7))
            }
        }
    }

    // MARK: - Privacy Settings
}
