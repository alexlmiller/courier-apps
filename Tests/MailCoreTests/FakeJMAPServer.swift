import Foundation
import Synchronization
@testable import MailCore

/// An in-memory JMAP server, just big enough to drive sync, the outbox and sending in tests. It keeps a
/// change log per type, so `/changes` behaves like a real server's, and can fail or drop requests.
final class FakeJMAPServer: HTTPTransport, Sendable {
    let downloadGate = Gate()
    /// A request calling `holdMethod` waits here until it opens, before the server reads it.
    let methodGate = Gate()
    let feedRetryGate = Gate()
    struct Email {
        var id: String
        var threadId: String
        var mailboxIds: Set<String>
        var keywords: Set<String>
        var receivedAt: Date
        var subject: String
        var from: String
        var to: [String] = ["me@example.test"]
        var messageId: String
        var body: String
        var truncated = false
        var listId: String?
        var attachments: [FakeAttachment] = []
        /// The triage extension's `triage` property, returned only when asked for.
        var triage: JSONValue? = nil
    }

    struct FakeAttachment {
        var name: String?
        var type: String
        var data: Data
        var cid: String? = nil
        var disposition = "attachment"
    }

    struct State {
        var seq = 0
        var log: [(type: String, id: String, seq: Int)] = []
        /// `/changes` from a state at or below this answers `cannotCalculateChanges`.
        var compactedThrough = -1
        var mailboxes: [String: (name: String, role: String?)] = [
            "mb-inbox": ("Inbox", "inbox"), "mb-archive": ("Archive", "archive"),
            "mb-drafts": ("Drafts", "drafts"), "mb-sent": ("Sent", "sent"),
        ]
        var emails: [String: Email] = [:]
        var submissions: [String: (emailId: String, identityId: String)] = [:]
        var nextId = 0
        /// Fail a request containing this method with a transport error before handling it.
        var failBefore: Set<String> = []
        /// A request containing one of these methods waits this long before it is handled: a slow network.
        var slow: [String: Duration] = [:]
        /// Handle a request containing this method, then drop the response (a timeout after commit).
        var dropAfter: Set<String> = []
        /// A request containing one of these methods reaches the server this long after it is sent and is handled
        /// then even if the client gave up on it: a client that cancels gets `URLError.cancelled` at once, while the
        /// server still commits it later. `requests` lists it when sent and again when it arrives.
        var commitLate: [String: Duration] = [:]
        /// Fail every request: the network is down.
        var offline = false
        var requests: [[String]] = []
        /// Answer this method with a method-level error of the given type.
        var methodErrors: [String: String] = [:]
        /// Session resource fetches (GET).
        var sessionFetches = 0
        /// Replaces the session document's apiUrl, to test endpoint checks.
        var apiUrlOverride: String?
        /// Answer this many API requests with 429 and `Retry-After: 1`.
        var busyRequests = 0
        /// Replaces the session document's downloadUrl, to test endpoint checks.
        var downloadUrlOverride: String?
        /// Download requests, by path.
        var downloads: [String] = []
        /// Downloads wait on `downloadGate` until it opens.
        var holdDownloads = false
        var holdMethod: String?
        /// `Email/get` lists what it found in the reverse of the order it was asked for, as RFC 8620 allows.
        var reverseGets = false
        /// Destroys this many of the listed messages right after the next unfiltered `Email/query`, before
        /// the `Email/get` in the same request: a deletion racing a first-sync page.
        var destroyAfterKeyedQuery = 0
        /// Answers this many more API requests, then goes offline: a deterministic network cut.
        var offlineAfter: Int?
        /// The arguments of each `Email/set` create, by the id it was given: what the client sent.
        var createArgs: [String: JSONValue] = [:]
        /// Advertises the outbound extension: submissions start `queued` and `finishSend` decides them.
        var outbound = false
        /// The outbound extension's state of each submission.
        var sendStates: [String: (state: String, error: String?, sentEmailId: String?)] = [:]
        /// Sending identities after the first, `id-me`.
        var moreIdentities: [(id: String, email: String)] = []
        var classifications: JSONValue?
        var previewDevice: String?
        var contextualImport = false
        /// Advertises the settings extension, with these Setting objects by id.
        var settingsCapability = false
        var settings: [String: (key: String, value: JSONValue)] = [:]
        /// The request comes from an agent's token: `server.*` writes are `forbidden`.
        var agent = false
        /// Another device creates the key of the next `Setting/set` create first, with this value.
        var settingCreatedElsewhere: JSONValue?
        /// Advertises the apns extension (`enabled` as given), with these `PushDevice` objects by id.
        var apnsCapability: Bool?
        var pushDevices: [String: [String: JSONValue]] = [:]
        /// Advertises the calendar extension, with `eventAlerts` as given.
        var calendarEventAlerts: Bool?
        /// The calendar extension's `feeds` (needs `calendarEventAlerts` set), and its `CalendarFeed` objects by id.
        var calendarFeeds = false
        var feedCreationId = true
        var holdFeedRetry = false
        var feedAlreadyGone = false
        var feeds: [String: [String: JSONValue]] = [:]
        /// Every `CalendarFeed/set`'s arguments, in order.
        var feedSets: [[String: JSONValue]] = []
        /// `EventAlert/snooze` calls, by their arguments.
        var eventAlertSnoozes: [[String: JSONValue]] = []
        /// The bundle ids `PushDevice/set` accepts; empty accepts any.
        var apnsBundleIds: [String] = []
        /// Advertises the triage extension.
        var triage = false
        var orders = false
        var review: JSONValue?
        var reviewStale = false
        var answers: [[String: JSONValue]] = []
        /// `TriageCorrection/set` creates, in order.
        var triageCorrections: [[String: JSONValue]] = []
        /// `TriageSuggestion` objects by id.
        var triageSuggestions: [String: [String: JSONValue]] = [:]
        /// The session's `maxObjectsInGet`: a `/get` of more ids is `requestTooLarge`.
        var maxObjectsInGet = 500
        /// Lists at most this many ids per `/query`, saying so in the response's `limit` (RFC 8620 section 5.5).
        var maxQueryLimit: Int?
        /// The `using` of each API request.
        var usings: [Set<String>] = []
        /// Each `EmailSubmission/query` is followed by a submission change, so the listing moves under its pages.
        var submissionsMove = false
        /// The session's primary account: another id is what a rebuilt server, or another account, would name.
        var primaryAccount = "acct"
        /// The session's primary submission account, when another account than the mail one has submission.
        var submissionAccount: String?
        /// The `properties` of each `Email/get`, in order (nil: none named).
        var emailGetProperties: [[String]?] = []
        /// The arguments of each `EmailSubmission/set` create, in order.
        var submissionCreates: [JSONValue] = []
        /// With `outbound`: each idempotency key and alias, and the submission it names (cf-mail-server's ledger).
        var idempotency: [String: String] = [:]
        /// Answer this many requests containing the method with 503 before handling them, as cf-mail-server does while
        /// a restore hands the account over.
        var unavailable: [String: Int] = [:]
        /// Apply cf-mail-server's junk rules on `Email/set` update (`docs/extensions/spam.md`), returning keywords the
        /// server changed beyond the patch in `updated`.
        var junkRules = false
        /// Submissions canceled before they went (`undoStatus: canceled`).
        var canceled: Set<String> = []
        /// The session's `maxObjectsInSet`: a `/set` naming more objects is `requestTooLarge` (RFC 8620 section 5.3).
        var maxObjectsInSet = 500
        /// The `Retry-After` of a `busyRequests` answer, in seconds.
        var busyRetryAfter = 1
        /// The extensions (outbound, triage) are advertised in the session, but only a second account has them: the
        /// mail account refuses their properties.
        var extensionsOnOtherAccount = false
        /// Submissions `EmailSubmission/query` lists that `EmailSubmission/get` then reports `notFound`, by id, with the
        /// Email each names: a listing the server can no longer back.
        var ghostSubmissions: [String: String] = [:]
        /// Right after the next request with an `EmailSubmission/query`, another client submits this Email (its filing
        /// fails, so it stays a draft): a send made between a check and the submission.
        var submitAfterCheck: String?
        /// Right after the next request with an `Email/get` naming the id, another device files it in these mailboxes.
        var fileAfterGet: (id: String, mailboxIds: Set<String>)?
        /// Answers this many more requests with an `Email/set`, then goes offline.
        var offlineAfterEmailSets: Int?
        /// Right after the next `EmailSubmission/query` is answered, within the same request and before the calls after
        /// it, another client submits this Email: a send that lands between a check's query and its get.
        var submitAfterQuery: String?
        /// Right after the next `Email/get` naming `getId` is answered, within the same request and before the calls
        /// after it, another client submits `emailId` (its filing fails, so it stays a draft).
        var submitAfterGetOf: (getId: String, emailId: String)?
        /// The session's `maxCallsInRequest`: a request with more calls is refused (RFC 8620 section 3.6.1).
        var maxCallsInRequest = 32
        /// `Retry-After` of a `busyRequests` answer as written, overriding `busyRetryAfter` (an HTTP-date, say).
        var busyRetryAfterHeader: String?
        /// The next `Email/set` update of each id is refused with this per-object error type, once.
        var notUpdatedOnce: [String: String] = [:]
        /// Right after the first page (position 0) of an `Email/query` with an `after` filter is answered, these Emails
        /// are destroyed: a deletion that shifts what the next page lists.
        var destroyAfterFirstPage: [String] = []
        /// Each page of an `Email/query` with an `after` filter is followed by an Email change: a listing that keeps
        /// moving.
        var afterQueriesMove = false
        /// Goes offline right after the last (empty) page of an `Email/query` with an `after` filter is answered.
        var offlineAfterAfterQuery = false
        /// `Email/set` destroys of these ids are refused (`forbidden`), per object.
        var refuseDestroy: Set<String> = []
        /// An `undoStatus: canceled` update is answered `notUpdated` with this type.
        var refuseCancel: String?
        /// The next submission create is answered `notCreated` with this type.
        var notCreatedOnce: String?
        /// A request with any of these methods can't connect (`notConnectedToInternet`).
        var cutBefore: Set<String> = []
        /// A request with any of these methods is answered 401.
        var unauthorizedFor: Set<String> = []
        /// The next request that is only an id-only `Email/get` times out.
        var timeOutIdOnlyGet = false
        /// Advertised `maxSizeRequest`; an `Email/set` request larger than it is answered 413.
        var maxSizeRequest: Int?
        /// Advertised `maxSizeUpload` on `urn:ietf:params:jmap:core`.
        var maxSizeUpload = 50_000_000
        /// Advertised `maxDelayedSend` on `urn:ietf:params:jmap:submission` (seconds; 0 omits it).
        var maxDelayedSend = 0
        /// Blobs uploaded via `POST /u/{accountId}/`.
        var uploads: [(blobId: String, type: String, data: Data)] = []
        /// Each `Email/query` of a mailbox moves the listing's state, as new mail would.
        var mailboxQueriesMove = false
        /// The next `Mailbox/get` is followed by a change to an Email, as new mail would.
        var emailChangeAfterMailboxGet = false
        /// `TriageSuggestion/query` lists at most this many ids a page, honoring `position`, with `total`.
        var triagePage: Int?
        /// Right after the first page of a `TriageSuggestion/query`, this suggestion is added: it sorts first, so
        /// the next page starts again with the last id of the first.
        var triageAddAfterFirstPage: (id: String, value: [String: JSONValue])?
        /// Advertises the tracking extension (cf-mail-server `docs/extensions/tracking.md`).
        var tracking = false
        var unsubscribeStatus: String?
        var unsubscribeCalls: [[String: JSONValue]] = []
        /// Submissions created with `track: true`.
        var tracked: Set<String> = []
        /// `TrackingEvent` objects by id.
        var trackingEvents: [String: (submissionId: String, at: Date, source: String)] = [:]
        /// Each event's device class, when the tracker could tell.
        var trackingDevices: [String: String] = [:]
        /// Tracked submissions stopped with `track: false`.
        var untracked: Set<String> = []
        /// Advertises the snooze extension (cf-mail-server `docs/extensions/snooze.md`).
        var snooze = false
        /// `Snooze` objects by id: thread, until, returnOnReply, reminder.
        var snoozes: [String: (threadId: String, until: String, returnOnReply: Bool, reminder: Bool, followUp: Bool)] = [:]
        /// Stored sendAt ISO8601 strings per submission id (`HOLDUNTIL` / `HOLDFOR`).
        var submissionSendAt: [String: String] = [:]
        /// Stored identity signatures (id -> (text, html)).
        var identitySignatures: [String: (text: String, html: String)] = [:]
        /// When true, `Identity/set` returns `forbidden` so tests can verify local fallback.
        var refuseIdentitySet = false
        /// Advertises `Capability.threadNotes`.
        var threadNotes = false
        var notes: [String: (threadId: String, anchorEmailIds: [String], body: String, created: String, updated: String)] = [:]
        /// Advertises `Capability.vacationResponse`.
        var vacationResponse = false
        var vacation: VacationResponseDTO = VacationResponseDTO(isEnabled: false)
        /// Advertises `Capability.spam`.
        var spam = false
        var spamRules: [String: (sender: String, verdict: String, source: String)] = [:]
    }

    let state = Mutex(State())
    let base = URL(string: "https://jmap.example.test")!

    var sessionURL: URL { base.appending(path: ".well-known/jmap") }

    func with<T>(_ body: (inout State) -> T) -> T { state.withLock { body(&$0) } }

    // MARK: Fixtures

    @discardableResult
    func deliver(subject: String, from: String = "dana@example.test", to: [String] = ["me@example.test"], at date: Date,
                 thread: String? = nil, mailbox: String = "mb-inbox", body: String = "Hello", listId: String? = nil,
                 attachments: [FakeAttachment] = []) -> String {
        with { s in
            s.nextId += 1
            let id = "e\(s.nextId)"
            s.emails[id] = Email(id: id, threadId: thread ?? "t\(s.nextId)", mailboxIds: [mailbox], keywords: [],
                                 receivedAt: date, subject: subject, from: from, to: to, messageId: "\(id)@example.test",
                                 body: body, listId: listId, attachments: attachments)
            Self.log(&s, "Email", id)
            Self.log(&s, "Mailbox", mailbox)
            return id
        }
    }

    func setKeyword(_ id: String, _ keyword: String, _ on: Bool) {
        with { s in
            if on { s.emails[id]?.keywords.insert(keyword) } else { s.emails[id]?.keywords.remove(keyword) }
            Self.log(&s, "Email", id)
        }
    }

    /// The server triages a message again (cf-mail-server's re-triage job): its `triage` changes, logged as an Email change.
    func setTriage(_ id: String, _ triage: JSONValue?) {
        with { s in
            s.emails[id]?.triage = triage
            Self.log(&s, "Email", id)
        }
    }

    /// Moves a message as another device would.
    func setMailboxes(_ id: String, _ mailboxIds: Set<String>) {
        with { s in
            s.emails[id]?.mailboxIds = mailboxIds
            Self.log(&s, "Email", id)
            for m in mailboxIds { Self.log(&s, "Mailbox", m) }
        }
    }

    func destroy(_ id: String) {
        with { s in
            s.emails[id] = nil
            Self.log(&s, "Email", id)
        }
    }

    /// Forgets the change log, as a server restored into a new epoch would.
    func compactLog() { with { s in s.compactedThrough = s.seq } }

    /// The outbound extension's verdict on a submission (cf-mail-server `docs/extensions/outbound.md`). Accepted: the
    /// server's own Sent copy replaces the submitted Email. Failed: the Email goes back to Drafts with `$draft`.
    @discardableResult
    func finishSend(_ submissionId: String, _ state: String, error: String? = nil) -> String? {
        with { s in
            guard let sub = s.submissions[submissionId] else { return nil }
            var sent: String?
            if state == "accepted", let e = s.emails.removeValue(forKey: sub.emailId) {
                Self.log(&s, "Email", e.id)
                s.nextId += 1
                var copy = e
                copy.id = "e\(s.nextId)"
                copy.keywords.remove("$draft")
                s.emails[copy.id] = copy
                Self.log(&s, "Email", copy.id)
                sent = copy.id
            } else if state == "failed", var e = s.emails[sub.emailId] {
                e.mailboxIds = ["mb-drafts"]
                e.keywords.insert("$draft")
                s.emails[e.id] = e
                Self.log(&s, "Email", e.id)
            }
            s.sendStates[submissionId] = (state, error, sent)
            Self.log(&s, "EmailSubmission", submissionId)
            return sent
        }
    }

    /// An image load of a tracked send, as the tracker records it.
    @discardableResult
    func recordOpen(_ submissionId: String, source: String = "client", at: Date, device: String? = nil) -> String {
        with { s in
            s.nextId += 1
            let id = "te\(s.nextId)"
            s.trackingEvents[id] = (submissionId, at, source)
            s.trackingDevices[id] = device
            Self.log(&s, "TrackingEvent", id)
            Self.log(&s, "EmailSubmission", submissionId)
            return id
        }
    }

    static func trackingState(_ s: State, _ submissionId: String) -> String {
        guard s.tracked.contains(submissionId) else { return "notTracked" }
        let sources = Set(s.trackingEvents.values.filter { $0.submissionId == submissionId }.map(\.source))
        if !sources.isDisjoint(with: ["client", "proxy"]) { return "possibleOpen" }
        return sources.isEmpty ? "noSignal" : "automaticLoad"
    }

    static func log(_ s: inout State, _ type: String, _ id: String) {
        s.seq += 1
        s.log.append((type, id, s.seq))
    }

    // MARK: Transport

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let cut = with { s -> Bool in
            if request.httpMethod == "POST", let n = s.offlineAfter {
                if n <= 0 { s.offline = true; s.offlineAfter = nil } else { s.offlineAfter = n - 1 }
            }
            return s.offline
        }
        if cut { throw URLError(.notConnectedToInternet) }
        if request.httpMethod != "POST", let url = request.url, url.path().hasPrefix("/d/") {
            // /d/{accountId}/{blobId}/{name}: blob ids are "att-<emailId>-<index>".
            let parts = url.path().split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
            let hold = with { s -> Bool in s.downloads.append(url.path()); return s.holdDownloads }
            if hold {
                await downloadGate.wait()
                try Task.checkCancellation()
            }
            guard parts.count >= 3, request.value(forHTTPHeaderField: "Authorization") != nil else {
                return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            let blob = parts[2]
            let data: Data? = with { s in
                for e in s.emails.values { for (i, a) in e.attachments.enumerated() where "att-\(e.id)-\(i)" == blob { return a.data } }
                return nil
            }
            guard let data else { return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!) }
            return (data, ok)
        }
        if request.httpMethod == "POST", let url = request.url, url.path().hasPrefix("/u/") {
            guard request.value(forHTTPHeaderField: "Authorization") != nil else {
                return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            let data = request.httpBody ?? Data()
            let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            let maxUpload = with { $0.maxSizeUpload }
            if data.count > maxUpload {
                return (Data(#"{"type":"urn:ietf:params:jmap:error:limit","limit":"maxSizeUpload","status":413}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: 413, httpVersion: nil, headerFields: nil)!)
            }
            let (account, blobId) = with { s -> (String, String) in
                s.nextId += 1
                let id = "blob-\(s.nextId)"
                s.uploads.append((id, contentType, data))
                return (s.primaryAccount, id)
            }
            let body: JSONValue = ["accountId": .string(account), "blobId": .string(blobId),
                                   "type": .string(contentType), "size": .number(Double(data.count))]
            let created = HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (try JSONEncoder.jmap.encode(body), created)
        }
        if request.httpMethod != "POST" {
            var doc = session
            let override = with { s in s.sessionFetches += 1; return s.apiUrlOverride }
            if let override, case .object(var o) = doc { o["apiUrl"] = .string(override); doc = .object(o) }
            if let d = with({ $0.downloadUrlOverride }), case .object(var o) = doc { o["downloadUrl"] = .string(d); doc = .object(o) }
            return (try JSONEncoder.jmap.encode(doc), ok)
        }
        if with({ s in s.busyRequests > 0 ? { s.busyRequests -= 1; return true }() : false }) {
            let wait = with { $0.busyRetryAfterHeader } ?? String(with { $0.busyRetryAfter })
            let busy = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": wait])!
            return (Data(#"{"type":"about:blank","status":429}"#.utf8), busy)
        }
        let body = try JSONDecoder.jmap.decode(JSONValue.self, from: request.httpBody ?? Data())
        let calls = body["methodCalls"]?.array ?? []
        let names = calls.compactMap { $0.array?[0].string }
        if let held = with({ $0.holdMethod }), names.contains(held) {
            with { $0.holdMethod = nil }
            await methodGate.wait()
        }
        if names.contains("CalendarFeed/get"), with({ $0.holdFeedRetry && !$0.feedSets.isEmpty }) {
            await feedRetryGate.wait()
        }
        if calls.count > with({ $0.maxCallsInRequest }) {
            let bad = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"type":"urn:ietf:params:jmap:error:limit","limit":"maxCallsInRequest","status":400}"#.utf8), bad)
        }
        let using = Set(body["using"]?.array?.compactMap(\.string) ?? [])
        let (failBefore, dropAfter) = with { s in
            s.requests.append(names)
            s.usings.append(using)
            return (s.failBefore, s.dropAfter)
        }
        if !failBefore.isDisjoint(with: names) { throw URLError(.timedOut) }
        let early = with { s -> Int? in
            if !s.cutBefore.isDisjoint(with: names) { return 0 }
            if !s.unauthorizedFor.isDisjoint(with: names) { return 401 }
            if s.timeOutIdOnlyGet, names == ["Email/get"], calls.first?.array?[1]["properties"] == ["id"] {
                s.timeOutIdOnlyGet = false
                return 408
            }
            if let max = s.maxSizeRequest, names.contains("Email/set"), (request.httpBody?.count ?? 0) > max { return 413 }
            return nil
        }
        switch early {
        case 0: throw URLError(.notConnectedToInternet)
        case 408: throw URLError(.timedOut)
        case let status?: return (Data(#"{"type":"about:blank"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        case nil: break
        }
        let cutNow = with { s -> Bool in
            guard names.contains("Email/set"), let n = s.offlineAfterEmailSets else { return false }
            if n <= 0 { s.offline = true; s.offlineAfterEmailSets = nil; return true }
            s.offlineAfterEmailSets = n - 1
            return false
        }
        if cutNow { throw URLError(.notConnectedToInternet) }
        let refused = with { s -> Bool in
            guard let m = names.first(where: { (s.unavailable[$0] ?? 0) > 0 }) else { return false }
            s.unavailable[m]! -= 1
            return true
        }
        if refused {
            let moved = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"type":"about:blank","status":503,"detail":"account moved; retry"}"#.utf8), moved)
        }
        if request.value(forHTTPHeaderField: Self.lateHeader) == nil, let late = with({ s in names.compactMap { s.commitLate[$0] }.max() }) {
            var arrived = request
            arrived.setValue("1", forHTTPHeaderField: Self.lateHeader)
            let answer = Mutex<Result<(Data, HTTPURLResponse), any Error>?>(nil)
            Task.detached { [self, arrived] in
                try? await Task.sleep(for: late)
                let r: Result<(Data, HTTPURLResponse), any Error>
                do { r = .success(try await self.send(arrived)) } catch { r = .failure(error) }
                answer.withLock { $0 = r }
            }
            while true {
                if let r = answer.withLock({ $0 }) { return try r.get() }
                if Task.isCancelled { throw URLError(.cancelled) }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        if let wait = with({ s in names.compactMap { s.slow[$0] }.max() }) { try await Task.sleep(for: wait) }
        // As Stalwart does (spike C6): an escaped slash in a result reference fails it.
        if String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains(#"\/"#) {
            let bad = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"type":"about:blank","status":400,"detail":"escaped slash"}"#.utf8), bad)
        }
        // As Stalwart does (spike C6): an empty filter object fails the whole request.
        if calls.contains(where: { $0.array?[1]["filter"].map { $0 == .object([:]) } == true }) {
            let bad = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"type":"about:blank","status":400,"detail":"One or multiple parameters could not be parsed."}"#.utf8), bad)
        }
        var responses: [JSONValue] = []
        var results: [String: JSONValue] = [:]
        var resultNames: [String: String] = [:]
        let advertised = Set(session["capabilities"]?.object.map { Array($0.keys) } ?? [])
        for call in calls {
            guard let a = call.array, a.count == 3, let name = a[0].string, var args = a[1].object, let id = a[2].string
            else { continue }
            var badReference = false
            for (k, v) in args where k.hasPrefix("#") {
                // RFC 8620 section 3.7: the reference names the method whose result it reads.
                if let ref = v["resultOf"]?.string, v["name"]?.string != resultNames[ref] { badReference = true }
                args[String(k.dropFirst())] = resolve(v, results)
                args[k] = nil
            }
            if badReference {
                responses.append(["error", ["type": "invalidResultReference"], .string(id)])
                continue
            }
            if let type = with({ $0.methodErrors[name] }) {
                responses.append(["error", ["type": .string(type)], .string(id)])
                continue
            }
            // As cf-mail-server does: a method or property whose capability isn't in `using` is refused.
            if let refusal = Self.refusal(name, args, using: using, advertised: advertised) ?? with({ Self.accountRefusal(name, args, $0) }) {
                responses.append(["error", ["type": .string(refusal)], .string(id)])
                continue
            }
            for (rName, var rArgs) in handle(name, args) {
                if rName == name { rArgs = Self.withoutUnasked(name, rArgs, args: args, using: using) }
                responses.append([.string(rName), rArgs, .string(id)])
                if rName == name { results[id] = rArgs; resultNames[id] = name }
                if name == "Email/get" {
                    with { s in
                        guard let hook = s.submitAfterGetOf, args["ids"]?.array?.contains(.string(hook.getId)) == true else { return }
                        s.submitAfterGetOf = nil
                        s.submissions["s-late"] = (hook.emailId, "id-me")
                        Self.log(&s, "EmailSubmission", "s-late")
                    }
                }
                if name == "EmailSubmission/query" {
                    with { s in
                        guard let emailId = s.submitAfterQuery else { return }
                        s.submitAfterQuery = nil
                        s.submissions["s-between"] = (emailId, "id-me")
                        Self.log(&s, "EmailSubmission", "s-between")
                    }
                }
                if name == "Email/query", args["filter"]?["inMailbox"] == nil {
                    with { s in
                        let n = s.destroyAfterKeyedQuery
                        guard n > 0 else { return }
                        s.destroyAfterKeyedQuery = 0
                        for v in (rArgs["ids"]?.array ?? []).prefix(n) {
                            if let i = v.string { s.emails[i] = nil; Self.log(&s, "Email", i) }
                        }
                    }
                }
            }
        }
        with { s in
            if names.contains("EmailSubmission/query"), let emailId = s.submitAfterCheck {
                s.submitAfterCheck = nil
                s.submissions["s-late"] = (emailId, "id-me")
                Self.log(&s, "EmailSubmission", "s-late")
            }
            if let f = s.fileAfterGet, names.contains("Email/get"),
               calls.contains(where: { $0.array?[1]["ids"]?.array?.contains(.string(f.id)) == true }) {
                s.fileAfterGet = nil
                s.emails[f.id]?.mailboxIds = f.mailboxIds
                Self.log(&s, "Email", f.id)
            }
        }
        if !dropAfter.isDisjoint(with: names) { throw URLError(.timedOut) }
        // RFC 8620 §3.4: sessionState changes only when the Session object does.
        return (try JSONEncoder.jmap.encode(["methodResponses": .array(responses), "sessionState": session["state"] ?? "0"] as JSONValue), ok)
    }

    /// Marks a `commitLate` request that has reached the server.
    static let lateHeader = "X-Fake-Arrived"

    /// The error for a call that uses a capability the request's `using` or the server lacks (RFC 8620 section 3.6.2).
    static func refusal(_ name: String, _ args: [String: JSONValue], using: Set<String>, advertised: Set<String>) -> String? {
        func lacks(_ c: String) -> Bool { !using.contains(c) || !advertised.contains(c) }
        let method: String? = switch name.split(separator: "/").first.map(String.init) ?? "" {
        case "Email", "Mailbox", "Thread", "SearchSnippet": Capability.mail
        case "EmailSubmission", "Identity": Capability.submission
        case "Setting": Capability.settings
        case "PushDevice": Capability.apns
        case "Triage", "TriageCorrection", "TriageSuggestion": Capability.triage
        case "TrackingEvent": Capability.tracking
        case "CalendarFeed", "EventAlert": Capability.calendar
        case "Snooze": Capability.snooze
        case "ThreadNote": Capability.threadNotes
        case "VacationResponse": Capability.vacationResponse
        case "SpamRule": Capability.spam
        default: nil
        }
        if let method, lacks(method) { return "unknownMethod" }
        if name == "Email/unsubscribe", lacks(Capability.unsubscribe) { return "unknownMethod" }
        // `track` exists only in a request that names tracking.
        if name == "EmailSubmission/set", args["update"]?.object?.values.contains(where: { $0["track"] != nil }) == true,
           lacks(Capability.tracking) { return "invalidArguments" }
        let properties = args["properties"]?.array?.compactMap(\.string) ?? []
        if properties.contains("triage"), lacks(Capability.triage) { return "invalidArguments" }
        if properties.contains("authResult") || properties.contains("duplicateOf"), lacks(Capability.facts) { return "invalidArguments" }
        return nil
    }

    /// The error for a call the named account can't take (RFC 8620 section 3.6.2): submission methods on a mail account
    /// whose submission is another account's, and extension properties on one without them.
    static func accountRefusal(_ name: String, _ args: [String: JSONValue], _ s: State) -> String? {
        guard args["accountId"]?.string == s.primaryAccount else { return nil }
        if name.hasPrefix("EmailSubmission/"), let other = s.submissionAccount, other != s.primaryAccount {
            return "accountNotSupportedByMethod"
        }
        let properties = args["properties"]?.array?.compactMap(\.string) ?? []
        if s.extensionsOnOtherAccount, properties.contains("triage") { return "invalidArguments" }
        return nil
    }

    /// Drops what a call didn't ask for: on `Email/get`, every property `properties` doesn't list (and `triage`
    /// unless it does), and body values unless a `fetch…BodyValues` asks for them (RFC 8621 section 4.2); the
    /// outbound extension's submission properties unless `using` has it.
    static func withoutUnasked(_ name: String, _ r: JSONValue, args: [String: JSONValue], using: Set<String>) -> JSONValue {
        let properties = args["properties"]?.array?.compactMap(\.string)
        var drop: [String] = []
        var keep: Set<String>?
        switch name {
        case "Email/get":
            if properties?.contains("triage") != true { drop = ["triage"] }
            if let properties { keep = Set(properties + ["id"]) }
            let values = ["fetchTextBodyValues", "fetchHTMLBodyValues", "fetchAllBodyValues"].contains { args[$0] == true }
            if !values { drop.append("bodyValues") }
        case "EmailSubmission/get":
            drop = using.contains(Capability.outbound) ? [] : ["sendState", "sendError", "sentEmailId"]
            if !using.contains(Capability.tracking) { drop.append("trackingState") }
        // RFC 8620 section 5.1: only the properties asked for, and the id.
        case "Mailbox/get": if let properties { keep = Set(properties + ["id"]) }
        default: break
        }
        guard !drop.isEmpty || keep != nil, case .object(var o) = r, let list = o["list"]?.array else { return r }
        o["list"] = .array(list.map { item in
            guard case .object(var e) = item else { return item }
            for k in drop { e[k] = nil }
            if let keep { e = e.filter { keep.contains($0.key) } }
            return .object(e)
        })
        return .object(o)
    }

    private func resolve(_ ref: JSONValue, _ results: [String: JSONValue]) -> JSONValue {
        guard let id = ref["resultOf"]?.string, let path = ref["path"]?.string, let r = results[id] else { return [] }
        return r[String(path.dropFirst())] ?? []
    }

    var session: JSONValue {
        var capabilities: [String: JSONValue] = [
            "urn:ietf:params:jmap:core": ["maxCallsInRequest": .number(Double(with { $0.maxCallsInRequest })), "maxObjectsInGet": .number(Double(with { $0.maxObjectsInGet })),
                                          "maxObjectsInSet": .number(Double(with { $0.maxObjectsInSet })), "maxSizeUpload": .number(Double(with { $0.maxSizeUpload }))],
            "urn:ietf:params:jmap:mail": [:],
            "urn:ietf:params:jmap:submission": with({ $0.maxDelayedSend }) > 0 ? ["maxDelayedSend": .number(Double(with { $0.maxDelayedSend }))] : [:],
        ]
        if let max = with({ $0.maxSizeRequest }), case .object(var core) = capabilities["urn:ietf:params:jmap:core"] {
            core["maxSizeRequest"] = .number(Double(max))
            capabilities["urn:ietf:params:jmap:core"] = .object(core)
        }
        if with({ $0.outbound }) { capabilities["https://alexmiller.net/jmap/outbound"] = [:] }
        if with({ $0.triage }) { capabilities["https://alexmiller.net/jmap/triage"] = [:] }
        if with({ $0.settingsCapability }) { capabilities["https://alexmiller.net/jmap/settings"] = [:] }
        if with({ $0.tracking }) { capabilities[Capability.tracking] = [:] }
        if with({ $0.unsubscribeStatus != nil }) { capabilities[Capability.unsubscribe] = [:] }
        if with({ $0.snooze }) { capabilities[Capability.snooze] = [:] }
        if with({ $0.threadNotes }) { capabilities[Capability.threadNotes] = [:] }
        if with({ $0.vacationResponse }) { capabilities[Capability.vacationResponse] = [:] }
        if with({ $0.spam }) { capabilities[Capability.spam] = [:] }
        var accountCapabilities: [String: JSONValue] = [:]
        if with({ $0.maxDelayedSend }) > 0 {
            accountCapabilities[Capability.submission] = ["maxDelayedSend": .number(Double(with { $0.maxDelayedSend }))]
        }
        let account = with { $0.primaryAccount }
        // The extensions are account capabilities too, as cf-mail-server lists them (`src/jmap/routes.ts`).
        var extensions: [String: JSONValue] = [:]
        for c in [Capability.outbound, Capability.triage, Capability.settings, Capability.snooze, Capability.unsubscribe,
                  Capability.threadNotes, Capability.vacationResponse, Capability.spam] where capabilities[c] != nil { extensions[c] = [:] }
        if with({ $0.orders }) { extensions[Capability.triage] = ["orders": true] }
        if with({ $0.review != nil }) { extensions[Capability.triage] = ["splitReview": true] }
        if with({ $0.contextualImport }) { extensions[Capability.triage] = ["contextualImport": true] }
        if capabilities[Capability.tracking] != nil { extensions[Capability.tracking] = ["retentionDays": 180] }
        let elsewhere = with { $0.extensionsOnOtherAccount }
        if let enabled = with({ $0.apnsCapability }) {
            capabilities["https://alexmiller.net/jmap/apns"] = [:]
            let apns: JSONValue = ["maxDevices": 20, "enabled": .bool(enabled)]
            if elsewhere { extensions["https://alexmiller.net/jmap/apns"] = apns } else { accountCapabilities["https://alexmiller.net/jmap/apns"] = apns }
        }
        if let events = with({ $0.calendarEventAlerts }) {
            capabilities[Capability.calendar] = [:]
            extensions[Capability.calendar] = ["guestHoldSeconds": 10, "eventAlerts": .bool(events), "feeds": .bool(with { $0.calendarFeeds }),
                                                "feedCreationId": .bool(with { $0.feedCreationId }), "maxFeeds": 20, "minFeedIntervalMinutes": 15, "dedupKey": false]
        }
        if !elsewhere { accountCapabilities.merge(extensions) { $1 } }
        return [
            "capabilities": .object(capabilities),
            "accounts": .object([account: ["name": "Test", "isPersonal": true, "isReadOnly": false,
                                           "accountCapabilities": .object(accountCapabilities)]]
                .merging(elsewhere ? ["acct-ext": ["name": "Shared", "isPersonal": false, "isReadOnly": false,
                                                    "accountCapabilities": .object(extensions)]] : [:]) { $1 }),
            "primaryAccounts": ["urn:ietf:params:jmap:mail": .string(account), "urn:ietf:params:jmap:submission": .string(with { $0.submissionAccount } ?? account)],
            "username": "me@example.test",
            "apiUrl": .string(base.appending(path: "api").absoluteString),
            "downloadUrl": "https://jmap.example.test/d/{accountId}/{blobId}/{name}",
            "uploadUrl": "https://jmap.example.test/u/{accountId}/",
            "state": "0",
        ]
    }

    // MARK: Methods

    private func handle(_ name: String, _ args: [String: JSONValue]) -> [(String, JSONValue)] {
        with { s in
            let parts = name.split(separator: "/").map(String.init)
            let (type, method) = (parts[0], parts[1])
            let state = JSONValue.string(String(s.seq))
            switch (type, method) {
            case (_, "changes"):
                let since = Int(args["sinceState"]?.string ?? "") ?? -1
                if since <= s.compactedThrough {
                    return [("error", ["type": "cannotCalculateChanges"])]
                }
                let max = args["maxChanges"]?.int ?? 1000
                let entries = s.log.filter { $0.type == type && $0.seq > since }.prefix(max)
                let upTo = entries.count == max ? entries.last!.seq : s.seq
                var created: [String] = [], updated: [String] = [], destroyed: [String] = []
                for id in Set(entries.map(\.id)) {
                    let exists = Self.exists(s, type, id)
                    if !exists { destroyed.append(id) } else if s.log.first(where: { $0.type == type && $0.id == id })!.seq > since {
                        created.append(id)
                    } else { updated.append(id) }
                }
                return [(name, [
                    "accountId": "acct", "oldState": .string(String(since)), "newState": .string(String(upTo)),
                    "hasMoreChanges": .bool(upTo < s.seq && entries.count == max),
                    "created": .strings(created.sorted()), "updated": .strings(updated.sorted()),
                    "destroyed": .strings(destroyed.sorted()),
                ])]
            case ("Email", "unsubscribe"):
                s.unsubscribeCalls.append(args)
                return [(name, ["accountId": .string(s.primaryAccount), "emailId": args["emailId"] ?? .null,
                                "status": .string(s.unsubscribeStatus ?? "unavailable")])]
            case ("Mailbox", "get"):
                let asked = args["ids"]?.array?.compactMap(\.string)
                let list: [JSONValue] = s.mailboxes.sorted { $0.key < $1.key }.filter { asked?.contains($0.key) ?? true }.map { id, m in
                    ["id": .string(id), "name": .string(m.name), "role": m.role.map { .string($0) } ?? .null,
                     "totalEmails": .number(Double(s.emails.values.filter { $0.mailboxIds.contains(id) }.count)),
                     "unreadEmails": 0]
                }
                if s.emailChangeAfterMailboxGet { s.emailChangeAfterMailboxGet = false; Self.log(&s, "Email", "moving") }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list), "notFound": .strings((asked ?? []).filter { s.mailboxes[$0] == nil })])]
            case ("Identity", "get"):
                func identityJSON(_ id: String, _ email: String) -> JSONValue {
                    var obj: [String: JSONValue] = ["id": .string(id), "name": "Me", "email": .string(email)]
                    if let sig = s.identitySignatures[id] {
                        obj["textSignature"] = .string(sig.text)
                        obj["htmlSignature"] = .string(sig.html)
                    }
                    return .object(obj)
                }
                let more = s.moreIdentities.map { identityJSON($0.id, $0.email) }
                return [(name, ["accountId": "acct", "state": state,
                                "list": .array([identityJSON("id-me", "me@example.test")] + more), "notFound": []])]
            case ("Identity", "set"):
                if s.refuseIdentitySet { return [("error", ["type": "forbidden"])] }
                let valid = Set(["id-me"] + s.moreIdentities.map(\.id))
                var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
                for (id, patch) in args["update"]?.object ?? [:] {
                    guard valid.contains(id) else { notUpdated[id] = ["type": "notFound"]; continue }
                    var current = s.identitySignatures[id] ?? ("", "")
                    if let t = patch["textSignature"]?.string { current.text = t }
                    if let h = patch["htmlSignature"]?.string { current.html = h }
                    s.identitySignatures[id] = current
                    Self.log(&s, "Identity", id)
                    updated[id] = .null
                }
                return [(name, ["accountId": "acct", "updated": .object(updated), "notUpdated": .object(notUpdated)])]
            case ("EmailSubmission", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? Array(s.submissions.keys)
                // RFC 8620 section 5.1: more ids than maxObjectsInGet is an error.
                if ids.count > s.maxObjectsInGet { return [("error", ["type": "requestTooLarge"])] }
                let list: [JSONValue] = ids.compactMap { id in
                    s.submissions[id].map { sub in
                        let st = s.sendStates[id]
                        let pendingUndo = (st?.state == "queued" || st?.state == "held") && !s.canceled.contains(id)
                        var o: [String: JSONValue] = ["id": .string(id), "emailId": .string(sub.emailId),
                                                      "identityId": .string(sub.identityId),
                                                      "undoStatus": s.canceled.contains(id) ? "canceled" : (pendingUndo ? "pending" : "final")]
                        if let threadId = s.emails[sub.emailId]?.threadId { o["threadId"] = .string(threadId) }
                        if let sendAt = s.submissionSendAt[id] { o["sendAt"] = .string(sendAt) }
                        if let st {
                            o["sendState"] = .string(st.state)
                            o["sendError"] = st.error.map(JSONValue.string) ?? .null
                            o["sentEmailId"] = st.sentEmailId.map(JSONValue.string) ?? .null
                        }
                        if s.tracking {
                            o["trackingState"] = .string(Self.trackingState(s, id))
                            o["track"] = .bool(s.tracked.contains(id) && !s.untracked.contains(id))
                        }
                        return .object(o)
                    }
                }
                return [(name, ["accountId": "acct", "state": .string(Self.submissionState(s)), "list": .array(list),
                                "notFound": .strings(ids.filter { s.submissions[$0] == nil })])]
            case ("EmailSubmission", "query"):
                var all = (Array(s.submissions.keys) + Array(s.ghostSubmissions.keys)).sorted()
                // RFC 8621 section 7.3: the `emailIds` filter condition.
                if let emails = args["filter"]?["emailIds"]?.array?.compactMap(\.string) {
                    all = all.filter { emails.contains(s.submissions[$0]?.emailId ?? s.ghostSubmissions[$0] ?? "") }
                }
                let position = min(args["position"]?.int ?? 0, all.count)
                let (limit, clamped) = Self.limit(args, s)
                let page = all.dropFirst(position).prefix(limit ?? all.count)
                var out: [String: JSONValue] = ["accountId": "acct", "ids": .strings(Array(page)), "position": .number(Double(position)),
                                                "queryState": .string(String(s.log.filter { $0.type == "EmailSubmission" }.count))]
                if clamped, let limit { out["limit"] = .number(Double(limit)) }
                if s.submissionsMove { Self.log(&s, "EmailSubmission", "moving") }
                return [(name, .object(out))]
            case ("Email", "get"):
                s.emailGetProperties.append(args["properties"]?.array?.compactMap(\.string))
                let ids = args["ids"]?.array?.compactMap(\.string) ?? Array(s.emails.keys)
                if ids.count > s.maxObjectsInGet { return [("error", ["type": "requestTooLarge"])] }
                let found = ids.compactMap { s.emails[$0] }
                let list: [JSONValue] = (s.reverseGets ? found.reversed() : found).map { Self.json($0) }
                let notFound = ids.filter { s.emails[$0] == nil }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list), "notFound": .strings(notFound)])]
            case ("Email", "query"):
                var list = Array(s.emails.values)
                if let f = args["filter"] { list = list.filter { Self.matches($0, f) } }
                list.sort { ($0.receivedAt, $0.id) > ($1.receivedAt, $1.id) }
                if args["collapseThreads"] == true {
                    var seen = Set<String>()
                    list = list.filter { seen.insert($0.threadId).inserted }
                }
                let (asked, clamped) = Self.limit(args, s)
                let limit = asked ?? list.count
                var position = args["position"]?.int ?? 0
                if let anchor = args["anchor"]?.string {
                    guard let i = list.firstIndex(where: { $0.id == anchor }) else { return [("error", ["type": "anchorNotFound"])] }
                    position = max(0, i + (args["anchorOffset"]?.int ?? 0))
                }
                let page = list.dropFirst(position).prefix(limit)
                // The listing changes with any Email change (RFC 8620 section 5.5).
                let queryState = String(s.log.last { $0.type == "Email" }?.seq ?? 0)
                var out: [String: JSONValue] = ["accountId": "acct", "ids": .strings(page.map(\.id)), "position": .number(Double(position)),
                                                "queryState": .string(queryState)]
                if clamped { out["limit"] = .number(Double(limit)) }
                if position == 0, args["filter"]?["after"] != nil, !s.destroyAfterFirstPage.isEmpty {
                    for id in s.destroyAfterFirstPage { s.emails[id] = nil; Self.log(&s, "Email", id) }
                    s.destroyAfterFirstPage = []
                }
                if args["filter"]?["after"] != nil, s.afterQueriesMove { Self.log(&s, "Email", "moving") }
                if args["filter"]?["inMailbox"] != nil, s.mailboxQueriesMove { Self.log(&s, "Email", "moving") }
                if args["filter"]?["after"] != nil, page.isEmpty, s.offlineAfterAfterQuery {
                    s.offlineAfterAfterQuery = false
                    s.offline = true
                }
                return [(name, .object(out))]
            case ("Email", "set"):
                let objects = (args["create"]?.object?.count ?? 0) + (args["update"]?.object?.count ?? 0) + (args["destroy"]?.array?.count ?? 0)
                if objects > s.maxObjectsInSet { return [("error", ["type": "requestTooLarge"])] }
                // RFC 8620 section 5.3: a state other than the current one is refused whole.
                if let expected = args["ifInState"]?.string, expected != String(s.seq) { return [("error", ["type": "stateMismatch"])] }
                return [(name, Self.emailSet(&s, args))]
            case ("EmailSubmission", "set"):
                // RFC 8620 section 5.3: a state other than the current one is refused whole.
                if let expected = args["ifInState"]?.string, expected != Self.submissionState(s) { return [("error", ["type": "stateMismatch"])] }
                var created: [String: JSONValue] = [:]
                var notCreated: [String: JSONValue] = [:]
                var createdIds: [String: String] = [:]
                for (cid, v) in args["create"]?.object ?? [:] {
                    s.submissionCreates.append(v)
                    if let type = s.notCreatedOnce {
                        s.notCreatedOnce = nil
                        notCreated[cid] = ["type": .string(type)]
                        continue
                    }
                    // cf-mail-server's idempotent create: a key or alias already in the ledger repeats that submission.
                    let keys = s.outbound ? ([v["idempotencyKey"]?.string].compactMap { $0 }
                        + (v["idempotencyAliases"]?.array?.compactMap(\.string) ?? [])) : []
                    // An account without the outbound extension doesn't know its properties.
                    if s.extensionsOnOtherAccount, v["idempotencyKey"] != nil {
                        notCreated[cid] = ["type": "invalidProperties", "properties": ["idempotencyKey"]]
                        continue
                    }
                    let ledger = s.idempotency
                    if let prior = keys.compactMap({ ledger[$0] }).first {
                        let state = s.sendStates[prior]?.state ?? "queued"
                        created[cid] = ["id": .string(prior), "undoStatus": ["queued", "held"].contains(state) ? "pending" : "final"]
                        continue
                    }
                    // RFC 8621 section 7.5: the Email and the Identity must both exist.
                    let identities = ["id-me"] + s.moreIdentities.map(\.id)
                    guard let emailId = v["emailId"]?.string, s.emails[emailId] != nil,
                          let identityId = v["identityId"]?.string, identities.contains(identityId) else {
                        notCreated[cid] = ["type": "invalidProperties"]
                        continue
                    }
                    s.nextId += 1
                    let id = "s\(s.nextId)"
                    s.submissions[id] = (emailId, v["identityId"]?.string ?? "")
                    let params = v["envelope"]?["mailFrom"]?["parameters"]
                    let holdFor = params?["HOLDFOR"]?.string.flatMap(Int.init)
                    let holdUntil = params?["HOLDUNTIL"]?.string
                    let delayed = s.maxDelayedSend > 0 && (holdFor != nil || holdUntil != nil)
                    if let holdUntil {
                        s.submissionSendAt[id] = holdUntil
                    } else if let holdFor, delayed {
                        s.submissionSendAt[id] = JMAPDate.format(Date().addingTimeInterval(TimeInterval(holdFor)))
                    }
                    if s.outbound || delayed { s.sendStates[id] = ("queued", nil, nil) }
                    if s.tracking, v["track"] == true { s.tracked.insert(id) }
                    for k in keys { s.idempotency[k] = id }
                    Self.log(&s, "EmailSubmission", id)
                    var createdObj: [String: JSONValue] = ["id": .string(id), "undoStatus": s.outbound || delayed ? "pending" : "final"]
                    if let threadId = s.emails[emailId]?.threadId { createdObj["threadId"] = .string(threadId) }
                    if let sendAt = s.submissionSendAt[id] { createdObj["sendAt"] = .string(sendAt) }
                    created[cid] = .object(createdObj)
                    createdIds[cid] = id
                }
                // RFC 8621 section 7.5: only `undoStatus: canceled` may be set, and only while the send can be stopped
                // (cf-mail-server: `queued` or `held`).
                var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
                for (id, patch) in args["update"]?.object ?? [:] {
                    guard s.submissions[id] != nil else { notUpdated[id] = ["type": "notFound"]; continue }
                    // tracking.md: `track: false`, alone in its patch, stops recording.
                    if patch["track"] != nil {
                        guard s.tracking, patch == ["track": false] else { notUpdated[id] = ["type": "invalidProperties"]; continue }
                        if s.tracked.contains(id) { s.untracked.insert(id) }
                        Self.log(&s, "EmailSubmission", id)
                        updated[id] = .null
                        continue
                    }
                    guard patch == ["undoStatus": "canceled"] else { notUpdated[id] = ["type": "invalidProperties"]; continue }
                    if let type = s.refuseCancel { notUpdated[id] = ["type": .string(type)]; continue }
                    let state = s.sendStates[id]?.state ?? "final"
                    guard ["queued", "held"].contains(state) else { notUpdated[id] = ["type": "cannotUnsend"]; continue }
                    s.canceled.insert(id)
                    s.sendStates[id] = ("canceled", nil, nil)
                    Self.log(&s, "EmailSubmission", id)
                    updated[id] = .null
                }
                var out: [(String, JSONValue)] = [(name, ["accountId": "acct", "created": .object(created),
                                                          "notCreated": .object(notCreated), "updated": .object(updated),
                                                          "notUpdated": .object(notUpdated)])]
                if let onSuccess = args["onSuccessUpdateEmail"]?.object {
                    var update: [String: JSONValue] = [:]
                    for (ref, patch) in onSuccess {
                        let resolved = ref.hasPrefix("#") ? createdIds[String(ref.dropFirst())] : (updated[ref] != nil ? ref : nil)
                        guard let id = resolved, let sub = s.submissions[id] else { continue }
                        update[sub.emailId] = patch
                    }
                    out.append(("Email/set", Self.emailSet(&s, ["update": .object(update)])))
                }
                return out
            case ("Triage", "classifications"):
                guard let config = s.classifications else { return [("error", ["type": "unknownMethod"])] }
                return [(name, config)]
            case ("Triage", "previewSplits"):
                s.previewDevice = args["device"]?.string
                let items: [JSONValue] = s.emails.values
                    .sorted { $0.receivedAt > $1.receivedAt }
                    .prefix(args["limit"]?.int ?? 15)
                    .map { e in
                        .object([
                            "emailId": .string(e.id),
                            "subject": .string(e.subject),
                            "from": .string(e.from),
                            "currentCategory": .string(e.triage?["category"]?.string ?? "other"),
                            "currentImportance": .string(e.triage?["importance"]?.string ?? "normal"),
                            "proposedCategory": .string("admin"),
                            "proposedImportance": .string("normal"),
                            "confidence": .number(0.91),
                            "actionRequired": .bool(false),
                            "reason": .string("ai: matched Admin description"),
                            "source": .string("ai"),
                            "matches": ["admin", "travel"],
                            "placements": [["id": "admin", "name": "Admin", "rollupId": "docs", "rollup": "Documents"]],
                            "changed": .bool((e.triage?["category"]?.string ?? "other") != "admin"),
                            "manuallyCorrected": .bool(false),
                        ])
                    }
                return [(name, ["accountId": "acct", "splitsVersion": "s1", "model": "test", "items": .array(items), "counts": ["admin": .number(Double(items.count))], "overlap": .number(Double(items.count))])]
            case ("Triage", "review"):
                guard let review = s.review, !s.agent else { return [("error", ["type": "forbidden"])] }
                return [(name, review)]
            case ("Triage", "answer"):
                if s.reviewStale { return [("error", ["type": "stateMismatch"])] }
                s.answers.append(args)
                return [(name, ["accountId": .string(s.primaryAccount), "accepted": true, "emailId": args["emailId"] ?? .null])]
            case ("Triage", "retriage"):
                if s.agent { return [("error", ["type": "forbidden"])] }
                return [(name, ["accountId": "acct", "queued": .bool(true), "rulesVersion": .number(8), "splitsVersion": "s1"])]
            case ("TriageCorrection", "set"):
                var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:]
                for (key, c) in args["create"]?.object ?? [:] {
                    guard let emailId = c["emailId"]?.string, s.emails[emailId] != nil else {
                        notCreated[key] = ["type": "invalidProperties", "description": "emailId"]; continue
                    }
                    s.triageCorrections.append(c.object ?? [:])
                    // The email is re-triaged at once, and a sender correction clears its pending suggestions.
                    var t = s.emails[emailId]!.triage?.object ?? [:]
                    if let cat = c["category"] { t["category"] = cat }
                    if let imp = c["importance"] {
                        t["importance"] = imp
                        if imp.string == "high" {
                            s.emails[emailId]!.keywords.insert("$important")
                        } else {
                            s.emails[emailId]!.keywords.remove("$important")
                        }
                    }
                    t["reason"] = "corrected"
                    s.emails[emailId]!.triage = .object(t)
                    Self.log(&s, "Email", emailId)
                    if c["scope"]?.string == "sender" {
                        let sender = s.emails[emailId]!.from.lowercased()
                        for (id, v) in s.triageSuggestions where v["sender"]?.string == sender { s.triageSuggestions[id] = nil }
                    }
                    s.nextId += 1
                    created[key] = ["id": .string("tc\(s.nextId)")]
                }
                return [(name, ["accountId": "acct", "created": .object(created), "notCreated": .object(notCreated)])]
            case ("TriageSuggestion", "query"):
                let all = s.triageSuggestions.keys.sorted()
                guard let size = s.triagePage else { return [(name, ["accountId": "acct", "ids": .strings(all), "position": 0])] }
                let position = args["position"]?.int ?? 0
                let page = Array(all.dropFirst(position).prefix(size))
                if position == 0, let add = s.triageAddAfterFirstPage {
                    s.triageAddAfterFirstPage = nil
                    s.triageSuggestions[add.id] = add.value
                }
                return [(name, ["accountId": "acct", "ids": .strings(page), "position": .number(Double(position)),
                                "total": .number(Double(s.triageSuggestions.count))])]
            case ("TriageSuggestion", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? s.triageSuggestions.keys.sorted()
                let list: [JSONValue] = ids.compactMap { id in s.triageSuggestions[id].map { .object($0.merging(["id": .string(id)]) { $1 }) } }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list), "notFound": []])]
            case ("TriageSuggestion", "set"):
                var destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
                for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
                    if s.triageSuggestions.removeValue(forKey: id) != nil { destroyed.append(id) } else { notDestroyed[id] = ["type": "notFound"] }
                }
                return [(name, ["accountId": "acct", "destroyed": .strings(destroyed), "notDestroyed": .object(notDestroyed)])]
            case ("Setting", "query"):
                let key = args["filter"]?["key"]?.string
                let ids = s.settings.filter { key == nil || $0.value.key == key }.keys.sorted()
                return [(name, ["accountId": "acct", "ids": .strings(ids), "position": 0])]
            case ("Setting", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? Array(s.settings.keys)
                let list: [JSONValue] = ids.compactMap { id in
                    s.settings[id].map { ["id": .string(id), "key": .string($0.key), "value": $0.value] }
                }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list),
                                "notFound": .strings(ids.filter { s.settings[$0] == nil })])]
            case ("Setting", "set"):
                if let expected = args["ifInState"], expected != state {
                    return [("error", ["type": "stateMismatch"])]
                }
                return [(name, Self.settingSet(&s, args))]
            case ("PushDevice", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? s.pushDevices.keys.sorted()
                let list: [JSONValue] = ids.compactMap { id in s.pushDevices[id].map { .object($0.merging(["id": .string(id)]) { $1 }) } }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list),
                                "notFound": .strings(ids.filter { s.pushDevices[$0] == nil })])]
            case ("PushDevice", "set"):
                return [(name, Self.pushDeviceSet(&s, args))]
            case ("CalendarFeed", "get"):
                let list: [JSONValue] = s.feeds.keys.sorted().map { id in .object(s.feeds[id]!.merging(["id": .string(id), "url": .null]) { $1 }) }
                return [(name, ["accountId": "acct", "state": .string("f\(s.feeds.count)"), "list": .array(list), "notFound": []])]
            case ("CalendarFeed", "set"):
                // calendar.md, Type: CalendarFeed: https only, a name, at most 20.
                s.feedSets.append(args)
                if let expected = args["ifInState"]?.string, expected != "f\(s.feeds.count)" {
                    return [("error", ["type": "stateMismatch"])]
                }
                var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:], updated: [String: JSONValue] = [:]
                var notUpdated: [String: JSONValue] = [:], destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
                for (cid, v) in args["create"]?.object ?? [:] {
                    guard s.calendarFeeds else { notCreated[cid] = ["type": "forbidden"]; continue }
                    guard let url = v["url"]?.string.flatMap(URL.init(string:)), url.scheme == "https", let host = url.host, host.hasSuffix(".example.com"),
                          v["name"]?.string?.isEmpty == false else { notCreated[cid] = ["type": "invalidProperties"]; continue }
                    if let key = v["creationId"]?.string,
                       s.feedAlreadyGone || s.feeds.values.contains(where: { $0["creationId"]?.string == key }) {
                        notCreated[cid] = ["type": "alreadyExists"]; continue
                    }
                    guard s.feeds.count < 20 else { notCreated[cid] = ["type": "overQuota"]; continue }
                    s.nextId += 1
                    let id = "feed\(s.nextId)"
                    s.feeds[id] = ["creationId": v["creationId"] ?? .null, "urlHost": .string(host), "name": v["name"]!, "color": v["color"] ?? .null,
                                   "calendarHref": .string("/dav/calendars/acct/feed-\(id)/"), "intervalMinutes": v["intervalMinutes"] ?? 15,
                                   "alerts": v["alerts"] ?? false, "lastSuccessAt": .null, "lastError": .null, "failingSince": .null]
                    created[cid] = ["id": .string(id)]
                }
                for (id, patch) in args["update"]?.object ?? [:] {
                    guard s.feeds[id] != nil else { notUpdated[id] = ["type": "notFound"]; continue }
                    for (k, v) in patch.object ?? [:] { s.feeds[id]?[k] = v }
                    updated[id] = .null
                }
                for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
                    if s.feeds.removeValue(forKey: id) != nil { destroyed.append(id) } else { notDestroyed[id] = ["type": "notFound"] }
                }
                return [(name, ["accountId": "acct", "created": .object(created), "notCreated": .object(notCreated), "updated": .object(updated),
                                "notUpdated": .object(notUpdated), "destroyed": .strings(destroyed), "notDestroyed": .object(notDestroyed)])]
            case ("EventAlert", "snooze"):
                guard let minutes = args["minutes"]?.int, (1...120).contains(minutes), args["eventHref"]?.string != nil else {
                    return [("error", ["type": "invalidArguments"])]
                }
                s.eventAlertSnoozes.append(args)
                let at = ISO8601DateFormatter().date(from: "2026-12-08T09:05:00Z")!
                return [(name, ["accountId": "acct", "at": .string(ISO8601DateFormatter().string(from: at))])]
            case ("TrackingEvent", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? s.trackingEvents.keys.sorted()
                let list: [JSONValue] = ids.compactMap { id in
                    s.trackingEvents[id].map { ["id": .string(id), "submissionId": .string($0.submissionId),
                                                "at": .string(ISO8601DateFormatter().string(from: $0.at)), "source": .string($0.source),
                                                "device": s.trackingDevices[id].map(JSONValue.string) ?? .null] }
                }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list),
                                "notFound": .strings(ids.filter { s.trackingEvents[$0] == nil })])]
            case ("Snooze", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? s.snoozes.keys.sorted()
                let list: [JSONValue] = ids.compactMap { id in
                    s.snoozes[id].map { sn in
                        ["id": .string(id), "threadId": .string(sn.threadId), "until": .string(sn.until),
                         "returnOnReply": .bool(sn.returnOnReply), "reminder": .bool(sn.reminder), "followUp": .bool(sn.followUp)]
                    }
                }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list),
                                "notFound": .strings(ids.filter { s.snoozes[$0] == nil })])]
            case ("Snooze", "query"):
                let threadFilter = args["filter"]?["threadId"]?.string
                let ids = s.snoozes.filter { threadFilter == nil || $0.value.threadId == threadFilter }.map(\.key).sorted()
                return [(name, ["accountId": "acct", "ids": .strings(ids)])]
            case ("Snooze", "set"):
                // snooze.md: one per thread; a thread with nothing in the Inbox makes a reminder and moves nothing.
                var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:]
                var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
                for (cid, v) in args["create"]?.object ?? [:] {
                    guard let thread = v["threadId"]?.string, let until = v["until"]?.string else {
                        notCreated[cid] = ["type": "invalidProperties"]; continue
                    }
                    if s.snoozes.values.contains(where: { $0.threadId == thread }) { notCreated[cid] = ["type": "alreadyExists"]; continue }
                    let inInbox = s.emails.values.contains { $0.threadId == thread && $0.mailboxIds.contains("mb-inbox") }
                    s.nextId += 1
                    let id = "sn\(s.nextId)"
                    s.snoozes[id] = (thread, until, v["returnOnReply"]?.bool ?? true, !inInbox, v["followUp"]?.bool ?? false)
                    Self.log(&s, "Snooze", id)
                    created[cid] = ["id": .string(id), "reminder": .bool(!inInbox)]
                }
                var destroyed: [JSONValue] = []
                for id in args["destroy"]?.array?.compactMap(\.string) ?? [] where s.snoozes.removeValue(forKey: id) != nil {
                    Self.log(&s, "Snooze", id)
                    destroyed.append(.string(id))
                }
                for (id, v) in args["update"]?.object ?? [:] {
                    guard var existing = s.snoozes[id] else { notUpdated[id] = ["type": "notFound"]; continue }
                    if let until = v["until"]?.string { existing.until = until }
                    if let ror = v["returnOnReply"]?.bool { existing.returnOnReply = ror }
                    s.snoozes[id] = existing
                    Self.log(&s, "Snooze", id)
                    updated[id] = .null
                }
                return [(name, ["accountId": "acct", "created": .object(created), "notCreated": .object(notCreated),
                                "updated": .object(updated), "notUpdated": .object(notUpdated), "destroyed": .array(destroyed)])]
            case ("ThreadNote", "query"):
                let threadFilter = args["filter"]?["threadId"]?.string
                let ids = s.notes.filter { threadFilter == nil || $0.value.threadId == threadFilter }
                    .sorted { ($0.value.updated, $0.key) > ($1.value.updated, $1.key) }
                    .map(\.key)
                return [(name, ["accountId": "acct", "ids": .strings(ids), "position": 0])]
            case ("ThreadNote", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? s.notes.keys.sorted()
                let list: [JSONValue] = ids.compactMap { id in
                    s.notes[id].map { n in
                        ["id": .string(id), "threadId": .string(n.threadId), "anchorEmailIds": .strings(n.anchorEmailIds),
                         "body": .string(n.body), "created": .string(n.created), "updated": .string(n.updated)]
                    }
                }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list),
                                "notFound": .strings(ids.filter { s.notes[$0] == nil })])]
            case ("ThreadNote", "set"):
                var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:]
                var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
                var destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
                let nowISO = JMAPDate.format(Date())
                for (cid, v) in args["create"]?.object ?? [:] {
                    guard let threadId = v["threadId"]?.string, !threadId.isEmpty, let body = v["body"]?.string else {
                        notCreated[cid] = ["type": "invalidProperties"]; continue
                    }
                    s.nextId += 1
                    let id = "tn\(s.nextId)"
                    let anchors = s.emails.values.filter { $0.threadId == threadId }.map(\.id).sorted()
                    s.notes[id] = (threadId, anchors, body, nowISO, nowISO)
                    created[cid] = ["id": .string(id), "anchorEmailIds": .strings(anchors), "created": .string(nowISO), "updated": .string(nowISO)]
                }
                for (id, patch) in args["update"]?.object ?? [:] {
                    guard var existing = s.notes[id] else { notUpdated[id] = ["type": "notFound"]; continue }
                    guard let body = patch["body"]?.string else { notUpdated[id] = ["type": "invalidProperties"]; continue }
                    existing.body = body
                    existing.updated = nowISO
                    s.notes[id] = existing
                    updated[id] = ["updated": .string(nowISO)]
                }
                for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
                    if s.notes.removeValue(forKey: id) != nil { destroyed.append(id) } else { notDestroyed[id] = ["type": "notFound"] }
                }
                return [(name, ["accountId": "acct", "created": .object(created), "notCreated": .object(notCreated),
                                "updated": .object(updated), "notUpdated": .object(notUpdated),
                                "destroyed": .strings(destroyed), "notDestroyed": .object(notDestroyed)])]
            case ("VacationResponse", "get"):
                let v = s.vacation
                let obj: JSONValue = [
                    "id": .string(v.id),
                    "isEnabled": .bool(v.isEnabled),
                    "fromDate": v.fromDate.map { .string(JMAPDate.format($0)) } ?? .null,
                    "toDate": v.toDate.map { .string(JMAPDate.format($0)) } ?? .null,
                    "subject": v.subject.map(JSONValue.string) ?? .null,
                    "textBody": v.textBody.map(JSONValue.string) ?? .null,
                    "htmlBody": v.htmlBody.map(JSONValue.string) ?? .null,
                ]
                return [(name, ["accountId": "acct", "state": state, "list": [obj], "notFound": []])]
            case ("VacationResponse", "set"):
                var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
                for (id, patch) in args["update"]?.object ?? [:] {
                    guard id == VacationResponseDTO.singletonId else { notUpdated[id] = ["type": "notFound"]; continue }
                    if let en = patch["isEnabled"]?.bool { s.vacation.isEnabled = en }
                    if let from = patch["fromDate"] { s.vacation.fromDate = from.string.flatMap(JMAPDate.parse) }
                    if let to = patch["toDate"] { s.vacation.toDate = to.string.flatMap(JMAPDate.parse) }
                    if let subj = patch["subject"] { s.vacation.subject = subj.string }
                    if let txt = patch["textBody"] { s.vacation.textBody = txt.string }
                    if let html = patch["htmlBody"] { s.vacation.htmlBody = html.string }
                    updated[id] = .null
                }
                return [(name, ["accountId": "acct", "updated": .object(updated), "notUpdated": .object(notUpdated)])]
            case ("SpamRule", "query"):
                let senderFilter = args["filter"]?["sender"]?.string?.lowercased()
                let ids = s.spamRules.filter { senderFilter == nil || $0.value.sender == senderFilter }.keys.sorted()
                return [(name, ["accountId": "acct", "ids": .strings(ids), "position": 0])]
            case ("SpamRule", "get"):
                let ids = args["ids"]?.array?.compactMap(\.string) ?? s.spamRules.keys.sorted()
                let list: [JSONValue] = ids.compactMap { id in
                    s.spamRules[id].map { r in
                        ["id": .string(id), "sender": .string(r.sender), "verdict": .string(r.verdict), "source": .string(r.source)]
                    }
                }
                return [(name, ["accountId": "acct", "state": state, "list": .array(list),
                                "notFound": .strings(ids.filter { s.spamRules[$0] == nil })])]
            case ("SpamRule", "set"):
                var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:]
                var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
                var destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
                for (cid, v) in args["create"]?.object ?? [:] {
                    guard let sender = v["sender"]?.string?.lowercased(), !sender.isEmpty,
                          let verdict = v["verdict"]?.string, ["junk", "notjunk"].contains(verdict) else {
                        notCreated[cid] = ["type": "invalidProperties"]; continue
                    }
                    if s.spamRules.values.contains(where: { $0.sender == sender }) {
                        notCreated[cid] = ["type": "alreadyExists"]; continue
                    }
                    s.nextId += 1
                    let id = "sr\(s.nextId)"
                    s.spamRules[id] = (sender, verdict, v["source"]?.string ?? "manual")
                    created[cid] = ["id": .string(id)]
                }
                for (id, patch) in args["update"]?.object ?? [:] {
                    guard var existing = s.spamRules[id] else { notUpdated[id] = ["type": "notFound"]; continue }
                    if let verdict = patch["verdict"]?.string { existing.verdict = verdict }
                    if let source = patch["source"]?.string { existing.source = source }
                    s.spamRules[id] = existing
                    updated[id] = .null
                }
                for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
                    if s.spamRules.removeValue(forKey: id) != nil { destroyed.append(id) } else { notDestroyed[id] = ["type": "notFound"] }
                }
                return [(name, ["accountId": "acct", "created": .object(created), "notCreated": .object(notCreated),
                                "updated": .object(updated), "notUpdated": .object(notUpdated),
                                "destroyed": .strings(destroyed), "notDestroyed": .object(notDestroyed)])]
            case ("TrackingEvent", "query"):
                let all = s.trackingEvents.sorted { ($0.value.at, $0.key) > ($1.value.at, $1.key) }.map(\.key)
                let position = args["position"]?.int ?? 0
                let page = Array(all.dropFirst(position).prefix(min(1000, args["limit"]?.int ?? 1000)))
                return [(name, ["accountId": "acct", "ids": .strings(page), "position": .number(Double(position))])]
            default:
                return [("error", ["type": "unknownMethod"])]
            }
        }
    }

    /// `Setting/set` with the server's checks on `server.*` keys (cf-mail-server `src/account/config.ts`): a new
    /// send-as address gets an Identity.
    static func settingSet(_ s: inout State, _ args: [String: JSONValue]) -> JSONValue {
        func refusal(_ key: String, _ value: JSONValue) -> JSONValue? {
            guard key.hasPrefix("server.") else { return nil }
            if s.agent { return ["type": "forbidden"] }
            let list = value.array?.compactMap(\.string) ?? []
            switch key {
            case ServerSettings.sendAsKey:
                let ok = value.array?.count == list.count && (1...50).contains(list.count) && Set(list).count == list.count
                    && list.allSatisfy { ServerSettings.address($0) == $0 }
                return ok ? Optional.none : ["type": "invalidProperties", "description": "1 to 50 distinct lowercase addresses"]
            case ServerSettings.bundleIdsKey:
                let ok = value.array?.count == list.count && list.count <= 20 && list.allSatisfy { ServerSettings.bundleId($0) == $0 }
                return ok ? Optional.none : ["type": "invalidProperties", "description": "up to 20 reverse-DNS bundle ids"]
            case RoutingRule.settingKey:
                let ok = value.array != nil && (value.array?.count ?? 0) <= 50
                return ok ? Optional.none : ["type": "invalidProperties", "description": "up to 50 routing rules"]
            case CalendarSettings.serverAlertMinutesKey:
                let ok: Bool = if case .null = value { true }
                else if case .number(let n) = value { n.rounded() == n && n >= 0 && n <= 40_320 }
                else { false }
                return ok ? Optional.none : ["type": "invalidProperties", "description": "minutes from 0 to 40320, or null for no default alert"]
            case HostedProcessingConsent.key, ServerSettings.hybridSpamKey:
                return value.bool != nil ? Optional.none : ["type": "invalidProperties"]
            case LaneSync.settingKey:
                let ok = value.array != nil && (value.array?.count ?? 0) <= 25
                return ok ? Optional.none : ["type": "invalidProperties", "description": "up to 25 splits"]
            default:
                return ["type": "invalidProperties", "description": "unknown server key"]
            }
        }
        func identities(_ key: String, _ value: JSONValue) {
            guard key == ServerSettings.sendAsKey else { return }
            for email in value.array?.compactMap(\.string) ?? []
            where email != "me@example.test" && !s.moreIdentities.contains(where: { $0.email == email }) {
                s.nextId += 1
                s.moreIdentities.append(("id-\(s.nextId)", email))
                log(&s, "Identity", "id-\(s.nextId)")
            }
        }
        var out: [String: JSONValue] = ["accountId": "acct"]
        var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:]
        for (cid, v) in args["create"]?.object ?? [:] {
            guard let key = v["key"]?.string else { notCreated[cid] = ["type": "invalidProperties"]; continue }
            if let other = s.settingCreatedElsewhere {
                s.settingCreatedElsewhere = nil
                s.nextId += 1
                s.settings["set\(s.nextId)"] = (key, other)
                log(&s, "Setting", "set\(s.nextId)")
            }
            let value = v["value"] ?? .null
            if s.settings.values.contains(where: { $0.key == key }) { notCreated[cid] = ["type": "alreadyExists"]; continue }
            if let e = refusal(key, value) { notCreated[cid] = e; continue }
            s.nextId += 1
            let id = "set\(s.nextId)"
            s.settings[id] = (key, value)
            log(&s, "Setting", id)
            identities(key, value)
            created[cid] = ["id": .string(id)]
        }
        var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
        for (id, patch) in args["update"]?.object ?? [:] {
            guard let current = s.settings[id] else { notUpdated[id] = ["type": "notFound"]; continue }
            if let k = patch["key"]?.string, k != current.key { notUpdated[id] = ["type": "invalidProperties"]; continue }
            let value = patch["value"] ?? current.value
            if let e = refusal(current.key, value) { notUpdated[id] = e; continue }
            s.settings[id] = (current.key, value)
            log(&s, "Setting", id)
            identities(current.key, value)
            updated[id] = .null
        }
        var destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
        for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
            guard let current = s.settings[id] else { notDestroyed[id] = ["type": "notFound"]; continue }
            if current.key.hasPrefix("server."), s.agent { notDestroyed[id] = ["type": "forbidden"]; continue }
            s.settings[id] = nil
            log(&s, "Setting", id)
            destroyed.append(id)
        }
        out["created"] = .object(created); out["notCreated"] = .object(notCreated)
        out["updated"] = .object(updated); out["notUpdated"] = .object(notUpdated)
        out["destroyed"] = .strings(destroyed); out["notDestroyed"] = .object(notDestroyed)
        return .object(out)
    }

    /// `PushDevice/set` with the server's checks (cf-mail-server `src/jmap/devices.ts`).
    static func pushDeviceSet(_ s: inout State, _ args: [String: JSONValue]) -> JSONValue {
        let levels = ["codes", "important", "all"]
        var created: [String: JSONValue] = [:], notCreated: [String: JSONValue] = [:]
        for (cid, v) in args["create"]?.object ?? [:] {
            var d = v.object ?? [:]
            d["environment"] = d["environment"] ?? "production"
            d["alertLevel"] = d["alertLevel"] ?? "important"
            let token = d["deviceToken"]?.string ?? "", bundle = d["bundleId"]?.string ?? ""
            if s.pushDevices.values.contains(where: { $0["deviceToken"]?.string?.lowercased() == token.lowercased() }) {
                notCreated[cid] = ["type": "alreadyExists"]; continue
            }
            guard levels.contains(d["alertLevel"]?.string ?? ""),
                  token.wholeMatch(of: /[0-9a-fA-F]{64,200}/) != nil,
                  ["production", "sandbox"].contains(d["environment"]?.string ?? ""),
                  ServerSettings.bundleId(bundle) == bundle, s.apnsBundleIds.isEmpty || s.apnsBundleIds.contains(bundle) else {
                notCreated[cid] = ["type": "invalidProperties"]; continue
            }
            s.nextId += 1
            let id = "pd\(s.nextId)"
            s.pushDevices[id] = d
            log(&s, "PushDevice", id)
            created[cid] = ["id": .string(id)]
        }
        var updated: [String: JSONValue] = [:], notUpdated: [String: JSONValue] = [:]
        for (id, patch) in args["update"]?.object ?? [:] {
            guard var d = s.pushDevices[id] else { notUpdated[id] = ["type": "notFound"]; continue }
            let p = patch.object ?? [:]
            if p.keys.contains(where: { ["deviceToken", "bundleId", "environment"].contains($0) }) {
                notUpdated[id] = ["type": "invalidProperties"]; continue
            }
            if let level = p["alertLevel"], !levels.contains(level.string ?? "") { notUpdated[id] = ["type": "invalidProperties"]; continue }
            d.merge(p) { $1 }
            s.pushDevices[id] = d
            log(&s, "PushDevice", id)
            updated[id] = .null
        }
        var destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
        for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
            guard s.pushDevices[id] != nil else { notDestroyed[id] = ["type": "notFound"]; continue }
            s.pushDevices[id] = nil
            log(&s, "PushDevice", id)
            destroyed.append(id)
        }
        return ["accountId": "acct", "created": .object(created), "notCreated": .object(notCreated),
                "updated": .object(updated), "notUpdated": .object(notUpdated),
                "destroyed": .strings(destroyed), "notDestroyed": .object(notDestroyed)]
    }

    /// A query's limit, cut to `maxQueryLimit`; true when the server lists fewer than asked.
    static func limit(_ args: [String: JSONValue], _ s: State) -> (Int?, Bool) {
        let asked = args["limit"]?.int
        guard let most = s.maxQueryLimit, asked.map({ $0 > most }) ?? true else { return (asked, false) }
        return (most, true)
    }

    /// The EmailSubmission state: the newest change to a submission, so other types' changes leave it alone.
    static func submissionState(_ s: State) -> String {
        String(s.log.last { $0.type == "EmailSubmission" }?.seq ?? 0)
    }

    static func exists(_ s: State, _ type: String, _ id: String) -> Bool {
        switch type {
        case "Email": return s.emails[id] != nil
        case "Mailbox": return s.mailboxes[id] != nil
        case "EmailSubmission": return s.submissions[id] != nil
        case "Setting": return s.settings[id] != nil
        case "PushDevice": return s.pushDevices[id] != nil
        case "TrackingEvent": return s.trackingEvents[id] != nil
        case "Snooze": return s.snoozes[id] != nil
        default: return true
        }
    }

    /// A body starting with `<` is an HTML-only message (RFC 8621 puts the HTML part in both lists).
    /// A FilterOperator or FilterCondition (RFC 8621 section 4.4.1), for the conditions the client sends. Text
    /// conditions match a case-insensitive substring.
    static func matches(_ e: Email, _ f: JSONValue) -> Bool {
        if let op = f["operator"]?.string {
            let list = f["conditions"]?.array ?? []
            switch op {
            case "AND": return list.allSatisfy { matches(e, $0) }
            case "OR": return list.contains { matches(e, $0) }
            default: return !list.contains { matches(e, $0) }
            }
        }
        func has(_ text: String, _ v: JSONValue?) -> Bool { v?.string.map { text.localizedCaseInsensitiveContains($0) } ?? true }
        if let m = f["inMailbox"]?.string, !e.mailboxIds.contains(m) { return false }
        if let other = f["inMailboxOtherThan"]?.array?.compactMap(\.string), e.mailboxIds.isSubset(of: Set(other)) { return false }
        if let b = f["before"]?.string.flatMap(JMAPDate.parse), e.receivedAt >= b { return false }
        if let a = f["after"]?.string.flatMap(JMAPDate.parse), e.receivedAt < a { return false }
        if let k = f["hasKeyword"]?.string, !e.keywords.contains(k) { return false }
        if let k = f["notKeyword"]?.string, e.keywords.contains(k) { return false }
        if let a = f["hasAttachment"]?.bool, a != hasAttachment(e) { return false }
        if let n = f["minSize"]?.int, size < n { return false }
        if let n = f["maxSize"]?.int, size >= n { return false }
        // No Cc or Bcc is kept: those match nothing.
        if f["cc"] != nil || f["bcc"] != nil { return false }
        return has(e.subject + " " + e.body + " " + e.from + " " + e.to.joined(separator: " "), f["text"])
            && has(e.from, f["from"]) && has(e.to.joined(separator: " "), f["to"]) && has(e.subject, f["subject"])
            && has(e.body, f["body"])
    }

    /// Every Email's `size`.
    static let size = 100

    static func hasAttachment(_ e: Email) -> Bool { e.attachments.contains { $0.disposition == "attachment" } }

    static func json(_ e: Email) -> JSONValue {
        let type: JSONValue = e.body.hasPrefix("<") ? "text/html" : "text/plain"
        return [
            "id": .string(e.id), "threadId": .string(e.threadId), "blobId": .string("b-\(e.id)"),
            "mailboxIds": .object(Dictionary(uniqueKeysWithValues: e.mailboxIds.map { ($0, JSONValue.bool(true)) })),
            "keywords": .object(Dictionary(uniqueKeysWithValues: e.keywords.map { ($0, JSONValue.bool(true)) })),
            "receivedAt": .string(JMAPDate.format(e.receivedAt)), "subject": .string(e.subject),
            "from": [["name": nil, "email": .string(e.from)]], "to": .array(e.to.map { ["email": .string($0)] }),
            "messageId": [.string(e.messageId)], "preview": .string(String(e.body.prefix(80))), "size": .number(Double(size)),
            "hasAttachment": .bool(hasAttachment(e)), "header:List-Id:asText": e.listId.map(JSONValue.string) ?? .null, "triage": e.triage ?? .null,
            "textBody": [["partId": "1", "type": type]], "htmlBody": [["partId": "1", "type": type]],
            "bodyValues": ["1": ["value": .string(e.body), "isTruncated": .bool(e.truncated)]],
            "attachments": .array(e.attachments.enumerated().map { i, a in
                ["partId": .string("a\(i)"), "blobId": .string("att-\(e.id)-\(i)"), "type": .string(a.type),
                 "name": a.name.map(JSONValue.string) ?? .null, "size": .number(Double(a.data.count)),
                 "disposition": .string(a.disposition), "cid": a.cid.map(JSONValue.string) ?? .null]
            }),
        ]
    }

    static func emailSet(_ s: inout State, _ args: [String: JSONValue]) -> JSONValue {
        var created: [String: JSONValue] = [:], updated: [String: JSONValue] = [:]
        var notUpdated: [String: JSONValue] = [:], destroyed: [String] = [], notDestroyed: [String: JSONValue] = [:]
        var notCreated: [String: JSONValue] = [:]
        for (cid, v) in args["create"]?.object ?? [:] {
            s.nextId += 1
            let id = "e\(s.nextId)"
            // The text part's value: a formatted message has an HTML part beside it.
            let values = v["bodyValues"]?.object ?? [:]
            let textPart = v["textBody"]?.array?.first?["partId"]?.string
            let body = (textPart.flatMap { values[$0] } ?? values.values.first)?["value"]?.string ?? ""
            // RFC 8621 section 4.6: every mailbox must exist.
            if let boxes = v["mailboxIds"]?.object?.keys, !boxes.allSatisfy({ s.mailboxes[$0] != nil }) {
                s.nextId -= 1
                notCreated[cid] = ["type": "invalidProperties", "properties": ["mailboxIds"]]
                continue
            }
            // Each revision owns its own part blobs. Destroying a message retires its blob IDs.
            var files: [FakeAttachment] = []
            for file in v["attachments"]?.array ?? [] {
                let blob = file["blobId"]?.string
                var data = s.uploads.first { $0.blobId == blob }?.data
                if data == nil {
                    for email in s.emails.values {
                        for (i, part) in email.attachments.enumerated() where "att-\(email.id)-\(i)" == blob {
                            data = part.data
                        }
                    }
                }
                guard let data else {
                    notCreated[cid] = ["type": "invalidProperties", "properties": ["attachments"]]
                    break
                }
                files.append(FakeAttachment(name: file["name"]?.string, type: file["type"]?.string ?? "application/octet-stream", data: data))
            }
            if notCreated[cid] != nil { continue }
            s.emails[id] = Email(
                id: id, threadId: "t\(s.nextId)", mailboxIds: Set(v["mailboxIds"]?.object?.keys ?? [:].keys),
                keywords: Set(v["keywords"]?.object?.keys ?? [:].keys), receivedAt: Date(),
                subject: v["subject"]?.string ?? "", from: v["from"]?.array?.first?["email"]?.string ?? "me@example.test",
                to: v["to"]?.array?.compactMap { $0["email"]?.string } ?? [],
                messageId: v["messageId"]?.array?.first?.string ?? "\(id)@example.test", body: body, attachments: files)
            s.createArgs[id] = v
            log(&s, "Email", id)
            created[cid] = ["id": .string(id), "threadId": .string("t\(s.nextId)"), "blobId": .string("b-\(id)")]
        }
        for (id, patch) in args["update"]?.object ?? [:] {
            guard var e = s.emails[id] else {
                notUpdated[id] = ["type": "notFound"]
                continue
            }
            if let type = s.notUpdatedOnce.removeValue(forKey: id) {
                notUpdated[id] = ["type": .string(type)]
                continue
            }
            // RFC 8621 section 4.6: a mailbox the patch adds must exist.
            let adds = (patch.object ?? [:]).filter { $0.key.hasPrefix("mailboxIds/") && $0.value.bool == true }
                .map { String($0.key.dropFirst("mailboxIds/".count)) }
            if !adds.allSatisfy({ s.mailboxes[$0] != nil }) {
                notUpdated[id] = ["type": "invalidProperties", "properties": ["mailboxIds"]]
                continue
            }
            let wasJunk = e.mailboxIds.contains("mb-junk")
            for (path, value) in patch.object ?? [:] {
                let p = path.split(separator: "/", maxSplits: 1).map(String.init)
                let on = value.bool == true
                if p[0] == "keywords" { if on { e.keywords.insert(p[1]) } else { e.keywords.remove(p[1]) } }
                if p[0] == "mailboxIds" { if on { e.mailboxIds.insert(p[1]) } else { e.mailboxIds.remove(p[1]) } }
            }
            // cf-mail-server: moving out of Junk anywhere but the Inbox without `$notjunk` is disposal, which keeps
            // `$junk` even when the patch removed it. Keywords changed beyond the patch come back in `updated`.
            let patched = e.keywords
            if s.junkRules, wasJunk, !e.mailboxIds.contains("mb-junk"), !e.mailboxIds.contains("mb-inbox"),
               !e.keywords.contains("$notjunk") {
                e.keywords.insert("$junk")
            }
            // RFC 8621 section 4.1.1: an Email is in at least one mailbox.
            guard !e.mailboxIds.isEmpty else {
                notUpdated[id] = ["type": "invalidProperties", "properties": ["mailboxIds"]]
                continue
            }
            s.emails[id] = e
            log(&s, "Email", id)
            updated[id] = e.keywords == patched ? .null
                : ["keywords": .object(Dictionary(uniqueKeysWithValues: e.keywords.map { ($0, JSONValue.bool(true)) }))]
        }
        for id in args["destroy"]?.array?.compactMap(\.string) ?? [] {
            if s.refuseDestroy.contains(id) {
                notDestroyed[id] = ["type": "forbidden"]
            } else if s.emails.removeValue(forKey: id) != nil {
                log(&s, "Email", id)
                destroyed.append(id)
            } else {
                notDestroyed[id] = ["type": "notFound"]
            }
        }
        return [
            "accountId": "acct", "newState": .string(String(s.seq)), "created": .object(created), "notCreated": .object(notCreated),
            "updated": .object(updated), "notUpdated": .object(notUpdated), "destroyed": .strings(destroyed),
            "notDestroyed": .object(notDestroyed),
        ]
    }
}

/// A one-shot latch for tests: `wait()` suspends until `open()`; `arrived()` returns once someone waits.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []
    private var waiting = 0

    func wait() async {
        await withCheckedContinuation { c in
            lock.lock()
            if isOpen { lock.unlock(); c.resume(); return }
            waiters.append(c); waiting += 1
            let w = watchers; watchers = []
            lock.unlock()
            for x in w { x.resume() }
        }
    }

    func arrived() async {
        await withCheckedContinuation { c in
            lock.lock()
            if waiting > 0 { lock.unlock(); c.resume(); return }
            watchers.append(c)
            lock.unlock()
        }
    }

    func open() {
        lock.lock(); isOpen = true; let w = waiters; waiters = []; lock.unlock()
        for x in w { x.resume() }
    }
}
