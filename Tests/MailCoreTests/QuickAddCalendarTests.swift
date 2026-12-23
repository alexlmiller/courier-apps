import Foundation
import Testing
@testable import MailCore
@testable import MailUI

extension CalendarTests {
    @Test @MainActor func quickAddSelectsAWritableCalendarByPhraseOrRow() async throws {
        let ctx = try context()
        try ctx.mail.write { db in
            try db.execute(sql: """
                INSERT INTO calendar (href, name, read_only, position) VALUES
                    ('/team/', 'Jordan - Team', 0, 0), ('/personal/', 'Jordan – Personal', 0, 1),
                    ('/feed/', 'Jordan Feed', 1, 2), ('/home/', 'Home', 0, 3)
                """)
        }
        let record = AccountRecord(id: "test", sessionURL: mail.sessionURL, username: "test", name: "Test")
        let model = AccountModel(record: record, context: ctx)
        model.reloadAgenda(now: now)
        for _ in 0..<400 where !model.hasCalendar { try await Task.sleep(for: .milliseconds(5)) }
        let parser = model.quickAddParser(now: now)
        var draft = QuickAddState(text: "Appointment /jordan")
        draft.read(parser)
        #expect(model.quickAddCalendar(named: "jordan") == nil)
        #expect(model.quickAddCalendar(for: draft) == nil)
        #expect(draft.calendarChoices(in: model.calendars).map(\.href) == ["/team/", "/personal/"])
        _ = draft.moveCalendarRow(by: -1, in: model.calendars)
        #expect(draft.calendarRow == 1)
        _ = draft.moveCalendarRow(by: 1, in: model.calendars)
        #expect(draft.calendarRow == 0)
        _ = draft.moveCalendarRow(by: 1, in: model.calendars)
        _ = draft.pickCalendarRow(in: model.calendars)
        draft.text += " tomorrow 1:45pm"
        draft.read(parser)
        #expect(draft.calendarChoices(in: model.calendars).isEmpty)
        #expect(model.quickAddCalendar(for: draft)?.href == "/personal/")
        #expect(draft.event?.summary == "Appointment")

        for name in ["jordan personal", "Jordan - Per", "Jordan-Personal", "JORDAN   p"] {
            draft.text = "Appointment /\(name) tomorrow 1:45pm"
            draft.read(parser)
            let result = try #require(draft.result)
            let calendar = try #require(result.tokens.first { $0.kind == .calendar })
            #expect(result.text[calendar.range] == "/\(name)")
            #expect(result.title == "Appointment")
            #expect(result.start == parser.parse("Appointment tomorrow 1:45pm").start)
            #expect(draft.calendarHref == nil)
            #expect(model.quickAddCalendar(for: draft)?.href == "/personal/")
        }

        draft.text = "Appointment /jordan feed"
        draft.read(parser)
        #expect(draft.hasCalendarRequest)
        #expect(model.quickAddCalendar(for: draft) == nil)
        draft.chooseCalendar(try #require(model.calendars.first { $0.readOnly }))
        #expect(draft.calendarHref == nil)
        draft.chooseCalendar(try #require(model.calendars.first { $0.href == "/home/" }))
        #expect(model.quickAddCalendar(for: draft)?.href == "/home/")
        draft.text = "Appointment /jordan team"
        draft.read(parser)
        #expect(model.quickAddCalendar(for: draft)?.href == "/team/")
        draft.text = "Appointment"
        draft.read(parser)
        draft.chooseCalendar(try #require(model.calendars.first { $0.href == "/home/" }))
        draft.text += " 3pm"
        draft.read(parser)
        #expect(model.quickAddCalendar(for: draft)?.href == "/home/")
        #expect(model.defaultCalendar == "/team/")
    }

    @Test func inlineAppointmentSubjectIsLiteralEvenWhenPickingAnotherTime() {
        let parser = QuickAdd(now: now, calendarNames: ["Work", "Home"])
        let subject = "Follow up /work tomorrow 9am guest@example.com"
        let times = ["tomorrow 9am", "tomorrow 3pm"].map {
            EmailTimes.Found(start: now, part: nil, phrase: $0, sentence: "", author: nil, sent: now)
        }
        var draft = QuickAddState(text: subject + " tomorrow 9am /home")
        draft.source = EmailSource(found: times, picked: 0, guests: [], messageId: nil, literalTitle: subject)
        draft.read(parser)
        #expect(draft.result?.title == subject)
        #expect(draft.result?.calendar == "home")
        #expect(draft.result?.guests.isEmpty == true)
        draft.pickFound(1)
        draft.read(parser)
        #expect(draft.text == subject + " tomorrow 3pm /home")
        #expect(draft.result?.start == parser.parse("Call tomorrow 3pm").start)
        draft.text = "New " + draft.text
        draft.read(parser)
        #expect(draft.result?.title == "New " + subject)
        #expect(draft.result?.guests.isEmpty == true)
        #expect(draft.result?.calendar == "home")
        draft.text = String(draft.text.dropFirst(4))
        draft.source?.literalTitle = nil
        draft.read(parser)
        #expect(draft.result?.calendar == "work")
        draft.source?.literalTitle = "Follow up /wor"
        draft.read(parser)
        #expect(draft.result?.calendar == "work")
    }

    @Test func editorLocationUnifiesLegacyURLWithoutDirtying() {
        let start = now.addingTimeInterval(3600)
        let end = start.addingTimeInterval(1800)
        let legacy = EventFields(summary: "Sync", start: start, end: end, location: nil, url: "https://us02web.zoom.us/j/123456789")
        var editor = EditorState(item: nil, fields: legacy, calendar: "/personal/")
        #expect(editor.locationText == "https://us02web.zoom.us/j/123456789")
        #expect(!editor.dirty, "surfacing a legacy url in Location must not mark the editor dirty")

        editor.locationText = "https://meet.google.com/abc-defg-hij"
        #expect(editor.fields.location == "https://meet.google.com/abc-defg-hij")
        #expect(editor.fields.url == nil, "replacing Location clears superseded legacy url")
        #expect(editor.dirty)

        editor.locationText = ""
        #expect(editor.fields.location == nil && editor.fields.url == nil)
    }
}
