import Foundation
import Testing
@testable import MailCore
@testable import MailUI

// Review round 8: the account list, removal and grants.

extension Review8SyncTests {
    func registry() -> AccountRegistry { AccountRegistry(root: dir, keychainService: "net.alexmiller.courier.tests") }

    /// An account list that can't be read is never taken for an empty one: adding an account fails instead of
    /// writing over the accounts it names.
    @Test func anUnreadableAccountListIsNeverWrittenOver() async throws {
        let registry = registry()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let garbage = Data("[{\"id\": ".utf8)
        try garbage.write(to: registry.listURL)
        #expect(throws: (any Error).self) { try registry.list() }
        await #expect(throws: (any Error).self) { try await registry.add(sessionURL: server.sessionURL, token: "t", transport: server) }
        #expect(try Data(contentsOf: registry.listURL) == garbage)
    }

    /// Changes to the list made at the same time all land.
    @Test func concurrentListChangesKeepEveryEntry() async throws {
        let registry = registry()
        let url = server.sessionURL
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<20 {
                g.addTask { _ = try? registry.update { $0.append(AccountRecord(sessionURL: url, username: "u\(i)", name: "n")) } }
            }
        }
        #expect(registry.load().count == 20)
    }
}

extension SignInTests {
    /// A sign-in that reaches another account is refused, and the grant it just made is revoked.
    @Test @MainActor func aSignInForAnotherAccountRevokesItsNewGrant() async throws {
        let (_, fresh) = try await signIn()
        let dir = URL.temporaryDirectory.appending(path: "courier-r8-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "x", directory: dir, client: JMAPClient(sessionURL: session, credentials: Credentials(Credential(accessToken: "old"), transport: server), transport: server))
        let other = AccountModel(record: AccountRecord(id: "x", sessionURL: session, username: "someone@example.test", name: "n"), context: ctx)
        await #expect(throws: OAuth.Failure.otherAccount("me@example.test")) { try await AppState.adopt(fresh, for: other, transport: server) }
        #expect(server.state.withLock { $0.grants }.isEmpty)
        await ctx.stop()
    }

    /// Signing in again revokes the grant the new one replaces.
    @Test func signingInAgainRevokesTheGrantItReplaces() async throws {
        let (_, old) = try await signIn()
        let dir = URL.temporaryDirectory.appending(path: "courier-r8-\(UUID().uuidString)")
        let ctx = try AccountContext(id: "x", directory: dir, client: JMAPClient(sessionURL: session, credentials: Credentials(old, transport: server), transport: server))
        let (_, fresh) = try await signIn()
        try await ctx.signedInAgain(with: fresh)
        let deadline = ContinuousClock.now + .seconds(5)
        while server.state.withLock({ $0.grants.count }) > 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(server.state.withLock { $0.grants.map { $0["clientId"] } } == [fresh.clientId])
        await ctx.stop()
    }

    /// A removal cut off before it reached the server finishes at the next launch, revoking this device's grant first.
    @Test func aRemovalCutOffByAQuitRevokesTheGrantAtTheNextLaunch() async throws {
        let (_, c) = try await signIn()
        let root = URL.temporaryDirectory.appending(path: "courier-r8-\(UUID().uuidString)")
        let registry = AccountRegistry(root: root, keychainService: "net.alexmiller.courier.tests")
        let record = AccountRecord(sessionURL: session, username: "me@example.test", name: "Me")
        try registry.save([record])
        try Keychain.set(c.encoded, service: "net.alexmiller.courier.tests", account: record.id)
        try registry.markRemoving(record.id)
        #expect(await registry.finishRemovals(transport: server).isEmpty)
        #expect(server.state.withLock { $0.grants }.isEmpty)
        #expect(registry.load().isEmpty)
        #expect(registry.token(for: record.id) == nil)
    }
}

// MARK: iPhone lifecycle

extension Review8SyncTests {
    /// The app numbers a suspend when it goes, so a resume that comes before the suspend's work starts still wins.
    @Test @MainActor func aResumeBeforeTheSuspendWorkStartsWins() async throws {
        let ctx = try context()
        let app = AppState(preset: (AccountRecord(sessionURL: server.sessionURL, username: "me@example.test", name: "n"), ctx))
        let steps = app.beginSuspend()
        app.resumeAll()
        await app.suspendAll(steps)
        let deadline = ContinuousClock.now + .seconds(5)
        while await ctx.lifecycleStep < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        // Resumed, not suspended: the poll runs.
        #expect(await ctx.lifecycleStep == 2)
        #expect(await ctx.pollTask != nil)
        await ctx.stop()
    }
}
