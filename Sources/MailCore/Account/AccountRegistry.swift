import Foundation
import Security
import Synchronization

/// One local store. Shares point to the login that owns their single Keychain item.
public struct AccountRecord: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var sessionURL: URL
    public var username: String
    public var name: String
    public var loginId: String?
    public var serverAccountId: String?
    public var primaryAccountId: String?
    private var appPassword: Bool?
    public var isShared: Bool { loginId != nil }
    public var usesAppPassword: Bool { appPassword == true }
    public var isMailOnly: Bool { isShared || usesAppPassword }
    /// Set when removal started and its local files are not all deleted yet. Such an account is never
    /// opened; removal is retried instead.
    public var removing: Bool? = nil

    public init(id: String = UUID().uuidString.lowercased(), sessionURL: URL, username: String, name: String,
                loginId: String? = nil, serverAccountId: String? = nil, primaryAccountId: String? = nil,
                usesAppPassword: Bool = false) {
        self.id = id
        self.sessionURL = sessionURL
        self.username = username
        self.name = name
        self.loginId = loginId
        self.serverAccountId = serverAccountId
        self.primaryAccountId = primaryAccountId
        self.appPassword = usesAppPassword ? true : nil
    }
}

extension Credential {
    /// Courier app passwords issued for the protocol hostname have a reserved prefix. Keep
    /// supporting ordinary pasted tokens for a server that offers the full app API.
    public var usesAppPassword: Bool { !isOAuth && accessToken.hasPrefix("courier-") }
}

/// The app-wide list of accounts (design.md "Accounts"). Each login has one Keychain item.
public struct AccountRegistry: Sendable {
    public let root: URL
    let keychainService: String

    private let removePushKey: @Sendable (String) throws -> Void

    public init(root: URL, keychainService: String = CourierBuild.baseID,
                removePushKey: @escaping @Sendable (String) throws -> Void = { _ in }) {
        self.removePushKey = removePushKey
        self.root = root
        self.keychainService = keychainService
    }

    /// The app's data folder. The Mac app isn't sandboxed, so its folder is named for its bundle id: a folder named
    /// `courier` would be the work app's `Courier` on a case-insensitive volume.
    public static var defaultRoot: URL {
        #if os(macOS)
        URL.applicationSupportDirectory.appending(path: CourierBuild.baseID, directoryHint: .isDirectory)
        #else
        URL.applicationSupportDirectory.appending(path: "courier", directoryHint: .isDirectory)
        #endif
    }

    var listURL: URL { root.appending(path: "accounts.json") }

    /// An account id names a folder, so only the app's own form is accepted: a lowercase UUID.
    public static func isValidId(_ id: String) -> Bool {
        UUID(uuidString: id) != nil && id == id.lowercased() && id.count == 36
    }

    public func directory(for id: String) -> URL {
        precondition(Self.isValidId(id), "account id")
        return root.appending(path: "accounts/\(id)", directoryHint: .isDirectory)
    }

    /// The list, or empty if it can't be read. Only for showing: a change goes through `update`.
    public func load() -> [AccountRecord] {
        (try? list()) ?? []
    }

    /// The list. No file is an empty list; a file that can't be read or decoded throws, so it is never taken for
    /// an empty one and written over. An entry whose id is not the app's own form is ignored, so it can never
    /// name a folder.
    public func list() throws -> [AccountRecord] {
        guard FileManager.default.fileExists(atPath: listURL.path) else { return [] }
        let data = try Data(contentsOf: listURL)
        return try JSONDecoder.jmap.decode([AccountRecord].self, from: data).filter { Self.isValidId($0.id) }
    }

    /// Serializes every read-modify-write of a list in this process.
    private static let writes = Mutex(())

    /// Reads, changes and writes the list as one step.
    @discardableResult
    func update<T>(_ change: (inout [AccountRecord]) throws -> T) throws -> T {
        try Self.writes.withLock { _ in
            var l = try list()
            let before = l
            let out = try change(&l)
            if l != before { try save(l) }
            return out
        }
    }

    /// Marks the account for removal, so it is never opened again and the next launch finishes removing it.
    public func markRemoving(_ id: String) throws {
        try update { l in for i in l.indices where l[i].id == id || l[i].loginId == id { l[i].removing = true } }
    }

    /// Apply only a verified, complete Session for this login. A failure to fetch one leaves
    /// membership untouched. A revoked mailbox is never opened again, even after an interrupted purge.
    public func reconcileShares(loginId: String, session: JMAPSession) throws -> (active: [AccountRecord], retired: [AccountRecord]) {
        try update { list in
            guard let i = list.firstIndex(where: { $0.id == loginId && !$0.isShared && $0.removing != true }),
                  !session.isShared, let primary = session.mailAccountId, !primary.isEmpty, session.selectedAccount != nil,
                  list[i].serverAccountId.map({ $0 == primary }) ?? true,
                  list[i].username.lowercased() == session.username.lowercased() else {
                throw OAuth.Failure.otherAccount(session.username)
            }
            list[i].serverAccountId = primary
            let login = list[i]
            var shares = session.sharedMailboxes
            var active: [AccountRecord] = []
            var retired: [AccountRecord] = []
            for j in list.indices where list[j].loginId == loginId && list[j].removing != true {
                guard let id = list[j].serverAccountId, list[j].primaryAccountId == primary,
                      list[j].sessionURL == login.sessionURL, list[j].username == login.username,
                      let account = shares.removeValue(forKey: id) else {
                    list[j].removing = true
                    retired.append(list[j])
                    continue
                }
                list[j].name = account.name
                active.append(list[j])
            }
            for (id, account) in shares.sorted(by: { $0.key < $1.key }) {
                let share = AccountRecord(sessionURL: login.sessionURL, username: login.username, name: account.name,
                                          loginId: loginId, serverAccountId: id, primaryAccountId: primary,
                                          usesAppPassword: login.usesAppPassword)
                list.append(share)
                active.append(share)
            }
            return (active, retired)
        }
    }

    /// Writes the list owner-only: the folder 0700, the file 0600.
    public func save(_ list: [AccountRecord]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes(AccountContext.protection.merging([.posixPermissions: 0o700]) { $1 }, ofItemAtPath: root.path)
        try JSONEncoder.jmap.encode(list).write(to: listURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: listURL.path)
    }

    /// Checks the server, stores the token and adds the account.
    public func add(sessionURL: URL, token: String, transport: HTTPTransport? = nil) async throws -> AccountRecord {
        try await add(sessionURL: sessionURL, credential: Credential(accessToken: token), transport: transport)
    }

    /// Checks the server with a pasted token or this device's OAuth grant, stores it and adds the account. Without
    /// a transport it uses its own for the check and ends it after.
    public func add(sessionURL: URL, credential: Credential, transport given: HTTPTransport? = nil) async throws -> AccountRecord {
        let transport = given ?? URLSessionTransport()
        defer { if given == nil { (transport as? URLSessionTransport)?.invalidate() } }
        let client = JMAPClient(sessionURL: sessionURL, credentials: Credentials(credential, transport: transport), transport: transport)
        let session = try await client.fetchSession()
        guard let accountId = session.mailAccountId else { throw JMAPError.badResponse("no mail account") }
        // The same user on the same server is the account already listed, signed out after a restore onto a new
        // device or signed in again: the grant goes to its id, so its local mail and unsent work stay with it.
        let appPassword = credential.usesAppPassword
        let credential = await client.credentials.current.encoded
        let service = keychainService
        var created: String?
        do {
            return try update { l in
                if let known = l.first(where: { r in
                    !r.isShared && r.removing != true && Self.sameServer(r.sessionURL, sessionURL) && r.username.lowercased() == session.username.lowercased()
                }) {
                    guard known.serverAccountId.map({ $0 == accountId }) ?? true, known.usesAppPassword == appPassword else {
                        throw OAuth.Failure.otherAccount(session.username)
                    }
                    try Keychain.set(credential, service: service, account: known.id)
                    return known
                }
                let record = AccountRecord(sessionURL: sessionURL, username: session.username,
                                           name: session.accounts[accountId]?.name ?? session.username,
                                           serverAccountId: accountId, usesAppPassword: appPassword)
                created = record.id
                try Keychain.set(credential, service: service, account: record.id)
                l.append(record)
                return record
            }
        } catch {
            // A new account whose entry didn't reach the list leaves no Keychain item nothing could remove.
            if let created, (try? list().contains { $0.id == created }) != true {
                try? Keychain.delete(service: service, account: created)
            }
            throw error
        }
    }

    /// Two session URLs for one server: the same URL, or the same scheme, host and port (one may be the
    /// `/.well-known/jmap` address, the other where it leads).
    public static func sameServer(_ a: URL, _ b: URL) -> Bool {
        if a == b { return true }
        guard let ha = a.host()?.lowercased(), let hb = b.host()?.lowercased() else { return false }
        return ha == hb && a.scheme?.lowercased() == b.scheme?.lowercased() && Endpoints.port(a) == Endpoints.port(b)
    }

    /// Removes the account: stops its context, deletes its files, then its token and its entry. The
    /// entry stays, marked `removing`, until the files are gone, so a failed deletion is reported and
    /// retried instead of leaving private mail behind silently. Other accounts are untouched.
    public func remove(_ id: String, context: AccountContext?) async throws {
        try markRemoving(id)
        if let context { try await context.close() }
        let dir = directory(for: id)
        if FileManager.default.fileExists(atPath: dir.path) {
            do { try FileManager.default.removeItem(at: dir) } catch { throw RemovalError.filesRemain(dir.path, String(describing: error)) }
        }
        if try !list().contains(where: { $0.id == id && $0.isShared }) {
            try Keychain.delete(service: keychainService, account: id)
        }
        try removePushKey(id)
        try update { $0.removeAll { $0.id == id } }
    }

    /// Retries removals cut off by a failure or a quit, removing this device's push registration and revoking its
    /// grant first while its token is still stored. Returns the ids still not removed.
    public func finishRemovals(transport given: HTTPTransport? = nil) async -> [String] {
        var left: [String] = []
        for r in load() where r.removing == true {
            if r.isShared {
                do { try await remove(r.id, context: nil) } catch { left.append(r.id) }
                continue
            }
            // Each removal gets its own transport: closing an account's context ends the one it was given.
            let transport = given ?? URLSessionTransport()
            defer { if given == nil { (transport as? URLSessionTransport)?.invalidate() } }
            // A grant the Keychain can't read now is revoked at a later launch rather than left at the server.
            let read: String?
            do { read = try Keychain.read(service: keychainService, account: r.id, migrateLegacy: false) } catch { left.append(r.id); continue }
            // This device's push registration goes first, while the token still works: a pasted token has no grant
            // to revoke, so its server would otherwise go on pushing. One the server can't be told of now waits.
            if read != nil, FileManager.default.fileExists(atPath: directory(for: r.id).path),
               let context = try? makeContext(r, transport: transport) {
                let off: Bool
                do {
                    _ = try await context.registerPush(nil, level: .off)
                    off = true
                } catch PushDeviceError.unsupported {
                    off = true
                } catch JMAPError.unauthorized {
                    // A token the server refuses has nothing left to remove with.
                    off = true
                } catch {
                    // Nothing was ever registered, nor tried: a create whose answer was lost counts as made.
                    off = (try? context.pushRegistration()) == .some(nil)
                        && (try? context.mail.read { try $0.meta(MetaKey.pushAttempt) }) == .some(nil)
                }
                // Revoked with the context's own credentials, which a refresh above may have replaced, before it
                // closes and ends its transport.
                if off { await context.signOutThisDevice() }
                try? await context.close()
                if !off { left.append(r.id); continue }
            } else if let stored = read {
                await JMAPClient(sessionURL: r.sessionURL, credentials: Credentials(Credential.decode(stored), transport: transport),
                                 transport: transport).signOutThisDevice()
            }
            do { try await remove(r.id, context: nil) } catch { left.append(r.id) }
        }
        return left
    }

    public func token(for id: String) -> String? {
        guard (try? list().contains { $0.id == id && $0.removing != true }) == true else { return nil }
        return Keychain.get(service: keychainService, account: id)
    }

    /// The account's context. With no grant on this device (a restored backup: the Keychain item is device-only),
    /// it opens signed out, with its local mail and unsent work.
    public func makeContext(_ record: AccountRecord, login: AccountContext? = nil,
                            transport: HTTPTransport = URLSessionTransport()) throws -> AccountContext {
        if let loginId = record.loginId {
            guard let login, login.id == loginId, !login.isShared, record.removing != true,
                  login.client.sessionURL == record.sessionURL, let primary = record.primaryAccountId,
                  login.client.pinnedAccountId == primary, let id = record.serverAccountId, id != primary,
                  record.id != login.id, record.usesAppPassword == login.usesAppPassword else {
                throw JMAPError.badResponse("the shared mailbox requires its original sign-in")
            }
            let client = JMAPClient(login: login.client, sharedAccountId: id, transport: transport)
            return try AccountContext(id: record.id, directory: directory(for: record.id), client: client)
        }
        let stored = try Keychain.read(service: keychainService, account: record.id, migrateLegacy: record.removing != true)
        let service = keychainService, id = record.id
        var credential = stored.map(Credential.decode) ?? Credential(accessToken: "")
        // The token endpoint was checked at sign-in; check it again, since the refresh token goes there.
        if let e = credential.tokenEndpoint, (try? Endpoints.check(e.absoluteString, session: record.sessionURL)) == nil {
            credential.tokenEndpoint = nil
        }
        // A refreshed pair replaces the stored one before it is used: the old refresh token stops working.
        let credentials = Credentials(credential, transport: transport) { next in
            try Keychain.set(next.encoded, service: service, account: id)
        }
        let client = JMAPClient(sessionURL: record.sessionURL, credentials: credentials, transport: transport,
                                username: record.username, mailOnly: record.usesAppPassword)
        if let accountId = record.serverAccountId { client.pin(accountId: accountId) }
        return try AccountContext(id: record.id, directory: directory(for: record.id), client: client, signedOut: stored == nil)
    }
}

public enum RemovalError: Error, Sendable {
    /// The account's folder could not be deleted. Its entry stays marked for removal.
    case filesRemain(String, String)
}

enum Keychain {
    // Local ad-hoc builds and SwiftPM tests have no application identifier.
    private static let protected: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) is String
        #else
        return true
        #endif
    }()

    static func query(service: String, account: String, protected: Bool) -> [String: Any] {
        var match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        match[kSecUseDataProtectionKeychain as String] = protected
        #endif
        return match
    }

    /// Update in place so a failed write never removes a usable grant.
    static func set(_ value: String, service: String, account: String) throws {
        var match = query(service: service, account: account, protected: protected)
        let data = Data(value.utf8)
        let updated = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw KeychainError.status(updated) }
        match[kSecValueData as String] = data
        match[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        match[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(match as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    static func get(service: String, account: String) -> String? { try? read(service: service, account: account) }

    private static func lookup(_ match: [String: Any]) throws -> String? {
        var query = match
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError.status(status) }
        guard let value = String(data: data, encoding: .utf8) else { throw KeychainError.status(errSecDecode) }
        return value
    }

    /// Migrate only a missing item. A locked keychain or a failed write leaves the original intact.
    static func read(service: String, account: String, migrateLegacy: Bool = true) throws -> String? {
        let match = query(service: service, account: account, protected: protected)
        if let value = try lookup(match) { return value }
        #if os(macOS)
        if protected {
            let legacy = query(service: service, account: account, protected: false)
            guard let value = try lookup(legacy) else { return nil }
            // A pending removal may still need the grant for server sign-out. Never re-import it.
            guard migrateLegacy else { return value }
            // Add only. A concurrent token refresh must win over this older credential.
            var copy = match
            copy[kSecValueData as String] = Data(value.utf8)
            copy[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            copy[kSecAttrSynchronizable as String] = false
            let status = SecItemAdd(copy as CFDictionary, nil)
            guard status == errSecSuccess || status == errSecDuplicateItem else { throw KeychainError.status(status) }
            guard let saved = try lookup(match) else { throw KeychainError.status(errSecItemNotFound) }
            try remove(legacy)
            return saved
        }
        #endif
        return nil
    }

    private static func remove(_ match: [String: Any]) throws {
        let status = SecItemDelete(match as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }

    static func delete(service: String, account: String) throws {
        try deleteCopies(protected: protected) { selected in
            try remove(query(service: service, account: account, protected: selected))
        }
    }

    /// A failure in either store keeps the account marked for removal, without skipping the other store.
    static func deleteCopies(protected: Bool, erase: (Bool) throws -> Void) throws {
        var failure: Error?
        do { try erase(protected) } catch { failure = error }
        #if os(macOS)
        if protected {
            do { try erase(false) } catch { if failure == nil { failure = error } }
        }
        #endif
        if let failure { throw failure }
    }
}

public enum KeychainError: Error, Equatable {
    case status(OSStatus)
}
