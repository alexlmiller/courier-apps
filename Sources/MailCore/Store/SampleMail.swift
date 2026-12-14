import Foundation

/// The sample account never enters the registry or Keychain. Only this transport marks a context as local.
private struct SampleTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
}

extension AccountContext {
    public nonisolated var isSample: Bool { client.transport is SampleTransport }
}

/// Synthetic mail and calendars for the offline sample and the design mockups.
public enum SampleMail {
    // Keep old debug-only sample profiles separate from the offline demo.
    public static let accountID = "local-sample"

    package static func open(in root: URL) throws -> (AccountRecord, AccountContext) {
        var dir = root.appending(path: accountID, directoryHint: .isDirectory)
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.appending(path: "PROFILE").path) {
            // A partial seed never contains user edits. The marker is written last.
            if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
            _ = try makeProfile(at: dir, now: Date(), mockup: false)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        let url = URL(string: "https://jmap.example.test/.well-known/jmap")!
        let record = AccountRecord(id: accountID, sessionURL: url, username: me.email, name: "Sample mail")
        let client = JMAPClient(sessionURL: url, token: "synthetic", transport: SampleTransport())
        return (record, try AccountContext(id: accountID, directory: dir, client: client))
    }

    static let me = EmailAddress(name: "Casey", email: "casey@example.test")
    static let pitchIdentity = EmailAddress(name: "Casey", email: "casey@fund.example.test")

    static let mailboxes: [MailboxDTO] = [
        .seed(id: "mb-inbox", name: "Inbox", role: "inbox", sortOrder: 0),
        .seed(id: "mb-archive", name: "Archive", role: "archive", sortOrder: 1),
        .seed(id: "mb-sent", name: "Sent", role: "sent", sortOrder: 2),
        .seed(id: "mb-drafts", name: "Drafts", role: "drafts", sortOrder: 3),
        .seed(id: "mb-trash", name: "Trash", role: "trash", sortOrder: 4),
        .seed(id: "mb-junk", name: "Junk", role: "junk", sortOrder: 5),
        .seed(id: "mb-house", name: "House", role: nil, sortOrder: 10),
    ]

    #if DEBUG
    /// Default rollups for the Dev split: CI runs and GitHub comments are separate collections, followed by
    /// Grafana resolved alerts, routing tests, and any remaining low-importance notifications.
    public static let defaultDevRollups: [RollupRule] = [
        RollupRule(
            id: "dev-ci",
            name: "CI runs",
            rule: "from:@github.com and (reason:\"ci activity\" or reason:\"actions run\" or subject:\"run failed:\" or subject:\"pr run failed:\" or subject:\"run cancelled\")",
            groupLabel: "GitHub"
        ),
        RollupRule(
            id: "dev-github-comments",
            name: "Comments",
            rule: "from:@github.com and not (reason:\"ci activity\" or reason:\"actions run\" or subject:\"run failed:\" or subject:\"pr run failed:\" or subject:\"run cancelled\") and (fact:reply or subject:\"re: [\" or reason:comment or reason:subscribed or reason:\"state change\")",
            groupLabel: "GitHub"
        ),
        RollupRule(
            id: "dev-resolved",
            name: "Resolved alerts",
            rule: "reason:resolved or subject:\"[resolved]\"",
            groupLabel: "Grafana"
        ),
        RollupRule(
            id: "dev-routing-tests",
            name: "Routing tests",
            rule: "reason:\"routing test\" or subject:\"[email-routing-test]\""
        ),
        RollupRule(
            id: "dev-low",
            name: "Notifications",
            rule: "importance:low"
        ),
    ]

    /// Mailbox-specific example configuration used by the mockups and regression tests only.
    public static let configuredLanes = Lane.defaults + [
        Lane(id: "admin", name: "Admin", rule: "category:admin", onlyHere: true),
        Lane(id: "dev", name: "Dev", rule: "category:dev or category:alert or (not is:triaged and (from:@github.com or from:@gitlab.com or from:@sentry.io or from:@cloudflare.com))", onlyHere: true, rollups: defaultDevRollups),
        Lane(id: "receipts", name: "Commerce", rule: "category:transactional or (not is:triaged and (fact:auto or from:noreply) and not fact:list)", onlyHere: true),
        Lane(id: "marketing", name: "Marketing", rule: "category:marketing or category:bulk or (not is:triaged and fact:unsubscribe and not fact:list)", onlyHere: true),
        Lane(id: "pitches", name: "Pitches", rule: "category:pitch or (not is:triaged and identity:fund.example.test and not from:known)", onlyHere: true)
    ]

    static let lanes: [Lane] = {
        var l = configuredLanes
        l.insert(Lane(id: "quinn", name: "Quinn", rule: "from:quinn@example.test"), at: 1)
        return l
    }()

    #endif

    struct Message {
        var from: EmailAddress
        var to: [EmailAddress]
        var subject: String
        var body: String
        var minutesAgo: Double
        var unread = false
        var mailboxes = ["mb-inbox"]
        /// Attached file names. Their blobs don't exist: the files list and forward, but don't open.
        var files: [String] = []
        var listId: String?
        var unsubscribe: String?
        var auto: String?
        /// An invitation for this SampleCalendar event (its title): the server's `calendarEvent` names it.
        var invite: String?
        /// The SampleCalendar event (its title) made from this message, whose LINK points back to it.
        var madeEvent: String?
    }

    static func a(_ name: String, _ email: String) -> EmailAddress { EmailAddress(name: name, email: email) }

    static let quinn = a("Quinn", "quinn@example.test"), dana = a("Dana Whitlock", "dana@whitlocklaw.example")
    static let sam = a("Sam Ortega", "sam@example.test"), hannah = a("Hannah Cole", "hannah@example.test")
    static let mom = a("Mom", "mom@example.test"), dad = a("Dad", "dad@example.test")
    static let tobias = a("Tobias Lindqvist", "tobias@example.test"), priya = a("Priya Raman", "priya@example.test")
    static let lee = a("Lee Parker", "lee@example.test")
    /// A second Priya, so quick add asks "Which Priya?" (MacQuickAdd).
    static let priyaShah = a("Priya Shah", "pshah@northwind.example")

    static func news(_ name: String, _ host: String, _ subject: String, _ body: String, _ minutes: Double, unread: Bool = false) -> Message {
        Message(from: a(name, "newsletter@\(host)"), to: [me], subject: subject, body: body, minutesAgo: minutes, unread: unread,
                listId: "<weekly.\(host)>", unsubscribe: "<https://\(host)/unsubscribe>, <mailto:leave@\(host)>")
    }

    static func receipt(_ name: String, _ email: String, _ subject: String, _ body: String, _ minutes: Double) -> Message {
        Message(from: a(name, email), to: [me], subject: subject, body: body, minutesAgo: minutes, auto: "auto-generated")
    }

    static func pitch(_ name: String, _ email: String, _ subject: String, _ body: String, _ minutes: Double) -> Message {
        Message(from: a(name, email), to: [pitchIdentity], subject: subject, body: body, minutesAgo: minutes, unread: true,
                unsubscribe: "<https://\(email.split(separator: "@").last ?? "")/optout>")
    }

    /// Threads, each a list of messages oldest first. Times are minutes before now.
    static let threads: [[Message]] = [
        [Message(from: priya, to: [me, dana], subject: "Invitation: CPA year-end plan",
                 body: "Hi Casey, sending a hold for the year-end planning call. We need about an hour to go through estimated payments and the K-1 timing.\n\nIf tomorrow is too tight, I am also open Thursday at 3 or Friday morning.\n\nPriya",
                 minutesAgo: 30, unread: true, invite: "CPA year-end plan")],
        [Message(from: priyaShah, to: [me], subject: "Northwind intro and deck",
                 body: "Seed round, warehouse picking arms. Deck v3 attached.", minutesAgo: 6000, mailboxes: ["mb-archive"],
                 madeEvent: "Pitch: Northwind Robotics"),
         Message(from: me, to: [priyaShah], subject: "Re: Northwind intro and deck", body: "Thanks Priya. Tuesday at 11 works.",
                 minutesAgo: 5900, mailboxes: ["mb-archive", "mb-sent"])],
        [Message(from: a("GitHub", "noreply@github.com"), to: [me], subject: "[GitHub] Your sign-in code",
                 body: "Your GitHub sign-in code is 482913.\n\nIt expires in 10 minutes. If you did not try to sign in, you can ignore this message.",
                 minutesAgo: 2, unread: true, auto: "auto-generated")],
        [Message(from: quinn, to: [me], subject: "Saturday plan",
                 body: "Trailhead at 9 if the road is open. I can bring the stove and the good coffee.\n\nJ", minutesAgo: 38, unread: true)],
        [Message(from: dana, to: [me], subject: "Lease renewal terms",
                 body: "Hi Casey, attaching the renewal draft the landlord sent over on Monday. Let me know what you think.\n\nDana",
                 minutesAgo: 3 * 1440 + 200, mailboxes: ["mb-inbox", "mb-house"], files: ["Lease renewal draft.pdf"]),
         Message(from: me, to: [dana], subject: "Re: Lease renewal terms",
                 body: "Could we do 14 months instead of 12, ending in February?\n\nCasey", minutesAgo: 3 * 1440 + 100, mailboxes: ["mb-sent", "mb-house"]),
         Message(from: dana, to: [me], subject: "Re: Lease renewal terms",
                 body: "Thanks Casey. The landlord agreed to the 14 month term, so I will send the revised lease for signature this afternoon.\n\nTwo things to confirm before I do: the rent stays flat for the full term, and the second parking spot is included at no charge. Are you both fine with that?\n\nDana",
                 minutesAgo: 59, unread: true, mailboxes: ["mb-inbox", "mb-house"], files: ["Lease 2027 revised.pdf"])],
        [Message(from: a("Grafana", "alerts@grafana.example"), to: [me], subject: "DiskSpaceLow on storage-01",
                 body: "Root volume at 92 percent and rising. Firing for 3 h.", minutesAgo: 120)],
        [Message(from: a("Marco Reyes", "marco@example.test"), to: [me, priya], subject: "Intro: Priya at Northlight",
                 body: "Connecting you two as promised. Priya runs platform engineering and is piloting a JMAP gateway.", minutesAgo: 145)],
        [Message(from: me, to: [sam], subject: "Signer upgrade window", body: "Does Wednesday at 18:00 UTC work for the signer upgrade?",
                 minutesAgo: 400, mailboxes: ["mb-sent"]),
         Message(from: sam, to: [me], subject: "Re: Signer upgrade window", body: "Works for me. Wednesday 18:00 UTC then.", minutesAgo: 190)],
        [Message(from: a("GitHub", "notifications@github.com"), to: [me], subject: "trail-log #24: review requested",
                 body: "Update the trail map legend. 2 files changed.", minutesAgo: 208, unread: true)],
        [Message(from: mom, to: [me], subject: "Photos from the lake",
                 body: "Finally got these off the camera. The one of you two on the dock is my favorite.", minutesAgo: 232, files: ["Dock.jpg", "Sunset over the lake.jpg"])],
        [Message(from: a("Dr. Hsu’s office", "frontdesk@clinic.example"), to: [me], subject: "Appointment moved to the 14th",
                 body: "We had a cancellation and can see you earlier if that helps. Reply to confirm.", minutesAgo: 1440 + 60)],
        [Message(from: tobias, to: [me], subject: "Garden lighting question",
                 body: "Does the relay board need its own 5 V supply or can it share with the ESP32?", minutesAgo: 1440 + 120)],
        [Message(from: hannah, to: [me], subject: "Cabin dates in February", body: "Would the 14th to the 17th work for you both?",
                 minutesAgo: 2 * 1440),
         Message(from: me, to: [hannah], subject: "Re: Cabin dates in February", body: "Sending the deposit tonight.",
                 minutesAgo: 1440 + 200, mailboxes: ["mb-inbox", "mb-sent"])],
        [Message(from: priya, to: [me], subject: "Notes from Tuesday",
                 body: "Here is what I wrote down, with the two open questions at the bottom.", minutesAgo: 3 * 1440)],
        [Message(from: sam, to: [me], subject: "Runbook draft", body: "First pass at the upgrade runbook. Section 3 needs your eyes.",
                 minutesAgo: 3 * 1440 + 30, files: ["Signer upgrade runbook.pdf"])],
        [Message(from: me, to: [quinn], subject: "Holiday flights", body: "Should we take the 7:40 or the 11:15?", minutesAgo: 4 * 1440 + 90,
                 mailboxes: ["mb-sent"]),
         Message(from: quinn, to: [me], subject: "Re: Holiday flights", body: "Booked the 7:40. Seats are together.", minutesAgo: 4 * 1440)],
        [Message(from: hannah, to: [me], subject: "Cabin photos", body: "A few from last winter so you know what to expect.",
                 minutesAgo: 4 * 1440 + 60, files: ["Cabin deck.jpg", "Cabin stove.jpg", "Trail map.pdf"])],
        [Message(from: lee, to: [me], subject: "Coffee next week?", body: "I am in town Tuesday through Thursday.", minutesAgo: 5 * 1440)],
        [Message(from: me, to: [dad], subject: "Truck registration", body: "Mailed it this morning.", minutesAgo: 5 * 1440 + 30,
                 mailboxes: ["mb-inbox", "mb-sent"])],
        // Pitches: addressed to the fund.example.test identity by people never written to.
        [pitch("Ruth Okafor", "ruth@lumenfoundry.example", "Seed round for Lumen Foundry", "We are raising a seed round for a durable mail sync engine.", 300)],
        [pitch("Theo Marsh", "theo@quillstack.example", "Quick intro: Quillstack", "Quillstack turns support inboxes into searchable knowledge.", 900)],
        [pitch("Nadia Brooks", "nadia@harborgrid.example", "Harborgrid pre-seed deck", "Sharing our deck for the pre-seed round, closing this month.", 2000)],
        // Dev
        [Message(from: a("GitHub", "notifications@github.com"), to: [me], subject: "trail-log #32: checks failed",
                 body: "The deploy workflow failed on main.", minutesAgo: 260, unread: true)],
        [Message(from: a("Cloudflare", "noreply@cloudflare.com"), to: [me], subject: "Worker deployed: trail-map",
                 body: "Version 4f2a was deployed to production.", minutesAgo: 1440 + 300)],
        // Newsletters
        [news("Stratechery", "stratechery.example", "The Aggregator at Fifteen", "It has been a decade and a half since the first version of this theory.", 80, unread: true)],
        [news("Money Stuff", "moneystuff.example", "The Bonds Were Fine", "Also private credit, a merger arbitrage puzzle and a reader question.", 110, unread: true)],
        [news("Platformer", "platformer.example", "What the new app store rules change", "Three takeaways from this week’s ruling.", 235, unread: true)],
        [news("The Diff", "thediff.example", "Capacity as a moat", "Why idle capacity keeps turning into pricing power.", 330)],
        [news("Hetzner News", "hetzner.example", "December product update", "New locations, a storage tier and maintenance windows.", 3 * 1440)],
        [news("Stacks Weekly", "stacks.example", "Signer release notes roundup", "What changed in the last release.", 3 * 1440 + 100)],
        [news("REI Co-op", "rei.example", "Member rewards are here", "Your annual reward and a coupon for one full-price item.", 4 * 1440)],
        [news("Cloudflare Blog", "blog.cloudflare.example", "Workers platform digest", "A roundup of launches from the last two weeks.", 4 * 1440 + 50)],
        // Commerce
        [receipt("Trailside Outfitters", "orders@trailside.example", "Your order has shipped",
                 "Hi Casey, good news. Your order 20418 left our warehouse this morning.\n\n1 × Two-burner camp stove\n1 × Fuel adapter\n\nTracking number: 1Z 84F 2A9 03 5512 7741\nArrives Tue, Dec 8. Order total $84.20.",
                 175)],
        [receipt("Apple", "no_reply@email.apple.example", "Your receipt from Apple", "iCloud+ with 200 GB. Total $2.99.", 1440 + 400)],
        [receipt("City Market", "receipts@citymarket.example", "Your City Market receipt", "Thanks for shopping with us. Total $41.17.", 2 * 1440 + 100)],
    ]

    /// Opens of the sample sends, by subject: minutes before now.
    static let opens: [String: [Double]] = [
        "Signer upgrade window": [36],
        "Re: Lease renewal terms": [1440 + 300, 2 * 1440 + 600],
        "Holiday flights": [1440 + 200],
        "Re: Cabin dates in February": [1440 + 100],
    ]

    #if DEBUG
    /// Makes a profile folder holding the sample mailbox: `PROFILE`, `cache/mail.sqlite` and `work/`. A folder
    /// that already holds a profile is refused. Returns the number of messages.
    @discardableResult
    public static func makeProfile(at dir: URL, now: Date = Date()) throws -> Int {
        try makeProfile(at: dir, now: now, mockup: true)
    }
    #endif

    private static func makeProfile(at dir: URL, now: Date, mockup: Bool) throws -> Int {
        let fm = FileManager.default, cache = dir.appending(path: "cache")
        guard !fm.fileExists(atPath: cache.path) else { throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: dir.path]) }
        for d in [dir, cache, dir.appending(path: "work")] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let store = try MailStore(path: cache.appending(path: "mail.sqlite").path)
        // Closed before the account opens its own store on the same file.
        defer { try? store.close() }
        let n = try make(store, now: now, mockup: mockup)
        // Written last: a folder without it is half made, and is made again.
        try Data("synthetic profile for courier-bench and --profile\n".utf8).write(to: dir.appending(path: "PROFILE"))
        return n
    }

    /// Writes the sample mailbox into a new profile's store.
    static func make(_ store: MailStore, now: Date = Date(), mockup: Bool = true) throws -> Int {
        try store.seed(mailboxes: mailboxes, identities: [.seed(id: "id-me", name: me.name ?? "", email: me.email),
                                                          .seed(id: "id-pitch", name: "Casey", email: pitchIdentity.email)])
        #if DEBUG
        if mockup { try store.setLanesForSeed(lanes) }
        #endif
        var batch: [SeedMessage] = [], n = 0
        for (t, thread) in threads.enumerated() {
            var previous: String?
            for (i, var m) in thread.enumerated() {
                if !mockup {
                    // Mock attachments have no blobs. The standalone sample has no external actions.
                    m.files = []
                    m.unsubscribe = nil
                    if m.from.email.hasSuffix(".com") { m.from = a(m.from.name ?? "", m.from.email + ".example") }
                }
                n += 1
                let id = "mock-\(t)-\(i)", messageId = "<\(id)@example.test>"
                var e = EmailDTO.seed(id: id, threadId: "mock-thread-\(t)", mailboxIds: m.mailboxes,
                                      keywords: m.unread ? [] : ["$seen"], receivedAt: now.addingTimeInterval(-m.minutesAgo * 60),
                                      from: m.from, to: m.to, subject: m.subject,
                                      preview: String(m.body.replacingOccurrences(of: "\n", with: " ").prefix(180)),
                                      hasAttachment: !m.files.isEmpty, messageId: messageId, inReplyTo: previous,
                                      size: m.body.utf8.count + 800, listId: m.listId, listUnsubscribe: m.unsubscribe)
                e.autoSubmitted = m.auto
                let files = m.files.enumerated().map { k, name in
                    let photo = name.hasSuffix(".jpg")
                    return BodyPartDTO(partId: "\(k + 2)", blobId: "blob-\(id)-\(k)", type: photo ? "image/jpeg" : "application/pdf",
                                       name: name, size: (photo ? 2_400_000 : 180_000) + name.utf8.count * 1000, disposition: "attachment")
                }
                batch.append(SeedMessage(email: e, body: m.body, attachments: files))
                previous = messageId
            }
        }
        try store.seed(batch)
        // Tracked sends and their opens (MailTracking and PhoneOpens artboards): minutes before now, newest first.
        try store.write { db in
            for (t, thread) in threads.enumerated() {
                for (i, m) in thread.enumerated() where m.from == me {
                    guard let opens = opens[m.subject] else { continue }
                    let id = "mock-\(t)-\(i)", sub = "mock-sub-\(t)-\(i)"
                    try db.noteTracking(SubmissionDTO(id: sub, emailId: id, threadId: "mock-thread-\(t)", identityId: "id-me",
                                                      undoStatus: "final", sendAt: nil, sendState: "accepted", sendError: nil,
                                                      sentEmailId: id, trackingState: "possibleOpen"))
                    for (k, minutes) in opens.enumerated() where minutes < m.minutesAgo {
                        try db.upsertTrackingEvent(TrackingEventDTO(id: "mock-open-\(t)-\(i)-\(k)", submissionId: sub,
                                                                    at: now.addingTimeInterval(-minutes * 60), source: "client",
                                                                    device: k.isMultiple(of: 2) ? "phone" : "desktop"))
                    }
                }
            }
        }
        // The calendar mockups' week (SampleCalendar).
        try store.write { db in
            var links: [String: String] = [:]
            for (t, thread) in threads.enumerated() {
                for (i, m) in thread.enumerated() { if let title = m.madeEvent { links[title] = "mock-\(t)-\(i)@example.test" } }
            }
            try SampleCalendar.make(db, now: now, me: me.email, links: links, mockup: mockup)
            for (t, thread) in threads.enumerated() {
                for (i, m) in thread.enumerated() {
                    guard let title = m.invite, let uid = SampleCalendar.uid(of: title) else { continue }
                    try db.execute(sql: "UPDATE email SET calendar_uid = ?, calendar_method = 'REQUEST' WHERE id = ?", arguments: [uid, "mock-\(t)-\(i)"])
                }
            }
        }
        try store.seedFinish(states: ["Mailbox": "mockup", "Email": "mockup", "Identity": "mockup", "EmailSubmission": "mockup",
                                      "TrackingEvent": "mockup"])
        return n
    }
}
