import Foundation

/// The containing app's identity is written into the signed plist of all three bundles.
/// Extension bundle identifiers differ, but they use the app's Keychain service and group.
public enum CourierBuild {
    public static let officialID = "net.alexmiller.courier"
    public static let baseID = Bundle.main.object(forInfoDictionaryKey: "CourierBaseID") as? String ?? officialID
    public static let appGroup = "group." + baseID
    public static let pushMode = Bundle.main.object(forInfoDictionaryKey: "CourierPushMode") as? String ?? "off"

    /// Only set by the signing scripts for a matching push entitlement. In particular, an
    /// ad-hoc build and a Simulator build must never request remote notification permission.
    public static let pushEnvironment = environment(
        mode: pushMode, entitlement: Bundle.main.object(forInfoDictionaryKey: "CourierPushEntitlement") as? String
    )

    static func environment(mode: String, entitlement: String?) -> String? {
        guard mode == "direct" || mode == "relay" else { return nil }
        switch entitlement {
        case "development": return "sandbox"
        case "production": return "production"
        default: return nil
        }
    }
}
