import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A parsed XML element, namespaces resolved: `name` is `{namespace}local`.
struct XMLNode: Sendable {
    var name: String
    var text: String
    var children: [XMLNode]

    func all(_ n: String) -> [XMLNode] { children.filter { $0.name == n } }
    func first(_ n: String) -> XMLNode? { children.first { $0.name == n } }
    /// The first element anywhere below with this name.
    func find(_ n: String) -> XMLNode? {
        for c in children { if c.name == n { return c }; if let f = c.find(n) { return f } }
        return nil
    }

    static func parse(_ data: Data) -> XMLNode? {
        let b = Builder()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = true
        // A server answer never needs entities from outside.
        p.shouldResolveExternalEntities = false
        p.delegate = b
        return p.parse() && !b.tooDeep && !b.hasDTD ? b.root : nil
    }

    /// Deeper than any DAV answer: a hostile server can't recurse `find` off the stack.
    static let maxDepth = 64

    private final class Builder: NSObject, XMLParserDelegate {
        var stack: [XMLNode] = []
        var root: XMLNode?
        var tooDeep = false
        /// A DAV answer has no DTD; one that declares a DTD or entities is refused.
        var hasDTD = false
        func parser(_ p: XMLParser, didStartElement e: String, namespaceURI ns: String?, qualifiedName q: String?, attributes a: [String: String] = [:]) {
            guard stack.count < XMLNode.maxDepth else { tooDeep = true; p.abortParsing(); return }
            stack.append(XMLNode(name: "{\(ns ?? "")}\(e)", text: "", children: []))
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { if !stack.isEmpty { stack[stack.count - 1].text += s } }
        func parser(_ p: XMLParser, foundCDATA d: Data) { if !stack.isEmpty { stack[stack.count - 1].text += String(decoding: d, as: UTF8.self) } }
        func parser(_ p: XMLParser, foundInternalEntityDeclarationWithName n: String, value v: String?) { refuse(p) }
        func parser(_ p: XMLParser, foundExternalEntityDeclarationWithName n: String, publicID: String?, systemID: String?) { refuse(p) }
        func parser(_ p: XMLParser, foundElementDeclarationWithName n: String, model: String) { refuse(p) }
        private func refuse(_ p: XMLParser) { hasDTD = true; p.abortParsing() }
        func parser(_ p: XMLParser, didEndElement e: String, namespaceURI ns: String?, qualifiedName q: String?) {
            guard !stack.isEmpty else { return }
            let n = stack.removeLast()
            if stack.isEmpty { root = n } else { stack[stack.count - 1].children.append(n) }
        }
    }
}

/// A calendar collection in the calendar home.
public struct CalendarInfo: Sendable, Hashable, Identifiable {
    public var href: String
    public var name: String
    public var color: String?
    public var syncToken: String?
    public var readOnly: Bool
    public var id: String { href }
}

/// One resource from a listing or a multiget.
struct DAVResource: Sendable, Hashable {
    var href: String
    var etag: String?
    var data: String?
}

/// CalDAV ([RFC 4791](https://www.rfc-editor.org/rfc/rfc4791)) for one account, with the account's own
/// credentials and transport. Every URL it requests is on the session's origin (design.md "Sync" under Calendar).
public actor CalDAVClient {
    static let dav = "DAV:", cal = "urn:ietf:params:xml:ns:caldav", apple = "http://apple.com/ns/ical/"
    let origin: URL
    let credentials: Credentials
    let transport: HTTPTransport
    private(set) var home: URL?
    /// The server's DAV header said it schedules (RFC 6638): RSVP and guests are offered.
    public private(set) var schedules = false

    public init(sessionURL: URL, credentials: Credentials, transport: HTTPTransport) {
        var c = URLComponents(url: sessionURL, resolvingAgainstBaseURL: false)!
        c.path = ""
        c.query = nil
        origin = c.url!
        self.credentials = credentials
        self.transport = transport
    }

    public enum Failure: Error, Equatable, Sendable {
        /// No CalDAV here: the calendar is hidden, and mail works as before.
        case unsupported
        case status(Int)
        /// The sync token was refused: list the collection in full.
        case tokenRejected
        case badResponse(String)
        /// An expansion refused with the `CALDAV:max-instances` precondition (RFC 4791 section 9.6.5).
        case tooManyInstances
    }

    func url(_ href: String) throws -> URL {
        guard let u = URL(string: href, relativeTo: origin)?.absoluteURL else { throw Failure.badResponse("href") }
        return try Endpoints.check(u.absoluteString, session: origin)
    }

    func request(_ method: String, _ url: URL, depth: String? = nil, body: String? = nil, contentType: String = "application/xml; charset=utf-8",
                 headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 60
        if let depth { req.setValue(depth, forHTTPHeaderField: "Depth") }
        if let body {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(body.utf8)
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let token = try await credentials.bearer()
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        await credentials.accessHeaders()?.apply(to: &req)
        var (data, http) = try await send(req)
        if http.statusCode == 401, let fresh = try await credentials.afterUnauthorized(token) {
            req.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            (data, http) = try await send(req)
        }
        // Cloudflare Access redirected or challenged instead of reaching CalDAV: treat as unauthorized rather than unsupported.
        if AccessCredential.isAccessChallenge(http) { throw JMAPError.unauthorized }
        // Only a 401 means the sign-in is gone: it signs the whole account out. A 403 is about this request (a
        // refused sync token, max-instances, a calendar the account may not read) and callers handle it.
        if http.statusCode == 401 { throw JMAPError.unauthorized }
        return (data, http)
    }

    private func send(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do { return try await transport.send(req) } catch { throw JMAPError.wrapping(error) }
    }

    static func propfind(_ props: String) -> String {
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><d:propfind xmlns:d=\"DAV:\" xmlns:c=\"\(cal)\" xmlns:a=\"\(apple)\"><d:prop>\(props)</d:prop></d:propfind>"
    }

    /// `/.well-known/caldav` (RFC 6764), then the principal and its calendar home.
    public func discover() async throws -> URL {
        if let home { return home }
        try Endpoints.checkSession(origin)
        var at = try url("/.well-known/caldav")
        var (data, http) = try await request("PROPFIND", at, depth: "0", body: Self.propfind("<d:current-user-principal/>"))
        // A transport that does not follow redirects hands them back: follow a few, on the session's origin only.
        var hops = 0
        while [301, 302, 303, 307, 308].contains(http.statusCode), hops < 3,
              let location = http.value(forHTTPHeaderField: "Location") {
            guard let next = URL(string: location, relativeTo: at)?.absoluteURL else { throw Failure.badResponse("Location") }
            at = try Endpoints.check(next.absoluteString, session: origin)
            (data, http) = try await request("PROPFIND", at, depth: "0", body: Self.propfind("<d:current-user-principal/>"))
            hops += 1
        }
        // Anything but a multistatus means no CalDAV here (a 404, or a page). A busy server is asked again later.
        guard http.statusCode == 207 else {
            throw http.statusCode == 429 || http.statusCode >= 500 ? Failure.status(http.statusCode) : Failure.unsupported
        }
        schedules = (http.value(forHTTPHeaderField: "DAV") ?? "").contains("calendar-auto-schedule")
        guard let principal = XMLNode.parse(data)?.find("{DAV:}current-user-principal")?.first("{DAV:}href")?.text.trimmed else {
            throw Failure.badResponse("current-user-principal")
        }
        let (pdata, phttp) = try await request("PROPFIND", try url(principal), depth: "0", body: Self.propfind("<c:calendar-home-set/>"))
        guard phttp.statusCode == 207, let h = XMLNode.parse(pdata)?.find("{\(Self.cal)}calendar-home-set")?.first("{DAV:}href")?.text.trimmed else {
            throw Failure.badResponse("calendar-home-set")
        }
        let u = try url(h)
        // RFC 4791 section 5.1 puts the DAV header on OPTIONS; a PROPFIND's need not list everything.
        if !schedules, let (_, o) = try? await request("OPTIONS", u) {
            schedules = (o.value(forHTTPHeaderField: "DAV") ?? "").contains("calendar-auto-schedule")
        }
        home = u
        return u
    }

    /// The calendars in the home that hold events.
    public func calendars() async throws -> [CalendarInfo] { try await listing().calendars }

    /// The calendars in the home that hold events, and the hrefs the listing answered with an error (a 207 may hold
    /// one per collection): whether those are still calendars is unknown, so what is stored for them is kept.
    func listing() async throws -> (calendars: [CalendarInfo], unsure: Set<String>) {
        let home = try await discover()
        let props = "<d:resourcetype/><d:displayname/><a:calendar-color/><d:sync-token/><d:current-user-privilege-set/>"
        let (data, http) = try await request("PROPFIND", home, depth: "1", body: Self.propfind(props))
        guard http.statusCode == 207, let root = XMLNode.parse(data) else { throw Failure.status(http.statusCode) }
        var unsure = Set<String>()
        let calendars: [CalendarInfo] = root.all("{DAV:}response").compactMap { r in
            guard let href = r.first("{DAV:}href")?.text.trimmed else { return nil }
            guard let prop = Self.found(r) else {
                let statuses = ([r] + r.all("{DAV:}propstat")).compactMap { $0.first("{DAV:}status")?.text }
                if statuses.isEmpty || !statuses.allSatisfy({ $0.contains(" 404") }) { unsure.insert(Self.key(href)) }
                return nil
            }
            guard let type = prop.first("{DAV:}resourcetype") else {
                // Its type came back with an error: not known to be gone, or not a calendar.
                let statuses = r.all("{DAV:}propstat").compactMap { $0.first("{DAV:}status")?.text }
                if statuses.contains(where: { !$0.contains(" 200") && !$0.contains(" 404") }) { unsure.insert(Self.key(href)) }
                return nil
            }
            guard type.first("{\(Self.cal)}calendar") != nil else { return nil }
            let privileges = prop.first("{DAV:}current-user-privilege-set")
            let writable = privileges == nil || privileges!.find("{DAV:}write") != nil || privileges!.find("{DAV:}all") != nil
                || privileges!.find("{DAV:}write-content") != nil
            let name = prop.first("{DAV:}displayname")?.text.trimmed
            return CalendarInfo(href: href, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? "Calendar",
                                color: prop.first("{\(Self.apple)}calendar-color")?.text.trimmed, syncToken: prop.first("{DAV:}sync-token")?.text.trimmed.nonEmpty,
                                readOnly: !writable)
        }
        return (calendars, unsure)
    }

    /// `sync-collection` (RFC 6578): changed resources with their ETags, removed hrefs, and the new token.
    /// A listing the server truncated (507 on the collection, RFC 6578 §3.6) is followed with the token it gave,
    /// so the result holds every page. It goes on as long as each page's token is new: a token seen before is a cycle,
    /// and the listing is an error rather than taken for the whole.
    func changes(_ calendar: String, since token: String?) async throws -> (changed: [DAVResource], removed: [String], token: String?) {
        // By href in page order: a later page's answer replaces an earlier one's (removed, then made again, say).
        var latest: [String: DAVResource?] = [:], order: [String] = [], next = token
        var seen: Set<String> = token.map { [$0] } ?? []
        while true {
            let page = try await changesPage(calendar, since: next)
            for r in page.changed {
                if latest[r.href] == nil { order.append(r.href) }
                latest[r.href] = .some(r)
            }
            for h in page.removed {
                if latest[h] == nil { order.append(h) }
                latest[h] = .some(nil)
            }
            guard page.truncated else {
                let changed = order.compactMap { latest[$0] ?? nil }
                let removed = order.filter { latest[$0].map { $0 == nil } ?? false }
                return (changed, removed, page.token)
            }
            // Truncated with no way on: the listing is partial, which is never taken for the whole.
            guard let t = page.token, seen.insert(t).inserted else { throw Failure.status(507) }
            next = t
        }
    }

    private func changesPage(_ calendar: String, since token: String?) async throws
        -> (changed: [DAVResource], removed: [String], token: String?, truncated: Bool) {
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><d:sync-collection xmlns:d=\"DAV:\"><d:sync-token>\(Self.escape(token ?? ""))</d:sync-token>" +
            "<d:sync-level>1</d:sync-level><d:prop><d:getetag/></d:prop></d:sync-collection>"
        let (data, http) = try await request("REPORT", try url(calendar), depth: "0", body: body)
        if (http.statusCode == 403 || http.statusCode == 409), String(decoding: data, as: UTF8.self).contains("valid-sync-token") { throw Failure.tokenRejected }
        guard http.statusCode == 207, let root = XMLNode.parse(data) else { throw Failure.status(http.statusCode) }
        var changed: [DAVResource] = [], removed: [String] = [], truncated = false
        for r in root.all("{DAV:}response") {
            guard let href = r.first("{DAV:}href")?.text.trimmed else { continue }
            let status = r.first("{DAV:}status")?.text ?? ""
            if Self.same(href, calendar) {
                if status.contains(" 507") { truncated = true }
                continue
            }
            if status.contains(" 404") { removed.append(Self.canonical(href)); continue }
            // Only a found ETag: an empty one from a 404 propstat is none, and the resource is fetched.
            let etag = Self.found(r)?.first("{DAV:}getetag")?.text.trimmed
            changed.append(DAVResource(href: Self.canonical(href), etag: etag?.isEmpty == false ? etag : nil, data: nil))
        }
        return (changed, removed, root.first("{DAV:}sync-token")?.text.trimmed.nonEmpty, truncated)
    }

    /// What a `calendar-multiget` gave back.
    struct Fetched: Sendable {
        var resources: [DAVResource] = []
        /// Answered with an error, without its data, or not at all: keep what is stored and ask again.
        var failed: Set<String> = []
        /// Answered 404: removed since it was listed.
        var gone: Set<String> = []

        mutating func merge(_ other: Fetched) {
            resources += other.resources
            failed.formUnion(other.failed)
            gone.formUnion(other.gone)
        }
    }

    /// `calendar-multiget` (RFC 4791 section 7.9). With `expand`, the server returns each recurring event as its
    /// instances in the window, in UTC with RECURRENCE-ID (RFC 4791 section 9.6.5); one with no instance there
    /// comes back with no VEVENT, or with empty calendar data.
    func multiget(_ calendar: String, hrefs: [String], expand: DateInterval?) async throws -> Fetched {
        guard !hrefs.isEmpty else { return Fetched() }
        let data: String
        if let expand {
            data = "<c:calendar-data><c:expand start=\"\(Self.utc(expand.start))\" end=\"\(Self.utc(expand.end))\"/></c:calendar-data>"
        } else {
            data = "<c:calendar-data/>"
        }
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><c:calendar-multiget xmlns:d=\"DAV:\" xmlns:c=\"\(Self.cal)\"><d:prop><d:getetag/>\(data)</d:prop>" +
            hrefs.map { "<d:href>\(Self.escape($0))</d:href>" }.joined() + "</c:calendar-multiget>"
        let (resp, http) = try await request("REPORT", try url(calendar), depth: "1", body: body)
        // Only the precondition itself means too many instances; another 403 or 507 is a failure like any other.
        if expand != nil, http.statusCode == 403 || http.statusCode == 507,
           let error = XMLNode.parse(resp), error.name == "{\(Self.cal)}max-instances" || error.find("{\(Self.cal)}max-instances") != nil {
            throw Failure.tooManyInstances
        }
        guard http.statusCode == 207, let root = XMLNode.parse(resp) else { throw Failure.status(http.statusCode) }
        var out = Fetched()
        var answered = Set<String>()
        for r in root.all("{DAV:}response") {
            guard let raw = r.first("{DAV:}href")?.text.trimmed else { continue }
            let href = Self.canonical(raw)
            answered.insert(Self.key(href))
            let propstats = r.all("{DAV:}propstat")
            let prop = Self.found(r)
            let ics = prop?.first("{\(Self.cal)}calendar-data")?.text
            let etag = prop?.first("{DAV:}getetag")?.text.trimmed
            let statuses = ([r] + propstats).compactMap { $0.first("{DAV:}status")?.text }
            if let ics, !ics.trimmed.isEmpty {
                out.resources.append(DAVResource(href: href, etag: etag, data: ics))
            } else if prop == nil, !statuses.isEmpty, statuses.allSatisfy({ $0.contains(" 404") }) {
                out.gone.insert(href)
            } else if expand != nil, ics != nil {
                out.resources.append(DAVResource(href: href, etag: etag, data: ""))
            } else {
                out.failed.insert(href)
            }
        }
        for h in hrefs where !answered.contains(Self.key(h)) { out.failed.insert(Self.canonical(h)) }
        return out
    }

    /// Writes one event (design.md "Calendar writes"): `If-None-Match: *` for a new one, else `If-Match` with the
    /// ETag the change was made against. Returns the status and the new ETag, which RFC 6638 section 3.2.3 lets a
    /// scheduling server leave out when it changed what was sent.
    func put(_ href: String, ics: String, ifMatch: String?, quiet: Bool) async throws -> (status: Int, etag: String?) {
        var headers = ifMatch.map { ["If-Match": $0] } ?? ["If-None-Match": "*"]
        headers["Schedule-Send"] = Self.scheduleSend(quiet: quiet)
        let (_, http) = try await request("PUT", try url(href), body: ics, contentType: "text/calendar; charset=utf-8", headers: headers)
        return (http.statusCode, http.value(forHTTPHeaderField: "ETag"))
    }

    /// Deletes one event if it still has `ifMatch`. `quiet` also sends `Schedule-Reply: F` (RFC 6638 section 8.1), so a
    /// server without `Schedule-Send` still sends a guest's delete no decline.
    func delete(_ href: String, ifMatch: String?, quiet: Bool) async throws -> Int {
        var headers = ["Schedule-Send": Self.scheduleSend(quiet: quiet)]
        if let ifMatch { headers["If-Match"] = ifMatch }
        if quiet { headers["Schedule-Reply"] = "F" }
        let (_, http) = try await request("DELETE", try url(href), headers: headers)
        return http.statusCode
    }

    /// Courier Server guest messages (docs/extensions/calendar.md, “Guest messages”).
    /// `hold` lets guest messages wait 10 s, so an Undo inside that window reaches no one; `none` tells no one. A server
    /// without it ignores the header.
    static func scheduleSend(quiet: Bool) -> String { quiet ? "none" : "hold" }

    /// The properties a response found: every `200` propstat's, since RFC 4918 lets a server split them.
    static func found(_ response: XMLNode) -> XMLNode? {
        let props = response.all("{DAV:}propstat").filter { ($0.first("{DAV:}status")?.text ?? "").contains(" 200") }.compactMap { $0.first("{DAV:}prop") }
        guard let first = props.first else { return nil }
        return XMLNode(name: first.name, text: "", children: props.flatMap(\.children))
    }

    /// An href's path, decoded and without edge slashes: two spellings of one resource have the same key.
    static func key(_ href: String) -> String {
        let path = URL(string: href)?.path() ?? href
        return (path.removingPercentEncoding ?? path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// The one spelling of an event's href that is stored and compared: its path, percent-encoded one way, segment
    /// by segment, so an encoded `/` in a name (`2026%2F12.ics`) stays encoded. A multiget may answer with the
    /// absolute URL of a resource the listing named by its path.
    static func canonical(_ href: String) -> String {
        let path = URL(string: href)?.path(percentEncoded: true) ?? href
        return path.split(separator: "/", omittingEmptySubsequences: false).map { part in
            let s = String(part)
            return (s.removingPercentEncoding ?? s).addingPercentEncoding(withAllowedCharacters: segment) ?? s
        }.joined(separator: "/")
    }

    private static let segment = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    static func same(_ a: String, _ b: String) -> Bool { key(a) == key(b) }

    static func utc(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: d)
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Nil for an empty string, as an empty `<d:sync-token/>` is no token.
    var nonEmpty: String? { isEmpty ? nil : self }
}
