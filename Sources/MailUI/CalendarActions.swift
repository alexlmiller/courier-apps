import Foundation
import MailCore
import Observation

/// What the calendar screens do to events, through the account's context (design.md "Calendar writes"): add, change,
/// delete and answer, each followed by a toast with Undo for 5 s, before any guest is told.
@MainActor
extension AccountModel {
    /// A parser for quick add lines, matching guests against the people this account writes to.
    /// The editor's When is read from the event's own start when that has passed, so a past event's day reads as typed.
    public func whenParser(_ e: EditorState) -> QuickAdd { quickAddParser(now: min(Date(), e.original.start.addingTimeInterval(-3600))) }

    public func quickAddParser(now: Date = Date()) -> QuickAdd {
        let ctx = context
        return QuickAdd(now: now, settings: calendarSettings.quickAdd,
                        calendarNames: calendars.filter { !$0.readOnly }.map(\.name)) { text in
            ctx.suggestRecipients(matching: text, limit: 5).map { QuickAdd.Contact(name: $0.name, email: $0.email) }
        }
    }

    /// Saves the calendar's settings here, then on the server for the other devices.
    public func saveCalendarSettings(_ s: CalendarSettings) {
        calendarSettings = s
        let ctx = context
        calendarChange("Couldn’t save the calendar settings.", retry: { [weak self] in self?.saveCalendarSettings(s) }) {
            try await ctx.setCalendarSettings(s)
        }
    }

    /// Runs a settings change, keeping why it failed for the pane to show with Retry.
    private func calendarChange(_ failure: String, retry: @escaping () -> Void, _ work: @escaping @Sendable () async throws -> Void) {
        Task {
            do {
                try await work()
                calendarSettingsProblem = nil
            } catch {
                calendarSettingsProblem = ("\(failure) \(Self.describe(error))", retry)
            }
        }
    }

    func reloadFeeds() {
        feedLimits = context.feedLimits()
        calendarFeeds = context.calendarFeeds()
    }

    /// Subscribes to an outside calendar. `url` may be `webcal:`, which the server reads as `https:`.
    public func addCalendarFeed(url: String, name: String, color: String?, alerts: Bool) {
        let ctx = context
        calendarChange("Couldn’t add “\(name)”.", retry: { [weak self] in self?.addCalendarFeed(url: url, name: name, color: color, alerts: alerts) }) {
            _ = try await ctx.addCalendarFeed(url: url, name: name, color: color, alerts: alerts)
        }
    }

    public func updateCalendarFeed(_ id: String, intervalMinutes: Int? = nil, alerts: Bool? = nil) {
        let ctx = context
        calendarChange("Couldn’t change the outside calendar.", retry: { [weak self] in
            self?.updateCalendarFeed(id, intervalMinutes: intervalMinutes, alerts: alerts)
        }) {
            try await ctx.updateCalendarFeed(id, intervalMinutes: intervalMinutes, alerts: alerts)
        }
    }

    public func removeCalendarFeed(_ id: String) {
        let ctx = context
        calendarChange("Couldn’t remove the outside calendar.", retry: { [weak self] in self?.removeCalendarFeed(id) }) {
            try await ctx.removeCalendarFeed(id)
        }
    }

    static func proposalAuthor(_ m: MessageSummary, me: Set<String>) -> String? {
        guard !m.from.contains(where: { me.contains($0.email.lowercased()) }) else { return nil }
        return m.from.first.map { $0.name?.split(separator: " ").first.map(String.init) ?? $0.email }
    }

    /// The open thread read for an event (`B`, spec "Event from an email"): the times proposed in it, everyone else on
    /// it, its subject without "Re:", and the newest message's Message-ID for the event's link back. Nil with no thread.
    public func threadForEvent(now: Date = Date()) -> (found: [EmailTimes.Found], guests: [QuickAdd.Contact], title: String, messageId: String?)? {
        let shown = messages.filter { !$0.isDraft }
        guard let last = shown.last else { return nil }
        let me = myAddresses
        let texts = shown.map { m in
            EmailTimes.Message(text: bodies[m.id]?.text ?? m.preview, sent: m.receivedAt,
                               author: Self.proposalAuthor(m, me: me))
        }
        var seen = Set<String>(), guests: [QuickAdd.Contact] = []
        for m in shown {
            for a in m.from + m.to + m.cc where !me.contains(a.email.lowercased()) && seen.insert(a.email.lowercased()).inserted {
                guests.append(QuickAdd.Contact(name: a.name, email: a.email))
            }
        }
        return (EmailTimes.find(texts, now: now), guests, Self.eventTitle(last.subject), last.messageId)
    }

    /// Each time found, with what the user has then: "free", "overlaps Standup", or for a part of the day ("Friday morning")
    /// its longest free stretch, "free 11 AM – 2 PM", which the time moves to the start of.
    public func checkFound(_ found: [EmailTimes.Found], length: TimeInterval = 1800) -> [(found: EmailTimes.Found, note: String, free: Bool)] {
        found.map { f in
            guard let part = f.part else {
                let busy = busy(f.start, f.start.addingTimeInterval(length))
                return (f, busy.first.map { "overlaps \($0)" } ?? "free", busy.isEmpty)
            }
            let end = f.start.addingTimeInterval(EmailTimes.partLength(part))
            guard let gap = freeStretch(f.start, end, atLeast: length) else { return (f, "busy", false) }
            var moved = f
            moved.start = gap.start
            moved.phrase = EmailTimes.phrase(gap.start, relativeTo: Date())
            if gap.start == f.start && gap.end == end { return (moved, "free", true) }
            let t = DateIntervalFormatter()
            t.dateStyle = .none
            t.timeStyle = .short
            return (moved, "free " + t.string(from: gap.start, to: gap.end), true)
        }
    }

    /// The longest stretch of at least `atLeast` in a span with no timed event of the user's.
    func freeStretch(_ start: Date, _ end: Date, atLeast: TimeInterval) -> DateInterval? {
        let hidden = hiddenCalendars
        let raw = (try? context.mail.read { try $0.occurrences(from: start, to: end) }) ?? []
        let items = CalendarGrid.merge(raw, calendars: calendars, hidden: hidden).map(\.item)
            .filter { !$0.allDay && !$0.declined && !$0.cancelled && $0.start < end && $0.end > start }.sorted { $0.start < $1.start }
        var best: DateInterval?, cursor = start
        func consider(_ a: Date, _ b: Date) {
            if b.timeIntervalSince(a) >= atLeast, b.timeIntervalSince(a) > (best?.duration ?? 0) { best = DateInterval(start: a, end: b) }
        }
        for i in items {
            consider(cursor, min(i.start, end))
            cursor = max(cursor, i.end)
        }
        consider(cursor, end)
        return best
    }

    /// The user's timed events overlapping a span, by title: "free" or "overlaps Design sync" beside a time found in mail.
    public func busy(_ start: Date, _ end: Date) -> [String] {
        let hidden = hiddenCalendars
        let raw = (try? context.mail.read { try $0.occurrences(from: start, to: end) }) ?? []
        return CalendarGrid.merge(raw, calendars: calendars, hidden: hidden).map(\.item)
            .filter { !$0.allDay && !$0.declined && !$0.cancelled && $0.start < end && $0.end > start }.map(\.summary)
    }

    /// The email an event links to (its `mid:` LINK), when it is in the local store.
    public func linkedEmail(messageId: String) -> LinkedEmail? {
        (try? context.mail.read { try $0.email(messageId: messageId) }) ?? nil
    }

    /// "Re: Fwd: Invitation: Year-end planning" → "Year-end planning".
    static func eventTitle(_ subject: String) -> String {
        var s = subject.trimmingCharacters(in: .whitespaces)
        while let r = s.range(of: #"^(re|fwd?|aw|invitation|updated invitation)\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
            s.removeSubrange(r)
        }
        return s
    }

    public func eventDetails(_ item: CalendarItem) async -> EventDetails? {
        try? await context.eventDetails(item)
    }

    /// Adds an event; its href, or nil when it couldn't be (a notice says why).
    @discardableResult
    public func addEvent(_ f: EventFields, calendar: String? = nil, notify: Bool = true) async -> String? {
        do {
            let href = try await context.createEvent(f, calendar: calendar ?? defaultCalendar, notify: notify)
            showCalendarToast("Added “\(f.summary)”")
            return href
        } catch {
            show(notice: Self.calendarFailure(error, f.summary))
            return nil
        }
    }

    @discardableResult
    public func saveEvent(_ item: CalendarItem, scope: EventScope, to f: EventFields, notify: Bool, moveTo: String? = nil) async -> Bool {
        do {
            try await context.updateEvent(item, scope: scope, to: f, notify: notify, moveTo: moveTo)
            let moved = moveTo.flatMap { to in to == item.calendarHref ? nil : calendars.first { $0.href == to }?.name }
            showCalendarToast(moved.map { "Moved “\(f.summary)” to \($0)" } ?? "Saved “\(f.summary)”")
            return true
        } catch {
            show(notice: Self.calendarFailure(error, f.summary))
            return false
        }
    }

    @discardableResult
    public func deleteEvent(_ item: CalendarItem, scope: EventScope, notify: Bool) async -> Bool {
        do {
            try await context.deleteEvent(item, scope: scope, notify: notify)
            showCalendarToast("Deleted “\(item.shownTitle)”", seconds: 15)
            return true
        } catch {
            show(notice: Self.calendarFailure(error, item.summary))
            return false
        }
    }

    /// Yes (ACCEPTED), Maybe (TENTATIVE) or No (DECLINED).
    @discardableResult
    public func respond(_ item: CalendarItem, scope: EventScope = .all, partstat: String) async -> Bool {
        do {
            try await context.respond(item, scope: scope, partstat: partstat)
            let word = ["ACCEPTED": "Yes", "TENTATIVE": "Maybe", "DECLINED": "No"][partstat] ?? partstat
            showCalendarToast("\(word) to “\(item.shownTitle)”")
            return true
        } catch {
            show(notice: Self.calendarFailure(error, item.summary))
            return false
        }
    }

    /// `Z` while the toast shows: the last change goes back as it was, and no guest hears of it.
    public func undoCalendar() async {
        guard calendarToast != nil else { return }
        hideCalendarToast()
        do {
            if try await context.undoCalendarChange(within: calendarUndoWindow + 1) { show(notice: "Undone") }
        } catch {
            show(notice: "Couldn’t undo")
        }
    }

    static func calendarFailure(_ error: Error, _ title: String) -> String {
        switch error as? CalendarWriteError {
        case .readOnly: "“\(title)” is on a read-only calendar"
        case .noCalendar: "No calendar to add to"
        default: "Couldn’t save “\(title)”"
        }
    }
}
