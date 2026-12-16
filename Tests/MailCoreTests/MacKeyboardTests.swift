#if os(macOS)
import AppKit
import Testing
@testable import CourierMac
@testable import MailCore
@testable import MailUI

@MainActor @Suite struct MacKeyboardTests {
    @Test func shortcutsAfterClickingSelectableText() async throws {
        let root = URL.temporaryDirectory.appending(path: "courier-keyboard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let (record, context) = try SampleMail.open(in: root)
        let app = AppState(root: root, preset: (record, context))
        let model = try #require(app.current)
        let router = MacWindow(app: app, model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        router.window = window
        let title = NSTextView(frame: window.frame)
        title.string = "A selectable subject"
        title.isEditable = false
        title.isSelectable = true
        window.contentView = title
        try #require(window.makeFirstResponder(title))

        func key(_ chars: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> Bool {
            let e = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
            return router.handle(e)
        }

        // Copy and native selection must still work. Backspace must never trash a message here.
        let selection = NSRange(location: 2, length: 10)
        title.setSelectedRange(selection)
        #expect(try !key("c", 8, .command))
        #expect(try !key("a", 0, .command))
        #expect(try !key("\u{f703}", 124, .shift))
        #expect(try !key("\u{7f}", 51))
        #expect(try !key("\u{7f}", 51, .command))
        #expect(title.selectedRange() == selection)
        #expect(window.firstResponder === title)

        #expect(try key("\u{1b}", 53))
        #expect(window.firstResponder !== title)

        try #require(window.makeFirstResponder(title))
        title.setSelectedRange(NSRange(location: 0, length: 0))
        app.paletteOpen = true
        #expect(try !key("/", 44))
        app.paletteOpen = false
        router.overlay = .help
        #expect(try !key("c", 8))
        router.overlay = .none
        #expect(try key("/", 44))
        #expect(router.searchFocus == 1)

        // The same physical keys belong to an actual editor.
        title.isEditable = true
        try #require(window.makeFirstResponder(title))
        #expect(try !key("/", 44))
        #expect(try !key("c", 8))
        #expect(router.searchFocus == 1)
        #expect(app.composer == nil)
        #expect(window.firstResponder === title)
        title.isEditable = false
        try #require(window.makeFirstResponder(title))
        router.calendarOpen = true
        #expect(try key("c", 8))
        #expect(router.calendar.quickAdd != nil)
        #expect(try !key("/", 44))
        #expect(router.searchFocus == 1)

        model.stop()
        try await context.close()
    }
}
#endif
