import CoreSpotlight
import Foundation
import MailCore
import UniformTypeIdentifiers
#if canImport(AppIntents)
import AppIntents
#endif

// MARK: - Handoff (`NSUserActivity`)

/// Shared Handoff builders and parsers using `CourierActivityType` identifiers, usable on both macOS and iOS.
public enum CourierHandoff {
    public static let accountIdKey = "accountId"
    public static let threadIdKey = "threadId"
    public static let draftIdKey = "draftId"
    public static let dayTimestampKey = "day"

    public enum Target: Sendable, Equatable {
        case thread(accountId: String, threadId: String)
        case compose(accountId: String, draftId: String?)
        case calendar(accountId: String, day: Date?)
    }

    public static func configureThread(_ activity: NSUserActivity, accountId: String, threadId: String, subject: String) {
        activity.title = subject.isEmpty ? "Conversation" : subject
        activity.isEligibleForHandoff = true
        activity.userInfo = [accountIdKey: accountId, threadIdKey: threadId]
        activity.requiredUserInfoKeys = [accountIdKey, threadIdKey]
    }

    public static func configureCompose(_ activity: NSUserActivity, accountId: String, draftId: String?, subject: String) {
        activity.title = subject.isEmpty ? "New Message" : "Draft: \(subject)"
        activity.isEligibleForHandoff = true
        var info: [String: Any] = [accountIdKey: accountId]
        if let draftId { info[draftIdKey] = draftId }
        activity.userInfo = info
        activity.requiredUserInfoKeys = [accountIdKey]
    }

    public static func configureCalendar(_ activity: NSUserActivity, accountId: String, day: Date?) {
        activity.title = "Calendar"
        activity.isEligibleForHandoff = true
        var info: [String: Any] = [accountIdKey: accountId]
        if let day { info[dayTimestampKey] = day.timeIntervalSince1970 }
        activity.userInfo = info
        activity.requiredUserInfoKeys = [accountIdKey]
    }

    public static func parse(_ activity: NSUserActivity) -> Target? {
        if activity.activityType == CSSearchableItemActionType,
           let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
            return SpotlightIndexer.parseIdentifier(identifier)
        }
        guard let info = activity.userInfo, let accountId = info[accountIdKey] as? String, !accountId.isEmpty else {
            return nil
        }
        switch activity.activityType {
        case CourierActivityType.viewThread:
            guard let threadId = info[threadIdKey] as? String, !threadId.isEmpty else { return nil }
            return .thread(accountId: accountId, threadId: threadId)
        case CourierActivityType.composeDraft:
            return .compose(accountId: accountId, draftId: info[draftIdKey] as? String)
        case CourierActivityType.viewCalendar:
            let day = (info[dayTimestampKey] as? Double).map(Date.init(timeIntervalSince1970:))
            return .calendar(accountId: accountId, day: day)
        default:
            return nil
        }
    }
}

// MARK: - CoreSpotlight Indexing

/// Indexes recent conversations and upcoming calendar events into CoreSpotlight and resolves Spotlight launches.
public enum SpotlightIndexer {
    private static let threadPrefix = "courier:thread:"
    private static let eventPrefix = "courier:event:"

    public static func threadIdentifier(accountId: String, threadId: String) -> String {
        "\(threadPrefix)\(accountId)::\(threadId)"
    }

    public static func eventIdentifier(accountId: String, day: Date, eventId: String) -> String {
        "\(eventPrefix)\(accountId)::\(Int(day.timeIntervalSince1970))::\(eventId)"
    }

    public static func parseIdentifier(_ identifier: String) -> CourierHandoff.Target? {
        if identifier.hasPrefix(threadPrefix) {
            let rest = String(identifier.dropFirst(threadPrefix.count))
            let parts = rest.components(separatedBy: "::")
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            return .thread(accountId: parts[0], threadId: parts[1])
        }
        if identifier.hasPrefix(eventPrefix) {
            let rest = String(identifier.dropFirst(eventPrefix.count))
            let parts = rest.components(separatedBy: "::")
            guard parts.count >= 2, !parts[0].isEmpty else { return nil }
            let day = Double(parts[1]).map(Date.init(timeIntervalSince1970:))
            return .calendar(accountId: parts[0], day: day)
        }
        return nil
    }

    /// Indexes up to 100 recent threads for `accountId` in the default Spotlight index.
    public static func indexThreads(_ rows: [ThreadSummary], accountId: String) {
        let slice = rows.prefix(100)
        guard !slice.isEmpty else { return }
        let items = slice.map { row -> CSSearchableItem in
            let attrs = CSSearchableItemAttributeSet(contentType: .emailMessage)
            attrs.title = row.subject.isEmpty ? "(no subject)" : row.subject
            attrs.contentDescription = row.preview
            attrs.authorNames = [row.participants]
            attrs.contentModificationDate = row.latestAt
            return CSSearchableItem(
                uniqueIdentifier: threadIdentifier(accountId: accountId, threadId: row.id),
                domainIdentifier: "courier.threads.\(accountId)",
                attributeSet: attrs
            )
        }
        CSSearchableIndex.default().indexSearchableItems(items)
    }

    /// Indexes upcoming calendar events for `accountId` in the default Spotlight index.
    public static func indexEvents(_ events: [CalendarItem], accountId: String) {
        let slice = events.filter { !$0.cancelled && !$0.declined }.prefix(50)
        guard !slice.isEmpty else { return }
        let items = slice.map { item -> CSSearchableItem in
            let attrs = CSSearchableItemAttributeSet(contentType: .calendarEvent)
            attrs.title = item.shownTitle
            attrs.contentDescription = item.location ?? item.calendarName
            attrs.startDate = item.start
            attrs.endDate = item.end
            return CSSearchableItem(
                uniqueIdentifier: eventIdentifier(accountId: accountId, day: item.start, eventId: item.id),
                domainIdentifier: "courier.events.\(accountId)",
                attributeSet: attrs
            )
        }
        CSSearchableIndex.default().indexSearchableItems(items)
    }

    /// Removes all Spotlight items belonging to a removed account.
    public static func removeAccount(_ accountId: String) {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [
            "courier.threads.\(accountId)",
            "courier.events.\(accountId)",
        ])
    }
}

// MARK: - AppState Handoff / Spotlight Routing

extension AppState {
    /// Routes a Handoff or CoreSpotlight `NSUserActivity` to the target thread, composer, or calendar day.
    @discardableResult
    public func handleUserActivity(_ activity: NSUserActivity) -> Bool {
        guard let target = CourierHandoff.parse(activity) else { return false }
        switch target {
        case .thread(let accountId, let threadId):
            guard let model = models.first(where: { $0.id == accountId }) else { return false }
            showThread(threadId, in: model)
            return true
        case .compose(let accountId, let draftId):
            guard let model = models.first(where: { $0.id == accountId }) else { return false }
            if current !== model { _ = switchAccount(to: model.id) }
            if let draftId, let existing = model.drafts.first(where: { $0.id == draftId }) {
                edit(existing, in: model)
            } else {
                compose(reply: false)
            }
            return true
        case .calendar(let accountId, let day):
            guard let model = models.first(where: { $0.id == accountId }) else { return false }
            let owner = inboxOwner(for: model)
            if current !== owner { _ = switchAccount(to: owner.id) }
            owner.importedEventDay = day ?? Date()
            return true
        }
    }
}

// MARK: - AppIntents & Shortcuts (macOS + iOS)

#if canImport(AppIntents)
/// Weak global bridge letting AppIntents reach the running `AppState`.
@MainActor
public final class CourierIntentBridge {
    public static let shared = CourierIntentBridge()
    public weak var app: AppState?
    private init() {}
}

public struct ComposeEmailIntent: AppIntent {
    public static let title: LocalizedStringResource = "Compose Email"
    public static let description = IntentDescription("Start a new email draft in Courier.")
    public static let openAppWhenRun = true

    @Parameter(title: "To")
    public var recipient: String?

    @Parameter(title: "Subject")
    public var subject: String?

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let app = CourierIntentBridge.shared.app, let model = app.current, model.access.canDraft else {
            return .result()
        }
        let to: [EmailAddress] = recipient.map { AddressList.parse($0) } ?? []
        let draft = model.newDraft(to: to, subject: subject ?? "")
        app.edit(draft, in: model)
        return .result()
    }
}

public struct SearchMailIntent: AppIntent {
    public static let title: LocalizedStringResource = "Search Mail"
    public static let description = IntentDescription("Search mail in Courier.")
    public static let openAppWhenRun = true

    @Parameter(title: "Query")
    public var query: String

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let app = CourierIntentBridge.shared.app, let model = app.current else {
            return .result()
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { model.recordRecentSearch(trimmed) }
        model.selectedMailbox = .search(trimmed)
        return .result()
    }
}

public struct NextMeetingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Next Meeting"
    public static let description = IntentDescription("Get your next upcoming meeting in Courier.")

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let app = CourierIntentBridge.shared.app, let current = app.current else {
            return .result(dialog: "No account is signed in.")
        }
        let owner = app.inboxOwner(for: current)
        guard owner.hasCalendar else {
            return .result(dialog: "No calendar is configured.")
        }
        let items = CalendarGrid.merge(owner.agenda, calendars: owner.calendars, hidden: owner.hiddenCalendars).map(\.item)
        let now = Date()
        let agenda = MeetingAgenda(items, now: now)
        if let next = agenda.current ?? agenda.next {
            let when = next.start.formatted(date: .omitted, time: .shortened)
            return .result(dialog: "\(next.shownTitle) at \(when)")
        }
        return .result(dialog: "No upcoming meetings today.")
    }
}

public struct CourierShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ComposeEmailIntent(),
            phrases: ["Compose email in \(.applicationName)", "New email in \(.applicationName)"],
            shortTitle: "Compose Email",
            systemImageName: "square.and.pencil"
        )
        AppShortcut(
            intent: SearchMailIntent(),
            phrases: ["Search mail in \(.applicationName)"],
            shortTitle: "Search Mail",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: NextMeetingIntent(),
            phrases: ["Next meeting in \(.applicationName)", "What is my next meeting in \(.applicationName)"],
            shortTitle: "Next Meeting",
            systemImageName: "calendar"
        )
    }
}
#endif
