import SwiftUI
import Shared

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case capture = "Capture"
    case storage = "Data"
    case privacy = "Privacy"
    case power = "Power"
    case tags = "Tags"
    case advanced = "Advanced"

    public var id: String { rawValue }

    var displayName: String {
        switch self {
        case .general: return L10n(.uiGeneral)
        case .capture: return L10n(.uiCapture)
        case .storage: return L10n(.uiData)
        case .privacy: return L10n(.uiPrivacy)
        case .power: return L10n(.uiPower)
        case .tags: return L10n(.uiTags)
        case .advanced: return L10n(.uiAdvanced)
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .capture: return "video"
        case .storage: return "externaldrive"
        case .privacy: return "lock.shield"
        case .power: return "bolt.fill"
        case .tags: return "tag"
        case .advanced: return "wrench.and.screwdriver"
        }
    }

    var description: String {
        switch self {
        case .general: return L10n(.uiStartupAppearanceAndShortcuts)
        case .capture: return L10n(.uiFrameRateResolutionAndDisplayOptions)
        case .storage: return L10n(.uiRetentionRewindAndDatabaseLocations)
        case .privacy: return L10n(.uiEncryptionExclusionsAndPermissions)
        case .power: return L10n(.uiOCRProcessingAndBatteryOptimization)
        case .tags: return L10n(.uiManageAndDeleteTags)
        case .advanced: return L10n(.uiDatabaseEncodingAndDeveloperTools)
        }
    }

    var gradient: LinearGradient {
        switch self {
        case .general: return .retraceAccentGradient
        case .capture: return .retracePurpleGradient
        case .storage: return .retraceOrangeGradient
        case .privacy: return .retraceGreenGradient
        case .power: return .retraceOrangeGradient
        case .tags: return .retraceAccentGradient
        case .advanced: return .retracePurpleGradient
        }
    }

    func resetAction(for view: SettingsView) -> (() -> Void)? {
        switch self {
        case .general:
            return { view.resetGeneralSettings() }
        case .capture:
            return { view.resetCaptureSettings() }
        case .storage:
            return { view.resetStorageSettings() }
        case .privacy:
            return { view.resetPrivacySettings() }
        case .power:
            return { view.resetPowerSettings() }
        case .advanced:
            return { view.resetAdvancedSettings() }
        case .tags:
            return nil
        }
    }
}

enum ThemePreference: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case light = "Light"
    case dark = "Dark"

    var id: String { rawValue }
}

enum TimelineScrollOrientation: String, CaseIterable, Identifiable {
    case horizontal
    case vertical

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .horizontal:
            return "Left/Right"
        case .vertical:
            return "Up/Down"
        }
    }

    var displayName: String {
        shortLabel
    }

    var description: String {
        switch self {
        case .horizontal:
            return L10n(.uiUseLeftRightScrollMovementToScrub)
        case .vertical:
            return L10n(.uiUseUpDownScrollMovementToScrub)
        }
    }
}

enum CaptureResolution: String, CaseIterable, Identifiable {
    case original = "Original"
    case uhd4k = "4K"
    case fullHD = "1080p"
    case hd = "720p"

    var id: String { rawValue }
}

enum CompressionQuality: String, CaseIterable, Identifiable {
    case low = "Low"
    case medium = "Medium"
    case high = "High"
    case lossless = "Lossless"

    var id: String { rawValue }
}

enum PermissionStatus: String {
    case granted = "Granted"
    case denied = "Denied"
    case notDetermined = "Not Determined"
}

struct ExcludedAppInfo: Codable, Identifiable, Equatable {
    let bundleID: String
    let name: String
    let iconPath: String?

    var id: String { bundleID }

    static func from(appURL: URL) -> ExcludedAppInfo? {
        guard let bundle = Bundle(url: appURL),
              let bundleID = bundle.bundleIdentifier else {
            return nil
        }

        let name = FileManager.default.displayName(atPath: appURL.path)
            .replacingOccurrences(of: ".app", with: "")

        return ExcludedAppInfo(
            bundleID: bundleID,
            name: name,
            iconPath: appURL.path
        )
    }
}

enum QuickDeleteOption: String, Identifiable {
    case fiveMinutes
    case oneHour
    case oneDay

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fiveMinutes: return L10n(.uiLast5Minutes)
        case .oneHour: return L10n(.uiLastHour2)
        case .oneDay: return L10n(.uiLast24Hours)
        }
    }

    var timeInterval: TimeInterval {
        switch self {
        case .fiveMinutes: return 5 * 60
        case .oneHour: return 60 * 60
        case .oneDay: return 24 * 60 * 60
        }
    }

    var cutoffDate: Date {
        Date().addingTimeInterval(-timeInterval)
    }
}
