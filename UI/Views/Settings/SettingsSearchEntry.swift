import Foundation

struct SettingsSearchEntry: Identifiable {
    let id: String
    let tab: SettingsTab
    let cardTitle: String
    let cardIcon: String
    let searchableText: [String]

    var displayTitle: String {
        guard let key = InterfaceCopy(rawValue: cardTitle) else { return cardTitle }
        return L10n(key)
    }

    var breadcrumb: String { "\(tab.displayName) > \(displayTitle)" }
}
