#if DEBUG
import AppKit
import MailUI
import SwiftUI

/// Debug builds only: `--drive <dir>` lets a script drive the window and capture it without Screen Recording access,
/// for checking screens against docs/mockups. The app reads `<dir>/cmd` when it changes and runs its lines in order,
/// then writes the line count to `<dir>/done`. Lines:
///
///     key <spec>          a key as KeyMap writes it: j, shift+e, cmd+k, return, escape, down
///     type <text>         characters to the first responder
///     shot <name>         the window's contents to <dir>/<name>.png
///     drag <x y x y>      press, move and release the mouse
///     dclick <x y>        a double click
///     sheetshot <name>    the sheet over it (⌘K, ?)
///     windows             lists the app's windows in windows.txt
///     closewindow         closes the mail window
///     menubar             the menu bar item's panel, as ⌃⌥C opens it
///     barshot <name>      that panel
///     wait <ms>
///     size <w>x<h>        the window's content size
///     appearance light|dark
///     click <x> <y>       a left click at a point in the window's content, from its top left
@MainActor final class Drive {
    static var shared: Drive?
    let dir: URL
    private var last: Date?

    init(dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Task { await loop() }
    }

    /// The main window, for shots and sizes.
    private var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.frame.width > 400 && $0.sheetParent == nil } }
    /// Where keys go: a sheet (⌘K, ?) when one is up.
    private var keyWindow: NSWindow? { MeetingBar.shared.panelWindow ?? NSApp.keyWindow ?? window?.attachedSheet ?? window }

    private func loop() async {
        let cmd = dir.appending(path: "cmd")
        while true {
            try? await Task.sleep(for: .milliseconds(150))
            guard let at = (try? FileManager.default.attributesOfItem(atPath: cmd.path))?[.modificationDate] as? Date, at != last,
                  let text = try? String(contentsOf: cmd, encoding: .utf8) else { continue }
            last = at
            let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for line in lines { await run(line) }
            try? "\(lines.count) \(Date().timeIntervalSince1970)".write(to: dir.appending(path: "done"), atomically: true, encoding: .utf8)
        }
    }

    private func run(_ line: String) async {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts[0] {
        case "key": post(arg); try? await Task.sleep(for: .milliseconds(120))
        case "type":
            for c in arg { post(String(c), raw: true) }
            try? await Task.sleep(for: .milliseconds(120))
        case "wait": try? await Task.sleep(for: .milliseconds(Int(arg) ?? 300))
        case "shot": try? await Task.sleep(for: .milliseconds(250)); shot(arg, of: window)
        case "sheetshot": try? await Task.sleep(for: .milliseconds(250)); shot(arg, of: window?.attachedSheet)
        case "windows":
            let list = NSApp.windows.map { "\($0.className) visible=\($0.isVisible) \($0.frame)" }.joined(separator: "\n")
            try? list.write(to: dir.appending(path: "windows.txt"), atomically: true, encoding: .utf8)
        case "closewindow": window?.performClose(nil); try? await Task.sleep(for: .milliseconds(500))
        case "menubar": MeetingHotKey.open(); try? await Task.sleep(for: .milliseconds(500))
        case "barshot":
            try? await Task.sleep(for: .milliseconds(250))
            shot(arg, of: MeetingBar.shared.panelWindow)
        case "size":
            let p = arg.split(separator: "x").compactMap { Double($0) }
            if p.count == 2, let w = window { w.setContentSize(NSSize(width: p[0], height: p[1])) }
            try? await Task.sleep(for: .milliseconds(300))
        case "appearance":
            NSApp.appearance = NSAppearance(named: arg == "dark" ? .darkAqua : .aqua)
            try? await Task.sleep(for: .milliseconds(300))
        case "click", "hover":
            let p = arg.split(separator: " ").compactMap { Double($0) }
            if p.count == 2 { click(CGPoint(x: p[0], y: p[1]), hover: parts[0] == "hover") }
            try? await Task.sleep(for: .milliseconds(200))
        case "drag":
            let p = arg.split(separator: " ").compactMap { Double($0) }
            if p.count == 4 { await drag(from: CGPoint(x: p[0], y: p[1]), to: CGPoint(x: p[2], y: p[3])) }
        case "dclick":
            let p = arg.split(separator: " ").compactMap { Double($0) }
            if p.count == 2 { click(CGPoint(x: p[0], y: p[1]), count: 2) }
            try? await Task.sleep(for: .milliseconds(200))
        default: break
        }
    }

    private func drag(from a: CGPoint, to b: CGPoint) async {
        guard let w = window, let content = w.contentView else { return }
        func post(_ type: NSEvent.EventType, _ p: CGPoint) {
            if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: content.bounds.height - p.y), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 1, pressure: 1) { w.sendEvent(e) }
        }
        post(.leftMouseDown, a)
        for i in 1...10 {
            try? await Task.sleep(for: .milliseconds(30))
            let t = Double(i) / 10
            post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
        try? await Task.sleep(for: .milliseconds(30))
        post(.leftMouseUp, b)
        try? await Task.sleep(for: .milliseconds(300))
    }

    private static let codes: [String: UInt16] = ["return": 36, "escape": 53, "tab": 48, "down": 125, "up": 126, "left": 123,
                                                  "right": 124, "delete": 51, "space": 49, "pagedown": 121, "pageup": 116]

    private func post(_ spec: String, raw: Bool = false) {
        guard let w = MeetingBar.shared.panelWindow ?? window?.attachedSheet ?? keyWindow else { return }
        var flags: NSEvent.ModifierFlags = []
        var key = spec
        if !raw {
            var parts = spec.split(separator: "+").map(String.init)
            key = parts.popLast() ?? ""
            if key.isEmpty { key = "+" }
            for m in parts {
                switch m {
                case "cmd": flags.insert(.command)
                case "shift": flags.insert(.shift)
                case "opt": flags.insert(.option)
                case "ctrl": flags.insert(.control)
                default: break
                }
            }
        }
        let code = raw ? 0 : Self.codes[key] ?? 0
        let chars: String = switch key {
        case "return" where !raw: "\r"
        case "escape" where !raw: "\u{1b}"
        case "tab" where !raw: "\t"
        case "space" where !raw: " "
        case "delete" where !raw: "\u{7f}"
        default: Self.codes[key] != nil && !raw ? "" : key
        }
        let shown = flags.contains(.shift) ? chars.uppercased() : chars
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: shown,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                NSApp.postEvent(e, atStart: false)
            }
        }
    }

    private func click(_ p: CGPoint, hover: Bool = false, count: Int = 1) {
        guard let w = window, let content = w.contentView else { return }
        let point = NSPoint(x: p.x, y: content.bounds.height - p.y)
        for type in hover ? [NSEvent.EventType.mouseMoved] : [.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) {
                // Straight to the window: SwiftUI's tap gestures miss mouse events posted to the app queue.
                if hover { NSApp.postEvent(e, atStart: false) } else { w.sendEvent(e) }
            }
        }
    }

    private func shot(_ name: String, of window: NSWindow?) {
        guard let view = window?.contentView?.superview ?? window?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appending(path: "\(name).png"))
    }
}

extension DebugFlags {
    static let drive: URL? = value("--drive").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
}
#endif
