import Foundation
import Testing
@testable import MailCore
@testable import MailUI

@Suite struct SharedLoginTests {
    actor Server: HTTPTransport {
        nonisolated let url = URL(string: "https://mail.example.test/jmap/session")!
        var member = true
        var paths: [String] = []
        var refreshes = 0
        var apiRequests: [JSONValue] = []

        func revoke() { member = false }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            paths.append(url.path())
            let body: JSONValue
            var status = 200
            switch url.path() {
            case "/oauth/token":
                refreshes += 1
                body = ["access_token": "fresh", "refresh_token": "rotated", "token_type": "bearer", "expires_in": 3600]
            case "/jmap/session":
                var accounts: [String: JSONValue] = [
                    "me": ["name": "Me", "isPersonal": true, "isReadOnly": false,
                           "accountCapabilities": [Capability.mail: [:], Capability.settings: [:]]],
                    "cal": ["name": "Calendar", "isPersonal": false, "isReadOnly": true,
                            "accountCapabilities": [Capability.calendar: [:]]],
                ]
                if member {
                    accounts["team"] = ["name": "Team", "isPersonal": false, "isReadOnly": true,
                                        "accountCapabilities": [Capability.mail: [:], Capability.activity: [:]]]
                }
                body = [
                    "capabilities": [Capability.core: [:], Capability.mail: [:], Capability.settings: [:],
                                     Capability.activity: [:], Capability.websocket: ["url": "wss://mail.example.test/ws"]],
                    "username": "me@example.test", "accounts": .object(accounts),
                    "primaryAccounts": [Capability.mail: "me", Capability.settings: "me"],
                    "apiUrl": "https://mail.example.test/jmap/api", "uploadUrl": "https://mail.example.test/upload/{accountId}",
                    "downloadUrl": "https://mail.example.test/download/{accountId}/{blobId}",
                    "state": member ? "1" : "2",
                ]
            case "/jmap/api":
                apiRequests.append(try JSONDecoder.jmap.decode(JSONValue.self, from: request.httpBody ?? Data()))
                body = ["methodResponses": [["Activity/query", ["accountId": "team", "list": []], "c0"]], "sessionState": "1"]
            case "/upload/team":
                body = ["accountId": "team", "type": "text/plain", "size": 1, "blobId": "b"]
            case "/download/team/b":
                body = "x"
            default:
                status = 404
                body = [:]
            }
            return (try JSONEncoder.jmap.encode(body), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    @Test func oneRefreshingCredentialAndSeparateStores() async throws {
        let server = Server()
        let registry = AccountRegistry(root: URL.temporaryDirectory.appending(path: UUID().uuidString),
                                       keychainService: "courier.tests.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: registry.root) }
        let grant = Credential(accessToken: "expired", refreshToken: "first", expiresAt: .distantPast, clientId: "app",
                               tokenEndpoint: URL(string: "https://mail.example.test/oauth/token")!)
        let owner = AccountRecord(sessionURL: server.url, username: "me@example.test", name: "Me")
        try registry.save([owner])
        let client = JMAPClient(sessionURL: server.url, credentials: Credentials(grant, transport: server), transport: server)
        let personal = try AccountContext(id: owner.id, directory: registry.directory(for: owner.id), client: client)
        let snapshot = try await client.fetchSession()
        var stream = personal.loginSessions.makeAsyncIterator()
        let published = await stream.next()
        #expect(published == snapshot)
        let changes = try registry.reconcileShares(loginId: owner.id, session: snapshot)
        #expect(changes.active.count == 1)
        let record = try #require(changes.active.first)
        #expect(record.loginId == owner.id && record.serverAccountId == "team")
        #expect(throws: (any Error).self) { try registry.makeContext(record, transport: server) }
        let team = try registry.makeContext(record, login: personal, transport: server)
        let sharedCredentials = await team.client.credentials
        let personalCredentials = await client.credentials
        #expect(sharedCredentials === personalCredentials)
        #expect(team.files != personal.files)
        #expect(team.isShared && team.isMailOnly && !team.usesAppPassword)
        let selected = try await team.client.sessionIfNeeded()
        #expect(selected.selectedAccount?.isReadOnly == true)
        #expect(selected.webSocketURL == nil)
        #expect(!selected.mailAccountHas(Capability.settings))
        #expect(selected.mailAccountHas(Capability.activity))
        await #expect(throws: CalDAVClient.Failure.unsupported) { try await team.syncCalendars() }
        var b = RequestBuilder()
        b.add("Activity/query", ["accountId": "team"])
        _ = try await team.client.call(b)
        b.add("Email/get", ["accountId": "me"])
        await #expect(throws: (any Error).self) { try await team.client.call(b) }
        let requests = await server.apiRequests
        #expect(requests.count == 1)
        #expect(requests.first?["using"]?.array?.contains(.string(Capability.activity)) == true)
        let upload = try await team.client.upload(data: Data([1]), contentType: "text/plain")
        let file = try await team.client.download(blobId: upload.blobId, type: upload.type, name: "a")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(await server.paths.contains("/download/team/b"))
        #expect(await server.refreshes == 1)
        var renamed = snapshot
        renamed.accounts["team"]?.name = "Support"
        let again = try registry.reconcileShares(loginId: owner.id, session: renamed)
        #expect(again.active.first?.name == "Support")
        #expect(again.active.first?.id == record.id)
        await server.revoke()
        await #expect(throws: (any Error).self) { try await team.client.fetchSession() }
        await #expect(throws: (any Error).self) { try await team.client.accountId() }
        let next = await stream.next()
        let revoked = try #require(next)
        let removed = try registry.reconcileShares(loginId: owner.id, session: revoked)
        #expect(removed.retired.map(\.id) == [record.id])
        try await registry.remove(record.id, context: team)
        #expect(registry.load().map(\.id) == [owner.id])
        #expect(try await client.accountId() == "me")
        #expect(try await client.credentials.bearer() == "fresh")
        try await personal.close()
    }

    @Test func passwordAndExtensionStayInTheirSelectedAccounts() async throws {
        let server = Server()
        let password = Credential(accessToken: "courier-example")
        let passwordClient = JMAPClient(sessionURL: server.url, credentials: Credentials(password, transport: server),
                                        transport: server, mailOnly: password.usesAppPassword)
        let session = try await passwordClient.fetchSession()
        #expect(!session.has(Capability.settings))
        #expect(session.webSocketURL == nil)
        let share = JMAPClient(login: passwordClient, sharedAccountId: "team", transport: server)
        #expect(share.usesAppPassword)
        #expect(try await share.accountId() == "team")
        var entry = PushDirectory.Entry(serverAccountId: "team", sessionURL: server.url, id: "share", name: "Team",
                                        loginId: "login", primaryAccountId: "me", username: "me@example.test")
        #expect(entry.credentialId == "login")
        #expect(try await entry.client(token: "token", transport: server).accountId() == "team")
        entry.primaryAccountId = "someone-else"
        await #expect(throws: (any Error).self) { try await entry.client(token: "token", transport: server).accountId() }
    }

    @Test @MainActor func missingDiscoveryDoesNotOpenEnrollment() async throws {
        let server = Server()
        do {
            _ = try await AppState.authorize(server.url, transport: server) { url in
                Issue.record("Enrollment was opened")
                return url
            }
            Issue.record("Missing discovery was accepted")
        } catch OAuth.Failure.unsupported {}
    }
}
