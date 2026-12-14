import Foundation
import MailCore

/// Events in `/` search on the Mac (design.md "Search", R6MacCalendarSearch, R6MacMailSearch): upcoming before past,
/// each part ranked by what was opened recently and often on this device, then by the store's order (soonest
/// upcoming, latest past).
public enum EventResults {
    public static func ranked(_ items: [CalendarItem], account: String, now: Date = Date(), frecency: Frecency = .shared) -> [CalendarItem] {
        items.enumerated().sorted { a, b in
            let ua = a.element.end >= now, ub = b.element.end >= now
            if ua != ub { return ua }
            let fa = frecency.score(Frecency.event(a.element.id, account: account), at: now),
                fb = frecency.score(Frecency.event(b.element.id, account: account), at: now)
            if fa != fb { return fa > fb }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// An event that can lead mail's results: upcoming within two weeks, not cancelled, with every word typed in its
    /// title (filters such as `with:` don't count). The first such in ranked order.
    public static func topHit(_ ranked: [CalendarItem], query: String, now: Date = Date()) -> CalendarItem? {
        let q = EventQuery.parse(query, now: now)
        guard !q.words.isEmpty, q.with.isEmpty, q.at.isEmpty, q.cal.isEmpty, q.before == nil, q.after == nil else { return nil }
        let words = q.words.map { $0.lowercased() }
        let soon = now.addingTimeInterval(14 * 86_400)
        return ranked.first { e in
            guard e.end >= now, e.start <= soon, !e.cancelled else { return false }
            let title = e.shownTitle.lowercased()
            return words.allSatisfy { title.contains($0) }
        }
    }
}
