import ApprovalKit
import Foundation

/// What the app and its notification service extension share: identifiers,
/// the keychain group that holds the approver's keys, and the App Group
/// file that holds the paired brokers and their rosters.
enum AppConfig {
    static let appGroup = "group.com.fmdlabs.blitzkvm"
    static let keychainService = "com.fmdlabs.blitzkvm.approvals"
    /// The keychain item `ApproverKeys` keeps the seal key in.
    static let sealKeyName = "seal"
    static let category = "APPROVAL"
    /// A request whose text was checked and that needs no password: the
    /// Watch offers Approve on it (the iPhone only Deny, as on the others).
    static let approvableCategory = "APPROVAL_CHECKED"
    static let approveAction = "APPROVE"
    static let denyAction = "DENY"
    /// What the Watch's notification shows besides title and body.
    static let detailKey = "detail", chainKey = "chain", warningKey = "warning"
    /// The userInfo key the extension adds to a request's notification.
    static let requestKey = "request"
    /// The pairing code the iPhone hands to the Watch (WatchConnectivity).
    static let watchPairingKey = "pairing"

    /// The App Group's defaults: settings the extension reads too.
    static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    /// Settings › Repeat Until Answered (on unless turned off): a request
    /// alerts again each time the broker pushes it again; off, the repeats
    /// arrive silently.
    static let repeatKey = "repeatNotifications"
    static var repeatsNotifications: Bool {
        get { defaults.object(forKey: repeatKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: repeatKey) }
    }

    /// Whether the notification service extension may drop a push
    /// (Info.plist's BKFiltersNotifications, set together with the
    /// com.apple.developer.usernotifications.filtering entitlement, which
    /// Apple grants per team). Without the entitlement, empty content
    /// hides nothing, so the extension shows the note instead.
    static var filtersNotifications: Bool {
        Bundle.main.object(forInfoDictionaryKey: "BKFiltersNotifications") as? Bool ?? false
    }

    /// The shared keychain access group ("<team>.com.fmdlabs.blitzkvm.shared",
    /// Info.plist's BKKeychainAccessGroup). Nil in builds without a team,
    /// whose AppIdentifierPrefix is empty: they use the default group.
    static var keychainAccessGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "BKKeychainAccessGroup") as? String,
              let prefix = group.split(separator: ".").first, prefix.count == 10,
              prefix.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return nil }
        return group
    }

    static func keychain() -> KeychainBlobStore {
        KeychainBlobStore(service: keychainService, accessGroup: keychainAccessGroup)
    }

    /// The App Group container (the app's Application Support without one).
    static var container: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// ApprovalCenter's file: the paired brokers and their rosters.
    static var brokersFile: URL { container.appendingPathComponent("Approvals/brokers.json") }

    /// The paired brokers as the app last saved them.
    static func loadBrokers(from file: URL = brokersFile) -> [PairedBroker] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? Wire.decoder.decode([PairedBroker].self, from: data)) ?? []
    }
}
