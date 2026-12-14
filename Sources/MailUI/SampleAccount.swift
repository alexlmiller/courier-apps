import Foundation
import MailCore

extension AppState {
    public static let sampleAccountId = SampleMail.accountID
    /// The account a debug build opens from `--profile`.
    public static let profileAccountId = "synthetic-profile"

    /// Sample mail or a synthetic profile: made-up mail with no server behind it.
    public static func isSample(_ id: String) -> Bool { id == sampleAccountId || id == profileAccountId }
}

#if DEBUG
extension AppState {
    /// A synthetic profile (`courier-bench make-profile` or `make-mockup`) opened as an account:
    /// no Keychain, no registry, and a transport that is always offline, so nothing in it reaches a server.
    public static func profileAccount(_ dir: URL, id: String = profileAccountId, name: String = "Casey") throws -> (AccountRecord, AccountContext) {
        guard FileManager.default.fileExists(atPath: dir.appending(path: "PROFILE").path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: dir.path])
        }
        let url = URL(string: "https://jmap.example.test/.well-known/jmap")!
        let record = AccountRecord(id: id, sessionURL: url, username: "casey@example.test", name: name)
        let context = try AccountContext(id: record.id, directory: dir, client: JMAPClient(sessionURL: url, token: "synthetic", transport: Offline()))
        return (record, context)
    }

    private struct Offline: HTTPTransport {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
    }
}
#endif

extension AppState {
    var sampleDirectory: URL { registry.root.appending(path: Self.sampleAccountId, directoryHint: .isDirectory) }

    /// Only an explicit request selects the sample. On launch a saved login always takes priority.
    func openSampleMail(select: Bool = true) async throws {
        if let open = models.first(where: { $0.id == Self.sampleAccountId }) {
            if select { switchAccount(to: open.id) }
            return
        }
        guard !openingSample, !removing.contains(Self.sampleAccountId) else { throw CocoaError(.fileWriteFileExists) }
        openingSample = true
        defer { openingSample = false }
        let root = registry.root
        let (record, context) = try await Task.detached(priority: .userInitiated) {
            try SampleMail.open(in: root)
        }.value
        let model = AccountModel(record: record, context: context)
        models.append(model)
        if select { switchAccount(to: model.id) }
        model.start()
    }

    func reopenSampleMail() async {
        guard FileManager.default.fileExists(atPath: sampleDirectory.appending(path: "PROFILE").path) else { return }
        do { try await openSampleMail(select: false) } catch { loadError = "Couldn’t open sample mail. \(error.localizedDescription)" }
    }

    func removeSampleMail(_ model: AccountModel?) async {
        do {
            try await model?.context.close()
            try FileManager.default.removeItem(at: sampleDirectory)
        } catch {
            loadError = "Couldn’t remove sample mail. \(error.localizedDescription)"
        }
    }
}
