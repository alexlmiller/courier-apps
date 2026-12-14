import Foundation
import Synchronization
import Testing
@testable import MailCore
@testable import MailUI

private let householdWirePath = ProcessInfo.processInfo.environment["COURIER_HOUSEHOLD_WIRE"]

/// scripts/check-household.sh captures these responses from the local Courier Server.
@MainActor @Suite struct HouseholdWireTests {
    private struct Snapshot: Decodable {
        let session: JMAPSession
        let boxes: GetDTO<MailboxDTO>
        let senders: SenderList?
        let mail: GetDTO<EmailDTO>
        let notes: GetDTO<CollaborationThread>
        let change: JSONValue?
    }

    private struct SessionTransport: HTTPTransport {
        let session: JMAPSession

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (try JSONEncoder.jmap.encode(session),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test(.enabled(if: householdWirePath != nil, "run scripts/check-household.sh"))
    func sharedFamilyInbox() async throws {
        let url = URL(fileURLWithPath: try #require(householdWirePath))
        let views = try JSONDecoder.jmap.decode([String: Snapshot].self, from: Data(contentsOf: url))
        let suite = "wire-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stacks = SharedStackPreferences(defaults: defaults)

        for person in ["sam", "lee"] {
            let view = try #require(views[person])
            let session = view.session
            #expect(session.mailAccountId == person)
            let selected = try session.selectingShare("family")
            let server = try #require(URL(string: session.apiUrl))
            if person == "lee" {
                let frame = try #require(view.change)
                let transport = SessionTransport(session: session)
                let client = JMAPClient(sessionURL: server, token: "synthetic", transport: transport)
                let primary = try await client.accountId()
                let share = JMAPClient(login: client, sharedAccountId: "family", transport: transport)
                let updates = Mutex(0)
                share.listenForChanges { updates.withLock { $0 += 1 } }
                let connection = PushConnection(client: client) { _ in Issue.record("Personal mailbox got Family's change") }
                await connection.receive(frame, accountId: primary)
                #expect(updates.withLock { $0 } == 1)
                await connection.stop()
            }
            let login = AccountRecord(sessionURL: server, username: session.username, name: person, serverAccountId: person)
            let shares = session.sharedMailboxes.map { id, box in
                AccountRecord(sessionURL: server, username: session.username, name: box.name,
                              loginId: login.id, serverAccountId: id, primaryAccountId: session.mailAccountId)
            }
            stacks.reconcile(login: login, shares: shares)
            let family = try #require(shares.first { $0.serverAccountId == "family" })
            #expect(stacks[login.id].map(\.shareID) == [family.id])

            let access = MailboxAccess.resolve(selected, mailboxes: view.boxes.list, senders: view.senders)
            #expect(access.collaborationMemberId == person)
            #expect(access.mayMarkRead && access.canDismiss)
            #expect(access.canDraft == (person == "sam"))
            #expect(access.primary == (person == "sam" ? "family@household.test" : nil))
            #expect(!access.canSend) // The fresh server has outgoing mail turned off.
            #expect(access.canPostNote == (person == "sam"))
            let email = try #require(view.mail.list.first)
            let folder = try #require(view.boxes.list.first { $0.role == (person == "sam" ? "archive" : "inbox") })
            #expect(email.mailboxIds == [folder.id: true])
            #expect((email.keywords?["$seen"] == true) == (person == "sam"))

            let thread = try #require(view.notes.list.first)
            #expect(thread.id == email.threadId)
            #expect(thread.needsYou == (person == "lee"))
            let note = try #require(thread.notes.first)
            #expect(note.author == "member:sam")
            #expect(note.body == "Pickup?")
            #expect(note.mentions == ["lee"])
        }
        #expect(views["sam"]?.mail.list.first?.id == views["lee"]?.mail.list.first?.id)
        #expect(views["sam"]?.notes.list.first?.notes == views["lee"]?.notes.list.first?.notes)
    }
}
