import Foundation
import MailCore

/// What a search found and where it looked, for the line above its results (design.md "Search").
public struct SearchStatus: Equatable, Sendable {
    public enum Server: Equatable, Sendable {
        /// Not asked yet: the user is still typing.
        case waiting
        case checking
        case checked
        /// No network, or the account is signed out.
        case offline
        case unreachable
        /// A term has no standard server filter, such as `list:`.
        case notAsked
    }

    public var text = ""
    /// `text` searches for something: not empty, and not only a term still being typed.
    public var asked = false
    /// The local search for `text` has not answered yet.
    public var searching = false
    /// Threads found on this device.
    public var local = 0
    /// More threads matched than a search shows.
    public var capped = false
    /// How long the local search took.
    public var millis = 0
    public var server: Server = .waiting
    /// Threads the server found that this device did not.
    public var fromServer = 0
    /// The first of those in `rows`, if it is loaded.
    public var serverStart: Int?
    public var coverage: SearchCoverage?
    /// Who the word being typed most likely means, offered as a `from:` term.
    public var suggestion: EmailAddress?

    public init(text: String = "") { self.text = text }

    /// Messages whose full text is not on this device: searched by subject, people and first lines only.
    public var unindexedBodies: Int { coverage.map { max(0, $0.messages - $0.withText) } ?? 0 }
}

extension AccountModel {
    /// The most threads a search lists.
    static let searchCap = 2000

    /// Shows `text`'s results: the local index first, then, after a pause in typing, what the server adds. The same
    /// text again reads the local results again instead, keeping what the server found.
    func search(_ text: String) {
        listMailboxId = nil
        frontier = nil
        if text == searchStatus.text, searchTask != nil { return refreshSearch() }
        startSearch(text)
    }

    private func startSearch(_ text: String) {
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
        serverFound = []
        let query = SearchQuery(text)
        searchTerms = query.highlights
        searchStatus = SearchStatus(text: text)
        searchStatus.asked = !query.isEmpty
        guard !query.isEmpty else {
            localHits = []
            rows = []
            hasMore = false
            selection = nil
            return
        }
        searchStatus.searching = true
        readSearch(query, depth: Self.pageSize)
        guard !context.isSample else { searchStatus.server = .notAsked; return }
        let generation = searchGeneration
        let context = context
        searchTask = Task { [weak self] in
            // Each keystroke starts a new search; only a pause asks the server.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, generation == self.searchGeneration else { return }
            switch self.status {
            case .offline, .signedOut: self.searchStatus.server = .offline; return
            default: break
            }
            self.searchStatus.server = .checking
            do {
                let found = try await context.searchServer(query)
                guard !Task.isCancelled, generation == self.searchGeneration else { return }
                guard let found else { self.searchStatus.server = .notAsked; return }
                self.serverFound = found
                // Checked once its hits show, so "nothing more" never flashes before them.
                self.readSearch(query, depth: max(self.rows.count, Self.pageSize), server: .checked)
            } catch {
                guard !Task.isCancelled, generation == self.searchGeneration else { return }
                self.searchStatus.server = Self.isNoConnection(error) ? .offline : .unreachable
            }
        }
    }

    /// No connection could be made: the client reports it as `JMAPError.noConnection`. A request that may have
    /// reached the server and got no answer is "The server didn't answer" instead.
    static func isNoConnection(_ error: any Error) -> Bool {
        if case JMAPError.noConnection = error { return true }
        return (error as? URLError)?.code == .notConnectedToInternet
    }

    /// Indexes mail stored before the search index existed, a batch at a time, then reads a shown search again.
    func startIndexing() {
        let context = context
        Task { [weak self] in
            try? await context.indexBacklog()
            guard let self, self.selectedMailbox.isSearch else { return }
            self.refreshSearch()
        }
    }

    /// Asks the server again, such as after it was out of reach.
    public func retrySearch() {
        guard case .search(let text) = selectedMailbox else { return }
        startSearch(text)
    }

    /// Reads the shown search's local results again after mail changed, keeping what the server found.
    func refreshSearch() {
        let query = SearchQuery(searchStatus.text)
        guard !query.isEmpty else { return }
        readSearch(query, depth: max(rows.count, Self.pageSize))
    }

    func moreSearchRows() {
        guard hasMore, case .search(let text) = selectedMailbox else { return }
        readSearch(SearchQuery(text), depth: rows.count + Self.pageSize)
    }

    func endSearch() {
        guard searchGeneration > 0, !searchStatus.text.isEmpty || searchTask != nil else { return }
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
        localHits = []
        serverFound = []
        searchTerms = []
        searchStatus = SearchStatus()
    }

    private struct SearchRead: Sendable {
        var local: [SearchHit]
        var extra: [SearchHit]
        /// How many hits `rows` was read from.
        var depth: Int
        var rows: [ThreadSummary]
        var coverage: SearchCoverage
        var millis: Int
        var suggestion: EmailAddress?
        /// The open thread as it is now, when the search no longer finds it; nil when it is gone or only in Trash or
        /// Spam the search leaves out.
        var kept: ThreadSummary?
        /// The thread open when the read started: `kept` says nothing about one opened since.
        var open: String?
    }

    /// Runs the local search off the main actor and shows its first `depth` rows, then the server's other hits.
    private func readSearch(_ query: SearchQuery, depth: Int, server: SearchStatus.Server? = nil) {
        searchReads += 1
        let read = searchReads, generation = searchGeneration
        let mail = context.mail, found = serverFound, cap = Self.searchCap
        let word = SearchChips.lastWord(query.text)
        let open = selection
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> SearchRead? in
                let clock = ContinuousClock(), start = clock.now
                return try? mail.read { db in
                    let local = try db.search(query, cap: cap)
                    let millis = Int((clock.now - start) / .milliseconds(1))
                    let seen = Set(local.map(\.threadId))
                    // A server hit stays until what this device knows rules it out, such as a message read since.
                    let extra = try db.searchServerHits(found.filter { !seen.contains($0.threadId) }, query)
                    let rows = try db.searchRows((local + extra).prefix(depth), terms: query.highlights)
                    let kept = try open.flatMap { id in rows.contains { $0.id == id } ? nil : try db.searchKeptRow(id, query) }
                    return SearchRead(local: local, extra: extra, depth: depth, rows: rows, coverage: try db.searchCoverage(), millis: millis,
                                      suggestion: try word.flatMap { try db.senderSuggestion($0) }, kept: kept, open: open)
                }
            }.value
            guard let self, generation == self.searchGeneration else { return }
            // A newer read replaces this one's rows, but the server status this read carries still holds.
            if let result, read == self.searchReads { self.showSearch(result) }
            if let server { self.searchStatus.server = server }
        }
    }

    private func showSearch(_ r: SearchRead) {
        localHits = r.local
        var next = r.rows
        // The open thread stays where it was, as it is now, even when it no longer matches (it was read, say), until
        // the next search, unless it is gone or moved to Trash or Spam the search leaves out. The first read of a new
        // search shows only what it found, and a thread it didn't find closes.
        let newSearch = searchStatus.searching
        // A thread an alert opened stays open whatever the search finds (`pinned`).
        if let s = selection, s != pinned, !next.contains(where: { $0.id == s }) {
            if newSearch {
                selection = nil
            } else if let i = rows.firstIndex(where: { $0.id == s }) {
                if var row = r.kept, row.id == s {
                    row.sortAt = rows[i].sortAt
                    row.preview = rows[i].preview
                    // With the preview, the message it is of: what Reply and quick actions answer.
                    row.shownId = rows[i].shownId
                    next.insert(row, at: min(i, next.count))
                } else if r.open != s {
                    // Opened after this read started, so the read couldn't keep it: it stays as shown until a read
                    // that knows it was open, which the change that matters starts, says otherwise.
                    next.insert(rows[i], at: min(i, next.count))
                } else {
                    selection = nil
                }
            }
        }
        next = markDrafts(next, fresh: true)
        if next != rows { rows = next }
        hasMore = r.depth < r.local.count + r.extra.count
        searchStatus.searching = false
        searchStatus.local = r.local.count
        searchStatus.capped = r.local.count >= Self.searchCap
        searchStatus.millis = r.millis
        searchStatus.coverage = r.coverage
        searchStatus.suggestion = r.suggestion
        searchStatus.fromServer = r.extra.count
        let firstExtra = r.extra.first.map(\.threadId)
        searchStatus.serverStart = firstExtra.flatMap { id in rows.firstIndex { $0.id == id } }
    }
}

/// The filters a search offers as chips (the PhoneSearch and MacSearch mockups): each adds or takes away one term,
/// and a suggested sender replaces the word being typed with a `from:` term.
public enum SearchChips {
    public struct Chip: Identifiable, Sendable {
        public let title: String
        public let term: String
        public var id: String { term }
    }

    public static let all = [
        Chip(title: "Unread", term: "is:unread"), Chip(title: "Starred", term: "is:starred"),
        Chip(title: "Attachment", term: "has:attachment"), Chip(title: "Sent", term: "in:sent"),
    ]

    public static func isOn(_ chip: Chip, in text: String) -> Bool {
        text.split(separator: " ").contains { $0.lowercased() == chip.term }
    }

    public static func toggle(_ chip: Chip, in text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        if isOn(chip, in: text) { words.removeAll { $0.lowercased() == chip.term } } else { words.append(chip.term) }
        return words.joined(separator: " ") + " "
    }

    /// The word being typed, when it is a plain word: not a term, a phrase or an operator.
    public static func lastWord(_ text: String) -> String? {
        guard let last = text.last, !last.isWhitespace,
              let word = text.split(separator: " ").last.map(String.init),
              !word.contains(":"), !word.contains("\""), !word.hasPrefix("-"), !word.contains("("), word != "OR",
              word.count >= 2 else { return nil }
        return word
    }

    /// The text with the word being typed replaced by `from:` the suggested address.
    public static func accept(_ suggestion: EmailAddress, in text: String) -> String {
        guard lastWord(text) != nil, let range = text.range(of: " ", options: .backwards) else {
            return lastWord(text) == nil ? text : "from:\(suggestion.email) "
        }
        return String(text[..<range.upperBound]) + "from:\(suggestion.email) "
    }

    /// The `from:` terms in the text, as typed.
    public static func senders(in text: String) -> [String] {
        text.split(separator: " ").map(String.init).filter { $0.lowercased().hasPrefix("from:") && $0.count > 5 }
    }

    public static func remove(_ term: String, from text: String) -> String {
        text.split(separator: " ").map(String.init).filter { $0 != term }.joined(separator: " ") + " "
    }

    public static func title(_ suggestion: EmailAddress) -> String {
        "From \(EmailAddress(name: suggestion.name, email: suggestion.email).displayName)"
    }
}

/// Recent search queries persisted per account in `UserDefaults` (MRU, case-insensitively deduplicated).
public enum RecentSearches {
    public static let maxCount = 8

    public static func key(for accountId: String) -> String { "courier.recentSearches.\(accountId)" }

    public static func load(accountId: String, defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: key(for: accountId)) ?? []
    }

    @discardableResult
    public static func record(_ raw: String, accountId: String, defaults: UserDefaults = .standard) -> [String] {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = load(accountId: accountId, defaults: defaults)
        guard !query.isEmpty else { return list }
        let lower = query.lowercased()
        list.removeAll { $0.lowercased() == lower }
        list.insert(query, at: 0)
        if list.count > maxCount { list.removeLast(list.count - maxCount) }
        defaults.set(list, forKey: key(for: accountId))
        return list
    }

    @discardableResult
    public static func remove(_ query: String, accountId: String, defaults: UserDefaults = .standard) -> [String] {
        var list = load(accountId: accountId, defaults: defaults)
        let lower = query.lowercased()
        list.removeAll { $0.lowercased() == lower }
        defaults.set(list, forKey: key(for: accountId))
        return list
    }

    public static func clear(accountId: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: accountId))
    }
}
