import Foundation
import GRDB
import Testing
@testable import MailCore
@testable import MailUI

/// Attachments (design.md "Reading"): listed with the body, downloaded on open from the session's origin,
/// kept 30 days from the last open.
@Suite struct AttachmentTests {
    let server = FakeJMAPServer()
    let dir = URL.temporaryDirectory.appending(path: "courier-att-\(UUID().uuidString)")
    let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    let pdf = Data("%PDF-1.4 synthetic".utf8)

    func context() throws -> AccountContext {
        try AccountContext(id: "test", directory: dir,
                           client: JMAPClient(sessionURL: server.sessionURL, token: "t", transport: server))
    }

    func sync(_ ctx: AccountContext) async {
        await ctx.requestSync()
        await ctx.waitForSync()
    }

    func delivered(_ attachments: [FakeJMAPServer.FakeAttachment], body: String = "Hello") async throws -> (AccountContext, String) {
        let id = server.deliver(subject: "files", at: t0, body: body, attachments: attachments)
        let ctx = try context()
        await sync(ctx)
        try await ctx.fetchBody(id)
        return (ctx, id)
    }

    @Test func theBodyListsEveryFileAsAChip() async throws {
        let (ctx, id) = try await delivered([
            .init(name: "Report.pdf", type: "application/pdf", data: pdf),
            .init(name: "logo.png", type: "image/png", data: Data([1, 2, 3]), cid: "<logo@x>", disposition: "inline"),
            .init(name: "unused.png", type: "image/png", data: Data([4]), cid: "<other@x>", disposition: "inline"),
        ], body: "<p>Hi <img src=\"cid:logo@x\"></p>")
        let body = try #require(try ctx.mail.read { try $0.body(id) })
        #expect(body.isCurrent)
        #expect(body.attachments.count == 3)
        // The reader does not draw `cid:` parts yet, so an inline image is a chip too.
        #expect(body.decode().attachments.map(\.name) == ["Report.pdf", "logo.png", "unused.png"])
        #expect(body.decode().attachments.first?.size == pdf.count)
        #expect(try ctx.mail.read { try $0.storedBodies(inThread: "t1") }["e1"]?.attachments.count == 3)
    }

    @Test func aBodyFetchedBeforeAttachmentsIsFetchedAgain() async throws {
        let (ctx, id) = try await delivered([.init(name: "a.txt", type: "text/plain", data: Data("x".utf8))])
        try ctx.mail.write { try $0.execute(sql: "UPDATE body SET parts = 0 WHERE email_id = ?", arguments: [id]) }
        #expect(try ctx.mail.read { try $0.body(id) }?.isCurrent == false)
        try await ctx.fetchBody(id)
        #expect(try ctx.mail.read { try $0.body(id) }?.isCurrent == true)
    }

    @Test func openingDownloadsOnceKeepsTheFilePrivateAndQuarantined() async throws {
        let (ctx, id) = try await delivered([.init(name: "Report 1/2.pdf", type: "application/pdf", data: pdf)])
        let a = try #require(try ctx.mail.read { try $0.attachments(id) }.first)
        #expect(a.name == "Report 1-2.pdf")
        let url = try await ctx.open(a)
        #expect(try Data(contentsOf: url) == pdf)
        #expect(url.lastPathComponent == "Report 1-2.pdf")
        #expect(url.path.hasPrefix(ctx.files.path))
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(Quarantine.isMarked(url))
        #expect(server.with { $0.downloads } == ["/d/acct/att-\(id)-0/Report%201-2.pdf"])

        let again = try await ctx.open(try #require(try ctx.mail.read { try $0.attachments(id) }.first))
        #expect(again == url)
        #expect(server.with { $0.downloads.count } == 1)
    }

    @Test func aDownloadFinishingAfterTheAccountIsRemovedLeavesNoFiles() async throws {
        let (ctx, id) = try await delivered([.init(name: "late.pdf", type: "application/pdf", data: pdf)])
        let a = try #require(try ctx.mail.read { try $0.attachments(id) }.first)
        server.with { $0.holdDownloads = true }
        let opening = Task { try await ctx.open(a) }
        await server.downloadGate.arrived()
        try await ctx.close()
        try FileManager.default.removeItem(at: dir)
        server.downloadGate.open()
        await #expect(throws: (any Error).self) { try await opening.value }
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func fileNamesStayWithinAPathComponentAndKeepTheirExtension() {
        let long = String(repeating: "é", count: 300) + ".pdf"
        let name = Database.displayName(long, type: "application/pdf", index: 0)
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".pdf"))
        #expect(Database.displayName(" \u{3000}\t ", type: "text/plain", index: 2) == "attachment-3")
        for risky in ["page.html", "logo.svg", "a.webarchive", "macro.docm"] {
            #expect(Attachment(emailId: "e", index: 0, blobId: "b", name: risky, type: "x", size: 1, inline: false).isExecutable, "\(risky)")
        }
    }

    @Test func openingUsesTheStoredNameNotTheCallers() async throws {
        let (ctx, id) = try await delivered([.init(name: "safe.pdf", type: "application/pdf", data: pdf)])
        var a = try #require(try ctx.mail.read { try $0.attachments(id) }.first)
        a.name = "../../escape.sh"
        let url = try await ctx.open(a)
        #expect(url.lastPathComponent == "safe.pdf")
        #expect(url.path.hasPrefix(ctx.files.path))
    }

    @Test func filesArePurgedAgainADayLaterWithoutARelaunch() async throws {
        let (ctx, id) = try await delivered([.init(name: "old.pdf", type: "application/pdf", data: pdf)])
        let url = try await ctx.open(try #require(try ctx.mail.read { try $0.attachments(id) }.first))
        let now = Date()
        await ctx.purgeFilesIfDue(now: now)
        #expect(FileManager.default.fileExists(atPath: url.path))
        await ctx.purgeFilesIfDue(now: now.addingTimeInterval(31 * 86_400))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test @MainActor func everyWayToGetAFileAsksFirstOnAMeteredNetworkAndDownloadsOnce() async throws {
        let (ctx, id) = try await delivered([.init(name: "big.pdf", type: "application/pdf", data: pdf)])
        var a = try #require(try ctx.mail.read { try $0.attachments(id) }.first)
        a.size = AttachmentPolicy.askAbove + 1
        let model = AccountModel(record: AccountRecord(id: "test", sessionURL: server.sessionURL, username: "u", name: "n"), context: ctx)
        AttachmentPolicy.metered = true
        defer { AttachmentPolicy.metered = false }
        var got: [URL] = []
        model.download(a) { got.append($0) }
        #expect(model.confirmDownload?.attachment == a)
        #expect(server.with { $0.downloads.isEmpty })
        let pending = try #require(model.confirmDownload)
        model.confirm(pending)
        model.download(a, confirmed: true) { got.append($0) } // a second request while the first runs is dropped
        while model.opening.contains(a.id) { await Task.yield() }
        #expect(got.count == 1)
        #expect(server.with { $0.downloads.count } == 1)
    }

    @Test func aDownloadURLOffTheSessionsOriginIsRefused() async throws {
        server.with { $0.downloadUrlOverride = "https://evil.example.test/d/{accountId}/{blobId}/{name}" }
        let (ctx, id) = try await delivered([.init(name: "a.pdf", type: "application/pdf", data: pdf)])
        let a = try #require(try ctx.mail.read { try $0.attachments(id) }.first)
        await #expect(throws: JMAPError.self) { try await ctx.open(a) }
        #expect(server.with { $0.downloads }.isEmpty)
    }

    @Test func filesGoThirtyDaysAfterTheirLastOpenAndOrphansGoAtOnce() async throws {
        let (ctx, id) = try await delivered([.init(name: "a.pdf", type: "application/pdf", data: pdf),
                                             .init(name: "b.pdf", type: "application/pdf", data: pdf)])
        let list = try ctx.mail.read { try $0.attachments(id) }
        let old = try await ctx.open(list[0])
        let recent = try await ctx.open(list[1])
        let orphan = ctx.files.appending(path: "orphan", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        let now = Date()
        try ctx.mail.write { try $0.execute(sql: "UPDATE attachment SET opened_at = ? WHERE idx = 0",
                                            arguments: [now.timeIntervalSince1970 - 31 * 86_400]) }
        try await ctx.purgeFiles(now: now)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(try ctx.mail.read { try $0.attachments(id) }.map(\.isLocal) == [false, true])
    }

    @Test func refetchingTheBodyKeepsDownloadedFiles() async throws {
        let (ctx, id) = try await delivered([.init(name: "a.pdf", type: "application/pdf", data: pdf)])
        _ = try await ctx.open(try #require(try ctx.mail.read { try $0.attachments(id) }.first))
        try ctx.mail.write { try $0.execute(sql: "UPDATE body SET parts = 0 WHERE email_id = ?", arguments: [id]) }
        try await ctx.fetchBody(id)
        #expect(try ctx.mail.read { try $0.attachments(id) }.first?.isLocal == true)
    }

    /// Review round 6: trimming spaces and dots in turn, and cutting by whole characters, could leave ".", "..",
    /// a hidden name or a bare ".pdf".
    @Test func cutOrTrimmedNamesAreNeverHiddenOrEmpty() {
        let accented = "a" + String(repeating: "\u{301}", count: 140) + ".pdf"
        let cut = Database.displayName(accented, type: "application/pdf", index: 0)
        #expect(cut.utf8.count <= 255 && cut.hasSuffix(".pdf") && !cut.hasPrefix("."), "\(cut)")
        let bare = "x" + String(repeating: "\u{301}", count: 300)
        let noExt = Database.displayName(bare, type: "x", index: 1)
        #expect(!noExt.isEmpty && noExt.utf8.count <= 255 && noExt.unicodeScalars.first == "x")
        for raw in [". .", " . . ", "..", ". .hidden", "name . ", "\u{3000}.\u{3000}"] {
            let n = Database.displayName(raw, type: "x", index: 4)
            #expect(!n.hasPrefix(".") && !n.hasSuffix(".") && !n.hasPrefix(" ") && !n.isEmpty, "\(raw) -> \(n)")
        }
        #expect(Database.displayName(". .hidden", type: "x", index: 0) == "hidden")
        #expect(Database.displayName("..", type: "x", index: 4) == "attachment-5")
        // A long cut ending in spaces or dots before the extension drops them.
        #expect(Database.displayName(String(repeating: "b", count: 248) + " . . " + String(repeating: "c", count: 20) + ".pdf", type: "x", index: 0)
                .contains(" . .") == false)
        // A numbered copy stays within the limit too.
        let long = String(repeating: "é", count: 125) + ".pdf"
        #expect(long.utf8.count == 254)
        let second = FileNames.numbered(long, 2)
        #expect(second.utf8.count <= 255 && second.hasSuffix(" 2.pdf"))
        #expect(FileNames.numbered("report", 3) == "report 3")
    }

    @Test func fileNamesCannotHideTheirKindOrLeaveTheFolder() {
        #expect(Database.displayName("invoice\u{202E}fdp.exe", type: "x", index: 0) == "invoicefdp.exe")
        #expect(Database.displayName("../../etc/passwd", type: "x", index: 0) == "-..-etc-passwd")
        #expect(Database.displayName("  ", type: "x", index: 2) == "attachment-3")
        #expect(Database.displayName(".hidden", type: "x", index: 0) == "hidden")
        let app = Attachment(emailId: "e", index: 0, blobId: "b", name: "Setup.PKG", type: "application/octet-stream", size: 1, inline: false)
        #expect(app.isExecutable)
    }

    @Test func templateValuesArePercentEncoded() {
        let url = JMAPClient.expand("https://h/d/{accountId}/{blobId}/{name}?type={type}",
                                    ["accountId": "a", "blobId": "b/1", "name": "x y?.pdf", "type": "application/pdf"])
        #expect(url == "https://h/d/a/b%2F1/x%20y%3F.pdf?type=application%2Fpdf")
    }
}
