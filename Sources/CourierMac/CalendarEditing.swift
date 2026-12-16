import AppKit
import MailCore
import MailUI
import SwiftUI

// Changing events on the Mac (spec "Mac": Quick add, Event details, Editor, Questions before a change): the state of
// each panel and the flow every change takes through "Change which events?" and "Tell the guests?".

/// A drag on the grid: moving or resizing a block, or drawing a new one.
struct GridDrag: Equatable {
    enum Kind: Equatable { case move, resize, create }
    var kind: Kind
    var id: String?
    /// Day column and quarter hours from the start of the day (`create`), or moved by (`move`, `resize`).
    var day: Int
    var quarters: Int
    var anchor: Int = 0
}

extension CalendarScreen {
    var selectedItem: CalendarItem? { selected.flatMap { id in model.calendarItems.first { $0.id == id } } }

    /// A panel over the calendar has the keys.
    var modalOpen: Bool { quickAdd != nil || editor != nil || ask != nil }

    func readOnly(_ item: CalendarItem) -> Bool { model.calendars.first { $0.href == item.calendarHref }?.readOnly ?? true }

    // MARK: Quick add

    func openQuickAdd(_ text: String = "") {
        details = nil
        quickAdd = QuickAddState(text: text)
        if !text.isEmpty { readQuickAdd() }
    }

    /// `B` on a thread: quick add written from it, the first time found in the line.
    func openQuickAdd(from source: EmailSource, title: String) {
        details = nil
        var q = QuickAddState(text: title)
        if let first = source.found.first { q.text += " " + first.phrase }
        q.source = source
        q.source?.picked = source.found.isEmpty ? nil : 0
        quickAdd = q
        readQuickAdd()
    }

    /// `⌘1`, `⌘2`…: the n-th time found in the thread replaces the one in the line.
    func pickFound(_ i: Int) {
        guard var q = quickAdd, var src = q.source, src.found.indices.contains(i) else { return }
        let new = src.found[i].phrase
        if let old = src.picked.map({ src.found[$0].phrase }), let r = q.text.range(of: old) { q.text.replaceSubrange(r, with: new) }
        else { q.text += " " + new }
        src.picked = i
        q.source = src
        quickAdd = q
        readQuickAdd()
    }

    func readQuickAdd(now: Date = Date()) {
        guard var q = quickAdd else { return }
        q.read(model.quickAddParser(now: now))
        quickAdd = q
        // The grid follows the day typed (spec: "The grid scrolls to the parsed day as you type").
        if let start = q.result?.start, mode == .day || mode == .week, !span.contains(start, calendar) { bring(start) }
    }

    /// `↩` on "Which Priya?": the contact under the arrow, or the name kept as title text.
    func chooseGuest() {
        guard var q = quickAdd, let g = q.asking, let r = q.result else { return }
        if q.choice < g.candidates.count {
            q.chosen[g.typed.lowercased()] = g.candidates[q.choice]
            quickAdd = q
            readQuickAdd()
        } else if let t = r.tokens.first(where: { $0.kind == .guest && $0.range == g.range }) {
            let kept = model.quickAddParser().restoring(t, in: r)
            q.text = kept.text
            q.result = kept
            q.choice = 0
            quickAdd = q
        }
    }

    /// The event the line makes, when it makes one.
    var quickAddEvent: EventFields? { quickAdd?.event }

    /// `↩` adds; `⌘↩` adds through the editor instead. True when the line was taken (added, or the editor opened).
    @discardableResult
    func commitQuickAdd(openEditor: Bool) -> Bool {
        guard let q = quickAdd, let r = q.result else { return false }
        if q.asking != nil { chooseGuest(); return false }
        guard var f = EventFields(r) else { return false }
        q.source?.add(to: &f)
        let target = model.quickAddCalendar(named: r.calendar)?.href
        quickAdd = nil
        if openEditor || target == nil {
            editor = Self.editor(new: f, calendar: target, defaultAlertMinutes: model.calendarSettings.defaultAlertMinutes)
            return true
        }
        Task { _ = await model.addEvent(f, calendar: target) }
        bring(f.start)
        return true
    }

    var defaultCalendar: String? { model.defaultCalendar }

    // MARK: Details

    /// `⌘J`: the selected meeting's link, launching Zoom or Google Meet directly when installed.
    func join() {
        guard let url = selectedItem?.joinURL ?? (selected == nil ? CalendarGrid.next(in: items).flatMap(\.item.joinURL) : nil) else { return }
        MeetingLink.open(url)
    }

    /// `↩` or a click on a selected event: its details beside it.
    func openDetails() {
        guard let item = selectedItem else { return }
        detailsFor = item.id
        Task {
            let d = await model.eventDetails(item)
            if detailsFor == item.id { details = d }
        }
    }

    /// The email the open details' event links to, when it is stored here.
    var detailsEmail: LinkedEmail? { details?.fields.emailLink.flatMap { model.linkedEmail(messageId: $0) } }

    /// `O` in event details: the conversation the event came from.
    func openEmail() {
        guard let e = detailsEmail else { return }
        closeDetails()
        showThread?(e.threadId)
    }

    func closeDetails() {
        detailsFor = nil
        details = nil
    }

    // MARK: Editor

    static func editor(new f: EventFields, calendar: String?, defaultAlertMinutes: Int? = CalendarSettings.defaultAlertMinutesStandard) -> EditorState {
        EditorState(item: nil, fields: f, calendar: calendar, defaultAlertMinutes: defaultAlertMinutes)
    }

    func openEditor() {
        guard let item = selectedItem, !readOnly(item) else { return }
        Task {
            guard let d = await model.eventDetails(item), !d.readOnly else { return }
            closeDetails()
            detailsCache = d
            var e = EditorState(item: item, fields: d.fields, calendar: item.calendarHref,
                                defaultAlertMinutes: model.calendarSettings.defaultAlertMinutes)
            e.guestOnly = !d.mine
            editor = e
        }
    }

    /// A new event over the time drawn or double-clicked on the grid.
    func newEvent(start: Date, end: Date) {
        selected = nil
        closeDetails()
        editor = Self.editor(new: EventFields(summary: "", start: start, end: end, alerts: model.calendarSettings.defaultAlertIntervals),
                             calendar: defaultCalendar, defaultAlertMinutes: model.calendarSettings.defaultAlertMinutes)
    }

    static func whenText(_ f: EventFields) -> String { EditorState.whenText(f) }

    /// Reads the editor's When again after an edit; a line it can't read leaves the times as they were.
    func readEditorWhen() {
        guard var e = editor, !e.guestOnly, e.whenEdited || e.when != EditorState.whenText(e.fields) else { return }
        e.readWhen(model.whenParser(e))
        editor = e
    }

    /// `⌘↩`: a new event is added; a change goes through the questions with the editor still open under them, and
    /// it closes once the change is made. A save that fails, or a question put away, leaves the form as it was.
    func saveEditor() {
        guard var e = editor else { return }
        if !e.guestText.trimmingCharacters(in: .whitespaces).isEmpty { addGuests(&e) }
        e.readWhenForSave(model.whenParser(e))
        guard e.canSave else { editor = e; return }
        let form = e
        e.fields = e.saved
        guard let item = e.item, let d = detailsCache else {
            editor = nil
            let f = e.fields, cal = e.calendar, notify = e.notify
            Task {
                if await model.addEvent(f, calendar: cal, notify: notify) == nil, editor == nil { editor = form }
            }
            bring(f.start)
            return
        }
        guard e.dirty || e.fields != e.original else { editor = nil; return }
        editor = form
        begin(.save(item, e.fields, details: d, moveTo: e.calendar != e.originalCalendar ? e.calendar : nil))
    }

    /// `Esc`: closes, or with changes, closes on the second press.
    func escapeEditor() {
        guard var e = editor else { return }
        if e.dirty, !e.closing { e.closing = true; editor = e; return }
        editor = nil
    }

    func duplicateEditor() {
        guard var e = editor else { return }
        e.duplicate()
        editor = e
    }

    func addGuests(_ e: inout EditorState) { e.addGuests(model) }

    // MARK: Changes and their questions

    /// `D` in details: the same event as a new one, in the editor.
    func duplicate() {
        guard let d = details else {
            guard let item = selectedItem else { return }
            Task {
                details = await model.eventDetails(item)
                if details != nil { duplicate() }
            }
            return
        }
        closeDetails()
        var f = d.fields
        f.guests = f.guests.filter { !d.me.contains($0.email.lowercased()) }
        let source = selectedItem.flatMap { readOnly($0) ? nil : $0.calendarHref }
        editor = Self.editor(new: f, calendar: source ?? defaultCalendar)
    }

    /// `⌫` in details.
    func deleteSelected() {
        guard let item = selectedItem, !readOnly(item) else { return }
        Task {
            guard let d = await model.eventDetails(item) else { return }
            closeDetails()
            begin(.delete(item, details: d))
        }
    }

    /// `⌥Y` `⌥M` `⌥N`.
    func answer(_ partstat: String) {
        guard let item = selectedItem else { return }
        begin(.respond(item, partstat))
    }

    /// A change asks which events of a series it is for, then whether to tell the guests, then goes out.
    func begin(_ c: PendingChange) {
        pending = c
        scope = .all
        switch c {
        case .save(let item, _, let d, _), .delete(let item, let d):
            if d.recurring, !item.recurrenceId.isEmpty, c.asksScope { return askScope(d, verb: c.isDelete ? "Delete" : "Change") }
            askNotifyOrRun()
        case .respond(let item, _):
            Task {
                if let d = await model.eventDetails(item), d.recurring, !item.recurrenceId.isEmpty { askScope(d, verb: "Answer") } else { run(notify: true) }
            }
        }
    }

    private func askScope(_ d: EventDetails, verb: String) { ask = .scope(d, verb: verb) }

    private func askNotifyOrRun() {
        guard let c = pending else { return }
        guard !model.context.isSample else { return run(notify: false) }
        guard let a = CalendarAsk.notify(c) else { return run(notify: true) }
        ask = a
    }

    /// `↩` on a question (or `D` for Don't send).
    func answerAsk(_ i: Int? = nil) {
        guard let a = ask else { return }
        let pick = i ?? a.choice
        ask = nil
        switch a.kind {
        case .scope:
            scope = CalendarAsk.scope(at: pick)
            if case .respond = pending { return run(notify: true) }
            askNotifyOrRun()
        case .notify: run(notify: pick == 0)
        }
    }

    func moveAsk(_ step: Int) {
        guard var a = ask else { return }
        a.choice = min(max(a.choice + step, 0), a.options.count - 1)
        ask = a
    }

    /// `Esc` on a question: nothing changes.
    func cancelAsk() {
        ask = nil
        pending = nil
        drag = nil
    }

    private func run(notify: Bool) {
        guard let c = pending else { return }
        pending = nil
        drag = nil
        let scope = scope
        if c.isDelete { selected = nil }
        // A save from the editor closes it once made; one that fails leaves the form to try again.
        let fromEditor: CalendarItem? = if case .save(let item, _, _, _) = c, editor?.item?.id == item.id { item } else { nil }
        Task {
            let made = await model.run(c, scope: scope, notify: notify)
            if made, let fromEditor, editor?.item?.id == fromEditor.id { editor = nil }
            // Open details show the answer as soon as it is made, not when they are next opened.
            if made, case .respond(let item, _) = c, detailsFor != nil, selected == item.id { details = await model.eventDetails(item) }
        }
    }

    // MARK: Dragging

    /// A block dropped `quarters` of an hour and `days` columns away, or its end moved: the change goes through the
    /// questions like any other.
    func drop(_ item: CalendarItem, days: Int, quarters: Int, resize: Bool) {
        guard !readOnly(item), days != 0 || quarters != 0 else { drag = nil; return }
        Task {
            guard let d = await model.eventDetails(item) else { drag = nil; return }
            // Someone else's meeting keeps the organizer's time: it snaps back, and says why.
            guard d.mine else { drag = nil; model.show(notice: "Only the organizer can move “\(item.shownTitle)”"); return }
            var f = d.fields
            let delta = TimeInterval(quarters * 900)
            if resize {
                f.end = max(f.end.addingTimeInterval(delta), f.start.addingTimeInterval(900))
            } else {
                let length = f.end.timeIntervalSince(f.start)
                f.start = (calendar.date(byAdding: .day, value: days, to: f.start) ?? f.start).addingTimeInterval(delta)
                // All day moves by calendar days, so a DST change between keeps it on midnights.
                f.end = f.allDay ? calendar.date(byAdding: .day, value: days, to: f.end) ?? f.end : f.start.addingTimeInterval(length)
            }
            begin(.save(item, f, details: d))
        }
    }

    func bring(_ day: Date) {
        if mode == .month || mode == .schedule { return }
        let s = span.bringing(day, calendar)
        if s != span { showSpan(s) }
    }
}
