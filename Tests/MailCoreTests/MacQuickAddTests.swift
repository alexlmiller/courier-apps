#if os(macOS)
import Foundation
import Testing
@testable import CourierMac
@testable import MailCore
@testable import MailUI

@MainActor @Suite struct MacQuickAddTests {
    private let root = URL.temporaryDirectory.appending(path: "courier-quick-add-\(UUID().uuidString)")

    private func calendarWindow() async throws -> MacWindow {
        let (record, context) = try SampleMail.open(in: root)
        try await context.setCalendarSettings(CalendarSettings(defaultAlertMinutes: 10, defaultCalendarHref: SampleCalendar.family.href))
        let app = AppState(root: root, preset: (record, context))
        let model = try #require(app.current)
        for _ in 0..<200 where !model.hasCalendar { try await Task.sleep(for: .milliseconds(10)) }
        let window = MacWindow(app: app, model: model)
        window.openCalendar()
        try #require(window.calendarOpen)
        return window
    }

    @Test func calendarShortcutOpensAnEmptyLineForTyping() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let window = try await calendarWindow()
        let shortcut = try #require(KeyMap.binding(for: "c", in: window.place))
        shortcut.run(window, "c")
        let screen = window.calendar
        let draft = try #require(screen.quickAdd)
        #expect(draft.text.isEmpty && draft.drawnRange == nil)
        #expect(screen.editor == nil && screen.quickAddEvent == nil)
        screen.quickAdd?.text = "Review tomorrow 9am"
        screen.readQuickAdd()
        #expect(screen.quickAddEvent?.summary == "Review")
        #expect(screen.quickAdd?.id == draft.id)
        window.model.stop()
        try await window.model.context.close()
    }

    @Test func inlineAppointmentCarriesTheSelectedMessageAndCalendarIntoTheEditor() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let window = try await calendarWindow()
        let model = window.model, screen = window.calendar
        model.selection = "mock-thread-4"
        for _ in 0..<200 where model.messages.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let message = try #require(model.messages.first)
        try #require(message.messageId != nil && message.messageId != model.messages.last?.messageId)
        let link = try #require(model.appointment(in: message) { screen.openQuickAdd(from: $0, title: $1) })
        let start = try #require(Calendar.current.date(byAdding: .day, value: 2, to: Date()))
        let found = EmailTimes.Found(start: start, part: nil, phrase: EmailTimes.phrase(start, relativeTo: Date()),
                                     sentence: "How about then?", author: nil, sent: link.sent)
        link.open(found)
        #expect(screen.quickAdd?.source?.found.first?.author == "Dana")
        #expect(screen.quickAddEvent?.emailLink == message.messageId)
        #expect(screen.quickAdd?.source?.replyEmailId == message.id)
        #expect(model.replyDraft(messageId: screen.quickAdd?.source?.replyEmailId)?.replyOf == message.id)
        #expect(screen.quickAddEvent?.guests.isEmpty == true)
        screen.quickAdd?.text += " /f"
        screen.readQuickAdd()
        let choices = try #require(screen.quickAdd?.calendarChoices(in: model.calendars))
        try #require(choices.count == 2)
        #expect(screen.quickAdd?.moveCalendarRow(by: 1, in: model.calendars) == true)
        #expect(!screen.commitQuickAdd(openEditor: false))
        #expect(screen.editor == nil && screen.quickAdd?.calendarHref == choices[1].href)
        #expect(screen.commitQuickAdd(openEditor: true))
        #expect(screen.editor?.calendar == choices[1].href)
        #expect(screen.editor?.fields.emailLink == message.messageId)
        screen.editor = nil
        model.selection = nil
        link.open(found)
        #expect(screen.quickAdd == nil)
        model.stop()
        try await model.context.close()
    }

    @Test func stripAndMessageLinkBothStartWithNoGuests() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let window = try await calendarWindow()
        let model = window.model
        model.selection = "mock-thread-7"
        for _ in 0..<200 where model.messages.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let proposal = try #require(model.firstAppointment(now: .distantPast))
        let message = try #require(model.messages.last)
        #expect(proposal.source.replyEmailId == message.id)
        #expect(proposal.source.messageId == message.messageId)
        #expect(proposal.source.literalTitle == proposal.title)
        #expect(proposal.source.guests.isEmpty)
        #expect(model.threadForEvent()?.guests.isEmpty == false)
        window.calendar.openQuickAdd(from: proposal.source, title: proposal.title)
        #expect(window.calendar.quickAdd?.result?.guests.isEmpty == true)
        model.stop()
        try await model.context.close()
    }

    @Test func drawnRangePreviewsAndOpensInTheEditorWithTheChosenCalendar() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let window = try await calendarWindow()
        let screen = window.calendar
        let start = try #require(screen.calendar.date(bySettingHour: 14, minute: 15, second: 0, of: Date()))
        let end = start.addingTimeInterval(75 * 60)
        for (line, destination) in [("Lunch", SampleCalendar.family.href), ("Lunch /personal", SampleCalendar.personal.href)] {
            screen.openQuickAdd(start: start, end: end)
            #expect(screen.editor == nil)
            let draft = try #require(screen.quickAdd)
            #expect(draft.text.hasSuffix(" "))
            #expect(draft.event?.start == start && draft.event?.end == end)
            screen.quickAdd?.text += line
            screen.readQuickAdd()
            let preview = try #require(screen.quickAddEvent)
            #expect(preview.summary == "Lunch" && !preview.allDay)
            #expect(preview.start == start && preview.end == end)
            #expect(preview.alerts == [600])
            #expect(screen.commitQuickAdd(openEditor: true))
            #expect(screen.quickAdd == nil)
            let editor = try #require(screen.editor)
            #expect(editor.calendar == destination)
            #expect(editor.fields == preview)
            screen.editor = nil
        }
        window.model.stop()
        try await window.model.context.close()
    }
}
#endif
