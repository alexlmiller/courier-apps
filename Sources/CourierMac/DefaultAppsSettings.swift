import AppKit
import MailUI
import SwiftUI
import UniformTypeIdentifiers

/// Launch Services tracks each scheme and file type independently, even within Calendar.
struct DefaultAppsSettings: View {
    private enum Target: String, CaseIterable {
        case mailto, webcal, webcals, ics

        var label: String {
            switch self {
            case .mailto: "Email links"
            case .webcal, .webcals: "Subscription links (\(rawValue))"
            case .ics: "Calendar files (.ics)"
            }
        }

        var currentApp: URL? {
            if self == .ics { return NSWorkspace.shared.urlForApplication(toOpen: UTType.courierCalendar) }
            // Ask Launch Services which app would open this scheme. No URL is opened.
            guard let url = URL(string: self == .mailto ? "mailto:" : "\(rawValue)://example.invalid") else { return nil }
            return NSWorkspace.shared.urlForApplication(toOpen: url)
        }

        func makeDefault() async throws {
            let app = Bundle.main.bundleURL
            if self == .ics {
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: UTType.courierCalendar)
            } else {
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: rawValue)
            }
        }
    }

    @State private var apps: [Target: URL] = [:]
    @State private var requested: [Target] = []
    @State private var problem: String?

    var body: some View {
        Form {
            section("Mail", [.mailto])
            section("Calendar", [.ics, .webcal, .webcals])
            if let problem { Text(problem).foregroundStyle(Theme.danger) }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .task(id: requested) {
            guard !requested.isEmpty else { return }
            defer { requested = [] }
            for target in requested {
                guard !Task.isCancelled else { return }
                do {
                    try await target.makeDefault()
                    refresh()
                    guard isCourier(target) else {
                        problem = "macOS didn’t change the default for \(target.label.lowercased())."
                        return
                    }
                } catch {
                    refresh()
                    if (error as? CocoaError)?.code != .userCancelled {
                        problem = "Couldn’t change the default for \(target.label.lowercased()). \(error.localizedDescription)"
                    }
                    return
                }
            }
        }
    }

    private func section(_ title: String, _ targets: [Target]) -> some View {
        Section(title) {
            ForEach(targets, id: \.self) { target in
                LabeledContent(target.label) {
                    if isCourier(target) {
                        Label("Courier", systemImage: "checkmark")
                    } else if let url = apps[target] {
                        Text(FileManager.default.displayName(atPath: url.path))
                    } else {
                        Text("No default")
                    }
                }
            }
            if targets.contains(where: { !isCourier($0) }) {
                Button("Make Courier Default") {
                    problem = nil
                    requested = targets.filter { !isCourier($0) }
                }
                .accessibilityLabel("Make Courier the default for \(title)")
                .disabled(!requested.isEmpty)
            }
        }
    }

    private func isCourier(_ target: Target) -> Bool {
        apps[target]?.standardizedFileURL.path == Bundle.main.bundleURL.standardizedFileURL.path
    }

    private func refresh() {
        for target in Target.allCases {
            apps[target] = target.currentApp
        }
    }
}
