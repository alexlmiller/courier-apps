import Foundation

public enum UnsubscribeResult: String, Sendable {
    case accepted, manual, unavailable, rejected, unknown
}

extension AccountContext {
    /// Only the Unsubscribe button calls this. The server checks the original signed message.
    /// A transport error can mean the POST succeeded. Never put it on the retrying outbox.
    public func unsubscribe(emailId: String) async -> UnsubscribeResult {
        do {
            let session = try await client.sessionIfNeeded()
            let account = try await client.accountId()
            var b = RequestBuilder()
            guard session.mailAccountHas(Capability.unsubscribe) else {
                // Older servers and cached mail predate this capability. Only a known ordinary
                // header may be opened in a browser. Never guess from the shape of a URL.
                let post = "header:List-Unsubscribe-Post:asText"
                let get = b.add("Email/get", ["accountId": .string(account), "ids": [.string(emailId)],
                                             "properties": ["id", .string(post)]])
                let row = try await client.call(b).result(get)["list"]?.array?.first
                return row?["id"]?.string == emailId && row?[post] == .null ? .manual : .unavailable
            }
            let ref = b.add("Email/unsubscribe", ["accountId": .string(account), "emailId": .string(emailId)])
            let reply = try await client.call(b).result(ref)
            guard reply["accountId"]?.string == account, reply["emailId"]?.string == emailId,
                  let status = reply["status"]?.string.flatMap(UnsubscribeResult.init(rawValue:)) else { return .unknown }
            if status == .accepted { requestSync() }
            return status
        } catch { return .unknown }
    }
}

extension Unsubscribe {
    /// Only user-selected manual alternatives. A one-click endpoint cannot double as an inferred GET.
    public func fallback(after result: UnsubscribeResult, body: MessageBody?) -> Unsubscribe? {
        guard result != .accepted else { return nil }
        var alternative = self
        if result != .manual { alternative.web = nil }
        if let body, !body.truncated, let html = body.html, let footer = Self.footer(in: html),
           result == .manual || footer != web {
            alternative.web = footer
        }
        return alternative.web != nil || alternative.mail != nil ? alternative : nil
    }

    /// A single explicitly labelled HTTPS link in the message itself. No network access.
    /// Use the reader's bounded tokenizer so entities decode exactly once and opaque URLs survive.
    static func footer(in html: String) -> URL? {
        var link: String?
        var label = ""
        var found: URL?
        var hidden: [String] = []
        var quote = false
        let complete = HTMLTokens.scan(html, limit: MailDocument.maxHTML) { token in
            switch token {
            case .start(let tag, let attributes):
                if tag == "blockquote" || QuotedHistory.quoteKind(tag, attributes) != nil {
                    quote = true
                    return false
                }
                if !HTMLTokens.void.contains(tag) {
                    let style = attributes["style"]?.lowercased().filter { !$0.isWhitespace } ?? ""
                    if !hidden.isEmpty || tag == "head" || attributes["hidden"] != nil ||
                        attributes["aria-hidden"]?.lowercased() == "true" || style.contains("display:none") ||
                        style.contains("visibility:hidden") {
                        guard hidden.count < 128 else { return false }
                        hidden.append(tag)
                        return true
                    }
                }
                if tag == "a", hidden.isEmpty {
                    guard link == nil else { return false }
                    link = attributes["href"]
                    label = ""
                }
            case .text(let text):
                if link != nil, hidden.isEmpty, label.utf8.count <= 80 { label += String(text.prefix(81)) }
            case .end(let tag):
                if let last = hidden.last {
                    if tag == last { hidden.removeLast() }
                    return true
                }
                guard tag == "a", let href = link else { return true }
                link = nil
                let title = label.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
                guard ["unsubscribe", "unsubscribe here", "opt out", "opt-out"].contains(title) else { return true }
                guard let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), encodingInvalidCharacters: false),
                      url.scheme?.lowercased() == "https", case .browser = Links.action(url),
                      found == nil || found == url else { return false }
                found = url
            }
            return true
        }
        return (complete || quote) && link == nil ? found : nil
    }
}
