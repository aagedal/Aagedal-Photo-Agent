import Foundation

/// Versioned, local-only acknowledgement state for the Known People privacy UX.
/// Copy changes that alter the described data lifecycle should bump the matching version.
nonisolated enum KnownPeoplePrivacyLifecycle {
    static let disclosureVersion = 3
    static let iCloudConsentVersion = 2

    static func hasAcknowledgedDisclosure(in defaults: UserDefaults = AppDefaults.store) -> Bool {
        defaults.integer(forKey: UserDefaultsKeys.knownPeopleDisclosureAcknowledgedVersion) >= disclosureVersion
    }

    static func acknowledgeDisclosure(in defaults: UserDefaults = AppDefaults.store) {
        defaults.set(disclosureVersion, forKey: UserDefaultsKeys.knownPeopleDisclosureAcknowledgedVersion)
    }

    static func hasConfirmedICloudTransfer(in defaults: UserDefaults = AppDefaults.store) -> Bool {
        defaults.integer(forKey: UserDefaultsKeys.knownPeopleICloudConsentVersion) >= iCloudConsentVersion
    }

    static func recordICloudTransferConfirmation(in defaults: UserDefaults = AppDefaults.store) {
        defaults.set(iCloudConsentVersion, forKey: UserDefaultsKeys.knownPeopleICloudConsentVersion)
    }

    static func requiresICloudConfirmation(
        enabling: Bool,
        currentlyEnabled: Bool,
        defaults: UserDefaults = AppDefaults.store
    ) -> Bool {
        enabling && !hasConfirmedICloudTransfer(in: defaults)
    }
}

/// Testable projection used by the single Known People Data Management section.
nonisolated struct KnownPeopleDataSummary: Equatable, Sendable {
    let peopleCount: Int
    let sampleCount: Int
    /// Nil when the directory could not be measured completely.
    let storedBytes: Int64?
    let syncEnabled: Bool

    var storageDestination: String {
        if syncEnabled {
            return String(localized: "iCloud Drive › Aagedal Photo Agent › KnownPeople")
        }
        return String(localized: "This Mac › Application Support › Aagedal Photo Agent › KnownPeople")
    }
}
