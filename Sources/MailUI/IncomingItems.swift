import MailCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

extension UTType {
    public static let courierCalendar = UTType("com.apple.ical.ics") ?? UTType(importedAs: "com.apple.ical.ics")
}

/// A URL from the system is separate from a link in a message. In particular, never follow
/// arbitrary file or subscription links found in mail, or consume the enrollment callback here.
enum IncomingItem: Sendable {
    case compose(URL)
    case events([EventFields])
    case subscription(URL)
    case problem(String)

    static func link(_ url: URL) -> Self? {
        switch url.scheme?.lowercased() {
        case "mailto":
            guard url.host == nil, Links.mailto(url) != nil else { return .problem("Invalid email link.") }
            return .compose(url)
        case "webcal", "webcals":
            guard let feed = CalendarSettingsView.feedAddress(url.absoluteString) else {
                return .problem("Invalid calendar subscription address.")
            }
            return .subscription(feed)
        default: return nil
        }
    }

    /// Read only a bounded regular file while the system's access grant or temporary representation is valid.
    static func file(_ url: URL?, typed: Bool = false) -> Self {
        guard let url, url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              typed || url.pathExtension.lowercased() == "ics" else { return .problem("Choose an .ics calendar file.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true else { throw ICalImport.Failure.invalid }
            guard (info.fileSize ?? 0) <= ICalImport.maxBytes else { throw ICalImport.Failure.tooLarge }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: ICalImport.maxBytes + 1) ?? Data()
            return .events(try ICalImport.parse(data))
        } catch let error as ICalImport.Failure {
            return .problem(error.localizedDescription)
        } catch {
            return .problem("Courier couldn’t read this calendar file. Save it locally and try again.")
        }
    }
}

@MainActor @Observable
public final class IncomingItems {
    public var choosingFile = false
    struct Review: Identifiable {
        let id = UUID()
        let item: IncomingItem
    }
    var review: Review?
    private var waiting: [IncomingItem] = []
    private(set) var revision = 0

    func enqueue(_ item: IncomingItem) {
        waiting.append(item)
        revision += 1
    }

    /// Cold launches wait for the account list. Leave any open draft alone until its composer closes.
    func presentNext(in app: AppState) {
        guard app.loaded, app.composer == nil, !choosingFile, review == nil, !waiting.isEmpty else { return }
        let item = waiting.removeFirst()
        if case .compose(let url) = item {
            if app.current?.access.canDraft == true {
                app.compose(mailto: url)
            } else {
                review = Review(item: .problem("Open an account that can write mail, then open the email link again."))
            }
        } else {
            review = Review(item: item)
        }
    }

    func open(_ url: URL) {
        if url.isFileURL {
            Task {
                let item = await Task.detached(priority: .userInitiated) { IncomingItem.file(url) }.value
                enqueue(item)
            }
        } else if let item = IncomingItem.link(url) {
            enqueue(item)
        }
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        guard providers.count == 1 else {
            enqueue(.problem("Drop one .ics file at a time."))
            return true
        }
        let type = UTType.courierCalendar.identifier
        if provider.hasItemConformingToTypeIdentifier(type) {
            // The provider deletes its copy as soon as the callback returns.
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { [weak self] url, _ in
                let item = IncomingItem.file(url, typed: true)
                Task { @MainActor in self?.enqueue(item) }
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                let item = IncomingItem.file(url)
                Task { @MainActor in self?.enqueue(item) }
            }
        } else { return false }
        return true
    }
}

extension View {
    public func courierOpenItems(_ app: AppState) -> some View {
        let incoming = app.incoming
        return self
            .onOpenURL { incoming.open($0) }
            .onChange(of: app.loaded, initial: true) { incoming.presentNext(in: app) }
            .onChange(of: incoming.revision) { incoming.presentNext(in: app) }
            .onChange(of: app.composer?.id) { incoming.presentNext(in: app) }
            #if os(iOS)
            .sheet(isPresented: Bindable(incoming).choosingFile, onDismiss: { incoming.presentNext(in: app) }) {
                CalendarFilePicker(incoming: incoming).ignoresSafeArea()
            }
            #else
            .fileImporter(isPresented: Bindable(incoming).choosingFile, allowedContentTypes: [.courierCalendar]) { result in
                switch result {
                case .success(let url): incoming.open(url)
                case .failure: incoming.enqueue(.problem("Courier couldn’t open the calendar file."))
                }
            }
            #endif
            .sheet(item: Bindable(incoming).review, onDismiss: { incoming.presentNext(in: app) }) { review in
                CalendarImportReview(app: app, item: review.item)
            }
    }

    public func calendarFileDropTarget() -> some View { modifier(CalendarFileDrop()) }
}

#if os(iOS)
/// Ask Files for a temporary copy. Importing never needs ongoing access to the source document.
private struct CalendarFilePicker: UIViewControllerRepresentable {
    let incoming: IncomingItems

    func makeCoordinator() -> Coordinator { Coordinator(incoming) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.courierCalendar], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let incoming: IncomingItems
        init(_ incoming: IncomingItems) { self.incoming = incoming }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { incoming.choosingFile = false }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { incoming.open(url) }
            else { incoming.enqueue(.problem("Courier couldn’t open the calendar file.")) }
            incoming.choosingFile = false
        }
    }
}
#endif

private struct CalendarFileDrop: ViewModifier {
    @Environment(AppState.self) private var app
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.courierCalendar, .fileURL], isTargeted: $targeted) { app.incoming.drop($0) }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.accent, lineWidth: 2)
                        .overlay {
                            Label("Import Calendar File", systemImage: "calendar.badge.plus")
                                .font(.headline).padding().background(.regularMaterial, in: Capsule())
                        }
                        .padding(6).allowsHitTesting(false)
                }
            }
    }
}
