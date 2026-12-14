import MailCore
import SwiftUI

/// A private shortcut to a mailbox, never a lane in the personal account's mail store.
/// Both account IDs are local registry IDs. A revoked and re-granted share gets a new ID.
struct SharedStackPin: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    let shareID: String
    var laneID: String?
    var name: String
    var visible = true
}

public struct SharedStackSummary: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let shareID: String
    public let laneID: String?
    public let destination: String
    public let unread: Int
}

@MainActor @Observable final class SharedStackPreferences {
    private static let key = "courier.sharedStacks.v1"
    private let defaults: UserDefaults
    private var layouts: [String: [SharedStackPin]] {
        didSet {
            guard oldValue != layouts, let data = try? JSONEncoder().encode(layouts) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        layouts = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: [SharedStackPin]].self, from: $0) } ?? [:]
    }

    subscript(loginID: String) -> [SharedStackPin] {
        get { layouts[loginID] ?? [] }
        set { layouts[loginID] = newValue }
    }

    /// The registry confirms the session before opening each share. Check those same links again
    /// when resolving a shortcut, including commands held over a change of membership.
    static func belongs(_ share: AccountRecord, to login: AccountRecord) -> Bool {
        guard !login.isShared, login.removing != true, share.removing != true, share.loginId == login.id,
              share.sessionURL == login.sessionURL, share.username == login.username,
              let primary = share.primaryAccountId, !primary.isEmpty,
              let account = share.serverAccountId, !account.isEmpty, account != primary else { return false }
        return login.serverAccountId == nil || login.serverAccountId == primary
    }

    static func title(_ record: AccountRecord) -> String {
        let name = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = name.firstIndex(of: "@"), at != name.startIndex else {
            return name.isEmpty ? record.serverAccountId ?? "Shared" : name
        }
        let local = String(name[..<at])
        return local.replacingOccurrences(of: #"[._-]+"#, with: " ", options: .regularExpression).capitalized
    }

    private func knownKey(_ id: String) -> String { Self.key + ".known." + id }

    func reconcile(login: AccountRecord, shares: [AccountRecord]) {
        let active = shares.filter { Self.belongs($0, to: login) }
        let ids = Set(active.map(\.id))
        let key = knownKey(login.id)
        let seen = defaults.stringArray(forKey: key).map(Set.init)
        var known = seen ?? []
        var pins = self[login.id].filter { ids.contains($0.shareID) }
        if seen == nil, layouts[login.id] != nil {
            // An earlier layout could already have removed the automatic Family pin.
            known.formUnion(active.filter {
                $0.serverAccountId == "family" || Self.title($0).lowercased() == "family"
            }.map(\.id))
        }
        known.formUnion(pins.map(\.shareID))
        // Remember discovery separately from visibility, including an intentionally empty layout.
        for share in active where known.insert(share.id).inserted {
            let title = Self.title(share)
            let duplicate = pins.contains { $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }
            pins.append(SharedStackPin(shareID: share.id, name: duplicate ? share.name : title))
        }
        if layouts[login.id] != pins { self[login.id] = pins }
        if seen != ids {
            defaults.set(ids.sorted(), forKey: key)
        }
    }

    func forget(_ id: String) {
        defaults.removeObject(forKey: knownKey(id))
        layouts.removeValue(forKey: id)
        for login in layouts.keys where self[login].contains(where: { $0.shareID == id }) {
            self[login].removeAll { $0.shareID == id }
        }
    }
}

/// All inbox tabs belong to the login. Each tab reads its own mailbox store.
public enum InboxTab: Identifiable {
    case inbox(unread: Int)
    case split(LaneSummary)
    case stack(SharedStackSummary)

    public var id: String {
        switch self {
        case .inbox: "inbox"
        case .split(let lane): "lane.\(lane.id)"
        case .stack(let pin): "stack.\(pin.id)"
        }
    }

    public var mailbox: MailboxSelector? {
        switch self {
        case .inbox: .role("inbox")
        case .split(let lane): .lane(lane.id)
        case .stack: nil
        }
    }

    public var name: String {
        switch self {
        case .inbox: "Inbox"
        case .split(let lane): lane.lane.name
        case .stack(let pin): pin.name
        }
    }

    public var label: String {
        if case .stack(let pin) = self { return "\(pin.name) · \(pin.destination)" }
        return name
    }

    public var unread: Int {
        switch self {
        case .inbox(let unread): unread
        case .split(let lane): lane.unread
        case .stack(let pin): pin.unread
        }
    }
}

extension AppState {
    public var loginModels: [AccountModel] { models.filter { !$0.record.isShared } }

    public func inboxOwner(for model: AccountModel) -> AccountModel {
        guard model.record.isShared, let login = models.first(where: { $0.id == model.record.loginId }),
              SharedStackPreferences.belongs(model.record, to: login.record) else { return model }
        return login
    }

    public func inboxTabs(for model: AccountModel) -> [InboxTab] {
        let login = inboxOwner(for: model)
        guard !login.record.isShared else { return [] }
        #if os(iOS)
        let lanes = login.lanes.filter { $0.lane.iPhone != .hidden || $0.id == Lane.other.id }
        #else
        let lanes = login.lanes.filter { $0.lane.mac == .tab || ($0.id == Lane.other.id && $0.count > 0) }
        #endif
        var tabs = lanes.map(InboxTab.split)
        if tabs.isEmpty {
            let unread = login.mailboxes.first { $0.role == "inbox" }?.unread ?? 0
            tabs.append(.inbox(unread: unread))
        }
        return tabs + sharedStacks(for: login).map(InboxTab.stack)
    }

    public func isSelected(_ tab: InboxTab, for model: AccountModel, mailbox: MailboxSelector) -> Bool {
        if case .stack(let pin) = tab {
            return model.id == pin.shareID && mailbox == (pin.laneID.map(MailboxSelector.lane) ?? .role("inbox"))
        }
        return !model.record.isShared && tab.mailbox == mailbox
    }

    /// Return a local destination to the current screen. A cross-mailbox transition
    /// instead opens the destination's own screen and clears its previous selection.
    public func routeInboxTab(_ tab: InboxTab, from model: AccountModel) -> MailboxSelector? {
        guard current === model else { return nil }
        let owner = inboxOwner(for: model)
        guard !owner.record.isShared else { return nil }
        if case .stack(let pin) = tab {
            guard let (target, mailbox) = destination(pin.id, login: owner), target.id == pin.shareID else { return nil }
            if target === model { return mailbox }
            navigate(to: target, mailbox: mailbox)
        } else if let mailbox = tab.mailbox {
            if model === owner { return mailbox }
            navigate(to: owner, mailbox: mailbox)
        }
        return nil
    }

    func stackTargets(for login: AccountModel) -> [AccountModel] {
        guard !login.record.isShared, login.status != .signedOut, models.contains(where: { $0 === login }) else { return [] }
        return models.filter { $0.status != .signedOut && SharedStackPreferences.belongs($0.record, to: login.record) }
    }

    public func sharedStacks(for model: AccountModel) -> [SharedStackSummary] {
        let login = inboxOwner(for: model)
        let pins = stackPreferences[login.id]
        guard !pins.isEmpty else { return [] }
        let targets = stackTargets(for: login)
        return pins.compactMap { pin in
            guard pin.visible, let target = targets.first(where: { $0.id == pin.shareID }) else { return nil }
            let lane = target.lanes.first { $0.id == pin.laneID }
            guard pin.laneID == nil || lane != nil else { return nil }
            let unread = lane?.unread ?? target.mailboxes.first { $0.role == "inbox" }?.unread ?? 0
            let title = pin.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return SharedStackSummary(id: pin.id, name: title.isEmpty ? lane?.lane.name ?? SharedStackPreferences.title(target.record) : title,
                                      shareID: pin.shareID, laneID: pin.laneID,
                                      destination: "\(target.record.name) · \(lane?.lane.name ?? "Inbox")", unread: unread)
        }
    }

    private func destination(_ id: String, login: AccountModel) -> (AccountModel, MailboxSelector)? {
        guard let pin = stackPreferences[login.id].first(where: { $0.id == id && $0.visible }),
              let target = stackTargets(for: login).first(where: { $0.id == pin.shareID }),
              pin.laneID == nil || target.lanes.contains(where: { $0.id == pin.laneID }) else { return nil }
        return (target, pin.laneID.map(MailboxSelector.lane) ?? .role("inbox"))
    }

    @discardableResult public func openSharedStack(_ id: String, from model: AccountModel) -> Bool {
        guard current === model, let (target, mailbox) = destination(id, login: inboxOwner(for: model)) else { return false }
        return navigate(to: target, mailbox: mailbox)
    }

    @discardableResult private func navigate(to target: AccountModel, mailbox: MailboxSelector) -> Bool {
        guard switchAccount(to: target.id) else { return false }
        target.selection = nil
        _ = target.takeAlert()
        target.selectedMailbox = mailbox
        pendingStack = target.id
        return true
    }

    /// A pin takes precedence over the screen or thread the user last left open on this account.
    public func takeStackNavigation(for model: AccountModel) -> Bool {
        guard current === model, pendingStack == model.id else { return false }
        pendingStack = nil
        return true
    }

    public func returnToLogin(from share: AccountModel) {
        guard current === share, let login = models.first(where: { $0.id == share.record.loginId }),
              SharedStackPreferences.belongs(share.record, to: login.record) else { return }
        switchAccount(to: login.id)
    }
}

/// Edits stay on this device. Only the shared account's own split editor changes its classification.
struct SharedStackSettings: View {
    @Environment(AppState.self) private var app
    let model: AccountModel
    private var pins: [SharedStackPin] {
        get { app.stackPreferences[model.id] }
        nonmutating set { app.stackPreferences[model.id] = newValue }
    }

    var body: some View {
        let targets = app.stackTargets(for: model)
        if !targets.isEmpty {
            Section {
                let snapshot = pins
                ForEach(snapshot) { pin in
                    if let target = targets.first(where: { $0.id == pin.shareID }) {
                        row(pin, target)
                    } else {
                        Text("Shared mailbox unavailable").foregroundStyle(Theme.secondary)
                    }
                }
                .onMove { offsets, destination in
                    guard snapshot.map(\.id) == pins.map(\.id) else { return }
                    pins.move(fromOffsets: offsets, toOffset: destination)
                }
                .onDelete { offsets in
                    let removed = Set(offsets.map { snapshot[$0].id })
                    pins.removeAll { removed.contains($0.id) }
                }
                Menu {
                    ForEach(targets) { target in
                        Menu(target.record.name) {
                            add("Inbox", target: target, name: SharedStackPreferences.title(target.record))
                            ForEach(target.lanes) { lane in
                                add(lane.lane.name, target: target, name: lane.lane.name, laneID: lane.id)
                            }
                        }
                    }
                } label: { Label("Add Shared Split", systemImage: "person.2.badge.plus") }
            } header: {
                Text("Shared inboxes")
            } footer: {
                Text("Each shared inbox starts as one split. Add individual splits or change the names and order on this device.")
            }
        }
    }

    private func add(_ label: String, target: AccountModel, name: String, laneID: String? = nil) -> some View {
        Button(label) {
            guard app.stackTargets(for: model).contains(where: { $0 === target }),
                  laneID == nil || target.lanes.contains(where: { $0.id == laneID }),
                  !pins.contains(where: { $0.shareID == target.id && $0.laneID == laneID }) else { return }
            pins.append(SharedStackPin(shareID: target.id, laneID: laneID, name: name))
        }
        .disabled(pins.contains { $0.shareID == target.id && $0.laneID == laneID })
    }

    private func row(_ pin: SharedStackPin, _ target: AccountModel) -> some View {
        let binding = Binding(get: { pins.first { $0.id == pin.id } ?? pin }, set: { value in
            guard let i = pins.firstIndex(where: { $0.id == pin.id }) else { return }
            pins[i] = value
        })
        let lane = target.lanes.first { $0.id == pin.laneID }
        return HStack {
            VStack(alignment: .leading) {
                TextField("Split name", text: binding.name)
                Text("\(target.record.name) · \(pin.laneID == nil ? "Inbox" : lane?.lane.name ?? "Split unavailable")")
                    .font(.caption).foregroundStyle(Theme.secondary)
            }
            Toggle("Show \(pin.name)", isOn: binding.visible).labelsHidden()
            Button(role: .destructive) { pins.removeAll { $0.id == pin.id } } label: {
                Label("Remove \(pin.name)", systemImage: "minus.circle").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
        }
    }
}
