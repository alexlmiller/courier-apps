import Foundation
import GRDB
import Testing
@testable import MailCore

// MARK: - Helpers

private func syncAccount(_ ctx: AccountContext) async {
    await ctx.requestSync()
    await ctx.waitForSync()
}

private func makePolishAccount(_ server: FakeJMAPServer) async throws -> AccountContext {
    let dir = FileManager.default.temporaryDirectory.appending(path: "courier-ux-polish-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let client = JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server)
    let ctx = try AccountContext(id: "ux-polish", directory: dir, client: client)
    await syncAccount(ctx)
    return ctx
}

// MARK: - 1. Send, Scheduled Send, Snooze, Signatures & Server Parity

struct ServerParityAndSendTests {
    @Test func scheduledSendUsesHoldUntilListsAndCancels() async throws {
        let server = FakeJMAPServer()
        server.with {
            $0.outbound = true
            $0.maxDelayedSend = 86_400 * 7
        }
        let ctx = try await makePolishAccount(server)

        var draft = Draft(
            identityId: "id-me",
            to: [EmailAddress(name: "Dana", email: "dana@example.test")],
            subject: "Scheduled update",
            body: "See you tomorrow morning."
        )
        try await ctx.saveDraftLocally(draft)
        let target = Date().addingTimeInterval(3600)
        let intent = try await ctx.send(draftId: draft.id, sendAt: target)
        #expect(intent.state == .submitted)
        let subId = try #require(intent.submissionId)

        let wireCreate = try #require(server.with { $0.submissionCreates.last })
        let params = wireCreate["envelope"]?["mailFrom"]?["parameters"]
        #expect(params?["HOLDUNTIL"]?.string == JMAPDate.format(target))
        #expect(params?["HOLDFOR"] == nil)

        let scheduled = try ctx.scheduledSubmissions()
        #expect(scheduled.count == 1)
        #expect(scheduled[0].submissionId == subId)
        #expect(scheduled[0].subject == "Scheduled update")
        #expect(scheduled[0].recipients.map(\.email) == ["dana@example.test"])
        #expect(abs(scheduled[0].sendAt.timeIntervalSince(target)) < 2)

        let canceled = try await ctx.cancelScheduledSend(submissionId: subId)
        #expect(canceled)
        #expect(server.with { $0.canceled.contains(subId) })
        #expect(try ctx.scheduledSubmissions().isEmpty)

        // Avoid unused var warning
        draft.subject = ""
    }

    @Test func scheduledSendRejectsUnsupportedOrTooFarTimes() async throws {
        let server = FakeJMAPServer()
        server.with { $0.maxDelayedSend = 0 }
        let ctx = try await makePolishAccount(server)

        let draft = Draft(identityId: "id-me", to: [EmailAddress(email: "dana@example.test")], subject: "Hi", body: "Hello")
        try await ctx.saveDraftLocally(draft)
        await #expect(throws: SendError.self) {
            try await ctx.send(draftId: draft.id, sendAt: Date().addingTimeInterval(600))
        }
        #expect(server.with { $0.submissionCreates.isEmpty })

        server.with { $0.maxDelayedSend = 300 }
        await #expect(throws: SendError.self) {
            try await ctx.send(draftId: draft.id, sendAt: Date().addingTimeInterval(3600))
        }
    }

    @Test func sendWithRemindIfNoReplyAndOfflineQueueArmsFollowUp() async throws {
        let server = FakeJMAPServer()
        server.with {
            $0.outbound = true
            $0.snooze = true
            $0.maxDelayedSend = 86_400 * 7
        }
        let ctx = try await makePolishAccount(server)
        let sendAt = Date().addingTimeInterval(7200)
        let remindAt = Date().addingTimeInterval(86_400 * 2)

        // Queue offline, then reconnect and sync.
        server.with { $0.offline = true }
        let draft = Draft(identityId: "id-me", to: [EmailAddress(email: "dana@example.test")], subject: "Proposal", body: "Thoughts?")
        try await ctx.saveDraftLocally(draft)
        let queued = try await ctx.send(draftId: draft.id, sendAt: sendAt, remindIfNoReply: remindAt)
        #expect(queued.state == .queued)
        #expect(queued.sendAt != nil && queued.remindIfNoReply != nil)

        server.with { $0.offline = false }
        await syncAccount(ctx)
        // Flush the follow-up queued when the send succeeded.
        await syncAccount(ctx)

        let wireCreate = try #require(server.with { $0.submissionCreates.last })
        #expect(wireCreate["envelope"]?["mailFrom"]?["parameters"]?["HOLDUNTIL"]?.string == JMAPDate.format(sendAt))
        let snooze = try #require(server.with { Array($0.snoozes.values).first })
        #expect(snooze.followUp == true)
        #expect(snooze.until == JMAPDate.format(remindAt))
    }

    @Test func snoozedThreadsCountSyncAndUnsnooze() async throws {
        let server = FakeJMAPServer()
        server.with { $0.snooze = true }
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        server.deliver(subject: "Follow up later", at: t0, thread: "t-snz")
        let ctx = try await makePolishAccount(server)

        let until = t0.addingTimeInterval(86_400 * 2)
        let undo = try await ctx.snooze(threadIds: ["t-snz"], until: until)
        #expect(undo != nil)
        #expect(try ctx.snoozeCount() == 1)
        let list = try ctx.snoozedThreads()
        #expect(list.count == 1)
        #expect(list[0].thread.id == "t-snz")
        #expect(!list[0].remindOnly)

        // Sync sends Snooze/set and updates snooze_id via Snooze/changes.
        await syncAccount(ctx)
        #expect(server.with { $0.snoozes.count } == 1)
        let synced = try ctx.snoozedThreads()
        #expect(synced.first?.snoozeId != nil)

        // Unsnooze restores thread to Inbox optimistically and removes from server on sync.
        try await ctx.unsnooze(threadIds: ["t-snz"])
        #expect(try ctx.snoozeCount() == 0)
        #expect(try ctx.snoozedThreads().isEmpty)
        let inInbox = try ctx.mail.read { db -> Bool in
            guard let inbox = try db.mailboxId(role: "inbox") else { return false }
            return try db.threads(in: inbox).contains { $0.id == "t-snz" }
        }
        #expect(inInbox)

        await syncAccount(ctx)
        #expect(server.with { $0.snoozes.isEmpty })
    }

    @Test func signaturesUpdateViaIdentitySetAndFallBackLocally() async throws {
        let server = FakeJMAPServer()
        let ctx = try await makePolishAccount(server)

        try await ctx.updateSignature(identityId: "id-me", text: "--\nAlex", html: "<p>Alex</p>")
        let sig = ctx.signature(for: "id-me")
        #expect(sig.text == "--\nAlex")
        #expect(sig.html == "<p>Alex</p>")
        #expect(server.with { $0.identitySignatures["id-me"]?.text } == "--\nAlex")
        #expect(server.with { $0.identitySignatures["id-me"]?.html } == "<p>Alex</p>")

        // Now simulate a server that rejects Identity/set.
        server.with { $0.refuseIdentitySet = true }
        try await ctx.updateSignature(identityId: "id-me", text: "Local sig", html: "<b>Local sig</b>")
        let fallback = ctx.signature(for: "id-me")
        #expect(fallback.text == "Local sig")
        #expect(fallback.html == "<b>Local sig</b>")
        let idents = try ctx.mail.read { try $0.identities() }
        #expect(idents.first { $0.id == "id-me" }?.textSignature == "Local sig")
        #expect(idents.first { $0.id == "id-me" }?.htmlSignature == "<b>Local sig</b>")
    }

    @Test func threadNotesVacationSpamRulesAndSenderAlertOverrides() async throws {
        let server = FakeJMAPServer()
        server.with {
            $0.threadNotes = true
            $0.vacationResponse = true
            $0.spam = true
            $0.settingsCapability = true
        }
        server.deliver(subject: "Contract", at: Date(timeIntervalSince1970: 1_760_000_000), thread: "t-note")
        let ctx = try await makePolishAccount(server)

        // Personal ThreadNote CRUD
        #expect(await ctx.supportsThreadNotes())
        let created = try await ctx.createThreadNote(threadId: "t-note", body: "Check clause 4")
        #expect(created.threadId == "t-note" && created.body == "Check clause 4")
        var notes = try await ctx.threadNotes(threadId: "t-note")
        #expect(notes.map(\.body) == ["Check clause 4"])
        let updatedAt = try await ctx.updateThreadNote(id: created.id, body: "Clause 4 approved")
        #expect(updatedAt != nil)
        notes = try await ctx.threadNotes(threadId: "t-note")
        #expect(notes.map(\.body) == ["Clause 4 approved"])
        try await ctx.deleteThreadNote(id: created.id)
        #expect(try await ctx.threadNotes(threadId: "t-note").isEmpty)

        // VacationResponse
        #expect(await ctx.supportsVacationResponse())
        let initialVac = try await ctx.vacationResponse()
        #expect(!initialVac.isEnabled)
        let from = Date(timeIntervalSince1970: 1_798_000_000)
        let to = Date(timeIntervalSince1970: 1_798_500_000)
        let vac = VacationResponseDTO(isEnabled: true, fromDate: from, toDate: to, subject: "Out of office", textBody: "Back Monday")
        try await ctx.setVacationResponse(vac)
        let fetchedVac = try await ctx.vacationResponse()
        #expect(fetchedVac.isEnabled && fetchedVac.subject == "Out of office" && fetchedVac.textBody == "Back Monday")

        // SpamRule & Hybrid Spam
        #expect(await ctx.supportsSpamRules())
        #expect(try await ctx.hybridSpamEnabled() == true)
        try await ctx.setHybridSpamEnabled(false)
        #expect(try await ctx.hybridSpamEnabled() == false)

        let r1 = try await ctx.setSpamRule(sender: "SPAM@BAD.TEST", verdict: .junk)
        #expect(r1.sender == "spam@bad.test" && r1.verdict == .junk)
        // Updating existing sender updates in place instead of failing with alreadyExists.
        let r1Updated = try await ctx.setSpamRule(sender: "spam@bad.test", verdict: .notjunk)
        #expect(r1Updated.id == r1.id && r1Updated.verdict == .notjunk)
        #expect(try await ctx.spamRules().count == 1)
        try await ctx.deleteSpamRule(id: r1.id)
        #expect(try await ctx.spamRules().isEmpty)

        // VIP / Sender alert overrides
        #expect(try await ctx.senderAlertOverrides().isEmpty)
        let afterVip = try await ctx.setSenderAlertOverride(address: "Boss@Work.Test", mode: .alert)
        #expect(afterVip == ["boss@work.test": .alert])
        let afterQuiet = try await ctx.setSenderAlertOverride(address: "@noisy.test", mode: .quiet)
        #expect(afterQuiet == ["boss@work.test": .alert, "@noisy.test": .quiet])
        #expect(try await ctx.senderAlertOverrides() == afterQuiet)
        let afterRemove = try await ctx.setSenderAlertOverride(address: "boss@work.test", mode: nil)
        #expect(afterRemove == ["@noisy.test": .quiet])
    }
}

// MARK: - 2. Calendar Core Fixes

struct CalendarCoreUpgradeTests {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, zone: TimeZone? = nil) -> Date {
        var c = cal
        if let zone { c.timeZone = zone }
        return c.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private var now: Date { at(2026, 12, 7, 10, 0) } // Monday Dec 7, 2026 10:00 AM PT

    @Test func quickAddAllDayTokenDoesNotLeakIntoTitle() {
        let qa = QuickAdd(now: now, calendar: cal)

        let r1 = qa.parse("Offsite dec 14 all day")
        #expect(r1.isAllDay && r1.title == "Offsite")
        #expect(r1.start == at(2026, 12, 14) && r1.end == at(2026, 12, 15))
        #expect(r1.tokens.contains { String(r1.text[$0.range]).lowercased() == "all day" })

        let r2 = qa.parse("Company Holiday all-day tomorrow")
        #expect(r2.isAllDay && r2.title == "Company Holiday")
        #expect(r2.start == at(2026, 12, 8) && r2.end == at(2026, 12, 9))

        let r3 = qa.parse("Offsite at Tahoe all day")
        #expect(r3.isAllDay && r3.title == "Offsite" && r3.place == "Tahoe")

        let r4 = qa.parse("Offsite tomorrow 3pm all day")
        #expect(r4.isAllDay && r4.start == at(2026, 12, 8) && r4.end == at(2026, 12, 9))

        // Restoring the "all day" token keeps it as title text.
        let tok = r1.tokens.first { String(r1.text[$0.range]).lowercased() == "all day" }!
        let restored = qa.restoring(tok, in: r1)
        #expect(restored.title.contains("all day"))
    }

    @Test func tonightAndBroadTimeZonesAndNumericOffsets() throws {
        // TimeText "tonight"
        #expect(TimeText.reminder("tonight", now: now, calendar: cal) == at(2026, 12, 7, 19, 0))
        #expect(TimeText.reminder("tonight at 8", now: now, calendar: cal) == at(2026, 12, 7, 20, 0))
        let slot = try TimeText.slot("tonight", now: now, calendar: cal).get()
        #expect(slot.0 == at(2026, 12, 7, 19, 0) && slot.1 == at(2026, 12, 7, 19, 30))

        // QuickAdd "tonight"
        let qa = QuickAdd(now: now, calendar: cal)
        let dinner = qa.parse("Dinner tonight")
        #expect(dinner.title == "Dinner" && !dinner.isAllDay && dinner.start == at(2026, 12, 7, 19, 0))
        let drinks = qa.parse("Drinks tonight at 8")
        #expect(drinks.title == "Drinks" && !drinks.isAllDay && drinks.start == at(2026, 12, 7, 20, 0))

        // Expanded timezone abbreviations & numeric offsets
        let expectedZones: [(String, Int)] = [
            ("IST", 19_800),
            ("SGT", 28_800),
            ("HKT", 28_800),
            ("HST", -36_000),
            ("UTC+5:30", 19_800),
            ("GMT-4", -14_400),
            ("UTC+9", 32_400),
            ("GMT+0", 0),
        ]
        for (abbr, expectedOffset) in expectedZones {
            let parsed = qa.parse("Call tomorrow 3pm \(abbr)")
            #expect(parsed.timeZone != nil, "Expected timezone for \(abbr)")
            #expect(parsed.timeZone?.secondsFromGMT(for: now) == expectedOffset, "Offset mismatch for \(abbr)")
        }
        #expect(qa.parse("Call tomorrow 3pm NZST").timeZone?.identifier == "Pacific/Auckland")
        #expect(qa.parse("Call tomorrow 3pm NZDT").timeZone?.identifier == "Pacific/Auckland")
        #expect(qa.parse("Call tomorrow 3pm AKST").timeZone?.identifier == "America/Anchorage")
        #expect(qa.parse("Call tomorrow 3pm AKDT").timeZone?.identifier == "America/Anchorage")
    }

    @Test func repeatWordsFormatsMonthlyOrdinalsUntilAndCount() {
        #expect(AccountContext.repeatWords("FREQ=DAILY", calendar: cal) == "every day")
        #expect(AccountContext.repeatWords("FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR", calendar: cal) == "every weekday")
        #expect(AccountContext.repeatWords("FREQ=MONTHLY;BYMONTHDAY=15", calendar: cal) == "every month on the 15th")
        #expect(AccountContext.repeatWords("FREQ=MONTHLY;BYMONTHDAY=-1", calendar: cal) == "every month on the last day")
        #expect(AccountContext.repeatWords("FREQ=MONTHLY;BYDAY=3TH", calendar: cal) == "every month on the 3rd Thursday")
        #expect(AccountContext.repeatWords("FREQ=MONTHLY;BYDAY=-1FR", calendar: cal) == "every month on the last Friday")
        #expect(AccountContext.repeatWords("FREQ=DAILY;COUNT=10", calendar: cal) == "every day, 10 times")
        #expect(AccountContext.repeatWords("FREQ=WEEKLY;BYDAY=TU;UNTIL=20260630", calendar: cal) == "every week on Tuesday, until Jun 30")
    }

    @Test func forgivingICalImportAndDefaultAlertInheritance() async throws {
        let ics = """
            BEGIN:VCALENDAR
            VERSION:2.0
            BEGIN:VEVENT
            UID:series-1
            DTSTART:20261201T150000Z
            DTEND:20261201T160000Z
            RRULE:FREQ=WEEKLY;COUNT=4
            EXDATE:20261208T150000Z
            SUMMARY:Team Sync
            END:VEVENT
            BEGIN:VEVENT
            UID:series-1
            RECURRENCE-ID:20261215T150000Z
            DTSTART:20261216T150000Z
            DTEND:20261216T160000Z
            SUMMARY:Team Sync (Moved)
            END:VEVENT
            BEGIN:VEVENT
            UID:series-1
            RECURRENCE-ID:20261222T150000Z
            STATUS:CANCELLED
            DTSTART:20261222T150000Z
            DTEND:20261222T160000Z
            SUMMARY:Team Sync
            END:VEVENT
            END:VCALENDAR
            """
        let parsed = try ICalImport.parse(Data(ics.utf8))
        #expect(parsed.count == 2)
        let master = try #require(parsed.first { $0.recurrence != nil })
        let moved = try #require(parsed.first { $0.recurrence == nil })
        #expect(master.summary == "Team Sync")
        // Original EXDATE + moved RECURRENCE-ID + cancelled RECURRENCE-ID = 3 excluded instants on the master.
        #expect(master.exdates.count == 3)
        #expect(moved.summary == "Team Sync (Moved)")

        // Standalone single-occurrence invite carrying RECURRENCE-ID also imports cleanly.
        let singleOverride = """
            BEGIN:VCALENDAR
            BEGIN:VEVENT
            UID:standalone-override
            RECURRENCE-ID:20261215T150000Z
            DTSTART:20261215T160000Z
            DTEND:20261215T170000Z
            SUMMARY:Rescheduled 1:1
            END:VEVENT
            END:VCALENDAR
            """
        let single = try ICalImport.parse(Data(singleOverride.utf8))
        #expect(single.count == 1 && single[0].summary == "Rescheduled 1:1")

        // Verify importEvents defaultAlert inheritance vs explicit suppression, plus EXDATE preservation.
        let server = FakeJMAPServer()
        let ctx = try await makePolishAccount(server)
        let work = "/dav/calendars/me/work/"
        try ctx.mail.write { try $0.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 0)", arguments: [work]) }

        try await ctx.importEvents([master], calendar: work)
        let defaultChange = try #require(try ctx.work.calendarChanges().last)
        let defaultICS = try #require(defaultChange.ics)
        #expect(!defaultICS.contains("VALARM") && !defaultICS.contains("ACTION:NONE"))
        #expect(defaultICS.contains("EXDATE"))

        try await ctx.importEvents([moved], calendar: work, useDefaultAlert: false)
        let silentChange = try #require(try ctx.work.calendarChanges().last)
        #expect(try #require(silentChange.ics).contains("ACTION:NONE"))
    }

    @Test func recurringRSVPFollowingDoesNotOverwriteEarlierOccurrences() async throws {
        let server = FakeJMAPServer()
        let ctx = try await makePolishAccount(server)
        let calHref = "/dav/calendars/me/primary/"
        let eventHref = "/dav/calendars/me/primary/weekly.ics"
        let ics = """
            BEGIN:VCALENDAR
            VERSION:2.0
            BEGIN:VEVENT
            UID:weekly-rsvp
            DTSTART:20261201T150000Z
            DTEND:20261201T160000Z
            RRULE:FREQ=WEEKLY;COUNT=3
            SUMMARY:Weekly Review
            ORGANIZER:mailto:boss@example.test
            ATTENDEE;PARTSTAT=ACCEPTED:mailto:me@example.test
            END:VEVENT
            END:VCALENDAR
            """
        let d1 = Date(timeIntervalSince1970: 1_796_137_200) // 2026-12-01T15:00:00Z
        let d2 = d1.addingTimeInterval(7 * 86_400)
        let d3 = d2.addingTimeInterval(7 * 86_400)
        try ctx.mail.write { db in
            try db.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Primary', 0, 0)", arguments: [calHref])
            try db.execute(sql: "INSERT INTO event (href, calendar_href, etag, uid, ics, recurring, fetched_at) VALUES (?, ?, 'e1', 'weekly-rsvp', ?, 1, 0)",
                           arguments: [eventHref, calHref, ics])
            for (rid, start) in [("20261201T150000Z", d1), ("20261208T150000Z", d2), ("20261215T150000Z", d3)] {
                try db.execute(sql: """
                    INSERT INTO occurrence (event_href, recurrence_id, calendar_href, uid, start, end, all_day, summary, my_partstat)
                    VALUES (?, ?, ?, 'weekly-rsvp', ?, ?, 0, 'Weekly Review', 'ACCEPTED')
                    """, arguments: [eventHref, rid, calHref, start.timeIntervalSince1970, start.addingTimeInterval(3600).timeIntervalSince1970])
            }
        }
        let occ2 = try ctx.mail.read { try $0.occurrences(from: d2.addingTimeInterval(-60), to: d2.addingTimeInterval(60)).first! }
        try await ctx.respond(occ2, scope: .following, partstat: "DECLINED")

        let all = try ctx.mail.read { try $0.occurrences(from: d1.addingTimeInterval(-60), to: d3.addingTimeInterval(7200)) }
        #expect(all.map(\.myPartstat) == ["ACCEPTED", "DECLINED", "DECLINED"])

        let queuedICS = try #require(try ctx.work.calendarChanges().last?.ics)
        let events = ICal.events(queuedICS)
        let master = try #require(events.first { $0.recurrenceId == nil })
        #expect(master.attendees.first { $0.email == "me@example.test" }?.partstat == "ACCEPTED")
        let overrides = events.filter { $0.recurrenceId != nil }
        #expect(overrides.count == 2)
        #expect(overrides.allSatisfy { $0.attendees.first { $0.email == "me@example.test" }?.partstat == "DECLINED" })
    }

    @Test func eventSearchQuotedNegationMailOperatorsHiddenAndCopyOf() throws {
        // Query parsing
        let q = EventQuery.parse(#"from:dana is:unread has:attachment at:"Sightglass Coffee" -standup -"all hands" coffee"#, now: now, calendar: cal)
        #expect(q.words == ["coffee"])
        #expect(q.at == ["Sightglass Coffee"])
        #expect(q.excludedWords == ["standup", "all hands"])

        let mailOnly = EventQuery.parse("from:dana is:unread has:attachment filename:invoice.pdf", now: now, calendar: cal)
        #expect(mailOnly.isEmpty)

        // Store-backed deduplication + hidden calendars + invitations + MeetingAgenda
        let path = FileManager.default.temporaryDirectory.appending(path: "courier-cal-search-\(UUID().uuidString).sqlite").path
        let store = try MailStore(path: path)
        let work = "/dav/work/", mirror = "/dav/personal/", hiddenCal = "/dav/hidden/"
        let start = at(2026, 12, 10, 14, 0), end = at(2026, 12, 10, 15, 0)
        try store.write { db in
            try db.execute(sql: "INSERT INTO calendar (href, name, read_only, position) VALUES (?, 'Work', 0, 0), (?, 'Personal', 0, 1), (?, 'Hidden', 0, 2)",
                           arguments: [work, mirror, hiddenCal])
            let origICS = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:orig-1\nDTSTART:20261210T220000Z\nDTEND:20261210T230000Z\nSUMMARY:Design Review\nLOCATION:Sightglass Coffee\nEND:VEVENT\nEND:VCALENDAR"
            let mirrorICS = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:copy-1\nX-COURIER-COPY-OF:orig-1\nDTSTART:20261210T220000Z\nDTEND:20261210T230000Z\nSUMMARY:Design Review\nLOCATION:Sightglass Coffee\nEND:VEVENT\nEND:VCALENDAR"
            let hiddenICS = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:hid-1\nDTSTART:20261210T220000Z\nDTEND:20261210T230000Z\nSUMMARY:Secret Review\nEND:VEVENT\nEND:VCALENDAR"
            try db.execute(sql: "INSERT INTO event (href, calendar_href, etag, uid, ics, recurring, fetched_at) VALUES ('/dav/work/1.ics', ?, 'e1', 'orig-1', ?, 0, 0)", arguments: [work, origICS])
            try db.execute(sql: "INSERT INTO event (href, calendar_href, etag, uid, ics, recurring, fetched_at) VALUES ('/dav/personal/1.ics', ?, 'e1', 'copy-1', ?, 0, 0)", arguments: [mirror, mirrorICS])
            try db.execute(sql: "INSERT INTO event (href, calendar_href, etag, uid, ics, recurring, fetched_at) VALUES ('/dav/hidden/1.ics', ?, 'e1', 'hid-1', ?, 0, 0)", arguments: [hiddenCal, hiddenICS])
            try db.execute(sql: "INSERT INTO occurrence (event_href, recurrence_id, calendar_href, uid, start, end, all_day, summary, location, copy_of, detail) VALUES ('/dav/work/1.ics', '', ?, 'orig-1', ?, ?, 0, 'Design Review', 'Sightglass Coffee', NULL, 3)",
                           arguments: [work, start.timeIntervalSince1970, end.timeIntervalSince1970])
            try db.execute(sql: "INSERT INTO occurrence (event_href, recurrence_id, calendar_href, uid, start, end, all_day, summary, location, copy_of, detail) VALUES ('/dav/personal/1.ics', '', ?, 'copy-1', ?, ?, 0, 'Design Review', 'Sightglass Coffee', 'orig-1', 1)",
                           arguments: [mirror, start.timeIntervalSince1970, end.timeIntervalSince1970])
            try db.execute(sql: "INSERT INTO occurrence (event_href, recurrence_id, calendar_href, uid, start, end, all_day, summary, location, copy_of, detail) VALUES ('/dav/hidden/1.ics', '', ?, 'hid-1', ?, ?, 0, 'Secret Review', NULL, NULL, 1)",
                           arguments: [hiddenCal, start.timeIntervalSince1970, end.timeIntervalSince1970])
            var inviteEmail = EmailDTO(id: "e-inv")
            inviteEmail.threadId = "t-inv"
            inviteEmail.receivedAt = now
            inviteEmail.subject = "Invitation: Design Review"
            inviteEmail.calendarEvent = CalendarEventFactDTO(uid: "orig-1", method: "REQUEST", applied: true)
            try db.upsertEmail(inviteEmail)
        }

        // EventSearch deduplicates copyOf and hides hidden calendars
        let hits = try store.read { try $0.searchEvents(EventQuery.parse("Review", now: now, calendar: cal), now: now, hidden: [hiddenCal]) }
        #expect(hits.count == 1)
        #expect(hits[0].uid == "orig-1" && hits[0].calendarHref == work)

        // Negation filters out matching event
        let negated = try store.read { try $0.searchEvents(EventQuery.parse(#"Review -at:"Sightglass Coffee""#, now: now, calendar: cal), now: now, hidden: [hiddenCal]) }
        #expect(negated.isEmpty)

        // Invitations exclude hidden calendars and never count a copyOf mirror as a conflict
        let invs = try store.read { try $0.invitations(["e-inv"], me: ["me@example.test"], hidden: [hiddenCal], now: now) }
        let inv = try #require(invs["e-inv"])
        #expect(inv.item?.uid == "orig-1")
        #expect(inv.conflicts.isEmpty)

        // MeetingAgenda respects hidden calendars and deduplicates copyOf
        let allOccs = try store.read { try $0.occurrences(from: start.addingTimeInterval(-3600), to: end.addingTimeInterval(3600)) }
        let agenda = MeetingAgenda(allOccs, now: start.addingTimeInterval(-600), calendar: cal, hidden: [hiddenCal])
        #expect(agenda.today.count == 1 && agenda.today[0].uid == "orig-1")
    }

    @Test func meetingLinkSupportsTeamsAndWebexNativeAppURLs() throws {
        let teams = try #require(URL(string: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc/0?context=1"))
        #expect(MeetingLink.kind(teams) == .teams)
        #expect(MeetingLink.service(teams) == "Teams")
        #expect(MeetingLink.isTeamsURL(teams))
        #expect(MeetingLink.teamsAppURL(for: teams)?.scheme == "msteams")

        let teamsLive = try #require(URL(string: "https://teams.live.com/meet/93829103"))
        #expect(MeetingLink.isTeamsURL(teamsLive))
        #expect(MeetingLink.teamsAppURL(for: teamsLive)?.absoluteString == "msteams://teams.live.com/meet/93829103")

        let webex = try #require(URL(string: "https://acme.webex.com/meet/alex"))
        #expect(MeetingLink.kind(webex) == .webex)
        #expect(MeetingLink.service(webex) == "Webex")
        #expect(MeetingLink.isWebexURL(webex))
        #expect(MeetingLink.webexAppURL(for: webex)?.absoluteString == "webex://acme.webex.com/meet/alex")
    }
}

// MARK: - 3. Search Core Upgrades

struct SearchCoreUpgradeTests {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private var now: Date {
        cal.date(from: DateComponents(year: 2026, month: 3, day: 15, hour: 12))!
    }

    @Test func searchQueryParsesNewOperatorsGigabytesAndNaturalDates() {
        #expect(SearchQuery("is:snoozed", now: now, calendar: cal).root == .flag(.snoozed))
        #expect(SearchQuery("has:invite", now: now, calendar: cal).root == .invite)
        #expect(SearchQuery("has:calendar", now: now, calendar: cal).root == .invite)
        #expect(SearchQuery("has:link", now: now, calendar: cal).root == .link)
        #expect(SearchQuery("filename:invoice.pdf", now: now, calendar: cal).root == .filename("invoice.pdf"))
        #expect(SearchQuery(#"filename:"Q4 report.pdf""#, now: now, calendar: cal).root == .filename("Q4 report.pdf"))

        #expect(SearchQuery("larger:1g", now: now, calendar: cal).root == .larger(1024 * 1024 * 1024))
        #expect(SearchQuery("smaller:2gb", now: now, calendar: cal).root == .smaller(2 * 1024 * 1024 * 1024))

        let yesterday = cal.date(from: DateComponents(year: 2026, month: 3, day: 14))!
        #expect(SearchQuery("before:yesterday", now: now, calendar: cal).root == .before(yesterday))

        let jan5 = cal.date(from: DateComponents(year: 2026, month: 1, day: 5))!
        #expect(SearchQuery("after:jan 5", now: now, calendar: cal).root == .after(jan5))
        #expect(SearchQuery(#"after:"jan 5""#, now: now, calendar: cal).root == .after(jan5))

        let lastWeek = cal.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        #expect(SearchQuery("after:last week", now: now, calendar: cal).root == .after(lastWeek))

        // Follow-up text tokens after natural dates stay intact.
        #expect(SearchQuery("after:jan 5 invoice", now: now, calendar: cal).root == .and([.after(jan5), .text("invoice", phrase: false)]))
        #expect(SearchQuery("after:last week report", now: now, calendar: cal).root == .and([.after(lastWeek), .text("report", phrase: false)]))
    }

    @Test func localSearchMatchesFilenameBareFilenameSnoozedInviteAndLink() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "courier-search-up-\(UUID().uuidString).sqlite").path
        let store = try MailStore(path: path)
        try store.write { db in
            try db.upsertMailbox(MailboxDTO(id: "mb-inbox", name: "Inbox", role: "inbox"))
            try db.upsertIdentity(IdentityDTO(id: "id-me", name: "Alex", email: "alex@example.test"))

            var e1 = EmailDTO(id: "e1")
            e1.threadId = "t1"
            e1.mailboxIds = ["mb-inbox": true]
            e1.receivedAt = now
            e1.subject = "Quarterly numbers"
            e1.preview = "Attached is the summary"
            e1.hasAttachment = true
            try db.upsertEmail(e1)
            try db.storeAttachments("e1", [BodyPartDTO(blobId: "b1", type: "application/pdf", name: "Q4-budget-2026.pdf", size: 4096)], html: nil)

            var e2 = EmailDTO(id: "e2")
            e2.threadId = "t2"
            e2.mailboxIds = ["mb-inbox": true]
            e2.receivedAt = now.addingTimeInterval(-60)
            e2.subject = "Team offsite invite"
            e2.preview = "Join us on Friday"
            e2.calendarEvent = CalendarEventFactDTO(uid: "uid-offsite", method: "REQUEST", applied: true)
            try db.upsertEmail(e2)

            var e3 = EmailDTO(id: "e3")
            e3.threadId = "t3"
            e3.mailboxIds = ["mb-inbox": true]
            e3.receivedAt = now.addingTimeInterval(-120)
            e3.subject = "Check this doc"
            e3.preview = "Read https://example.com/specs for details"
            try db.upsertEmail(e3)

            var e4 = EmailDTO(id: "e4")
            e4.threadId = "t4"
            e4.mailboxIds = ["mb-inbox": true]
            e4.receivedAt = now.addingTimeInterval(-180)
            e4.subject = "Snoozed thread"
            e4.preview = "Remind me next week"
            try db.upsertEmail(e4)
            try db.upsertLocalSnooze(threadId: "t4", until: now.addingTimeInterval(86_400), remindOnly: false)

            try db.rebuildThreads(["t1", "t2", "t3", "t4"])
        }

        let results = try store.read { db in
            (
                byFilename: try db.search(SearchQuery("filename:budget", now: now, calendar: cal)).map(\.threadId),
                byExt: try db.search(SearchQuery("filename:pdf", now: now, calendar: cal)).map(\.threadId),
                byBare: try db.search(SearchQuery("Q4-budget-2026", now: now, calendar: cal)).map(\.threadId),
                byInvite: try db.search(SearchQuery("has:invite", now: now, calendar: cal)).map(\.threadId),
                byCalendar: try db.search(SearchQuery("has:calendar", now: now, calendar: cal)).map(\.threadId),
                byLink: try db.search(SearchQuery("has:link", now: now, calendar: cal)).map(\.threadId),
                bySnoozed: try db.search(SearchQuery("is:snoozed", now: now, calendar: cal)).map(\.threadId)
            )
        }
        #expect(results.byFilename == ["t1"])
        #expect(results.byExt == ["t1"])
        #expect(results.byBare == ["t1"])
        #expect(results.byInvite == ["t2"])
        #expect(results.byCalendar == ["t2"])
        #expect(results.byLink == ["t3"])
        #expect(results.bySnoozed == ["t4"])
    }
}

// MARK: - 4. Push, Composer & Resources

struct PushComposerAndResourceTests {
    @Test func alertAndEventAlertPayloadsRoundTripConflictsGuestsAndActionIDs() throws {
        let start = Date(timeIntervalSince1970: 1_796_137_200)
        let end = start.addingTimeInterval(3600)
        let conflictAt = start.addingTimeInterval(1800)

        var mailAlert = AlertPayload(accountId: "a1", emailId: "e1", threadId: "t1", kind: .invite)
        mailAlert.inviteStart = start
        mailAlert.inviteEnd = end
        mailAlert.conflicts = [("Standup", conflictAt), ("1:1", start)]
        let decodedMail = try #require(AlertPayload(userInfo: mailAlert.userInfo))
        #expect(decodedMail.conflicts.count == 2)
        #expect(decodedMail.conflicts[0].title == "Standup" && decodedMail.conflicts[0].start == conflictAt)
        #expect(decodedMail == mailAlert)

        var eventAlert = EventAlertPayload(accountId: "a1", eventHref: "/cal/1.ics", uid: "u1", start: start)
        eventAlert.end = end
        eventAlert.title = "Design Sync"
        eventAlert.guests = ["Priya", "Sam"]
        eventAlert.guestCount = 5
        let decodedEvent = try #require(EventAlertPayload(userInfo: eventAlert.userInfo))
        #expect(decodedEvent.guests == ["Priya", "Sam"])
        #expect(decodedEvent.guestCount == 5)
        #expect(decodedEvent.title == "Design Sync" && decodedEvent.start == start && decodedEvent.end == end)
        #expect(decodedEvent.userInfo == eventAlert.userInfo)
        #expect(EventAlertPayload(userInfo: decodedEvent.userInfo) == decodedEvent)

        #expect(AlertAction.snooze == "SNOOZE")
        #expect(EventAlertAction.snooze10 == "SNOOZE_EVENT_10")
        #expect(EventAlertAction.snooze15 == "SNOOZE_EVENT_15")
        #expect(EventAlertAction.snoozeMinutes(EventAlertAction.snooze10) == 10)
        #expect(EventAlertAction.snoozeMinutes(EventAlertAction.snooze15) == 15)
    }

    @Test func blockquoteAutoformatAndMissingAttachmentDetection() {
        #expect(ListRules.autoformatQuote("> ") == true)
        #expect(ListRules.autoformatQuote(">") == false)
        #expect(ListRules.autoformatBlock("> ") == .quote)
        #expect(ListRules.autoformatBlock("- ") == .list(.bullet))
        #expect(ListRules.autoformatBlock("1. ") == .list(.number))
        #expect(ListRules.autoformatBlock("hello") == nil)

        // Positive missing-attachment cases
        #expect(Draft.mentionsMissingAttachment(subject: "Q4", body: "Please see attached report.", attachmentCount: 0))
        #expect(Draft.mentionsMissingAttachment(subject: "Q4", body: "I've attached the invoice below.", attachmentCount: 0))
        #expect(Draft.mentionsMissingAttachment(subject: "Q4", body: "Attaching slides now.", attachmentCount: 0))
        #expect(Draft.mentionsMissingAttachment(subject: "Q4", body: "See attachment for details.", attachmentCount: 0))
        #expect(Draft.mentionsMissingAttachment(subject: "Attached: Q4 slides", body: "Let me know what you think.", attachmentCount: 0))

        // Suppressed when an attachment is already present
        #expect(!Draft.mentionsMissingAttachment(subject: "Q4", body: "Please see attached report.", attachmentCount: 1))

        // Ignored when only inside quoted reply, `>` lines, or signature
        let reply = """
            Sounds great, thanks!

            On Mon, Dec 7, 2026 at 9:00 AM Dana wrote:
            > Please see attached invoice.
            """
        #expect(!Draft.mentionsMissingAttachment(subject: "Re: Invoice", body: reply, attachmentCount: 0))

        let inlineQuote = "Looks good to me.\n> I've attached the PDF."
        #expect(!Draft.mentionsMissingAttachment(subject: "Re: PDF", body: inlineQuote, attachmentCount: 0))

        let sigOnly = "See you tomorrow.\n-- \nSent with attached confidentiality notice"
        #expect(!Draft.mentionsMissingAttachment(subject: "Tomorrow", body: sigOnly, attachmentCount: 0))

        // Non-attachment English idioms
        #expect(!Draft.mentionsMissingAttachment(subject: "Coffee", body: "No strings attached, let's catch up!", attachmentCount: 0))
        #expect(!Draft.mentionsMissingAttachment(subject: "Feedback", body: "I'm not emotionally attached to this proposal.", attachmentCount: 0))
    }

    @Test func resourcePlistsDeclareCategoriesShortcutsAndHandoffTypes() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MailCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let resources = root.appending(path: "Resources")

        func plist(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: resources.appending(path: name))
            return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }

        // NotificationContent categories
        let notifPlist = try plist("Info-NotificationContent.plist")
        let ext = try #require(notifPlist["NSExtension"] as? [String: Any])
        let attrs = try #require(ext["NSExtensionAttributes"] as? [String: Any])
        let categories = Set(try #require(attrs["UNNotificationExtensionCategory"] as? [String]))
        #expect(categories.isSuperset(of: ["MAIL", "ORGANIZE", "SIGN_IN_CODE", "COPY_ONLY", "SIGN_IN_LINK", "LINK_ONLY", "INVITATION", "EVENT", "EVENT_PLACE", "EVENT_PLAIN"]))

        // iOS Info.plist shortcuts & Handoff
        let iosPlist = try plist("Info-iOS.plist")
        let shortcuts = try #require(iosPlist["UIApplicationShortcutItems"] as? [[String: Any]])
        let shortcutTypes = Set(shortcuts.compactMap { $0["UIApplicationShortcutItemType"] as? String })
        #expect(shortcutTypes == [CourierShortcutType.compose, CourierShortcutType.search, CourierShortcutType.calendar])

        let iosActivities = Set(try #require(iosPlist["NSUserActivityTypes"] as? [String]))
        #expect(iosActivities.isSuperset(of: [
            "INSendMessageIntent",
            CourierActivityType.viewThread,
            CourierActivityType.composeDraft,
            CourierActivityType.viewCalendar,
        ]))

        // macOS Info.plist Communication Notifications & Handoff
        let macPlist = try plist("Info.plist")
        let macActivities = Set(try #require(macPlist["NSUserActivityTypes"] as? [String]))
        #expect(macActivities.isSuperset(of: [
            "INSendMessageIntent",
            CourierActivityType.viewThread,
            CourierActivityType.composeDraft,
            CourierActivityType.viewCalendar,
        ]))
    }
}
