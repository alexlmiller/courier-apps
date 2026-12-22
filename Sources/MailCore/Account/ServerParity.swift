import Foundation
import GRDB

// MARK: - Personal Thread Notes (`https://alexmiller.net/jmap/thread-notes`)

/// A private note attached to a thread (`courier-server/src/jmap/notes.ts`).
public struct ThreadNoteDTO: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var threadId: String
    public var anchorEmailIds: [String]
    public var body: String
    public var created: Date?
    public var updated: Date?

    public init(id: String, threadId: String, anchorEmailIds: [String] = [], body: String,
                created: Date? = nil, updated: Date? = nil) {
        self.id = id
        self.threadId = threadId
        self.anchorEmailIds = anchorEmailIds
        self.body = body
        self.created = created
        self.updated = updated
    }

    private enum CodingKeys: String, CodingKey {
        case id, threadId, anchorEmailIds, body, created, updated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        threadId = try c.decode(String.self, forKey: .threadId)
        anchorEmailIds = try c.decodeIfPresent([String].self, forKey: .anchorEmailIds) ?? []
        body = try c.decode(String.self, forKey: .body)
        created = try c.decodeIfPresent(Date.self, forKey: .created)
        updated = try c.decodeIfPresent(Date.self, forKey: .updated)
    }
}

// MARK: - Vacation Response (RFC 8621 section 8)

/// The account's out-of-office auto-reply (`urn:ietf:params:jmap:vacationresponse`).
public struct VacationResponseDTO: Sendable, Codable, Hashable {
    public static let singletonId = "singleton"

    public var id: String
    public var isEnabled: Bool
    public var fromDate: Date?
    public var toDate: Date?
    public var subject: String?
    public var textBody: String?
    public var htmlBody: String?

    public init(id: String = VacationResponseDTO.singletonId, isEnabled: Bool, fromDate: Date? = nil,
                toDate: Date? = nil, subject: String? = nil, textBody: String? = nil, htmlBody: String? = nil) {
        self.id = id
        self.isEnabled = isEnabled
        self.fromDate = fromDate
        self.toDate = toDate
        self.subject = subject
        self.textBody = textBody
        self.htmlBody = htmlBody
    }
}

// MARK: - Spam Rules & Hybrid Spam (`https://alexmiller.net/jmap/spam`)

public enum SpamVerdict: String, Sendable, Codable, Hashable, CaseIterable {
    case junk
    case notjunk
}

public enum SpamRuleSource: String, Sendable, Codable, Hashable, CaseIterable {
    case manual
    case learned
}

/// A per-sender or per-domain spam verdict rule (`courier-server/src/jmap/spam.ts`).
public struct SpamRuleDTO: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var sender: String
    public var verdict: SpamVerdict
    public var source: SpamRuleSource

    public init(id: String, sender: String, verdict: SpamVerdict, source: SpamRuleSource = .manual) {
        self.id = id
        self.sender = sender
        self.verdict = verdict
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case id, sender, verdict, source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        sender = try c.decode(String.self, forKey: .sender)
        verdict = try c.decode(SpamVerdict.self, forKey: .verdict)
        source = try c.decodeIfPresent(SpamRuleSource.self, forKey: .source) ?? .manual
    }
}

// MARK: - VIP / Sender Alert Overrides (`alerts.senderOverrides`)

public enum SenderAlertMode: String, Sendable, Codable, Hashable, CaseIterable {
    /// Always alert for messages from this address or `@domain` (VIP).
    case alert
    /// Suppress alerts for messages from this address or `@domain`.
    case quiet
}

// MARK: - AccountContext APIs

extension ServerSettings {
    public static let hybridSpamKey = "server.hybridSpam"
    public static let senderOverridesKey = "alerts.senderOverrides"
}

extension AccountContext {

    // MARK: Email Signatures

    /// The text and HTML signatures for an identity, reflecting any local override when the server refuses `Identity/set`.
    public nonisolated func signature(for identityId: String) -> (text: String, html: String) {
        (try? mail.read { try $0.signature(for: identityId) }) ?? ("", "")
    }

    /// Updates an identity's text and HTML signatures via `Identity/set`, updating the local cache immediately on
    /// success and falling back to a local `meta` override if the server rejects `Identity/set`.
    public func updateSignature(identityId: String, text: String, html: String) async throws {
        func applyLocalFallback() throws {
            try mail.write { db in
                try db.setLocalSignatureOverride(for: identityId, text: text, html: html)
                try db.execute(
                    sql: "UPDATE identity SET text_signature = ?, html_signature = ? WHERE id = ?",
                    arguments: [text, html, identityId])
            }
            emit(.identitiesChanged)
        }

        if isSample {
            try applyLocalFallback()
            return
        }

        let session = try await client.sessionIfNeeded()
        guard session.mailAccountHas(Capability.submission) else {
            try applyLocalFallback()
            return
        }

        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let set = b.add("Identity/set", [
            "accountId": acct,
            "update": [identityId: [
                "textSignature": .string(text),
                "htmlSignature": .string(html),
            ]],
        ])
        do {
            let result = try await client.call(b).result(set, as: SetDTO.self)
            if result.notUpdated?[identityId] != nil || result.updated?[identityId] == nil {
                try applyLocalFallback()
                return
            }
            try mail.write { db in
                try db.setLocalSignatureOverride(for: identityId, text: nil, html: nil)
                try db.execute(
                    sql: "UPDATE identity SET text_signature = ?, html_signature = ? WHERE id = ?",
                    arguments: [text, html, identityId])
            }
            emit(.identitiesChanged)
        } catch let error as JMAPError where error.isMethod {
            try applyLocalFallback()
        }
    }

    // MARK: Personal Thread Notes

    public func supportsThreadNotes() async -> Bool {
        guard !isSample else { return false }
        return (try? await client.sessionIfNeeded().mailAccountHas(Capability.threadNotes)) ?? false
    }

    /// Lists personal notes attached to `threadId`, most recently updated first.
    public func threadNotes(threadId: String) async throws -> [ThreadNoteDTO] {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.threadNotes) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let q = b.add("ThreadNote/query", [
            "accountId": acct,
            "filter": ["threadId": .string(threadId)],
            "sort": [["property": "updated", "isAscending": false]],
        ])
        let g = b.add("ThreadNote/get", [
            "accountId": acct,
            "#ids": q.ref("/ids"),
        ])
        let response = try await client.call(b)
        let ids = try response.result(q, as: QueryDTO.self).ids
        let list = try response.result(g, as: GetDTO<ThreadNoteDTO>.self).list
        let byId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byId[$0] }
    }

    /// Creates a personal note on `threadId`.
    public func createThreadNote(threadId: String, body: String) async throws -> ThreadNoteDTO {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.threadNotes) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let set = b.add("ThreadNote/set", [
            "accountId": acct,
            "create": ["n": ["threadId": .string(threadId), "body": .string(body)]],
        ])
        let result = try await client.call(b).result(set, as: SetDTO.self)
        if let err = result.notCreated?["n"] {
            throw ServerSettingsError.refused(type: err.type, description: err.description)
        }
        guard let created = result.created?["n"], let id = created["id"]?.string else {
            throw JMAPError.badResponse("ThreadNote/set did not return an id")
        }
        return ThreadNoteDTO(
            id: id,
            threadId: threadId,
            anchorEmailIds: created["anchorEmailIds"]?.array?.compactMap(\.string) ?? [],
            body: body,
            created: created["created"]?.string.flatMap(JMAPDate.parse),
            updated: created["updated"]?.string.flatMap(JMAPDate.parse)
        )
    }

    /// Updates a personal note's text. Returns the server's `updated` timestamp if reported.
    @discardableResult
    public func updateThreadNote(id: String, body: String) async throws -> Date? {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.threadNotes) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let set = b.add("ThreadNote/set", [
            "accountId": acct,
            "update": [id: ["body": .string(body)]],
        ])
        let result = try await client.call(b).result(set, as: SetDTO.self)
        if let err = result.notUpdated?[id] {
            throw ServerSettingsError.refused(type: err.type, description: err.description)
        }
        return result.updated?[id]??["updated"]?.string.flatMap(JMAPDate.parse)
    }

    /// Deletes a personal note by id.
    public func deleteThreadNote(id: String) async throws {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.threadNotes) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let set = b.add("ThreadNote/set", [
            "accountId": acct,
            "destroy": [.string(id)],
        ])
        let result = try await client.call(b).result(set, as: SetDTO.self)
        if let err = result.notDestroyed?[id], err.type != "notFound" {
            throw ServerSettingsError.refused(type: err.type, description: err.description)
        }
    }

    // MARK: Vacation Response (RFC 8621 section 8)

    public func supportsVacationResponse() async -> Bool {
        guard !isSample else { return false }
        return (try? await client.sessionIfNeeded().mailAccountHas(Capability.vacationResponse)) ?? false
    }

    /// Reads the account's `VacationResponse` singleton.
    public func vacationResponse() async throws -> VacationResponseDTO {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.vacationResponse) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let g = b.add("VacationResponse/get", [
            "accountId": acct,
            "ids": [.string(VacationResponseDTO.singletonId)],
        ])
        let list = try await client.call(b).result(g, as: GetDTO<VacationResponseDTO>.self).list
        return list.first ?? VacationResponseDTO(isEnabled: false)
    }

    /// Updates the account's `VacationResponse` singleton.
    @discardableResult
    public func setVacationResponse(_ response: VacationResponseDTO) async throws -> VacationResponseDTO {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.vacationResponse) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        let patch: [String: JSONValue] = [
            "isEnabled": .bool(response.isEnabled),
            "fromDate": response.fromDate.map { .string(JMAPDate.format($0)) } ?? .null,
            "toDate": response.toDate.map { .string(JMAPDate.format($0)) } ?? .null,
            "subject": response.subject.map(JSONValue.string) ?? .null,
            "textBody": response.textBody.map(JSONValue.string) ?? .null,
            "htmlBody": response.htmlBody.map(JSONValue.string) ?? .null,
        ]
        var b = RequestBuilder()
        let set = b.add("VacationResponse/set", [
            "accountId": acct,
            "update": [VacationResponseDTO.singletonId: .object(patch)],
        ])
        let result = try await client.call(b).result(set, as: SetDTO.self)
        if let err = result.notUpdated?[VacationResponseDTO.singletonId] {
            throw ServerSettingsError.refused(type: err.type, description: err.description)
        }
        return response
    }

    // MARK: Spam Rules & Hybrid Spam

    public func supportsSpamRules() async -> Bool {
        guard !isSample else { return false }
        return (try? await client.sessionIfNeeded().mailAccountHas(Capability.spam)) ?? false
    }

    /// Lists all `SpamRule` objects on the server.
    public func spamRules() async throws -> [SpamRuleDTO] {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.spam) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let g = b.add("SpamRule/get", ["accountId": acct, "ids": .null])
        return try await client.call(b).result(g, as: GetDTO<SpamRuleDTO>.self).list
    }

    /// Creates or updates a spam rule for an exact email address or `@domain`.
    @discardableResult
    public func setSpamRule(sender: String, verdict: SpamVerdict, source: SpamRuleSource = .manual) async throws -> SpamRuleDTO {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.spam) else {
            throw ServerSettingsError.unsupported
        }
        let normalized = sender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let create = b.add("SpamRule/set", [
            "accountId": acct,
            "create": ["r": [
                "sender": .string(normalized),
                "verdict": .string(verdict.rawValue),
                "source": .string(source.rawValue),
            ]],
        ])
        let result = try await client.call(b).result(create, as: SetDTO.self)
        if let created = result.created?["r"], let id = created["id"]?.string {
            return SpamRuleDTO(id: id, sender: normalized, verdict: verdict, source: source)
        }
        if let err = result.notCreated?["r"] {
            if err.type == "alreadyExists" {
                var qb = RequestBuilder()
                let q = qb.add("SpamRule/query", [
                    "accountId": acct,
                    "filter": ["sender": .string(normalized)],
                ])
                if let existingId = try await client.call(qb).result(q, as: QueryDTO.self).ids.first {
                    var ub = RequestBuilder()
                    let u = ub.add("SpamRule/set", [
                        "accountId": acct,
                        "update": [existingId: [
                            "verdict": .string(verdict.rawValue),
                            "source": .string(source.rawValue),
                        ]],
                    ])
                    let updated = try await client.call(ub).result(u, as: SetDTO.self)
                    if let uErr = updated.notUpdated?[existingId] {
                        throw ServerSettingsError.refused(type: uErr.type, description: uErr.description)
                    }
                    return SpamRuleDTO(id: existingId, sender: normalized, verdict: verdict, source: source)
                }
            }
            throw ServerSettingsError.refused(type: err.type, description: err.description)
        }
        throw JMAPError.badResponse("SpamRule/set did not return an id")
    }

    /// Deletes a spam rule by id.
    public func deleteSpamRule(id: String) async throws {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.spam) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let set = b.add("SpamRule/set", [
            "accountId": acct,
            "destroy": [.string(id)],
        ])
        let result = try await client.call(b).result(set, as: SetDTO.self)
        if let err = result.notDestroyed?[id], err.type != "notFound" {
            throw ServerSettingsError.refused(type: err.type, description: err.description)
        }
    }

    /// Whether server-side hybrid spam classification (`server.hybridSpam`) is enabled. Defaults to `true` when unset.
    public func hybridSpamEnabled() async throws -> Bool {
        guard let (_, value) = try await readSetting(key: ServerSettings.hybridSpamKey) else { return true }
        return value.bool ?? true
    }

    /// Enables or disables server-side hybrid spam classification (`server.hybridSpam`).
    @discardableResult
    public func setHybridSpamEnabled(_ enabled: Bool) async throws -> Bool {
        try await writeSetting(key: ServerSettings.hybridSpamKey, value: .bool(enabled))
        return enabled
    }

    // MARK: VIP / Sender Alert Overrides (`alerts.senderOverrides`)

    /// Per-sender and per-domain push alert overrides (`alerts.senderOverrides`).
    public func senderAlertOverrides() async throws -> [String: SenderAlertMode] {
        guard let (_, value) = try await readSetting(key: ServerSettings.senderOverridesKey),
              let object = value.object else { return [:] }
        var out: [String: SenderAlertMode] = [:]
        for (rawAddress, rawMode) in object {
            guard let modeString = rawMode.string, let mode = SenderAlertMode(rawValue: modeString) else { continue }
            let normalized = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { continue }
            out[normalized] = mode
        }
        return out
    }

    /// Sets or clears (`mode == nil`) a sender alert override for an email address or `@domain`.
    @discardableResult
    public func setSenderAlertOverride(address: String, mode: SenderAlertMode?) async throws -> [String: SenderAlertMode] {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            throw ServerSettingsError.refused(type: "invalidProperties", description: "address must not be empty")
        }
        for attempt in 0..<2 {
            let current = try await readSetting(key: ServerSettings.senderOverridesKey)
            var overrides: [String: SenderAlertMode] = [:]
            if let obj = current?.value.object {
                for (k, v) in obj {
                    if let s = v.string, let m = SenderAlertMode(rawValue: s) {
                        overrides[k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = m
                    }
                }
            }
            if let mode {
                overrides[normalized] = mode
            } else {
                overrides.removeValue(forKey: normalized)
            }
            let payload: JSONValue? = overrides.isEmpty
                ? nil
                : .object(overrides.mapValues { .string($0.rawValue) })
            do {
                try await writeSettingOnce(key: ServerSettings.senderOverridesKey, currentId: current?.id, value: payload)
                return overrides
            } catch ServerSettingsError.refused(let type, _) where attempt == 0 && (type == "alreadyExists" || type == "notFound") {
                continue
            }
        }
        throw ServerSettingsError.refused(type: "conflict", description: "another device kept changing it")
    }

    // MARK: Setting helpers

    private func readSetting(key: String) async throws -> (id: String, value: JSONValue)? {
        guard try await client.sessionIfNeeded().mailAccountHas(Capability.settings) else {
            throw ServerSettingsError.unsupported
        }
        let acct = JSONValue.string(try await client.accountId())
        var b = RequestBuilder()
        let q = b.add("Setting/query", ["accountId": acct, "filter": ["key": .string(key)]])
        let g = b.add("Setting/get", ["accountId": acct, "#ids": q.ref("/ids"), "properties": ["id", "key", "value"]])
        let r = try await client.call(b)
        _ = try r.result(q)
        for item in try r.result(g)["list"]?.array ?? [] where item["key"]?.string == key {
            guard let id = item["id"]?.string, let value = item["value"] else { continue }
            return (id, value)
        }
        return nil
    }

    private func writeSetting(key: String, value: JSONValue?) async throws {
        for attempt in 0..<2 {
            let current = try await readSetting(key: key)
            do {
                try await writeSettingOnce(key: key, currentId: current?.id, value: value)
                return
            } catch ServerSettingsError.refused(let type, _) where attempt == 0 && (type == "alreadyExists" || type == "notFound") {
                continue
            }
        }
        throw ServerSettingsError.refused(type: "conflict", description: "another device kept changing it")
    }

    private func writeSettingOnce(key: String, currentId: String?, value: JSONValue?) async throws {
        let acct = JSONValue.string(try await client.accountId())
        var args: [String: JSONValue] = ["accountId": acct]
        switch (currentId, value) {
        case (nil, nil): return
        case (let id?, nil): args["destroy"] = [.string(id)]
        case (let id?, let v?): args["update"] = [id: ["value": v]]
        case (nil, let v?): args["create"] = ["k": ["key": .string(key), "value": v]]
        }
        var b = RequestBuilder()
        let set = b.add("Setting/set", args)
        let result = try await client.call(b).result(set)
        let refusal = ["notCreated", "notUpdated", "notDestroyed"].lazy.compactMap { result[$0]?.object?.values.first }.first
        if let refusal {
            throw ServerSettingsError.refused(type: refusal["type"]?.string ?? "unknown", description: refusal["description"]?.string)
        }
    }
}
