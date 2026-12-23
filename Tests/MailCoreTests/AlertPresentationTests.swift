import Foundation
import ImageIO
import Testing
@testable import MailCore
@testable import PushCrypto

/// How an alert looks (design.md "Push" and "Event alerts"): its avatar, its group, the server's fields and the
/// long-press card's text. Synthetic senders only.
@Suite struct AlertPresentationTests {
    let utc = TimeZone(identifier: "UTC")!

    @Test func aMonogramTakesTwoInitialsAndAColorStablePerAddress() {
        let a = AlertAvatar.monogram(name: "Dana Whitlock", email: "Dana@Example.test")
        let b = AlertAvatar.monogram(name: "D. W.", email: "dana@example.test")
        guard case .monogram(let letters, let color) = a, case .monogram(_, let color2) = b else {
            Issue.record("not a monogram"); return
        }
        #expect(letters == "DW")
        #expect(color == color2)
        #expect(AlertAvatar.palette.contains(color))
        guard case .monogram(let fromAddress, _) = AlertAvatar.monogram(name: nil, email: "noreply@acme.example") else { return }
        #expect(fromAddress == "N")
        guard case .monogram(let none, _) = AlertAvatar.monogram(name: "", email: nil) else { return }
        #expect(none == "?")
    }

    @Test func aDateTileShowsTheLocalDayInTheCalendarsColor() {
        let start = try! Date("2026-12-11T21:00:00Z", strategy: .iso8601)
        guard case .dateTile(let weekday, let day, let color, let cancelled) = AlertAvatar.dateTile(start: start, color: "#1F9D8AFF", zone: utc)
        else { Issue.record("not a date tile"); return }
        #expect(weekday == "FRI" && day == "11" && color == 0x1f9d8a && !cancelled)
        guard case .dateTile(_, _, let gray, true) = AlertAvatar.dateTile(start: start, color: "#1f9d8a", cancelled: true, zone: utc)
        else { Issue.record("not cancelled"); return }
        #expect(gray == AlertAvatar.cancelledGray)
        #expect(AlertAvatar.rgb("nope") == nil)
        guard case .dateTile(_, _, let fallback, _) = AlertAvatar.dateTile(start: start, color: nil, zone: utc) else { return }
        #expect(fallback == AlertAvatar.calendarDefault)
        // Two calendars on the same day with different colors keep distinct avatar keys.
        let blue = AlertAvatar.dateTile(start: start, color: "#2f6fde", zone: utc)
        let green = AlertAvatar.dateTile(start: start, color: "#1f9d8a", zone: utc)
        #expect(blue.key != green.key)
        // Undated calendar alerts still get a distinct calendar avatar.
        guard case .calendar(let calColor, false) = AlertAvatar.calendar(color: "#d93025") else {
            Issue.record("not a calendar avatar"); return
        }
        #expect(calColor == 0xd93025)
        guard case .calendar(let cancelledColor, true) = AlertAvatar.calendar(color: "#d93025", cancelled: true) else {
            Issue.record("not a cancelled calendar avatar"); return
        }
        #expect(cancelledColor == AlertAvatar.cancelledGray)
    }

    @Test func calendarNotificationsPickCalendarAvatarsAndRenderValidPNGs() throws {
        let start = try Date("2026-12-22T17:00:00Z", strategy: .iso8601)
        var event = EventAlertPayload(accountId: "a1", eventHref: "/e.ics", uid: "u1", start: start)
        event.calendarColor = "#1f9d8a"
        let eventAvatar = AlertArt.avatar(for: event, zone: utc)
        #expect(eventAvatar == AlertAvatar.dateTile(start: start, color: "#1f9d8a", zone: utc))

        var datedInvite = AlertPayload(accountId: "a1", emailId: "e1", threadId: "t1", kind: .invite)
        datedInvite.from = "lee@example.test"
        datedInvite.fromName = "Lee Park"
        datedInvite.inviteStart = start
        #expect(AlertArt.avatar(for: datedInvite, zone: utc) == AlertAvatar.dateTile(start: start, color: nil, zone: utc))

        var undatedInvite = AlertPayload(accountId: "a1", emailId: "e2", threadId: "t2", kind: .invite)
        undatedInvite.from = "lee@example.test"
        undatedInvite.fromName = "Lee Park"
        #expect(AlertArt.avatar(for: undatedInvite, zone: utc) == AlertAvatar.calendar())

        var mail = AlertPayload(accountId: "a1", emailId: "e3", threadId: "t3", kind: .contact)
        mail.from = "lee@example.test"
        mail.fromName = "Lee Park"
        #expect(AlertArt.avatar(for: mail, zone: utc) == AlertAvatar.monogram(name: "Lee Park", email: "lee@example.test"))

        let samples: [AlertAvatar] = [
            eventAvatar,
            AlertAvatar.dateTile(start: start, color: "#1f9d8a", cancelled: true, zone: utc),
            AlertAvatar.calendar(color: "#2f6fde"),
            AlertAvatar.monogram(name: "Lee Park", email: "lee@example.test"),
        ]
        var rendered: [Data] = []
        for sample in samples {
            let data = try #require(AlertArt.png(sample))
            #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
            let src = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
            #expect(img.width == Int(AlertArt.side))
            #expect(img.height == Int(AlertArt.side))
            rendered.append(data)
        }
        #expect(Set(rendered).count == samples.count)
    }

    @Test func codesAndLinksGroupTogetherAndInvitesGroupWithTheCalendar() {
        func payload(_ kind: AlertKind) -> AlertPayload { AlertPayload(accountId: "a1", emailId: "e1", threadId: "t1", kind: kind) }
        #expect(payload(.code).group(local: "L") == "L/codes")
        #expect(payload(.link).group(local: "L") == "L/codes")
        #expect(payload(.invite).group(local: "L") == "L/calendar")
        #expect(payload(.contact).group(local: "L") == AlertPayload.threadGroup(local: "L", threadId: "t1"))
        #expect(payload(.other).quiet && !payload(.contact).quiet)
    }

    @Test func theSendersAndAnInvitationsTimesRoundTrip() throws {
        let info: [AnyHashable: Any] = [
            "accountId": "a1", "emailId": "e1", "threadId": "t1", "kind": "invite", "from": "lee@example.test", "fromName": "Lee Park",
            "start": "2026-12-11T22:00:00Z", "end": "2026-12-11T23:00:00Z",
            "conflicts": [["title": "Dentist", "start": "2026-12-11T22:30:00Z"], ["title": "no start"]],
        ]
        let p = try #require(AlertPayload(userInfo: info))
        #expect(p.from == "lee@example.test" && p.fromName == "Lee Park")
        #expect(p.inviteEnd?.timeIntervalSince(try #require(p.inviteStart)) == 3600)
        #expect(p.conflicts.count == 1 && p.conflicts.first?.title == "Dentist")
        let back = try #require(AlertPayload(userInfo: p.userInfo))
        #expect(back.from == p.from && back.inviteStart == p.inviteStart && back.inviteEnd == p.inviteEnd)

        let text = AlertText.invitation(title: "Lee Park invited you", subtitle: "Design review", body: "Overlaps Dentist\nRoom 4B",
                                        payload: p, account: "Work", zone: utc)
        #expect(text.title == "Lee Park invited you")
        #expect(text.subtitle.hasPrefix("Work · Design review · "))
        #expect(text.body.hasPrefix("Overlaps Dentist 10:30"))
        #expect(text.body.hasSuffix("\nRoom 4B"))
    }

    @Test func aServedEventAlertPutsTheLocalTimeBeforeTheServersCountdown() throws {
        let info: [AnyHashable: Any] = [
            "accountId": "a1", "eventHref": "/e.ics", "uid": "u1", "kind": "event", "start": "2026-12-11T17:00:00Z",
            "end": "2026-12-11T17:30:00Z", "title": "Design review", "location": "Room 4B", "guests": ["Lee", "Dana"],
            "guestCount": 2, "calendarColor": "#1f9d8a",
        ]
        let p = try #require(EventAlertPayload(userInfo: info))
        #expect(p.title == "Design review" && p.location == "Room 4B" && p.calendarColor == "#1f9d8a")
        let text = EventAlertText.served(p, subtitle: "in 10 min", body: "Room 4B · with Lee and Dana", account: nil, zone: utc)
        #expect(text.title == "Design review")
        #expect(text.subtitle == "\(EventAlertText.range(p.start, p.end, zone: utc)) · in 10 min")
        #expect(text.body == "Room 4B · with Lee and Dana")
        #expect(EventAlertText.guestsLine(["Lee", "Dana", "Sam", "Ruth"], count: 6) == "with Lee, Dana and 4 more")
        #expect(EventAlertText.guestsLine(["Lee", "Dana"], count: 2) == "with Lee and Dana")
    }

    @Test func anEventsButtonsFollowItsJoinLinkThenItsPlace() {
        #expect(EventAlertPayload.category(join: URL(string: "https://meet.example.test/x"), location: "Room 4") == AlertCategory.event)
        #expect(EventAlertPayload.category(join: nil, location: "Room 4") == AlertCategory.eventPlace)
        #expect(EventAlertPayload.category(join: nil, location: nil) == AlertCategory.eventPlain)
    }

    @Test func theCardsExcerptStopsAtTheQuotedReplyAndStripsHTML() {
        let text = "Thanks Alex.\n\n\nThe landlord agreed.\n\nOn Tue, Dana wrote:\n> older"
        #expect(AlertCard.excerpt(text, html: false) == "Thanks Alex.\n\nThe landlord agreed.")
        let html = "<html><head><style>p{}</style></head><body><p>Hi &amp; welcome</p><script>x()</script><div>Line two</div></body></html>"
        #expect(AlertCard.excerpt(html, html: true) == "Hi & welcome\nLine two")
        #expect(AlertCard.excerpt((1...30).map { "line \($0)" }.joined(separator: "\n"), html: false, lines: 3) == "line 1\nline 2\nline 3")
    }
}
