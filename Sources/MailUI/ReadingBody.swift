import MailCore

/// The reader folds the signature and quoted history together. Expanding always returns
/// the unmodified MIME part.
struct ReadingBody {
    let source: String
    let isHTML: Bool
    let designed: Bool
    private(set) var designedHistory = false
    private let signature: Range<Int>?
    private let history: Int?
    var hasFoldedContent: Bool { signature != nil || history != nil }

    init(_ body: MessageBody, foldsQuote: Bool) {
        source = body.html ?? body.text
        isHTML = body.html != nil
        let layout = isHTML && MailDocument.isDesigned(source)
        guard !body.truncated, source.utf8.count <= MailDocument.maxHTML else {
            designed = layout
            signature = nil
            history = nil
            return
        }

        if isHTML {
            let cut = foldsQuote ? QuotedHistory.htmlCut(source) : nil
            let reply: String
            if let cut { reply = String(decoding: source.utf8.prefix(cut), as: UTF8.self) }
            else { reply = source }
            // An earlier receipt can be inside a plain reply. Keep its layout when reopened.
            designed = layout && (cut == nil || MailDocument.isDesigned(reply))
            designedHistory = layout && !designed
            history = designed ? nil : cut
            signature = designed ? nil : MailSignature.htmlRange(in: reply)
        } else {
            designed = false
            let reply = foldsQuote ? QuotedHistory.split(source)?.own : nil
            history = reply?.utf8.count
            signature = MailSignature.plainRange(in: reply ?? source)
        }
    }

    func visible(expanded: Bool) -> String {
        guard !expanded, hasFoldedContent else { return source }
        let bytes = source.utf8.prefix(history ?? source.utf8.count)
        let result: String
        if let signature {
            result = String(decoding: bytes.prefix(signature.lowerBound), as: UTF8.self)
                + String(decoding: bytes.dropFirst(signature.upperBound), as: UTF8.self)
        } else {
            result = String(decoding: bytes, as: UTF8.self)
        }
        return isHTML ? MailDocument.trimmingTrailingBlanks(result) : result
    }

    // A conversation redraws on every selection and sync. Reanalyze only a changed body.
    @MainActor private static var cache: [String: (body: MessageBody, foldsQuote: Bool, reading: ReadingBody)] = [:]

    @MainActor static func cached(id: String, body: MessageBody, foldsQuote: Bool) -> ReadingBody {
        if let hit = cache[id], hit.foldsQuote == foldsQuote, hit.body == body { return hit.reading }
        let reading = ReadingBody(body, foldsQuote: foldsQuote)
        if cache.count >= 200 { cache.removeAll() }
        cache[id] = (body, foldsQuote, reading)
        return reading
    }
}
