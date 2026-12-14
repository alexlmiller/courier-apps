import Foundation

/// A recipient field as text: "Name <a@b>, c@d". A comma inside a quoted name or inside angle brackets
/// does not separate addresses, and `format` quotes any name that needs it, so the two round-trip.
public enum AddressList {
    public static func format(_ list: [EmailAddress]) -> String {
        list.map { a in
            guard let name = a.name, !name.isEmpty else { return a.email }
            let special = CharacterSet(charactersIn: ",;<>@\"\\:()[]")
            let shown = name.rangeOfCharacter(from: special) == nil
                ? name
                : "\"" + name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
            return "\(shown) <\(a.email)>"
        }.joined(separator: ", ")
    }

    /// The text ends in `,` or `;` outside quotes and angle brackets: the address before it is finished, so a
    /// composer can turn it into a chip. A comma inside `"Doe, Jane"` is not.
    public static func endsAddress(_ text: String) -> Bool {
        guard let last = text.last, last == "," || last == ";" else { return false }
        var quoted = false, angle = false, escaped = false
        for ch in text.dropLast() {
            if escaped { escaped = false; continue }
            switch ch {
            case "\\" where quoted: escaped = true
            case "\"": quoted.toggle()
            case "<" where !quoted: angle = true
            case ">" where !quoted: angle = false
            default: break
            }
        }
        return !quoted && !angle
    }

    public static func parse(_ text: String) -> [EmailAddress] {
        entries(text).compactMap(address)
    }

    /// As `parse`, but an entry holding several addresses run together is kept whole as its own text, so it is never
    /// cut down to its last address by a save, and `ambiguous` still finds it before a send.
    public static func parseKeepingAmbiguous(_ text: String) -> [EmailAddress] {
        entries(text).compactMap { part in
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            return ambiguous(part).isEmpty ? address(part) : EmailAddress(email: trimmed)
        }
    }

    /// The entries of a field: split at commas, semicolons and line breaks outside quotes, angle brackets and
    /// (comments).
    static func entries(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quoted = false, escaped = false, angle = false, comment = 0
        for ch in text {
            if escaped { current.append(ch); escaped = false; continue }
            switch ch {
            case "\\" where quoted || comment > 0: escaped = true; current.append(ch)
            case "\"" where comment == 0: quoted.toggle(); current.append(ch)
            case "(" where !quoted && !angle: comment += 1; current.append(ch)
            case ")" where !quoted && !angle && comment > 0: comment -= 1; current.append(ch)
            case "<" where !quoted && comment == 0: angle = true; current.append(ch)
            case ">" where !quoted && comment == 0: angle = false; current.append(ch)
            case ",", ";", "\n", "\r", "\r\n":
                if quoted || angle || comment > 0 { current.append(ch) } else { parts.append(current); current = "" }
            default: current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    /// Pasted lines as one field: each line's address, separated by commas.
    public static func joiningLines(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ",;"))) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    /// Entries that hold more than one address with no separator between them, such as "Ada <a@x> Bo <b@x>": parsed,
    /// such an entry would send only to its last address, so a composer refuses to send it.
    public static func ambiguous(_ text: String) -> [String] {
        entries(text).filter { part in
            // Outside quotes: two bracketed addresses, two bare ones, or a bare one before a bracketed one (other than
            // the same address as its own name, "a@x <a@x>").
            var quoted = false, angle = false, escaped = false, bare = 0, opens = 0, closed: String.Index?
            // A (comment) is refused whole: what it holds could pass for an address or a second one.
            if part.contains("(") || part.contains(")") {
                var q = false, e = false
                for ch in part {
                    if e { e = false; continue }
                    if ch == "\\" && q { e = true } else if ch == "\"" { q.toggle() } else if !q && (ch == "(" || ch == ")") { return true }
                }
            }
            for i in part.indices {
                let ch = part[i]
                // The same escapes as `entries`: a backslash-quote inside a quoted name doesn't end it.
                if escaped { escaped = false; continue }
                switch ch {
                case "\\" where quoted: escaped = true
                // Quotes count inside the brackets too: `<"ops>east"@x>` is one address.
                case "\"": quoted.toggle()
                case "<" where !quoted: angle = true; opens += 1
                // A `>` with no `<` open is stray: where the address ends can't be told.
                case ">" where !quoted: if !angle { return true }; angle = false; closed = i
                case "@" where !quoted && !angle: bare += 1
                default: break
                }
            }
            // A quote or bracket left open: where the address ends can't be told.
            if quoted || angle { return true }
            if opens > 1 || bare > 1 { return true }
            // Text after the closing bracket is another address run on: parsing would drop it.
            if opens == 1, let gt = closed,
               !part[part.index(after: gt)...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            // A name that is an address, quoted or not, must be this one: the domain folds, the local part only as
            // written, since a server may tell `Ops@x` from `ops@x`.
            guard opens == 1, let a = address(part), let name = a.name else { return false }
            if bare == 1 { return EmailAddress.fold(name.trimmingCharacters(in: .whitespaces)) != EmailAddress.fold(a.email) }
            return !a.namesItsAddress
        }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    static func address(_ part: String) -> EmailAddress? {
        let s = part.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        // Brackets only outside quotes: in `"desk<a@x>"@relay` they are part of the quoted local part.
        var lt: String.Index?, gt: String.Index?, quoted = false, escaped = false
        for i in s.indices {
            let ch = s[i]
            if escaped { escaped = false; continue }
            switch ch {
            case "\\" where quoted: escaped = true
            case "\"": quoted.toggle()
            case "<" where !quoted: lt = i; gt = nil
            case ">" where !quoted && lt != nil && gt == nil: gt = i
            default: break
            }
        }
        if let lt, let gt, lt < gt {
            var name = s[..<lt].trimmingCharacters(in: .whitespaces)
            if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
                name = String(name.dropFirst().dropLast())
                    .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            }
            let email = String(s[s.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
            return EmailAddress(name: name.isEmpty ? nil : name, email: email)
        }
        return EmailAddress(email: s)
    }
}
