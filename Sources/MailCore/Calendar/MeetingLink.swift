import Foundation

extension CalendarItem {
    /// One-line grid label. Keep the full meeting URL, number and time for the event's details.
    public var compactPlace: String? {
        var place = (location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var service = joinURL.flatMap(MeetingLink.service)
        if place.lowercased().hasPrefix("tel:") || place.lowercased().hasPrefix("callto:") { return service ?? "Phone" }
        if place.contains("://") || place.lowercased().hasPrefix("www.") {
            service = service ?? ICalEvent.firstMeetingLink(place).flatMap(MeetingLink.service)
            // A room and a video link can share one LOCATION. Keep the room, never the URL or its PIN.
            guard let link = place.firstMatch(of: #/(?i)(?:[a-z][a-z0-9+.-]*://|www\.)/#) else { return service }
            let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—,·|:("))
            place = String(place[..<link.range.lowerBound]).trimmingCharacters(in: separators)
        }
        if place.isEmpty { return service }
        let lower = place.lowercased()
        // A dial-in can include international punctuation, pauses and an extension. A street address,
        // room number or conference ID in a sentence is not a phone number.
        if let match = lower.wholeMatch(of: #/(?:(?:phone|dial-in|call):?\s*)?(\+?[\d(][\d() .\-]+)(?:\s*(?:ext\.?|x|[,;])[\d #,;*]+)?/#),
           (7...15).contains(match.1.filter(\.isNumber).count) { return service ?? "Phone" }
        switch lower {
        case "google meet", "meet": return "Meet"
        case "zoom", "zoom meeting": return "Zoom"
        case "teams", "microsoft teams", "microsoft teams meeting": return "Teams"
        case "webex", "cisco webex", "webex meeting": return "Webex"
        case "online", "virtual", "video call", "meeting", "join", "join meeting": return service ?? place
        default: return place
        }
    }
}

/// Direct-launch deep links and PWA launch parameters for meeting URLs so joining invokes the
/// native app (Zoom, Google Meet) instead of routing through a browser tab.
public enum MeetingLink {
    /// Categorized meeting service for native app launch routing.
    public enum Service: String, Sendable, Equatable, CaseIterable {
        case zoom, meet, teams, webex, facetime, whereby, jitsi
    }

    /// Categorizes `url` into its meeting service, or nil if it isn't a recognized safe HTTPS meeting link.
    public static func kind(_ url: URL) -> Service? {
        guard isSafeHTTPS(url), let host = url.host()?.lowercased() else { return nil }
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if matches("zoom.us") || matches("zoomgov.com") || matches("zoom.com") { return .zoom }
        if matches("meet.google.com") { return .meet }
        if matches("teams.microsoft.com") || matches("teams.live.com") || matches("teams.cloud.microsoft") { return .teams }
        if matches("webex.com") { return .webex }
        if matches("facetime.apple.com") { return .facetime }
        if matches("whereby.com") { return .whereby }
        if matches("meet.jit.si") { return .jitsi }
        return nil
    }

    /// The parser and the short labels share the same set of meeting hosts.
    public static func service(_ url: URL) -> String? {
        switch kind(url) {
        case .zoom: return "Zoom"
        case .meet: return "Meet"
        case .teams: return "Teams"
        case .webex: return "Webex"
        case .facetime: return "FaceTime"
        case .whereby: return "Whereby"
        case .jitsi: return "Jitsi"
        case nil: return nil
        }
    }

    /// Normalizes a typed or pasted meeting link (with `https://` or schemeless `host/path`) into a safe HTTPS
    /// meeting URL, or nil when `raw` isn't a recognized meeting join/room link. Preserves exact case for passcodes
    /// and tokens, strips accidental wrapping punctuation, and rejects bare hostnames without a room path/fragment.
    public static func normalizedMeetingURL(from raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let pairs: [(Character, Character)] = [("<", ">"), ("(", ")"), ("[", "]"), ("\"", "\""), ("'", "'")]
        var changed = true
        while changed, !s.isEmpty {
            changed = false
            while let last = s.last, ",;.!".contains(last) {
                s.removeLast()
                changed = true
            }
            if s.last == "?", s.firstIndex(of: "?") == s.index(before: s.endIndex) {
                s.removeLast()
                changed = true
            }
            if s.count >= 2 {
                for (open, close) in pairs where s.first == open && s.last == close {
                    s.removeFirst()
                    s.removeLast()
                    changed = true
                }
            }
        }
        guard !s.isEmpty else { return nil }
        let lower = s.lowercased()
        let candidate: String
        if lower.hasPrefix("https://") {
            candidate = "https://" + s.dropFirst(8)
        } else if !lower.contains("://"), s.contains("."), s.contains("/") {
            candidate = "https://" + s
        } else {
            return nil
        }
        guard let url = URL(string: candidate), kind(url) != nil else { return nil }
        let hasRoom = url.path.count > 1 || !(url.fragment ?? "").isEmpty
        return hasRoom ? url : nil
    }

    /// First recognized meeting service in `text` (a single URL or a combined `"Room · URL"` location).
    public static func serviceKind(in text: String?) -> Service? {
        guard let text, !text.isEmpty else { return nil }
        if let direct = normalizedMeetingURL(from: text) { return kind(direct) }
        return ICalEvent.firstMeetingLink(text).flatMap(kind)
    }

    /// Custom URL schemes registered by the Zoom client on Apple platforms.
    public enum ZoomScheme: String, Sendable {
        /// Primary scheme registered by Zoom Workplace on macOS (`zoommtg://`).
        case desktop = "zoommtg"
        /// Primary scheme registered by Zoom Workplace on iOS (`zoomus://`).
        case mobile = "zoomus"
    }

    /// Launch metadata extracted from a macOS Chromium-family PWA shim's `Info.plist`.
    public struct ChromiumPWAConfig: Equatable, Sendable {
        public var hostBundleIdentifier: String
        public var appId: String
        public var profileDirectory: String?

        public init(hostBundleIdentifier: String, appId: String, profileDirectory: String? = nil) {
            self.hostBundleIdentifier = hostBundleIdentifier
            self.appId = appId
            self.profileDirectory = profileDirectory
        }
    }

    /// Known macOS Chromium PWA bundle identifiers for the official Google Meet web app
    /// (`kjgfgldnnfoeklkmfkjfagphfepbbdan`).
    public static let googleMeetChromiumBundleIDs: [String] = [
        "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
        "com.google.Chrome.beta.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
        "com.google.Chrome.canary.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
        "com.microsoft.edgemac.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
        "com.brave.Browser.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
        "org.chromium.Chromium.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
        "com.vivaldi.Vivaldi.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
    ]

    /// RFC 3986 unreserved characters: kept unescaped in query values; everything else (including
    /// `+`, `&`, `=`, `#`, spaces) is percent-encoded so passcodes and tokens cannot be altered or
    /// inject extra parameters.
    private static let queryValueAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    // MARK: - Zoom

    /// Rewrites a direct Zoom HTTPS join URL into a native Zoom client deep link (`zoommtg://` or
    /// `zoomus://`). Returns `nil` when `url` is not a direct Zoom join link (non-Zoom hosts,
    /// non-HTTPS or userinfo URLs, personal vanity rooms `/my/...`, host start links `/s/...`,
    /// registration/recording pages, or webinars `/w/...` without a registration token `tk`),
    /// letting callers open the original HTTPS URL in the browser.
    public static func zoomAppURL(for url: URL, scheme: ZoomScheme) -> URL? {
        guard isSafeHTTPS(url),
              let host = zoomHost(url.host()) else { return nil }

        let segments = url.pathComponents.filter { $0 != "/" }
        guard let (rawId, isWebinar) = extractMeetingId(segments),
              let confno = normalizeConferenceNumber(rawId) else { return nil }

        let incoming = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let params = queryValues(from: incoming)

        // Webinars without a registration token (`tk`) typically require browser registration first.
        if isWebinar, params["tk"] == nil { return nil }

        var encodedItems: [URLQueryItem] = [
            URLQueryItem(name: "action", value: "join"),
            URLQueryItem(name: "confno", value: confno),
        ]
        for key in ["pwd", "tk", "uname", "zc"] {
            if let value = params[key], let encoded = percentEncodeQueryValue(value) {
                encodedItems.append(URLQueryItem(name: key, value: encoded))
            }
        }

        var out = URLComponents()
        out.scheme = scheme.rawValue
        out.host = host
        out.path = "/join"
        out.percentEncodedQueryItems = encodedItems
        return out.url
    }

    /// Candidate Zoom app URLs in preference order for the supplied schemes.
    public static func zoomAppURLs(for url: URL, schemes: [ZoomScheme]) -> [URL] {
        schemes.compactMap { zoomAppURL(for: url, scheme: $0) }
    }

    // MARK: - Google Meet

    /// Whether `url` is a direct Google Meet meeting join link (`https://meet.google.com/abc-defg-hij`,
    /// `/lookup/<token>`, or `/_meet/<...>`), excluding landing, marketing, and dial-in pages.
    public static func isGoogleMeetURL(_ url: URL) -> Bool {
        guard isSafeHTTPS(url), url.host()?.lowercased() == "meet.google.com" else { return false }
        let segments = url.pathComponents.filter { $0 != "/" }
        switch segments.count {
        case 1:
            return isMeetCode(segments[0])
        case 2:
            let head = segments[0].lowercased()
            return (head == "lookup" || head == "_meet") && !segments[1].isEmpty
        default:
            return segments.count > 2 && segments[0].lowercased() == "_meet"
        }
    }

    /// Rewrites a Google Meet join URL to the iOS Google Meet custom URL scheme
    /// (`gmeet://meet.google.com/...`) as a secondary fallback when Universal Links are disabled.
    public static func googleMeetAppURL(for url: URL) -> URL? {
        guard isGoogleMeetURL(url), var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "gmeet"
        comps.host = "meet.google.com"
        comps.port = nil
        return comps.url
    }

    // MARK: - Microsoft Teams

    /// Whether `url` is a direct Microsoft Teams meeting join link (`teams.microsoft.com`, `teams.live.com`, or
    /// `teams.cloud.microsoft`).
    public static func isTeamsURL(_ url: URL) -> Bool {
        guard kind(url) == .teams else { return false }
        let segments = url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        guard !segments.isEmpty else { return false }
        if segments.count >= 2, segments[0] == "l", segments[1] == "meetup-join" { return true }
        if segments.count >= 2, segments[0] == "meet" { return true }
        if segments.count >= 2, segments[0] == "dl", segments[1] == "launcher" { return true }
        return false
    }

    /// Rewrites a direct Microsoft Teams join URL into its native app deep link (`msteams://...`).
    public static func teamsAppURL(for url: URL) -> URL? {
        guard isTeamsURL(url), var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "msteams"
        comps.port = nil
        return comps.url
    }

    // MARK: - Cisco Webex

    /// Whether `url` is a direct Cisco Webex meeting join link (`*.webex.com`).
    public static func isWebexURL(_ url: URL) -> Bool {
        guard kind(url) == .webex else { return false }
        let segments = url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        guard !segments.isEmpty else { return false }
        let first = segments[0]
        if ["meet", "join", "m", "webappng"].contains(first) { return segments.count >= 2 }
        if let last = segments.last, ["j.php", "k.php", "e.php", "c.php"].contains(last) { return true }
        return false
    }

    /// Rewrites a direct Cisco Webex join URL into its native app deep link (`webex://...`).
    public static func webexAppURL(for url: URL) -> URL? {
        guard isWebexURL(url), var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "webex"
        comps.port = nil
        return comps.url
    }

    /// Extracts Chromium PWA launch configuration from a macOS `.app` shim's `Info.plist` when
    /// that shim is a Google Meet PWA (`CrAppModeShortcutURL` on `meet.google.com`).
    public static func googleMeetChromiumConfig(fromInfoDictionary info: [String: Any]) -> ChromiumPWAConfig? {
        guard let hostBundle = info["CrBundleIdentifier"] as? String, !hostBundle.isEmpty,
              let appId = info["CrAppModeShortcutID"] as? String, isSafeAppId(appId),
              let shortcutURLString = info["CrAppModeShortcutURL"] as? String,
              let shortcutURL = URL(string: shortcutURLString),
              shortcutURL.host()?.lowercased() == "meet.google.com" else { return nil }
        let profile = (info["CrAppModeProfileDir"] as? String).flatMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return trimmed
        }
        return ChromiumPWAConfig(hostBundleIdentifier: hostBundle, appId: appId, profileDirectory: profile)
    }

    /// Whether a macOS `.app` bundle's `Info.plist` describes a Safari Web App for `meet.google.com`.
    public static func isGoogleMeetSafariWebApp(infoDictionary info: [String: Any]) -> Bool {
        let isTemplate = (info["LSTemplateApplication"] as? Bool) == true
        let isSafariWebAppId = (info["CFBundleIdentifier"] as? String)?.hasPrefix("com.apple.Safari.WebApp") == true
        guard isTemplate || isSafariWebAppId else { return false }

        var candidates: [String] = []
        if let manifest = info["Manifest"] as? [String: Any] {
            if let start = manifest["start_url"] as? String { candidates.append(start) }
            if let scope = manifest["scope"] as? String { candidates.append(scope) }
        }
        if let push = info["WKPushBundleMetadata"] as? [String: Any],
           let manifestId = push["manifestId"] as? String {
            candidates.append(manifestId)
        }
        return candidates.contains { URL(string: $0)?.host()?.lowercased() == "meet.google.com" }
    }

    /// Command-line arguments that launch an installed Chromium PWA directly to `url`.
    public static func chromiumPWALaunchArguments(for config: ChromiumPWAConfig, url: URL) -> [String]? {
        guard isGoogleMeetURL(url) else { return nil }
        var args: [String] = []
        if let profile = config.profileDirectory, !profile.isEmpty {
            args.append("--profile-directory=\(profile)")
        }
        args.append("--app-id=\(config.appId)")
        args.append("--app-launch-url-for-shortcuts-menu-item=\(url.absoluteString)")
        return args
    }

    // MARK: - Validation helpers

    private static func isSafeHTTPS(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443)
    }

    private static func isMeetCode(_ segment: String) -> Bool {
        let parts = segment.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 3, parts[1].count == 4, parts[2].count == 3 else { return false }
        return parts.allSatisfy { part in
            part.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
        }
    }

    private static func isSafeAppId(_ raw: String) -> Bool {
        !raw.isEmpty && raw.count <= 128 && raw.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_"
        }
    }

    /// Validates a Zoom host and normalizes bare/www `zoom.com` to `zoom.us`.
    private static func zoomHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let host = raw.lowercased()
        guard !host.isEmpty,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }) else { return nil }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") { return host }
        if host == "zoomgov.com" || host.hasSuffix(".zoomgov.com") { return host }
        if host == "zoom.com" || host == "www.zoom.com" { return "zoom.us" }
        return nil
    }

    /// Extracts `(rawMeetingId, isWebinar)` from supported Zoom join paths:
    /// - `/j/<id>`
    /// - `/wc/join/<id>`
    /// - `/wc/<id>/join`
    /// - `/w/<id>` (webinar; caller requires `tk`)
    private static func extractMeetingId(_ segments: [String]) -> (String, Bool)? {
        switch segments.count {
        case 2:
            switch segments[0].lowercased() {
            case "j": return (segments[1], false)
            case "w": return (segments[1], true)
            default: return nil
            }
        case 3:
            guard segments[0].lowercased() == "wc" else { return nil }
            if segments[1].lowercased() == "join" { return (segments[2], false) }
            if segments[2].lowercased() == "join" { return (segments[1], false) }
            return nil
        default:
            return nil
        }
    }

    /// Accepts digits (optionally separated by single hyphens, e.g. `123-456-7890`) and returns
    /// the compact digits-only conference number (3 to 20 digits).
    private static func normalizeConferenceNumber(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("-"), !raw.hasSuffix("-"), !raw.contains("--") else { return nil }
        var digits = ""
        for scalar in raw.unicodeScalars {
            if scalar == "-" { continue }
            guard ("0"..."9").contains(scalar) else { return nil }
            digits.unicodeScalars.append(scalar)
        }
        guard (3...20).contains(digits.count) else { return nil }
        return digits
    }

    /// Extracts the first non-empty value for each allowlisted Zoom query parameter (case-insensitive).
    private static func queryValues(from items: [URLQueryItem]) -> [String: String] {
        var out: [String: String] = [:]
        for item in items {
            let key = item.name.lowercased()
            guard out[key] == nil, let value = item.value, !value.isEmpty else { continue }
            out[key] = value
        }
        return out
    }

    private static func percentEncodeQueryValue(_ value: String) -> String? {
        guard value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed)
    }
}
