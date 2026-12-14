import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MailCore
@testable import MailUI

@Suite struct IncomingItemTests {
    private let root = URL.temporaryDirectory.appending(path: "courier-incoming-\(UUID().uuidString)")

    private func file(_ name: String, summary: String) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: name)
        let ics = CalendarTests.vevent("source", "20261202T150000Z", "20261202T160000Z", summary: summary)
        try Data(ics.utf8).write(to: url)
        return url
    }

    @Test func systemLinksLeaveEnrollmentAloneAndRequireValidSubscriptionAddresses() throws {
        for scheme in ["WeBcAl", "webcals"] {
            let url = try #require(URL(string: "\(scheme)://calendar.example.test/all.ics?key=a%2Bb"))
            guard case .subscription(let feed) = IncomingItem.link(url) else { Issue.record("Missing feed"); continue }
            #expect(feed.absoluteString == "https://calendar.example.test/all.ics?key=a%2Bb")
        }
        for text in ["webcal://user@example.test/feed", "webcal:///feed", "mailto://example.test/path"] {
            let url = try #require(URL(string: text))
            guard case .problem = IncomingItem.link(url) else { Issue.record("Accepted \(text)"); continue }
        }
        for text in ["org.example.courier://oauth/callback", "https://calendar.example.test/all.ics", "tel:123"] {
            let url = try #require(URL(string: text))
            #expect(IncomingItem.link(url) == nil)
        }
    }

    @Test func fileInputRequiresABoundedLocalCalendarOrTypedRepresentation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let calendar = try file("Coffee.ICS", summary: "Coffee")
        let temporary = try file("provider-copy", summary: "Coffee")
        guard case .events(let events) = IncomingItem.file(calendar),
              case .events(let fromProvider) = IncomingItem.file(temporary, typed: true) else {
            Issue.record("Missing calendar preview")
            return
        }
        #expect(events.map(\.summary) == ["Coffee"])
        #expect(events == fromProvider)
        let remote = try #require(URL(string: "file://other.example.test\(calendar.path)"))
        let web = try #require(URL(string: "https://calendar.example.test/coffee.ics"))
        for url in [temporary, remote, web] {
            guard case .problem = IncomingItem.file(url) else { Issue.record("Accepted \(url)"); continue }
        }
        try Data(repeating: 0, count: ICalImport.maxBytes + 1).write(to: calendar)
        guard case .problem(let reason) = IncomingItem.file(calendar) else {
            Issue.record("Accepted an oversized file")
            return
        }
        #expect(reason == ICalImport.Failure.tooLarge.localizedDescription)
    }

    @Test @MainActor func mailtoWaitsForAnOpenComposerAndOnlyOpensASafeDraft() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = FakeJMAPServer()
        server.with { $0.outbound = true }
        let login = AccountRecord(sessionURL: server.sessionURL, username: "reader", name: "Personal")
        let client = JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server)
        let context = try AccountContext(id: login.id, directory: root, client: client)
        await context.requestSync()
        await context.waitForSync()
        let app = AppState(root: root, preset: (login, context))
        let first = Draft(subject: "Still editing", body: "Keep this")
        app.edit(first)
        let link = try #require(URL(string: "MAILTO:pat+news@example.test?cc=jo@example.test&bcc=hidden@example.test&subject=Hi%0D%0Athere&body=One%0ATwo&attach=file:///file"))
        app.incoming.open(link)
        app.incoming.presentNext(in: app)
        #expect(app.composer?.draft == first)
        app.composer = nil
        app.incoming.presentNext(in: app)
        let draft = try #require(app.composer?.draft)
        #expect(app.composer?.accountId == login.id)
        #expect(draft.to.map(\.email) == ["pat+news@example.test"])
        #expect(draft.cc.map(\.email) == ["jo@example.test"])
        #expect(draft.subject == "Hithere" && draft.body == "One\nTwo")
        #expect(draft.bcc == nil && draft.attachments == nil)
        await app.current?.settle()
        #expect(try context.work.intents().isEmpty)
        #expect(server.with { $0.submissions.isEmpty })
        app.current?.stop()
        try await context.close()
    }

    @Test @MainActor func fileOpenAndDropQueueSeparatePreviewsWithoutSaving() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (record, context) = try SampleMail.open(in: root)
        let app = AppState(root: root, preset: (record, context))
        let incoming = app.incoming
        let opened = try file("opened.ics", summary: "Opened event")
        let dropped = try file("dropped.ics", summary: "Dropped event")
        let before = try context.mail.read { try $0.occurrences(from: .distantPast, to: .distantFuture).count }
        incoming.open(opened)
        for _ in 0..<200 where incoming.revision == 0 { try await Task.sleep(for: .milliseconds(10)) }
        incoming.presentNext(in: app)
        let first = try #require(incoming.review)
        guard case .events(let firstEvents) = first.item else { Issue.record("Expected the opened event"); return }
        #expect(firstEvents.map(\.summary) == ["Opened event"])

        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.courierCalendar.identifier, fileOptions: [], visibility: .all) { done in
            done(dropped, false, nil)
            return nil
        }
        #expect(incoming.drop([provider]))
        for _ in 0..<200 where incoming.revision == 1 { try await Task.sleep(for: .milliseconds(10)) }
        incoming.presentNext(in: app)
        #expect(incoming.review?.id == first.id)
        incoming.review = nil
        incoming.presentNext(in: app)
        guard case .events(let secondEvents) = incoming.review?.item else { Issue.record("Expected the dropped event"); return }
        #expect(secondEvents.map(\.summary) == ["Dropped event"])
        incoming.review = nil
        incoming.presentNext(in: app)
        #expect(incoming.review == nil)
        #expect(try context.mail.read { try $0.occurrences(from: .distantPast, to: .distantFuture).count } == before)
        #expect(try context.work.calendarChanges().isEmpty)
        app.current?.stop()
        try await context.close()
    }
}
