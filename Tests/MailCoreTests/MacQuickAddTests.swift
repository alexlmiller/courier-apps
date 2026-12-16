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
