import Foundation
import Testing
import UserNotifications
@testable import PushCrypto
@testable import MailCore
@testable import MailUI

@Suite struct PushEnvelopeTests {
    private let entry = PushDirectory.Entry(serverAccountId: "acct", sessionURL: URL(string: "https://mail.example.test")!,
                                            id: UUID().uuidString.lowercased(), name: "Personal", deviceId: "mac")
    private var envelope: PushEnvelope {
        PushEnvelope(["recipient": PushCrypto.recipient(entry.id), "ephemeral": "public", "sealed": "ciphertext",
                      "code": "outer", "localAccountId": "other", "kind": "link"])!
    }

    private func inner(device: String = "mac", account: String = "acct") -> [String: Any] {
        ["accountId": account, "deviceId": device, "emailId": "e", "threadId": "t",
         "localAccountId": "wrong", "enriched": "1", "kind": "code", "code": "482913",
         "aps": ["alert": ["title": "482 913", "subtitle": "Portal", "body": "Verification code"],
                 "category": "MAIL", "sound": "mail.caf", "interruption-level": "time-sensitive"]]
    }

    @Test func onlyAnEnabledUniqueRecipientMayOpenAndPlaceMail() throws {
        let content = UNMutableNotificationContent()
        #expect(PushEnvelope.isWrapped(["sealed": "incomplete"]))
        #expect(PushEnvelope(["sealed": "incomplete"]) == nil)
        #expect(envelope.userInfo["code"] == nil)
        var off = entry
        off.alerts = false
        var retired = entry
        retired.retiredUntil = .distantFuture
        var unreadable = PushDirectory(accounts: [entry])
        unreadable.unreadable = true
        for dir in [unreadable, .init(), .init(accounts: [off]), .init(accounts: [retired]), .init(accounts: [entry, entry])] {
            let ok = envelope.open(into: content, directory: dir) { _ in
                Issue.record("Attempted to read a key for an unavailable recipient")
                return inner()
            }
            #expect(!ok)
        }
        let active = PushDirectory(accounts: [entry])
        for bad in [inner(device: "stale"), inner(account: "other"), [:]] {
            #expect(!envelope.open(into: content, directory: active) { _ in bad })
        }
        #expect(!envelope.open(into: content, directory: active) { _ in throw PushCrypto.Failure.unavailable })
        #expect(content.title.isEmpty && content.categoryIdentifier.isEmpty && content.userInfo.isEmpty)
        #expect(envelope.open(into: content, directory: active) { _ in inner() })
        let mail = try #require(AlertPayload(userInfo: content.userInfo))
        #expect(mail.localAccountId == entry.id && mail.code == "482913")
        #expect(!PushEnvelope.isWrapped(content.userInfo))
        #expect(!PushEnvelope.place(mail, in: content, directory: .init(accounts: [off])))
        #expect(PushEnvelope.place(mail, in: content, directory: active))
        #expect(content.title == "482 913" && content.categoryIdentifier == AlertCategory.code)
        #expect(content.threadIdentifier == "\(entry.id)/codes" && content.interruptionLevel == .timeSensitive)
        var readOnly = entry
        readOnly.writable = false
        #expect(PushEnvelope.place(mail, in: content, directory: .init(accounts: [readOnly])))
        #expect(content.categoryIdentifier == AlertCategory.copyOnly)
    }

    @Test func recentFallbackBelongsOnlyToItsRecipient() {
        let now = Date()
        #expect(envelope.isRecent(for: entry.id, delivered: now.addingTimeInterval(-30), now: now))
        #expect(!envelope.isRecent(for: entry.id, delivered: now.addingTimeInterval(-121), now: now))
        #expect(!envelope.isRecent(for: "another", delivered: now, now: now))
    }

    @Test func ordinaryMailUsesTheInnerPreviewAndCurrentPermissions() throws {
        var mail = inner()
        mail["kind"] = "important"
        mail["code"] = nil
        mail["aps"] = ["alert": ["title": "Sender", "subtitle": "Subject", "body": "Hello"], "interruption-level": "passive"]
        let directory = PushDirectory(accounts: [entry])
        let content = UNMutableNotificationContent()
        #expect(envelope.open(into: content, directory: directory) { _ in mail })
        let payload = try #require(AlertPayload(userInfo: content.userInfo))
        #expect(PushEnvelope.place(payload, in: content, directory: directory))
        #expect(content.title == "Sender" && content.subtitle == "Subject" && content.body == "Hello")
        #expect(content.interruptionLevel == .passive && content.sound == nil)
        #expect(content.categoryIdentifier == AlertCategory.mail && payload.code == nil)
        var revoked = entry
        revoked.writable = false
        #expect(PushEnvelope.place(payload, in: content, directory: .init(accounts: [revoked])))
        #expect(content.categoryIdentifier.isEmpty)
    }

    #if os(macOS)
    @Test @MainActor func macReplacesOnlyAnActiveAccountsFallbackWithoutASecondSound() async throws {
        let server = FakeJMAPServer()
        server.with { $0.apnsCapability = true }
        let dir = URL.temporaryDirectory.appending(path: "courier-envelope-\(entry.id)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = AccountRecord(id: entry.id, sessionURL: server.sessionURL, username: "a", name: entry.name)
        let account = try AccountContext(id: entry.id, directory: dir,
                                         client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
        await account.requestSync()
        await account.waitForSync()
        let token = PushToken(deviceToken: Data(repeating: 1, count: 32), bundleId: "org.example.mail", environment: "sandbox", name: "Mac")
        let device = try #require(try await account.registerPush(token, level: .all))
        let app = AppState(preset: (record, account))
        let center = AlertCenter()
        center.app = app
        center.directoryURL = dir.appending(path: "push-accounts.json")
        center.levels[entry.id] = .all
        await center.writeDirectory()
        let directory = PushDirectory.load(from: center.directoryURL)
        let content = UNMutableNotificationContent()
        #expect(envelope.open(into: content, directory: directory) { _ in inner(device: device.id) })
        let fresh = try #require(center.recoveredRequest(content, replacing: nil))
        #expect(fresh.content.sound != nil && fresh.content.categoryIdentifier == AlertCategory.code)
        let replacement = try #require(center.recoveredRequest(content, replacing: "fallback-id"))
        #expect(replacement.identifier == "fallback-id" && replacement.content.sound == nil)
        #expect(AlertPayload(userInfo: replacement.content.userInfo)?.code == "482913")
        center.levels[entry.id] = .off
        #expect(center.recoveredRequest(content, replacing: nil) == nil)
        center.levels[entry.id] = .all
        try await account.registerPush(nil, level: .off)
        #expect(center.recoveredRequest(content, replacing: nil) == nil)
        await account.stop()
    }
    #endif
}
