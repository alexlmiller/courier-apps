import MailCore
import WebKit

/// The reader supplies only the identity and date. The message cannot specify a calendar or guests.
struct EmailAppointment {
    let id: String
    let sent: Date
    let open: @MainActor (EmailTimes.Found) -> Void
}

extension AccountModel {
    public var canLinkAppointments: Bool {
        hasCalendar && calendars.contains { !$0.readOnly } && shownInvitation == nil
    }

    func appointment(in message: MessageSummary, open: ((EmailSource, String) -> Void)?) -> EmailAppointment? {
        guard let open, !message.isDraft else { return nil }
        return EmailAppointment(id: message.id, sent: message.receivedAt) { [weak self, id = message.id] found in
            guard let self, self.canLinkAppointments, found.start > Date(),
                  let current = self.replyTarget(id), current.receivedAt == found.sent,
                  let draft = self.appointmentDraft(for: current, at: found) else { return }
            open(draft.source, draft.title)
        }
    }

    /// The iPhone strip offers the first proposal in the newest message with an available time.
    public func firstAppointment(now: Date = Date()) -> (source: EmailSource, title: String)? {
        guard canLinkAppointments else { return nil }
        for message in messages.reversed() where !message.isDraft {
            let text = bodies[message.id]?.text ?? message.preview
            let input = EmailTimes.Message(text: text, sent: message.receivedAt, author: nil)
            if let hit = EmailTimes.mentions(input, now: now).first {
                return appointmentDraft(for: message, at: hit.found)
            }
        }
        return nil
    }

    private func appointmentDraft(for message: MessageSummary, at found: EmailTimes.Found) -> (source: EmailSource, title: String)? {
        guard var checked = checkFound([found], length: calendarSettings.quickAdd.defaultLength).first else { return nil }
        checked.found.author = Self.proposalAuthor(message, me: myAddresses)
        var draft = Self.appointmentSource(subject: message.subject, messageId: message.messageId, checked: checked)
        draft.source.replyEmailId = message.id
        return draft
    }

    static func appointmentSource(subject: String, messageId: String?,
                                  checked: (found: EmailTimes.Found, note: String, free: Bool)) -> (source: EmailSource, title: String) {
        let subject = eventTitle(subject)
        let title = subject.isEmpty ? "Appointment" : subject
        let source = EmailSource(found: [checked.found], notes: [(checked.note, checked.free)], guests: [],
                                 messageId: messageId, literalTitle: title)
        return (source, title)
    }
}

/// One instance per page load. Only an opaque URL issued for this page can open Quick Add.
@MainActor final class AppointmentLinks {
    private var targets: [String: EmailTimes.Found] = [:]

    func target(_ url: URL) -> EmailTimes.Found? { targets[url.absoluteString] }

    func decorate(_ view: WKWebView, sent: Date, now: Date = Date()) {
        let token = UUID().uuidString
        view.callAsyncJavaScript(Self.collect, arguments: ["token": token], in: nil, in: MailWebView.Coordinator.world) { [weak self, weak view] result in
            guard case let .success(value) = result, let text = value as? String, !text.isEmpty else { return }
            let message = EmailTimes.Message(text: text, sent: sent, author: nil)
            Task { [weak self, weak view] in
                let mentions = await Task.detached(priority: .utility) { EmailTimes.mentions(message, now: now) }.value
                guard let self, let view else { return }
                let marks: [[String: Any]] = mentions.map { mention in
                    let href = "courier-appointment:" + UUID().uuidString
                    self.targets[href] = mention.found
                    let when = mention.found.start.formatted(date: .abbreviated, time: .shortened)
                    return ["start": mention.range.location, "end": NSMaxRange(mention.range),
                            "href": href, "label": "Add event · " + when]
                }
                view.callAsyncJavaScript("globalThis[token]?.(marks); delete globalThis[token]",
                                         arguments: ["token": token, "marks": marks], in: nil,
                                         in: MailWebView.Coordinator.world, completionHandler: nil)
            }
        }
    }

    // In WebKit's isolated client world, map UTF-16 offsets to the original text nodes. Inline
    // formatting may split a suggestion. Existing links and quotes are boundaries. Never parse
    // mail as script or HTML. Splitting from the end keeps earlier offsets valid.
    private static let collect = #"""
    const D = Document.prototype, E = Element.prototype;
    const body = D.querySelector.call(document, 'body');
    if (!body) return '';
    const pieces = [];
    let text = '', budget = 8192;
    function visit(node) {
        if (node.nodeType === 3) {
            const start = text.length;
            text += node.data.slice(0, 65536 - start).replace(/\u00a0/g, ' ');
            pieces.push({node, start, end: text.length});
            return;
        }
        if (node.nodeType !== 1) return;
        if (E.matches.call(node, 'a,blockquote,script,style,template,noscript,form,input,textarea,select,button,code,svg,math,iframe,object,[hidden],[aria-hidden="true"],.gmail_quote,.gmail_signature,.yahoo_quoted,.moz-signature')) {
            text += '\uFFFC';
            return;
        }
        const style = getComputedStyle(node);
        if (style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0') return;
        const block = node.localName === 'br' || !['inline','contents','inline-block'].includes(style.display);
        if (block && text && !text.endsWith('\n')) text += '\n';
        for (let c = node.firstChild; c && --budget >= 0 && text.length < 65536; c = c.nextSibling) visit(c);
        if (block && !text.endsWith('\n')) text += '\n';
    }
    visit(body);
    if (text) globalThis[token] = marks => {
        for (const mark of marks.reverse()) {
            for (const {node, start, end} of pieces) {
                if (start >= mark.end) break;
                if (end <= mark.start || start === end) continue;
                const part = node.splitText(Math.max(0, mark.start - start));
                part.splitText(Math.min(end, mark.end) - Math.max(start, mark.start));
                const link = D.createElement.call(document, 'a');
                link.href = mark.href;
                link.target = '_self';
                link.title = mark.label;
                link.setAttribute('aria-label', mark.label);
                link.style.cssText = 'color:inherit!important;text-decoration:underline dotted!important;text-underline-offset:0.2em;cursor:pointer';
                part.replaceWith(link);
                link.append(part);
            }
        }
    };
    return text;
    """#
}
