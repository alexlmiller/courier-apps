import Foundation
import GRDB

extension Database {
    /// Suggests matching recipient addresses from `known_address` and recent emails (`from`, `to`, `cc`).
    /// Ranks known contacts and prefix matches first; deduplicates case-insensitively and skips `excluding`.
    public func suggestRecipients(
        matching query: String,
        excluding: Set<String> = [],
        limit: Int = 6
    ) throws -> [EmailAddress] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, limit > 0 else { return [] }
        let skip = Set(excluding.map { $0.lowercased() })

        // Load known addresses (people the user has written to) for ranking boost.
        let known = Set(try String.fetchAll(self, sql: "SELECT email FROM known_address").map { $0.lowercased() })

        // Collect best (name, recency) per address from recent messages.
        var byEmail: [String: (name: String, recency: Int)] = [:]
        var rankIndex = 0
        func consider(_ rawEmail: String, _ rawName: String?) {
            let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard email.contains("@"), !email.contains(where: \.isWhitespace), !skip.contains(email) else { return }
            let cleanName = (rawName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = byEmail[email] {
                if existing.name.isEmpty, !cleanName.isEmpty {
                    byEmail[email] = (cleanName, existing.recency)
                }
            } else {
                byEmail[email] = (cleanName, rankIndex)
                rankIndex += 1
            }
        }

        // Seed known addresses first so even people without a cached recent message still autocomplete.
        for addr in known where addr.contains(q) && !skip.contains(addr) {
            byEmail[addr] = ("", Int.max / 2)
        }

        // Scan the most recent 600 messages for display names and correspondents.
        let rows = try Row.fetchAll(self, sql: """
            SELECT from_email, from_name, to_json, cc_json
            FROM email
            ORDER BY received_at DESC
            LIMIT 600
            """)
        let decoder = JSONDecoder.jmap
        for r in rows {
            if let f: String = r["from_email"] {
                consider(f, r["from_name"])
            }
            for col in ["to_json", "cc_json"] {
                if let text: String = r[col], !text.isEmpty,
                   let list = try? decoder.decode([EmailAddress].self, from: Data(text.utf8)) {
                    for a in list { consider(a.email, a.name) }
                }
            }
        }

        struct Scored {
            let address: EmailAddress
            let tier: Int
            let recency: Int
        }
        var matches: [Scored] = []
        for (email, info) in byEmail {
            let nameLower = info.name.lowercased()
            let emailPrefix = email.hasPrefix(q)
            let namePrefix = nameLower.hasPrefix(q) || nameLower.split(separator: " ").contains { $0.hasPrefix(q) }
            let emailContains = email.contains(q)
            let nameContains = nameLower.contains(q)
            guard emailPrefix || namePrefix || emailContains || nameContains else { continue }
            let isKnown = known.contains(email)
            let tier: Int
            if isKnown && (emailPrefix || namePrefix) { tier = 0 }
            else if emailPrefix || namePrefix { tier = 1 }
            else if isKnown { tier = 2 }
            else { tier = 3 }
            matches.append(Scored(
                address: EmailAddress(name: info.name.isEmpty ? nil : info.name, email: email),
                tier: tier,
                recency: info.recency
            ))
        }
        matches.sort {
            if $0.tier != $1.tier { return $0.tier < $1.tier }
            if $0.recency != $1.recency { return $0.recency < $1.recency }
            return $0.address.email < $1.address.email
        }
        return Array(matches.prefix(limit).map(\.address))
    }
}
