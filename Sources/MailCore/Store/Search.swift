import Foundation
import GRDB

/// A search as typed, in Gmail's query language (design.md "Search"). Words and quoted phrases match the
/// `email_fts` index; terms such as `from:`, `is:unread` and `before:` become predicates on `email`. Parsing never
/// fails: a term still being typed (`from:`, `before:2024/0`) is left out until it reads as one.
public struct SearchQuery: Sendable, Hashable {
    public enum Field: String, Sendable, Hashable { case from, to, cc, bcc, subject }
    public enum Flag: String, Sendable, Hashable { case unread, read, starred, important, draft, snoozed }

    public indirect enum Node: Sendable, Hashable {
        case and([Node]), or([Node]), not(Node)
        /// A word matches any word starting with it; a phrase matches its words in order.
        case text(String, phrase: Bool)
        case field(Field, String)
        /// `from:me`, `to:me` (any recipient field), `cc:me` or `bcc:me`: this account's identities.
        case me(Field)
        case attachment
        case filename(String)
        case invite
        case link
        case flag(Flag)
        /// `in:` or `label:`, lowercased: a role (`inbox`, `sent`, `spam`) or a mailbox's name.
        case mailbox(String)
        /// `in:anywhere`: Trash and Spam too.
        case anywhere
        case before(Date), after(Date)
        case larger(Int), smaller(Int)
        case list(String)
    }

    public let text: String
    public let root: Node?

    public init(_ text: String, now: Date = Date(), calendar: Calendar = .current) {
        self.text = text
        var p = Parser(tokens: Self.tokens(text), now: now, calendar: calendar)
        root = Self.all(p.sequence())
    }

    public var isEmpty: Bool { root == nil }

    /// What to mark in a result: the words and phrases searched for, and `subject:` values. Not what is excluded.
    public var highlights: [String] {
        var out: [String] = []
        func walk(_ n: Node) {
            switch n {
            case .and(let xs), .or(let xs): xs.forEach(walk)
            case .text(let w, _), .field(.subject, let w), .filename(let w): if !out.contains(w) { out.append(w) }
            default: break
            }
        }
        root.map(walk)
        return out
    }

    static func all(_ xs: [Node]) -> Node? { xs.count <= 1 ? xs.first : .and(xs) }
    static func any(_ xs: [Node]) -> Node? { xs.count <= 1 ? xs.first : .or(xs) }

    // MARK: Tokens

    enum Token: Equatable {
        case term(key: String?, value: String)
        case phrase(String)
        case minus, or, open, close, openBrace, closeBrace
    }

    static let keys: Set<String> = [
        "from", "to", "cc", "bcc", "subject", "has", "is", "in", "label", "filename", "before", "after", "older", "newer",
        "older_than", "newer_than", "larger", "smaller", "list",
    ]

    static func tokens(_ s: String) -> [Token] {
        var out: [Token] = []
        let c = Array(s)
        var i = 0
        func quoted() -> String {
            // From after an opening quote to the closing one, or to the end while it is still being typed.
            var v = ""
            while i < c.count, c[i] != "\"" { v.append(c[i]); i += 1 }
            if i < c.count { i += 1 }
            return v.trimmingCharacters(in: .whitespaces)
        }
        while i < c.count {
            let ch = c[i]
            if ch.isWhitespace { i += 1; continue }
            switch ch {
            case "(": out.append(.open); i += 1
            case ")": out.append(.close); i += 1
            case "{": out.append(.openBrace); i += 1
            case "}": out.append(.closeBrace); i += 1
            case "-" where i + 1 < c.count && !c[i + 1].isWhitespace: out.append(.minus); i += 1
            case "\"":
                i += 1
                out.append(.phrase(quoted()))
            default:
                var word = ""
                while i < c.count, !c[i].isWhitespace, !"(){}\"".contains(c[i]) { word.append(c[i]); i += 1 }
                if word == "OR" || word == "|" { out.append(.or); continue }
                if word == "AND" { continue }
                if let colon = word.firstIndex(of: ":"), case let key = word[..<colon].lowercased(), keys.contains(key) {
                    var value = String(word[word.index(after: colon)...])
                    if value.isEmpty, i < c.count, c[i] == "\"" { i += 1; value = quoted() }
                    out.append(.term(key: key, value: value))
                } else {
                    out.append(.term(key: nil, value: word))
                }
            }
        }
        return out
    }

    // MARK: Parsing

    /// Gmail's precedence: `OR` binds tighter than the implicit AND, so `a b OR c` is `a (b OR c)`.
    struct Parser {
        let tokens: [Token]
        let now: Date
        let calendar: Calendar
        var i = 0
        var ends: [Token] = []

        init(tokens: [Token], now: Date, calendar: Calendar) {
            self.tokens = tokens
            self.now = now
            self.calendar = calendar
        }

        private var atEnd: Bool { i >= tokens.count || ends.last == tokens[i] }

        mutating func sequence() -> [Node] {
            var out: [Node] = []
            while !atEnd { if let n = either() { out.append(n) } }
            return out
        }

        private mutating func either() -> Node? {
            var xs: [Node] = []
            if let n = unary() { xs.append(n) }
            while !atEnd, tokens[i] == .or {
                i += 1
                if !atEnd, let n = unary() { xs.append(n) }
            }
            return SearchQuery.any(xs)
        }

        private mutating func unary() -> Node? {
            guard !atEnd else { return nil }
            let t = tokens[i]
            i += 1
            switch t {
            case .minus: return unary().map { .not($0) }
            case .open, .openBrace:
                ends.append(t == .open ? .close : .closeBrace)
                let xs = sequence()
                ends.removeLast()
                if i < tokens.count, tokens[i] == (t == .open ? .close : .closeBrace) { i += 1 }
                return t == .open ? SearchQuery.all(xs) : SearchQuery.any(xs)
            case .close, .closeBrace, .or: return nil
            case .phrase(let p): return Self.hasWord(p) ? .text(p, phrase: true) : nil
            case .term(let key, let value): return term(key, value)
            }
        }

        static func hasWord(_ s: String) -> Bool { s.contains { $0.isLetter || $0.isNumber } }

        private mutating func term(_ key: String?, _ value: String) -> Node? {
            guard let key else { return Self.hasWord(value) ? .text(value, phrase: false) : nil }
            let v = value.lowercased()
            guard !v.isEmpty else { return nil }
            switch key {
            // An address term needs a word, as text does: `from:@` matches nothing locally and everything on a server.
            case "from": return v == "me" ? .me(.from) : Self.hasWord(value) ? .field(.from, value) : nil
            case "to", "cc", "bcc":
                return v == "me" ? .me(Field(rawValue: key)!) : Self.hasWord(value) ? .field(Field(rawValue: key)!, value) : nil
            case "subject": return Self.hasWord(value) ? .field(.subject, value) : nil
            case "filename": return Self.hasWord(value) ? .filename(value) : nil
            case "has":
                switch v {
                case "attachment", "attachments": return .attachment
                case "star", "stars": return .flag(.starred)
                case "invite", "calendar": return .invite
                case "link", "links": return .link
                default: return nil
                }
            case "is":
                switch v {
                case "unread": return .flag(.unread)
                case "read": return .flag(.read)
                case "starred", "flagged": return .flag(.starred)
                case "important": return .flag(.important)
                case "draft", "drafts": return .flag(.draft)
                case "snoozed": return .flag(.snoozed)
                default: return nil
                }
            case "in", "label":
                switch v {
                case "anywhere", "all": return .anywhere
                case "starred": return .flag(.starred)
                default: return .mailbox(v)
                }
            case "before", "older": return dateValue(value).map { .before($0) }
            case "after", "newer": return dateValue(value).map { .after($0) }
            case "older_than": return SearchQuery.ago(v, now, calendar).map { .before($0) }
            case "newer_than": return SearchQuery.ago(v, now, calendar).map { .after($0) }
            case "larger": return SearchQuery.bytes(v).map { .larger($0) }
            case "smaller": return SearchQuery.bytes(v).map { .smaller($0) }
            case "list": return .list(v)
            default: return nil
            }
        }

        private mutating func dateValue(_ raw: String) -> Date? {
            let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !trimmed.isEmpty else { return nil }
            if let numeric = SearchQuery.day(trimmed, calendar) { return numeric }
            if trimmed.contains(where: \.isWhitespace) {
                let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
                return SearchQuery.naturalDate(words, now: now, calendar: calendar)
            }
            if SearchQuery.monthNumber(trimmed) != nil, !atEnd,
               case .term(nil, let next) = tokens[i], SearchQuery.ordinalDay(next) != nil {
                var words = [trimmed, next.lowercased()]
                var advance = 1
                if i + 1 < tokens.count, ends.last != tokens[i + 1],
                   case .term(nil, let maybeYear) = tokens[i + 1],
                   maybeYear.count == 4, let y = Int(maybeYear), (1900...2100).contains(y) {
                    words.append(maybeYear)
                    advance = 2
                }
                if let full = SearchQuery.naturalDate(words, now: now, calendar: calendar) {
                    i += advance
                    return full
                }
                return nil
            }
            if let single = SearchQuery.naturalDate([trimmed], now: now, calendar: calendar) {
                return single
            }
            if trimmed == "last", !atEnd, case .term(nil, let next) = tokens[i] {
                if let relative = SearchQuery.naturalDate(["last", next.lowercased()], now: now, calendar: calendar) {
                    i += 1
                    return relative
                }
            }
            return nil
        }
    }

    /// Natural-language date values for `before:` / `after:` (`yesterday`, `today`, `tomorrow`, `last week`,
    /// `last month`, `last year`, `last monday`, `jan 5`, `jan 5 2025`, `1/5`, `1/5/2025`).
    static func naturalDate(_ words: [String], now: Date, calendar: Calendar) -> Date? {
        guard !words.isEmpty else { return nil }
        let today = calendar.startOfDay(for: now)
        if words.count == 1 {
            let w = words[0]
            switch w {
            case "today": return today
            case "yesterday": return calendar.date(byAdding: .day, value: -1, to: today)
            case "tomorrow": return calendar.date(byAdding: .day, value: 1, to: today)
            default: break
            }
            if let md = monthSlashDay(w, today: today, calendar: calendar) { return md }
            if let wd = weekdayNumber(w) { return mostRecentWeekday(wd, onOrBefore: today, strictlyBefore: false, calendar: calendar) }
            if let m = monthNumber(w) { return recentMonthDay(month: m, day: 1, year: nil, today: today, calendar: calendar) }
            return nil
        }
        if words.count == 2, words[0] == "last" {
            switch words[1] {
            case "week": return calendar.date(byAdding: .day, value: -7, to: today)
            case "month": return calendar.date(byAdding: .month, value: -1, to: today)
            case "year": return calendar.date(byAdding: .year, value: -1, to: today)
            default:
                if let wd = weekdayNumber(words[1]) {
                    return mostRecentWeekday(wd, onOrBefore: today, strictlyBefore: true, calendar: calendar)
                }
                return nil
            }
        }
        if let m = monthNumber(words[0]), words.count == 2 || words.count == 3, let d = ordinalDay(words[1]) {
            let explicitYear: Int?
            if words.count == 3 {
                guard words[2].count == 4, let y = Int(words[2]), (1900...2100).contains(y) else { return nil }
                explicitYear = y
            } else {
                explicitYear = nil
            }
            return recentMonthDay(month: m, day: d, year: explicitYear, today: today, calendar: calendar)
        }
        return nil
    }

    static func monthNumber(_ w: String) -> Int? {
        let map: [String: Int] = [
            "jan": 1, "january": 1, "feb": 2, "february": 2, "mar": 3, "march": 3,
            "apr": 4, "april": 4, "may": 5, "jun": 6, "june": 6, "jul": 7, "july": 7,
            "aug": 8, "august": 8, "sep": 9, "sept": 9, "september": 9, "oct": 10, "october": 10,
            "nov": 11, "november": 11, "dec": 12, "december": 12,
        ]
        return map[w.lowercased()]
    }

    static func weekdayNumber(_ w: String) -> Int? {
        let map: [String: Int] = [
            "sun": 1, "sunday": 1, "mon": 2, "monday": 2, "tue": 3, "tues": 3, "tuesday": 3,
            "wed": 4, "wednesday": 4, "thu": 5, "thur": 5, "thurs": 5, "thursday": 5,
            "fri": 6, "friday": 6, "sat": 7, "saturday": 7,
        ]
        return map[w.lowercased()]
    }

    static func ordinalDay(_ raw: String) -> Int? {
        var s = raw.lowercased()
        for suffix in ["st", "nd", "rd", "th"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(2))
            break
        }
        guard let d = Int(s), (1...31).contains(d) else { return nil }
        return d
    }

    private static func monthSlashDay(_ w: String, today: Date, calendar: Calendar) -> Date? {
        let parts = w.split(whereSeparator: { $0 == "/" || $0 == "-" }).map(String.init)
        guard (parts.count == 2 || parts.count == 3), parts[0].count <= 2,
              let m = Int(parts[0]), (1...12).contains(m),
              let d = Int(parts[1]), (1...31).contains(d) else { return nil }
        let year: Int?
        if parts.count == 3 {
            guard parts[2].count == 4, let y = Int(parts[2]), (1900...2100).contains(y) else { return nil }
            year = y
        } else {
            year = nil
        }
        return recentMonthDay(month: m, day: d, year: year, today: today, calendar: calendar)
    }

    private static func recentMonthDay(month: Int, day: Int, year: Int?, today: Date, calendar: Calendar) -> Date? {
        func exact(_ y: Int) -> Date? {
            guard let date = calendar.date(from: DateComponents(year: y, month: month, day: day)) else { return nil }
            let check = calendar.dateComponents([.year, .month, .day], from: date)
            return check.year == y && check.month == month && check.day == day ? date : nil
        }
        if let year { return exact(year) }
        let currentYear = calendar.component(.year, from: today)
        if let thisYear = exact(currentYear), thisYear <= today { return thisYear }
        return exact(currentYear - 1) ?? exact(currentYear)
    }

    private static func mostRecentWeekday(_ target: Int, onOrBefore today: Date, strictlyBefore: Bool, calendar: Calendar) -> Date? {
        let current = calendar.component(.weekday, from: today)
        var delta = (current - target + 7) % 7
        if strictlyBefore && delta == 0 { delta = 7 }
        return calendar.date(byAdding: .day, value: -delta, to: today)
    }

    /// `2024`, `2024/03` or `2024/03/15` (dashes or dots work too), as the start of that period in local time.
    static func day(_ v: String, _ calendar: Calendar) -> Date? {
        let parts = v.split(whereSeparator: { $0 == "/" || $0 == "-" || $0 == "." }).map(String.init)
        guard (1...3).contains(parts.count), parts[0].count == 4, let y = Int(parts[0]) else { return nil }
        var c = DateComponents(year: y, month: 1, day: 1)
        if parts.count > 1 { guard let m = Int(parts[1]), (1...12).contains(m) else { return nil }; c.month = m }
        if parts.count > 2 { guard let d = Int(parts[2]), (1...31).contains(d) else { return nil }; c.day = d }
        return calendar.date(from: c)
    }

    /// The furthest back `older_than:` and `newer_than:` reach, in days: about ten thousand years. A larger value is
    /// left out, like a term still being typed.
    static let maxAgoDays = 10_000 * 366

    /// `7d`, `2w`, `3m` or `1y` before `now`.
    static func ago(_ v: String, _ now: Date, _ calendar: Calendar) -> Date? {
        guard let unit = v.last, let n = Int(v.dropLast()), n >= 0 else { return nil }
        let days: Int
        switch unit {
        case "d": days = 1
        case "w": days = 7
        case "m": days = 31
        case "y": days = 366
        default: return nil
        }
        guard n <= maxAgoDays / days else { return nil }
        switch unit {
        case "d": return calendar.date(byAdding: .day, value: -n, to: now)
        case "w": return calendar.date(byAdding: .day, value: -7 * n, to: now)
        case "m": return calendar.date(byAdding: .month, value: -n, to: now)
        default: return calendar.date(byAdding: .year, value: -n, to: now)
        }
    }

    /// The largest size `larger:` and `smaller:` take: below JMAP's largest `UnsignedInt` (2^53 - 1, RFC 8620
    /// section 1.3), since the server filter for `larger:` adds one.
    static let maxBytes = Double(1 << 53) - 2

    /// `500`, `10k`, `5m`, `5mb`, `1g` or `1gb`, in bytes. Nil for a size that is not a finite number in range.
    static func bytes(_ v: String) -> Int? {
        var s = v
        if s.hasSuffix("b") { s.removeLast() }
        var scale = 1.0
        if s.hasSuffix("k") { scale = 1024; s.removeLast() }
        else if s.hasSuffix("m") { scale = 1024 * 1024; s.removeLast() }
        else if s.hasSuffix("g") { scale = 1024 * 1024 * 1024; s.removeLast() }
        guard let n = Double(s), n.isFinite, n >= 0 else { return nil }
        let total = (n * scale).rounded(.down)
        guard total <= maxBytes else { return nil }
        return Int(total)
    }
}

// MARK: - Local search

/// What a search needs from the store besides the query: mailboxes for `in:`, identities for `me`.
struct SearchEnv {
    var mailboxes: [(id: String, name: String, role: String?)]
    var me: [String]

    init(_ db: Database) throws {
        mailboxes = try Row.fetchAll(db, sql: "SELECT id, name, role FROM mailbox").map { ($0["id"], $0["name"], $0["role"]) }
        me = try String.fetchAll(db, sql: "SELECT DISTINCT lower(email) FROM identity")
    }

    init(mailboxes: [(id: String, name: String, role: String?)], me: [String]) {
        self.mailboxes = mailboxes
        self.me = me
    }

    private static let roleNames = ["spam": "junk", "draft": "drafts", "bin": "trash", "archived": "archive"]

    /// The mailboxes an `in:` value names: a role, or a name with any case and `-` for a space.
    func mailboxIds(_ v: String) -> [String] {
        let role = Self.roleNames[v] ?? v
        return mailboxes.filter { m in
            m.role == role || m.name.lowercased() == v || m.name.lowercased().replacingOccurrences(of: " ", with: "-") == v
        }.map(\.id)
    }

    /// Trash and Spam, which a search leaves out unless it names them or `in:anywhere`.
    var excluded: [String] { mailboxes.filter { $0.role == "trash" || $0.role == "junk" }.map(\.id) }
}

/// `courier_addressed(json, value)`, installed on every `mail.sqlite` connection: whether a stored address list
/// (`cc_json`, `bcc_json`) has one address whose name or address holds `value`'s words in order, as the index
/// matches them: ignoring case and accents, and the last word as a prefix once it has three characters.
enum Addressed {
    static let name = "courier_addressed"

    static let function = DatabaseFunction(name, argumentCount: 2, pure: true) { args in
        guard let json = String.fromDatabaseValue(args[0]), let value = String.fromDatabaseValue(args[1]) else { return false }
        return matches(json, value)
    }

    static func words(_ s: String) -> [Substring] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).split { !($0.isLetter || $0.isNumber) }
    }

    static func matches(_ json: String, _ value: String) -> Bool {
        let want = words(value)
        guard let last = want.last else { return false }
        let prefix = last.count >= 3
        let list = (try? JSONDecoder.jmap.decode([EmailAddress].self, from: Data(json.utf8))) ?? []
        return list.contains { address in
            let have = words(SearchIndex.people([address]))
            guard have.count >= want.count else { return false }
            return (0...(have.count - want.count)).contains { i in
                want.indices.allSatisfy { k in
                    prefix && k == want.count - 1 ? have[i + k].hasPrefix(want[k]) : have[i + k] == want[k]
                }
            }
        }
    }
}

/// A piece of SQL and its arguments, in order.
struct SQLPart {
    var sql: String
    var args: [DatabaseValue] = []

    static func joined(_ parts: [SQLPart], _ op: String) -> SQLPart {
        SQLPart(sql: parts.map { "(\($0.sql))" }.joined(separator: " \(op) "), args: parts.flatMap(\.args))
    }
}

extension SearchQuery {
    /// An FTS5 string for user text: quoted, so nothing in it is FTS syntax, and a prefix query when its last word
    /// has three or more characters. A shorter word matches only itself: a one- or two-letter prefix matches much of
    /// the mailbox, and only three-letter prefixes are indexed. Nil when it has no word to match.
    static func ftsString(_ s: String, prefix: Bool) -> String? {
        let clean = s.replacingOccurrences(of: "\"", with: " ").replacingOccurrences(of: "\0", with: "")
        let words = clean.split { !($0.isLetter || $0.isNumber) }
        guard let last = words.last else { return nil }
        return "\"\(clean)\"" + (prefix && last.count >= 3 ? "*" : "")
    }

    /// The node as one FTS5 expression, when it is made only of text: words, phrases, address and subject terms,
    /// and AND, OR and NOT of those (FTS5's NOT needs something to subtract from). Not `cc:` or `bcc:`: the index
    /// holds every recipient in one column, so those need `recipient(_:_:)`'s check too.
    static func fts(_ n: Node, _ env: SearchEnv) -> String? {
        switch n {
        case .text(let w, let phrase): return ftsString(w, prefix: !phrase)
        case .field(.cc, _), .field(.bcc, _): return nil
        case .field(let f, let v):
            let column = f == .subject ? "subject" : f == .from ? "sender" : "recipients"
            return ftsString(v, prefix: true).map { "\(column) : \($0)" }
        case .or(let xs):
            let parts = xs.compactMap { fts($0, env) }
            return parts.count == xs.count ? "(\(parts.joined(separator: " OR ")))" : nil
        case .and(let xs):
            var positive: [String] = [], negative: [String] = []
            for x in xs {
                if case .not(let y) = x, let f = fts(y, env) { negative.append(f) } else if let f = fts(x, env) { positive.append(f) } else { return nil }
            }
            return conjunction(positive, negative)
        default: return nil
        }
    }

    /// `positive` AND-ed, less each of `negative`. FTS5's NOT is left-associative, so each one is grouped:
    /// `a -(b -c)` is `a NOT (b NOT c)`, not `(a NOT b) NOT c`.
    static func conjunction(_ positive: [String], _ negative: [String]) -> String? {
        guard !positive.isEmpty else { return nil }
        return "((\(positive.joined(separator: " AND ")))" + negative.map { " NOT (\($0))" }.joined() + ")"
    }

    /// Any of this account's addresses among the recipients.
    static func meFTS(_ env: SearchEnv) -> String? {
        let list = env.me.compactMap { ftsString($0, prefix: false) }
        return list.isEmpty ? nil : "recipients : (\(list.joined(separator: " OR ")))"
    }

    /// A `cc:`, `bcc:` or `to:me` term: the FTS5 expression that finds its candidates among all the recipients, and
    /// the check that keeps those with the address in that header. `to:me` is checked too, as the index matches
    /// `team-alex@example.test` for `alex@example.test`.
    static func recipient(_ n: Node, _ env: SearchEnv) -> (text: String, check: SQLPart)? {
        let columns: [String]
        switch n {
        case .field(.cc, _), .me(.cc): columns = ["e.cc_json"]
        case .field(.bcc, _), .me(.bcc): columns = ["e.bcc_json"]
        case .me(.to): columns = ["e.to_json", "e.cc_json", "e.bcc_json"]
        default: return nil
        }
        if case .field(_, let v) = n {
            guard let f = ftsString(v, prefix: true) else { return nil }
            return ("recipients : \(f)", SQLPart(sql: "\(Addressed.name)(\(columns[0]), ?)", args: [v.databaseValue]))
        }
        guard let f = meFTS(env) else { return nil }
        let checks = columns.map { column in
            """
            EXISTS (SELECT 1 FROM json_each(\(column)) j
                    WHERE lower(json_extract(j.value, '$.email')) IN (SELECT lower(email) FROM identity))
            """
        }
        return (f, SQLPart(sql: "(" + checks.joined(separator: " OR ") + ")"))
    }

    static func match(_ expression: String) -> SQLPart {
        SQLPart(sql: "e.rowid IN (SELECT rowid & \(SearchIndex.rowidMask) FROM email_fts WHERE email_fts MATCH ?)",
                args: [expression.databaseValue])
    }

    /// The text terms an AND of `xs` requires, as one FTS5 expression, and the other terms as WHERE clauses over
    /// `email e`. Nil text when no text term is required (FTS5's NOT needs something to subtract from).
    static func split(_ xs: [Node], _ env: SearchEnv) -> (text: String?, rest: [SQLPart]) {
        var positive: [String] = [], negative: [String] = [], negated: [Node] = [], rest: [Node] = [], checks: [SQLPart] = []
        for x in xs {
            if case .not(let y) = x, let f = fts(y, env) {
                negative.append(f)
                negated.append(x)
            } else if let f = fts(x, env) {
                positive.append(f)
            } else if let r = recipient(x, env) {
                positive.append(r.text)
                checks.append(r.check)
            } else {
                rest.append(x)
            }
        }
        guard let text = conjunction(positive, negative) else { return (nil, (negated + rest).map { sql($0, env) }) }
        return (text, checks + rest.map { sql($0, env) })
    }

    /// A WHERE clause over `email e`.
    static func sql(_ n: Node, _ env: SearchEnv) -> SQLPart {
        if let f = fts(n, env) { return match(f) }
        switch n {
        case .and(let xs):
            // The text terms become one MATCH, which SQLite runs first; the rest filter what it found.
            let (text, rest) = split(xs, env)
            return SQLPart.joined((text.map { [match($0)] } ?? []) + rest, "AND")
        case .or(let xs): return SQLPart.joined(xs.map { sql($0, env) }, "OR")
        case .not(let x):
            let inner = sql(x, env)
            return SQLPart(sql: "NOT (\(inner.sql))", args: inner.args)
        case .field(.cc, _), .field(.bcc, _), .me(.to), .me(.cc), .me(.bcc):
            guard let r = recipient(n, env) else { return SQLPart(sql: "0") }
            return SQLPart.joined([match(r.text), r.check], "AND")
        case .text, .field: return SQLPart(sql: "0")
        case .me(.from):
            // NULL-safe, so `-from:me` keeps a message with no sender.
            return SQLPart(sql: "(e.from_email IS NOT NULL AND e.from_email IN (SELECT lower(email) FROM identity))")
        case .me: return SQLPart(sql: "0")
        case .attachment: return SQLPart(sql: "e.has_attachment = 1")
        case .filename(let v):
            guard let f = ftsString(v, prefix: true) else { return SQLPart(sql: "0") }
            return SQLPart(
                sql: "e.rowid IN (SELECT rowid & \(SearchIndex.rowidMask) FROM email_attachment_fts WHERE email_attachment_fts MATCH ?)",
                args: [f.databaseValue])
        case .invite:
            return SQLPart(sql: """
                (e.calendar_uid IS NOT NULL
                 OR EXISTS (SELECT 1 FROM attachment a WHERE a.email_id = e.id
                            AND (lower(a.type) = 'text/calendar' OR lower(a.name) LIKE '%.ics')))
                """)
        case .link:
            return SQLPart(sql: """
                (e.login_link IS NOT NULL
                 OR lower(e.preview) LIKE '%http://%'
                 OR lower(e.preview) LIKE '%https://%'
                 OR lower(e.preview) LIKE '%www.%'
                 OR e.rowid IN (SELECT rowid & \(SearchIndex.rowidMask) FROM email_fts
                                WHERE email_fts MATCH 'body : ("http" OR "https" OR "www")'))
                """)
        case .flag(let f):
            switch f {
            case .unread: return SQLPart(sql: "e.seen = 0")
            case .read: return SQLPart(sql: "e.seen = 1")
            case .starred: return SQLPart(sql: "e.flagged = 1")
            case .draft: return SQLPart(sql: "e.draft = 1")
            // `$important` (RFC 8457): the server's triage and the user's corrections.
            case .important: return SQLPart(sql: "e.keywords LIKE '%\"$important\"%'")
            case .snoozed:
                return SQLPart(sql: """
                    (EXISTS (SELECT 1 FROM snooze sn WHERE sn.thread_id = e.thread_id)
                     OR EXISTS (SELECT 1 FROM email_mailbox sm JOIN mailbox mb ON mb.id = sm.mailbox_id
                                WHERE sm.email_id = e.id AND mb.role = 'snoozed'))
                    """)
            }
        case .mailbox(let v):
            let ids = env.mailboxIds(v)
            guard !ids.isEmpty else { return SQLPart(sql: "0") }
            return SQLPart(
                sql: "EXISTS (SELECT 1 FROM email_mailbox x WHERE x.email_id = e.id AND x.mailbox_id IN (\(databaseQuestionMarks(count: ids.count))))",
                args: ids.map(\.databaseValue))
        case .anywhere: return SQLPart(sql: "1")
        case .before(let d): return SQLPart(sql: "e.received_at < ?", args: [d.timeIntervalSince1970.databaseValue])
        case .after(let d): return SQLPart(sql: "e.received_at >= ?", args: [d.timeIntervalSince1970.databaseValue])
        case .larger(let n): return SQLPart(sql: "e.size > ?", args: [n.databaseValue])
        case .smaller(let n): return SQLPart(sql: "e.size < ?", args: [n.databaseValue])
        case .list(let v):
            let like = v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            // NULL-safe, so `-list:` keeps mail from no list.
            return SQLPart(sql: "(e.list_id IS NOT NULL AND e.list_id LIKE ? ESCAPE '\\')", args: ["%\(like)%".databaseValue])
        }
    }

    /// Which of Trash and Spam the search asks for, by naming them or `in:anywhere`: the others are left out, as in
    /// Gmail. A negated term asks for nothing, so `-in:spam` still leaves Trash out, and `in:trash OR x` still leaves
    /// Spam out.
    static func reachedExcluded(_ n: Node, _ env: SearchEnv, negated: Bool = false) -> Set<String> {
        switch n {
        case .and(let xs), .or(let xs): return xs.reduce(into: []) { $0.formUnion(reachedExcluded($1, env, negated: negated)) }
        case .not(let x): return reachedExcluded(x, env, negated: !negated)
        case .anywhere: return negated ? [] : Set(env.excluded)
        case .mailbox(let v): return negated ? [] : Set(env.mailboxIds(v)).intersection(env.excluded)
        default: return []
        }
    }

    /// Trash and Spam mailboxes this search leaves out.
    func leftOut(_ env: SearchEnv) -> [String] {
        guard let root else { return [] }
        let reached = Self.reachedExcluded(root, env)
        return env.excluded.filter { !reached.contains($0) }
    }

    /// A message in none of `ids`, as a WHERE clause over `email e`.
    static func outside(_ ids: [String]) -> SQLPart {
        SQLPart(
            sql: "NOT EXISTS (SELECT 1 FROM email_mailbox x WHERE x.email_id = e.id AND x.mailbox_id IN (\(databaseQuestionMarks(count: ids.count))))",
            args: ids.map(\.databaseValue))
    }

    /// The node over `email e` with every text term unknown (NULL), as the server may have matched text this
    /// device doesn't hold: 0 only for a message the node can't match whatever its text.
    static func possible(_ n: Node, _ env: SearchEnv) -> SQLPart {
        switch n {
        case .text, .field, .me(.to), .me(.cc), .me(.bcc), .filename, .invite, .link: return SQLPart(sql: "NULL")
        case .and(let xs), .or(let xs):
            guard !xs.isEmpty else { return SQLPart(sql: "1") }
            if case .and = n { return SQLPart.joined(xs.map { possible($0, env) }, "AND") }
            return SQLPart.joined(xs.map { possible($0, env) }, "OR")
        case .not(let x):
            let inner = possible(x, env)
            return SQLPart(sql: "NOT (\(inner.sql))", args: inner.args)
        default: return sql(n, env)
        }
    }

    /// The whole search: the text every hit must match, when there is such text, and a WHERE clause over `email e`
    /// for the rest, with Trash and Spam left out unless named.
    func plan(_ env: SearchEnv) -> (text: String?, rest: SQLPart?)? {
        guard let root else { return nil }
        var text: String?, parts: [SQLPart] = []
        if let f = Self.fts(root, env) {
            text = f
        } else if case .and(let xs) = root {
            let s = Self.split(xs, env)
            text = s.text
            parts = s.text == nil ? [Self.sql(root, env)] : s.rest
        } else if let r = Self.recipient(root, env) {
            text = r.text
            parts = [r.check]
        } else {
            parts = [Self.sql(root, env)]
        }
        let excluded = leftOut(env)
        if !excluded.isEmpty { parts.append(Self.outside(excluded)) }
        return (text, parts.isEmpty ? nil : parts.count == 1 ? parts[0] : SQLPart.joined(parts, "AND"))
    }

    /// The whole search as one WHERE clause over `email e`.
    func whereClause(_ env: SearchEnv) -> SQLPart? {
        guard let (text, rest) = plan(env) else { return nil }
        let parts = (text.map { [Self.match($0)] } ?? []) + (rest.map { [$0] } ?? [])
        return parts.count == 1 ? parts[0] : SQLPart.joined(parts, "AND")
    }
}

/// One thread a search found, and the newest of its messages that matched.
public struct SearchHit: Sendable, Hashable {
    public var threadId: String
    public var emailId: String
    public var at: Date
}

/// How much of the account a local search can read: every message's subject, people and first lines, and the
/// full text of those whose body is on this device.
public struct SearchCoverage: Sendable, Equatable {
    public var messages: Int
    public var withText: Int
    /// Messages stored before the index existed are still being added to it.
    public var indexing: Bool
    public init(messages: Int, withText: Int, indexing: Bool) {
        self.messages = messages
        self.withText = withText
        self.indexing = indexing
    }
}

extension Database {
    /// The threads matching a search, newest matching message first, at most `cap` of them.
    public func search(_ query: SearchQuery, cap: Int = 2000) throws -> [SearchHit] {
        guard let (text, rest) = query.plan(try SearchEnv(self)) else { return [] }
        guard let text else {
            let clause = rest ?? SQLPart(sql: "1")
            return try Row.fetchAll(self, sql: """
                SELECT e.thread_id, e.id, MAX(e.received_at) AS at FROM email e WHERE \(clause.sql)
                GROUP BY e.thread_id ORDER BY at DESC, e.thread_id DESC LIMIT ?
                """, arguments: StatementArguments(clause.args + [cap.databaseValue])).map {
                SearchHit(threadId: $0["thread_id"], emailId: $0["id"], at: Date(timeIntervalSince1970: $0["at"]))
            }
        }
        // Matches stream a day at a time, newest day first (`SearchIndex.key`), so a word in half the mailbox reads
        // only the days that fill `cap` threads. Within a day they come in no date order, so a day is read whole.
        let cursor = try Row.fetchCursor(self, sql: """
            SELECT e.thread_id, e.id, e.received_at FROM email_fts f CROSS JOIN email e ON e.rowid = (f.rowid & \(SearchIndex.rowidMask))
            WHERE email_fts MATCH ?\(rest.map { " AND (\($0.sql))" } ?? "") ORDER BY f.rowid DESC
            """, arguments: StatementArguments([text.databaseValue] + (rest?.args ?? [])))
        var hits: [String: SearchHit] = [:]
        var lastDay: Int64?
        while let r = try cursor.next() {
            let at: Double = r[2]
            let day = SearchIndex.day(at)
            if hits.count >= cap, day != lastDay { break }
            lastDay = day
            let thread: String = r[0]
            if let hit = hits[thread], hit.at.timeIntervalSince1970 >= at { continue }
            hits[thread] = SearchHit(threadId: thread, emailId: r[1], at: Date(timeIntervalSince1970: at))
        }
        let sorted = hits.values.sorted { ($0.at, $0.threadId) > ($1.at, $1.threadId) }
        return Array(sorted.prefix(cap))
    }

    /// The rows for some hits, in their order. Each row's preview is a snippet of the message that matched, around
    /// the first place a term appears: in its first lines, else in its body when the body is on this device. A
    /// message whose subject or sender holds a term keeps its first lines, and at most `bodyLimit` bodies are read,
    /// since each is decompressed and reduced to text.
    public func searchRows(_ hits: some Collection<SearchHit>, terms: [String], bodyLimit: Int = 40) throws -> [ThreadSummary] {
        guard !hits.isEmpty else { return [] }
        var rows: [String: ThreadSummary] = [:]
        var texts: [String: (preview: String, shown: String, hasBody: Bool)] = [:]
        for chunk in Array(hits).chunked(400) {
            for r in try Row.fetchAll(self, sql: "SELECT * FROM thread_row WHERE thread_id IN (\(databaseQuestionMarks(count: chunk.count)))",
                                      arguments: StatementArguments(chunk.map(\.threadId))) {
                let row = ThreadSummary(r)
                rows[row.id] = row
            }
            // Whether a body is stored comes from its key alone: a body is read only for a row that needs it.
            for r in try Row.fetchAll(self, sql: """
                SELECT e.id, e.preview, e.subject, e.from_name, e.from_email,
                       EXISTS (SELECT 1 FROM body b WHERE b.email_id = e.id) AS has_body
                FROM email e WHERE e.id IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments(chunk.map(\.emailId))) {
                let shown = [r["subject"], r["from_name"], r["from_email"]].compactMap { $0 as String? }.joined(separator: " ")
                texts[r["id"]] = (r["preview"], shown, r["has_body"])
            }
        }
        var bodies = 0
        return try hits.compactMap { hit in
            guard var row = rows[hit.threadId] else { return nil }
            row.sortAt = hit.at
            // A hit whose message is gone (a server hit kept by its thread) shows nothing: its row would preview and
            // act on another message.
            guard let t = texts[hit.emailId] else { return nil }
            row.shownId = hit.emailId
            row.preview = t.preview
            guard !terms.isEmpty else { return row }
            if let s = SearchText.snippet(t.preview, terms: terms) {
                row.preview = s
            } else if bodies < bodyLimit, t.hasBody, SearchText.ranges(of: terms, in: t.shown, limit: 1).isEmpty,
                      let b = try Row.fetchOne(self, sql: "SELECT format, data FROM body WHERE email_id = ?", arguments: [hit.emailId]) {
                bodies += 1
                if let s = SearchText.snippet(SearchIndex.text(format: b["format"], data: b["data"]), terms: terms) { row.preview = s }
            }
            return row
        }
    }

    /// The person a word being typed most likely means: of recent senders whose name or address has a word starting
    /// with it, the one who wrote most. Nil for this account's own addresses, or when nobody matches.
    public func senderSuggestion(_ word: String) throws -> EmailAddress? {
        guard word.count >= 3, let f = SearchQuery.ftsString(word, prefix: true) else { return nil }
        let mine = Set(try String.fetchAll(self, sql: "SELECT lower(email) FROM identity"))
        var count: [String: Int] = [:], name: [String: String] = [:], order: [String] = []
        for r in try Row.fetchAll(self, sql: """
            SELECT e.from_name, e.from_email FROM email_fts f CROSS JOIN email e ON e.rowid = (f.rowid & \(SearchIndex.rowidMask))
            WHERE email_fts MATCH ? ORDER BY f.rowid DESC LIMIT 300
            """, arguments: ["sender : \(f)"]) {
            guard let email: String = r["from_email"], !email.isEmpty, !mine.contains(email) else { continue }
            if count[email] == nil { order.append(email) }
            count[email, default: 0] += 1
            if name[email] == nil, let n: String = r["from_name"], !n.isEmpty { name[email] = n }
        }
        guard let best = order.max(by: { count[$0]! < count[$1]! }) else { return nil }
        return EmailAddress(name: name[best], email: best)
    }

    /// The server's hits whose thread still has a message the search could match by what this device knows: a hit
    /// read since `is:unread` found it, or moved to Trash, is dropped.
    public func searchServerHits(_ hits: [SearchHit], _ query: SearchQuery) throws -> [SearchHit] {
        guard let root = query.root, !hits.isEmpty else { return hits }
        let env = try SearchEnv(self)
        let excluded = query.leftOut(env)
        let clause = SQLPart.joined([SearchQuery.possible(root, env)] + (excluded.isEmpty ? [] : [SearchQuery.outside(excluded)]), "AND")
        // By the message the server found, not its thread: another message there (unread, say) doesn't keep a hit
        // this device now rules out. A hit whose message isn't stored here stays: nothing rules it out.
        var stored = Set<String>(), keep = Set<String>()
        for chunk in hits.chunked(400) {
            let ids = StatementArguments(chunk.map(\.emailId).map(\.databaseValue))
            let marks = databaseQuestionMarks(count: chunk.count)
            stored.formUnion(try String.fetchAll(self, sql: "SELECT id FROM email WHERE id IN (\(marks))", arguments: ids))
            keep.formUnion(try String.fetchAll(self, sql: """
                SELECT e.id FROM email e WHERE e.id IN (\(marks)) AND (\(clause.sql)) IS NOT 0
                """, arguments: ids + StatementArguments(clause.args)))
        }
        return hits.filter { keep.contains($0.emailId) || !stored.contains($0.emailId) }
    }

    /// The open thread's row as it is now, kept in a search's list it no longer matches: nil when the thread is gone
    /// or is only in mailboxes the search leaves out, such as Trash it was moved to.
    public func searchKeptRow(_ threadId: String, _ query: SearchQuery) throws -> ThreadSummary? {
        let excluded = query.leftOut(try SearchEnv(self))
        let outside = excluded.isEmpty ? SQLPart(sql: "1") : SearchQuery.outside(excluded)
        return try Row.fetchOne(self, sql: """
            SELECT * FROM thread_row WHERE thread_id = ?
              AND EXISTS (SELECT 1 FROM email e WHERE e.thread_id = thread_row.thread_id AND \(outside.sql))
            """, arguments: StatementArguments([threadId.databaseValue] + outside.args)).map { ThreadSummary($0) }
    }

    public func searchCoverage() throws -> SearchCoverage {
        SearchCoverage(
            messages: try Int.fetchOne(self, sql: "SELECT COUNT(*) FROM email") ?? 0,
            withText: try Int.fetchOne(self, sql: "SELECT COUNT(*) FROM body") ?? 0,
            indexing: try meta(MetaKey.searchBackfill) != nil)
    }
}

// MARK: - Highlights and snippets

public enum SearchText {
    private static func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    /// Where the terms appear in `text`, each at the start of a word, ignoring case and accents, in order and
    /// without overlaps. At most `limit` places.
    public static func ranges(of terms: [String], in text: String, limit: Int = 50) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        for term in terms where !term.isEmpty {
            var from = text.startIndex
            while out.count < limit, let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex),
                  !r.isEmpty {  // a combining mark alone can match nothing, which would never advance
                if r.lowerBound == text.startIndex || !isWord(text[text.index(before: r.lowerBound)]) { out.append(r) }
                from = r.upperBound
            }
        }
        out.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for r in out {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// About `width` characters of `text` on one line, from a little before the first place a term appears, with
    /// an ellipsis where it was cut. Nil when no term appears.
    public static func snippet(_ text: String, terms: [String], width: Int = 160) -> String? {
        var first: Range<String.Index>?
        for term in terms where !term.isEmpty {
            var from = text.startIndex
            while let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex),
                  !r.isEmpty {  // a combining mark alone can match nothing, which would never advance
                if r.lowerBound == text.startIndex || !isWord(text[text.index(before: r.lowerBound)]) {
                    if first.map({ r.lowerBound < $0.lowerBound }) ?? true { first = r }
                    break
                }
                from = r.upperBound
            }
        }
        guard let hit = first else { return nil }
        // Up to 20 characters of lead-in, starting at a word: a phone row shows the preview beside the subject, so
        // the match has to come early.
        var start = text.index(hit.lowerBound, offsetBy: -20, limitedBy: text.startIndex) ?? text.startIndex
        if start > text.startIndex {
            while start < hit.lowerBound, isWord(text[start]) { start = text.index(after: start) }
            // A cut that saves only a word or so isn't worth the ellipsis.
            if text.distance(from: text.startIndex, to: start) <= 8 { start = text.startIndex }
        }
        let end = text.index(start, offsetBy: width, limitedBy: text.endIndex) ?? text.endIndex
        let line = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + line + (end < text.endIndex ? "…" : "")
    }
}

// MARK: - The index

/// `email_fts` (design.md "Tables"): one row per message with its subject, sender, recipients, and body text, or
/// its first lines until the body is fetched. Contentless: the text lives in `email` and `body`, and a row is
/// replaced whole.
enum SearchIndex {
    /// Body text beyond this is not indexed.
    static let bodyLimit = 100_000

    /// The low bits of a key hold the message's rowid, which stays below 2^28 (268 million stored messages).
    static let rowidBits: Int64 = 28
    static let rowidMask: Int64 = (1 << 28) - 1

    /// A message's row in `email_fts`: the day it arrived (UTC) above its rowid. FTS5 reads matches in key order,
    /// so a search reads the newest days first and stops once it has enough, however many messages match. Days,
    /// not seconds, keep neighboring keys close, which keeps the index small.
    static func key(rowid: Int64, receivedAt: Double) -> Int64 {
        (day(receivedAt) << rowidBits) | (rowid & rowidMask)
    }

    static func day(_ receivedAt: Double) -> Int64 { max(0, Int64(receivedAt)) / 86_400 }

    /// `key` in SQL, for the `email` row named `table`.
    static func keySQL(_ table: String) -> String {
        "((max(0, CAST(\(table).received_at AS INTEGER)) / 86400 << \(rowidBits)) | (\(table).rowid & \(rowidMask)))"
    }

    static func remove(_ db: Database, key: Int64) throws {
        try db.cachedStatement(sql: "DELETE FROM email_fts WHERE rowid = ?").execute(arguments: [key])
        try db.cachedStatement(sql: "DELETE FROM email_attachment_fts WHERE rowid = ?").execute(arguments: [key])
    }

    static func putAttachments(_ db: Database, key: Int64, filenames: String) throws {
        try db.cachedStatement(sql: "INSERT OR REPLACE INTO email_attachment_fts (rowid, filename) VALUES (?, ?)")
            .execute(arguments: [key, filenames])
    }

    static func removeAttachments(_ db: Database, key: Int64) throws {
        try db.cachedStatement(sql: "DELETE FROM email_attachment_fts WHERE rowid = ?").execute(arguments: [key])
    }

    static func people(_ list: [EmailAddress]) -> String {
        list.map { [$0.name ?? "", $0.email].filter { !$0.isEmpty }.joined(separator: " ") }.joined(separator: " ")
    }

    /// A stored body as plain text: HTML reduced to its text, cut at `bodyLimit`.
    static func text(format: String, data: Data) -> String {
        let s = BodyCodec.decode(data)
        let text = format == "html" ? PlainText.fromHTML(s) : s
        return text.count > bodyLimit ? String(text.prefix(bodyLimit)) : text
    }

    static func put(_ db: Database, key: Int64, subject: String, sender: String, recipients: String, body: String) throws {
        try db.cachedStatement(sql: "INSERT OR REPLACE INTO email_fts (rowid, subject, sender, recipients, body) VALUES (?, ?, ?, ?, ?)")
            .execute(arguments: [key, subject, sender, recipients, body])
    }

    private static func addresses(_ json: String?) -> [EmailAddress] {
        guard let json else { return [] }
        return (try? JSONDecoder.jmap.decode([EmailAddress].self, from: Data(json.utf8))) ?? []
    }

    static let rowColumns = """
        e.id AS email_id, e.rowid AS rowid, e.received_at, e.subject, e.from_name, e.from_email, e.to_json, e.cc_json, e.bcc_json, e.preview,
        b.format, b.data
        """

    /// Indexes a stored message from its row: its body text if the body is stored, else its first lines, plus its
    /// attachment filenames in both `email_fts` (for bare matches) and `email_attachment_fts` (for `filename:`).
    static func put(_ db: Database, row r: Row) throws {
        let baseBody: String
        if let format: String = r["format"], let data: Data = r["data"] { baseBody = text(format: format, data: data) } else { baseBody = r["preview"] ?? "" }
        let emailId: String = r["email_id"]
        let names = try String.fetchOne(
            db.cachedStatement(sql: "SELECT group_concat(name, ' ') FROM attachment WHERE email_id = ?"),
            arguments: [emailId]) ?? ""
        let body = names.isEmpty ? baseBody : (baseBody.isEmpty ? names : "\(baseBody)\n\(names)")
        let from = [r["from_name"] as String? ?? "", r["from_email"] as String? ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
        let to = people(addresses(r["to_json"]) + addresses(r["cc_json"]) + addresses(r["bcc_json"]))
        let k = key(rowid: r["rowid"], receivedAt: r["received_at"])
        try put(db, key: k, subject: r["subject"] ?? "", sender: from, recipients: to, body: body)
        if names.isEmpty {
            try removeAttachments(db, key: k)
        } else {
            try putAttachments(db, key: k, filenames: names)
        }
    }
}

extension Database {
    /// Indexes one stored message again, such as after its body arrives.
    func indexForSearch(emailId: String) throws {
        guard let r = try Row.fetchOne(self, sql: "SELECT \(SearchIndex.rowColumns) FROM email e LEFT JOIN body b ON b.email_id = e.id WHERE e.id = ?",
                                       arguments: [emailId]) else { return }
        try SearchIndex.put(self, row: r)
    }

    /// Indexes the next `limit` messages stored before the index existed. Returns false when none are left.
    func indexBacklog(limit: Int) throws -> Bool {
        guard let cursor = try meta(MetaKey.searchBackfill).flatMap(Int64.init) else { return false }
        let rows = try Row.fetchAll(self, sql: """
            SELECT \(SearchIndex.rowColumns) FROM email e LEFT JOIN body b ON b.email_id = e.id
            WHERE e.rowid > ? ORDER BY e.rowid LIMIT ?
            """, arguments: [cursor, limit])
        // In key order: FTS5 writes out what it holds whenever a key is lower than the one before.
        let keyed = rows.map { (SearchIndex.key(rowid: $0["rowid"], receivedAt: $0["received_at"]), $0) }
        for (_, r) in keyed.sorted(by: { $0.0 < $1.0 }) { try SearchIndex.put(self, row: r) }
        if rows.count < limit {
            try setMeta(MetaKey.searchBackfill, nil)
            return false
        }
        try setMeta(MetaKey.searchBackfill, String(rows.last!["rowid"] as Int64))
        return true
    }
}

extension MailStore {
    /// Indexes the next 500 unindexed messages in one transaction, then checkpoints. False when none are left. The
    /// checkpoint runs between batches because the WAL is reused only after one completes with no write in between:
    /// back-to-back batches would grow it by the size of the whole index.
    func indexBacklogBatch() throws -> Bool {
        let more = try write { try $0.indexBacklog(limit: 500) }
        try checkpointNow()
        return more
    }
}

#if DEBUG
extension MailStore {
    /// Drops the search index and builds it again, 500 messages per transaction, as after the update that adds it
    /// (the benchmark's `store_index_all_ms`).
    public func rebuildSearchIndex() throws {
        try write { db in
            try db.execute(sql: "INSERT INTO email_fts(email_fts) VALUES('delete-all')")
            try db.execute(sql: "INSERT INTO email_attachment_fts(email_attachment_fts) VALUES('delete-all')")
            try db.setMeta(MetaKey.searchBackfill, "0")
        }
        while try indexBacklogBatch() {}
    }
}
#endif

// MARK: - The server

/// What to ask the server: everything, or a filter.
enum ServerFilter: Equatable {
    case all
    case filter(JSONValue)
}

extension SearchQuery {
    /// The search as a JMAP `Email/query` filter (RFC 8621 section 4.4.1), with Trash and Spam left out as the local
    /// search leaves them. Nil when a term has no standard filter (`list:`) or names nothing (an unknown `in:`), so
    /// the server is not asked.
    func jmapFilter(_ env: SearchEnv) -> ServerFilter? {
        guard let root else { return nil }
        func combine(_ op: String, _ xs: [Node]) -> ServerFilter? {
            var list: [JSONValue] = []
            for x in xs {
                switch condition(x) {
                case nil: return nil
                case .all?: if op == "OR" { return .all }
                case .filter(let c)?: list.append(c)
                }
            }
            if list.isEmpty { return op == "NOT" ? nil : .all }
            if list.count == 1, op != "NOT" { return .filter(list[0]) }
            return .filter(.object(["operator": .string(op), "conditions": .array(list)]))
        }
        func any(_ list: [JSONValue]) -> ServerFilter {
            .filter(list.count == 1 ? list[0] : .object(["operator": "OR", "conditions": .array(list)]))
        }
        func condition(_ n: Node) -> ServerFilter? {
            switch n {
            case .and(let xs): return combine("AND", xs)
            case .or(let xs): return combine("OR", xs)
            case .not(let x): return combine("NOT", [x])
            case .text(let w, _): return .filter(["text": .string(w)])
            // `to:` is any recipient, as on this device.
            case .field(.to, let v): return any(["to", "cc", "bcc"].map { JSONValue.object([$0: .string(v)]) })
            case .field(let f, let v): return .filter(.object([f.rawValue: .string(v)]))
            case .me(let f):
                guard !env.me.isEmpty else { return nil }
                let keys = f == .to ? ["to", "cc", "bcc"] : [f.rawValue]
                return any(env.me.flatMap { a in keys.map { JSONValue.object([$0: .string(a)]) } })
            case .attachment: return .filter(["hasAttachment": true])
            case .filename, .invite, .link: return nil
            case .flag(let f):
                switch f {
                case .unread: return .filter(["notKeyword": "$seen"])
                case .read: return .filter(["hasKeyword": "$seen"])
                case .starred: return .filter(["hasKeyword": "$flagged"])
                case .draft: return .filter(["hasKeyword": "$draft"])
                case .important: return .filter(["hasKeyword": "$important"])
                case .snoozed:
                    let ids = env.mailboxIds("snoozed")
                    guard !ids.isEmpty else { return nil }
                    return any(ids.map { JSONValue.object(["inMailbox": .string($0)]) })
                }
            case .mailbox(let v):
                let ids = env.mailboxIds(v)
                guard !ids.isEmpty else { return nil }
                return any(ids.map { JSONValue.object(["inMailbox": .string($0)]) })
            case .anywhere: return .all
            case .before(let d): return .filter(["before": .string(JMAPDate.format(d))])
            case .after(let d): return .filter(["after": .string(JMAPDate.format(d))])
            case .larger(let n): return .filter(["minSize": .number(Double(n + 1))])
            case .smaller(let n): return .filter(["maxSize": .number(Double(n))])
            case .list: return nil
            }
        }
        guard let filter = condition(root) else { return nil }
        let excluded = leftOut(env)
        guard !excluded.isEmpty else { return filter }
        // In none of them, as the local query asks: `inMailboxOtherThan` would also admit a trashed message that
        // keeps another label, and a page of those could hide the matches that count.
        let outside = JSONValue.object(["operator": "NOT", "conditions": .array(excluded.map { .object(["inMailbox": .string($0)]) })])
        guard case .filter(let f) = filter else { return .filter(outside) }
        return .filter(["operator": "AND", "conditions": [f, outside]])
    }
}

extension AccountContext {
    /// Adds messages stored before the search index existed, a batch per transaction so sync and actions are not
    /// held up. Safe to call again: it resumes where it stopped.
    public func indexBacklog() async throws {
        while !closed {
            guard try mail.indexBacklogBatch() else { return }
            await Task.yield()
        }
    }

    /// Asks the server for the search and returns its hits, newest first, one per thread. A message not stored here
    /// yet is fetched and stored first, as sync would, so every hit has a row. Nil when the search can't be put to
    /// the server as a standard filter.
    public func searchServer(_ query: SearchQuery, limit: Int = 100) async throws -> [SearchHit]? {
        guard let filter = try mail.read({ db in query.jmapFilter(try SearchEnv(db)) }) else { return nil }
        guard !closed else { throw CancellationError() }
        let acct: JSONValue = .string(try await client.accountId())
        var args: [String: JSONValue] = [
            "accountId": acct, "sort": [["property": "receivedAt", "isAscending": false]],
            "collapseThreads": true, "limit": .number(Double(limit)),
        ]
        if case .filter(let f) = filter { args["filter"] = f }
        // Each `Email/get` asks for at most the server's `maxObjectsInGet`: the query and its hits go in one request
        // when they fit, in pages otherwise.
        let page = max(1, try await client.sessionIfNeeded().maxObjectsInGet)
        let properties: JSONValue = ["id", "threadId", "receivedAt"]
        var b = RequestBuilder()
        let q = b.add("Email/query", args)
        let g = limit <= page ? b.add("Email/get", ["accountId": acct, "#ids": q.ref("/ids"), "properties": properties]) : nil
        let response = try await client.call(b)
        let ids = try response.result(q, as: QueryDTO.self).ids
        var got = try g.map { try response.result($0, as: GetDTO<EmailDTO>.self).list } ?? []
        if g == nil {
            for chunk in ids.chunked(page) {
                var b = RequestBuilder()
                let get = b.add("Email/get", ["accountId": acct, "ids": .strings(chunk), "properties": properties])
                got += try await client.call(b).result(get, as: GetDTO<EmailDTO>.self).list
            }
        }
        // In the query's order: `Email/get` need not return its list in the order of the ids it was given.
        let byId = Dictionary(got.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let found = ids.compactMap { byId[$0] }
        guard !found.isEmpty else { return [] }
        let stored = try mail.read { db in
            // Chunked under SQLite's bound-argument limit, whatever count the server returned.
            try Set(found.map(\.id).chunked(400).flatMap { chunk in
                try String.fetchAll(db, sql: "SELECT id FROM email WHERE id IN (\(databaseQuestionMarks(count: chunk.count)))",
                                    arguments: StatementArguments(chunk))
            })
        }
        let missing = found.map(\.id).filter { !stored.contains($0) }
        for chunk in missing.chunked(page) {
            var b = RequestBuilder()
            let get = b.add("Email/get", ["accountId": acct, "ids": .strings(chunk), "properties": .strings(try await metadataProperties())])
            try store(try await client.call(b).result(get, as: GetDTO<EmailDTO>.self).list)
        }
        return found.map { SearchHit(threadId: $0.threadId ?? $0.id, emailId: $0.id, at: $0.receivedAt ?? Date()) }
    }
}
