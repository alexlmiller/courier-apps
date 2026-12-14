import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

@MainActor @Suite struct SampleAccountTests {
    @Test func sampleIsLocalEvenAfterEditingAndResuming() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appending(path: "sample-mail", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("old profile".utf8).write(to: legacy.appending(path: "PROFILE"))
        let (record, context) = try SampleMail.open(in: root)
        #expect(try Data(contentsOf: legacy.appending(path: "PROFILE")) == Data("old profile".utf8))
        #expect(!AccountRegistry.isValidId(record.id))
        #expect(try AccountRegistry(root: root).list().isEmpty)
        #expect(context.isSample)
        #expect(context.mailboxAccess().canDraft)
        #expect(!context.mailboxAccess().canSend)
        let now = Date()
        let events = try context.mail.read { try $0.occurrences(from: now.addingTimeInterval(-604800), to: now.addingTimeInterval(604800)) }
        #expect(!events.isEmpty)
        #expect(events.allSatisfy { $0.joinURL == nil })
        #expect(try context.mail.read { try $0.calendars().count } == 5)
        #expect(try context.mail.read { try $0.lanes().map(\.id) } == ["important"])
        let draft = Draft(to: [EmailAddress(name: "Sam", email: "sam@example.test")], subject: "Local only", body: "Testing")
        try await context.saveDraftLocally(draft)
        let saved = try await context.syncDraft(draft.id)
        #expect(saved?.body == draft.body)
        await #expect(throws: SendError.self) { try await context.send(draftId: draft.id) }
        #expect(try context.work.intents().isEmpty)
        let change = try await context.setFlagged(threadId: "mock-thread-0", true)
        try await context.undo(#require(change))
        try await context.createEvent(EventFields(summary: "Lunch", start: now, end: now.addingTimeInterval(3600)))
        #expect(try context.work.calendarChanges().isEmpty)
        let today = try context.mail.read { try $0.occurrences(from: now.addingTimeInterval(-1), to: now.addingTimeInterval(3601)) }
        #expect(today.contains { $0.summary == "Lunch" })
        try await context.setLanes(Lane.defaults)
        try await context.setCalendarSettings(context.calendarSettings())
        #expect(try context.mail.read { try $0.meta(MetaKey.lanesPending) } == nil)
        #expect(try context.mail.read { try $0.meta(MetaKey.calendarSettingsPending) } == nil)
        #expect(try context.mail.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outbox") } == 0)
        await context.start()
        await context.suspend()
        await context.resume()
        await context.refresh()
        await context.requestSync()
        await context.waitForSync()
        #expect(await context.status == .idle)
        #expect(await context.pollTask == nil)
        #expect(await context.push == nil)
        try await context.close()
    }

    @Test func sampleReopensAloneWithoutRegistryOrServer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, context) = try SampleMail.open(in: root)
        try await context.close()
        let app = AppState(root: root)
        for _ in 0..<200 where !app.loaded || app.current?.hasCalendar != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(app.loaded)
        #expect(app.currentId == AppState.sampleAccountId)
        #expect(app.current?.hasCalendar == true)
        #expect(app.current?.agenda.isEmpty == false)
        #expect(app.current?.rows.isEmpty == false)
        await app.remove(AppState.sampleAccountId)
        #expect(app.models.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: app.registry.listURL.path))
    }

    @Test func loginKeepsSelectionAndDataWhenSampleReopensAndIsRemoved() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = AccountRegistry(root: root)
        let server = FakeJMAPServer()
        let login = AccountRecord(sessionURL: server.sessionURL, username: "reader", name: "Personal")
        try registry.save([login])
        let records = try Data(contentsOf: registry.listURL)
        let client = JMAPClient(sessionURL: server.sessionURL, token: "test", transport: server)
        let personal = try AccountContext(id: login.id, directory: registry.directory(for: login.id), client: client)
        let app = AppState(root: root, preset: (login, personal))
        let ownDraft = Draft(subject: "Personal")
        try await personal.saveDraftLocally(ownDraft)
        try await app.openSampleMail()
        try await app.openSampleMail()
        let sample = try #require(app.current)
        #expect(sample.id == AppState.sampleAccountId)
        #expect(app.models.count == 2)
        let draft = sample.newDraft(subject: "Sample")
        try await sample.context.saveDraftLocally(draft)
        #expect(try personal.work.draft(draft.id) == nil)
        #expect(try sample.context.work.draft(ownDraft.id) == nil)
        sample.stop()
        try await sample.context.close()
        app.models.removeAll { $0 === sample }
        app.currentId = login.id
        await app.reopenSampleMail()
        #expect(app.currentId == login.id)
        let reopened = try #require(app.models.first { $0.id == sample.id })
        #expect(try reopened.context.work.draft(draft.id)?.subject == "Sample")
        #expect(app.switchAccount(to: sample.id))
        app.composer = OpenDraft(accountId: sample.id, draft: draft)
        await app.remove(sample.id)
        #expect(app.composer == nil)
        #expect(app.loadError == nil)
        #expect(app.currentId == login.id)
        #expect(!FileManager.default.fileExists(atPath: app.sampleDirectory.path))
        await app.reopenSampleMail()
        #expect(app.models.map(\.id) == [login.id])
        #expect(try Data(contentsOf: registry.listURL) == records)
        #expect(try personal.work.draft(ownDraft.id)?.subject == "Personal")
        app.current?.stop()
        try await personal.close()
    }
}
