#if DEBUG
import Foundation
import MailCore

/// A deterministic random source (SplitMix64), so a profile of a given size is always the same mailbox.
struct SyntheticRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
    mutating func chance(_ p: Double) -> Bool { Double(next() % 1_000_000) / 1_000_000 < p }
}

/// Synthetic mailboxes for the benchmark, adapted from the work app's `Synthetic.make` (`Debug.swift`) to JMAP:
/// made-up people and words, the same thread sizes, inbox share and body size mix. No real mail.
enum Synthetic {
    static let me = EmailAddress(name: "Casey Synthetic", email: "casey.synthetic@example.test")
    /// Words the benchmark searches for: one in some subjects, one only in some bodies.
    static let subjectWord = "quarterly", bodyWord = "zebrafish"
    /// Fixture threads: two long ones (50 messages) and a single message, all in the inbox and newest.
    static let longThread = "synthetic-thread-0", smallThread = "synthetic-thread-2"

    static let mailboxes: [MailboxDTO] = [
        .seed(id: "mb-inbox", name: "Inbox", role: "inbox", sortOrder: 0),
        .seed(id: "mb-archive", name: "Archive", role: "archive", sortOrder: 1),
        .seed(id: "mb-sent", name: "Sent", role: "sent", sortOrder: 2),
        .seed(id: "mb-drafts", name: "Drafts", role: "drafts", sortOrder: 3),
        .seed(id: "mb-trash", name: "Trash", role: "trash", sortOrder: 4),
        .seed(id: "mb-junk", name: "Junk", role: "junk", sortOrder: 5),
    ]

    struct Summary { var messages = 0, threads = 0, inboxThreads = 0, bodyBytes = 0 }

    /// Writes a mailbox of `count` messages into `store`. `inboxShare` is the part of threads in the inbox.
    static func make(_ store: MailStore, count n: Int, inboxShare: Double = 0.1, people peopleCount: Int = 400,
                     bodies: Bool = true, now: Date = Date()) throws -> Summary {
        try store.seed(mailboxes: mailboxes, identities: [.seed(id: "id-me", name: me.name ?? "", email: me.email)])
        var batch: [SeedMessage] = []
        let s = try generate(count: n, inboxShare: inboxShare, people: peopleCount, now: now) { m in
            batch.append(bodies ? m : SeedMessage(email: m.email, body: nil))
            if batch.count == 500 {
                try store.seed(batch, rebuild: false)
                batch.removeAll(keepingCapacity: true)
                // Lets the WAL be reused: back to back, the batches would grow it to several times the database.
                try store.checkpointNow()
            }
        }
        try store.seed(batch, rebuild: false)
        try store.seedRebuildAll()
        try store.seedFinish(states: ["Mailbox": "synthetic", "Email": "synthetic", "Identity": "synthetic", "EmailSubmission": "synthetic"])
        return s
    }

    /// The synthetic mailbox as a stream of messages, oldest thread first. The same `count` always gives the same
    /// messages (except dates, which follow `now`).
    static func generate(count n: Int, inboxShare: Double = 0.1, people peopleCount: Int = 400, now: Date = Date(),
                         emit: (SeedMessage) throws -> Void) throws -> Summary {
        var r = SyntheticRandom(state: 0x5EED_C0FFEE)
        let syllables = ["ka", "to", "mi", "ren", "sol", "va", "dex", "lor", "pa", "ne", "qui", "sta", "bru", "fen", "zo",
                         "tal", "mer", "ish", "cu", "ory", "em", "ipsu", "dol", "amet"]
        let vocabulary = (0..<3000).map { _ in (0..<(2 + r.int(3))).map { _ in syllables[r.int(syllables.count)] }.joined() }
        func words(_ k: Int) -> String { (0..<k).map { _ in vocabulary[r.int(vocabulary.count)] }.joined(separator: " ") }
        let people: [EmailAddress] = (0..<peopleCount).map { i in
            let first = vocabulary[r.int(vocabulary.count)].capitalized, last = vocabulary[r.int(vocabulary.count)].capitalized
            let domain = i % 400 < 280 ? "example.test" : "corp\(i % 40).example.test"
            return EmailAddress(name: "\(first) \(last)", email: "\(first.lowercased()).\(last.lowercased())\(i)@\(domain)")
        }
        let paragraphs = (0..<300).map { _ in words(8 + r.int(14)) + "." }
        let lists = (0..<30).map { "list\($0).example.test" }

        let t = now.timeIntervalSince1970
        var s = Summary()
        let big = min(50, max(n / 10, 2))
        while s.messages < n {
            let threads = s.threads
            let size = min(n - s.messages, threads < 2 ? big : threads == 2 ? 1
                           : 1 + (r.chance(0.55) ? 0 : r.int(4)) + (r.chance(0.02) ? r.int(40) : 0))
            let tid = threads < 3 ? "synthetic-thread-\(threads)" : String(format: "t%015llx", r.next())
            let inbox = threads < 3 || r.chance(inboxShare)
            let subject = (r.chance(0.01) ? "\(subjectWord.capitalized) " : "") + words(3 + r.int(6))
            var date = t - (inbox ? Double(r.int(r.chance(0.6) ? 30 * 86400 : 395 * 86400)) : Double(r.int(394 * 86400)))
                - Double(size) * 3600
            if threads < 3 { date = t - Double(size + threads) * 3600 }
            let cast = (0..<(2 + r.int(6))).map { _ in people[r.int(people.count)] }
            let trashed = !inbox && r.chance(0.005), unreadThread = inbox && r.chance(0.3)
            let list = r.chance(0.25) ? lists[r.int(lists.count)] : nil
            var previous: String?
            for i in 0..<size {
                let id = String(format: "m%015llx", r.next())
                let mine = i > 0 && r.chance(0.2)
                var boxes: [String] = []
                if trashed { boxes.append("mb-trash") }
                else if mine { boxes.append("mb-sent") }
                else { boxes.append(inbox ? "mb-inbox" : "mb-archive") }
                var keywords: [String] = []
                let unread = !mine && ((unreadThread && i >= size - 1 - r.int(2)) || r.chance(0.01))
                if !unread { keywords.append("$seen") }
                if r.chance(0.01) { keywords.append("$flagged") }
                if mine { keywords.append("$answered") }
                // Body size mix from the work app: text is about a fifth of the HTML it came from.
                let p = r.next() % 100
                let target = p < 60 ? 400 + r.int(1200) : p < 90 ? 2000 + r.int(4400) : p < 99 ? 8000 + r.int(16_000) : 40_000 + r.int(40_000)
                var text = r.chance(0.003) ? "Notes on the \(bodyWord) study follow.\n\n" : ""
                while text.utf8.count < target { text += paragraphs[r.int(paragraphs.count)] + "\n\n" }
                if i > 0 { text += "\nOn an earlier day someone wrote:\n> " + paragraphs[r.int(paragraphs.count)] }
                let from = mine ? me : cast[r.int(cast.count)]
                let to = mine ? Array(cast.prefix(1 + r.int(cast.count))) : [me] + Array(cast.prefix(r.int(cast.count)))
                let preview = String(text.prefix(160)).replacingOccurrences(of: "\n", with: " ")
                let messageId = "\(id)@mail.example.test"
                let email = EmailDTO.seed(
                    id: id, threadId: tid, mailboxIds: boxes, keywords: keywords, receivedAt: Date(timeIntervalSince1970: date),
                    from: from, to: to, cc: r.chance(0.4) ? Array(cast.suffix(2)) : [],
                    subject: (i > 0 ? "Re: " : "") + subject, preview: preview, hasAttachment: r.chance(0.15),
                    messageId: messageId, inReplyTo: previous, size: text.utf8.count * 5,
                    listId: mine ? nil : list.map { "<\($0)>" }, listUnsubscribe: list.map { "<https://\($0)/u>" })
                try emit(SeedMessage(email: email, body: text, htmlOnly: r.next() % 10 == 0))
                previous = messageId
                s.bodyBytes += text.utf8.count
                s.messages += 1
                date = min(t - 60, date + Double(600 + r.int(86400)))
                if s.messages % 25_000 == 0 { FileHandle.standardError.write(Data("  \(s.messages) of \(n)\n".utf8)) }
            }
            s.threads += 1
            if inbox { s.inboxThreads += 1 }
        }
        return s
    }

    /// New inbox messages for the insert timing, each in a thread of its own. Deterministic per `seed`.
    static func arrivals(_ k: Int, seed: UInt64, at date: Date) -> [SeedMessage] {
        var r = SyntheticRandom(state: seed)
        return (0..<k).map { i in
            let id = String(format: "n%015llx", r.next())
            let text = "A new message, number \(i), for the insert timing."
            return SeedMessage(email: .seed(
                id: id, threadId: "nt-" + id, mailboxIds: ["mb-inbox"], keywords: [], receivedAt: date.addingTimeInterval(Double(i)),
                from: EmailAddress(name: "New Sender", email: "new.sender@example.test"), to: [me],
                subject: "Arrival \(i)", preview: text, messageId: "\(id)@mail.example.test", size: 2000), body: text)
        }
    }
}
#endif
