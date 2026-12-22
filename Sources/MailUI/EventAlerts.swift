import MailCore
import PushCrypto
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// Event alerts in the app (design.md "Event alerts"): the switch per account, the EVENT category's buttons, and the
// alert filled in from the store when the app hears of the push itself.

extension AlertCenter {
    static func eventAlertsKey(_ id: String) -> String { "eventAlerts.\(id)" }

    /// Whether this device asks for event alerts from the account. On until turned off, as at the server.
    public func eventAlerts(_ accountId: String) -> Bool {
        if let on = eventAlertChoices[accountId] { return on }
        return UserDefaults.standard.object(forKey: Self.eventAlertsKey(accountId)) as? Bool ?? true
    }

    public func setEventAlerts(_ on: Bool, for model: AccountModel) {
        eventAlertChoices[model.id] = on
        UserDefaults.standard.set(on, forKey: Self.eventAlertsKey(model.id))
        Task { await register(model) }
    }

    /// An event alert of this account shows: its alerts are on and so are its event alerts.
    func eventAlertsShown(_ accountId: String) -> Bool { level(accountId) != .off && eventAlerts(accountId) }

    /// EVENT (Join first), EVENT_PLACE (Directions first) and EVENT_PLAIN: the extension picks by what the event has.
    static var eventCategories: Set<UNNotificationCategory> {
        #if os(iOS)
        // iOS opens a link, Maps and the composer only from an app in front.
        let front: UNNotificationActionOptions = [.foreground]
        #else
        let front: UNNotificationActionOptions = []
        #endif
        let join = UNNotificationAction(identifier: AlertAction.join, title: "Join", options: front, icon: .init(systemImageName: "video"))
        let directions = UNNotificationAction(identifier: AlertAction.directions, title: "Directions", options: front,
                                              icon: .init(systemImageName: "map"))
        let snooze5 = UNNotificationAction(identifier: EventAlertAction.snooze5, title: "Snooze 5 min", options: [],
                                           icon: .init(systemImageName: "clock.arrow.circlepath"))
        let snooze10 = UNNotificationAction(identifier: EventAlertAction.snooze10, title: "Snooze 10 min", options: [],
                                            icon: .init(systemImageName: "clock.arrow.circlepath"))
        let snooze15 = UNNotificationAction(identifier: EventAlertAction.snooze15, title: "Snooze 15 min", options: [],
                                            icon: .init(systemImageName: "clock.arrow.circlepath"))
        let late = UNNotificationAction(identifier: AlertAction.runningLate, title: "Running Late", options: [.foreground],
                                        icon: .init(systemImageName: "figure.walk"))
        let email = UNNotificationAction(identifier: AlertAction.emailGuests, title: "Email Guests", options: [.foreground],
                                         icon: .init(systemImageName: "envelope"))
        func category(_ id: String, _ first: [UNNotificationAction]) -> UNNotificationCategory {
            UNNotificationCategory(identifier: id, actions: first + [snooze5, snooze10, snooze15, late, email], intentIdentifiers: [],
                                   hiddenPreviewsBodyPlaceholder: "Event", categorySummaryFormat: "%u more calendar alerts", options: [])
        }
        return [category(AlertCategory.event, [join]), category(AlertCategory.eventPlace, [directions]),
                category(AlertCategory.eventPlain, [])]
    }

    /// Yes, Maybe and No on an invitation's alert. They answer as the card in the thread does, so they need the
    /// device unlocked: the organizer hears of it.
    static var invitationCategory: UNNotificationCategory {
        let yes = UNNotificationAction(identifier: AlertAction.yes, title: "Yes", options: [.authenticationRequired],
                                       icon: .init(systemImageName: "checkmark.circle"))
        let maybe = UNNotificationAction(identifier: AlertAction.maybe, title: "Maybe", options: [.authenticationRequired],
                                         icon: .init(systemImageName: "questionmark.circle"))
        let no = UNNotificationAction(identifier: AlertAction.no, title: "No", options: [.authenticationRequired],
                                      icon: .init(systemImageName: "xmark.circle"))
        return UNNotificationCategory(identifier: AlertCategory.invitation, actions: [yes, maybe, no], intentIdentifiers: [],
                                      hiddenPreviewsBodyPlaceholder: "Invitation", options: [])
    }

    /// Yes, Maybe or No from an invitation's alert: waits for the sync that brings the email (and, when the event
    /// isn't here yet, the calendar's), then answers the event the email's `calendarEvent` names, with the same write
    /// as the card. Nothing when it can't be answered (gone, cancelled, read-only, not a guest).
    func answer(_ partstat: String, payload: AlertPayload, in model: AccountModel) async {
        await model.context.requestSync()
        await model.context.waitForSync()
        if model.context.alertInvitation(emailId: payload.emailId)?.item == nil {
            try? await model.context.syncCalendars()
        }
        guard let invitation = model.context.alertInvitation(emailId: payload.emailId), let item = invitation.item,
              invitation.answerable else { return }
        guard (try? await model.context.respond(item, partstat: partstat)) != nil else { return }
        await model.context.waitForSync()
        try? model.context.mail.checkpointNow()
    }

    private static func mailPayload(_ e: EventAlertPayload) -> AlertPayload {
        AlertPayload(accountId: e.accountId, emailId: "", threadId: "", kind: .other, localAccountId: e.localAccountId, deviceId: e.deviceId)
    }

    /// The one account an event alert is for, as for mail.
    func model(for event: EventAlertPayload) async -> AccountModel? { await model(for: Self.mailPayload(event)) }

    /// The app heard of the push before the extension filled it in (the Mac, or the iPhone in front): fills it in
    /// from the store, which the calendar sync keeps. False when it can't, so the server's text shows.
    func enrich(_ pushed: EventAlertPayload, replacing: Bool = false) async -> Bool {
        // On the iPhone, one the server wrote from the occurrence itself (it has a title) stays: the store's copy may
        // be older. The Mac has no service extension, so it still writes the local time and account here.
        #if os(iOS)
        guard pushed.title == nil else { return false }
        #endif
        guard !pushed.enriched, let model = await model(for: pushed), eventAlertsShown(model.id),
              let event = model.context.eventAlertEvent(pushed) else { return false }
        let multi = (app?.models.filter { !AppState.isSample($0.id) }.count ?? 0) > 1
        let text = EventAlertText(event: event, account: multi ? model.record.name : nil)
        var payload = pushed
        payload.enriched = true
        payload.localAccountId = model.id
        payload.join = event.join
        payload.location = event.location
        if payload.calendarColor == nil { payload.calendarColor = event.calendarColor }
        let c = UNMutableNotificationContent()
        c.title = text.title
        c.subtitle = text.subtitle
        c.body = text.body
        c.categoryIdentifier = EventAlertPayload.category(join: event.join, location: event.location)
        c.threadIdentifier = "\(model.id)/calendar"
        c.userInfo = payload.userInfo
        c.sound = replacing ? nil : UNNotificationSound(named: UNNotificationSoundName("calendar.caf"))
        c.interruptionLevel = .timeSensitive
        let finalContent = await AlertArt.decorateAsync(c, event: payload)
        let id = EventAlertPayload.notificationId(local: model.id, href: payload.eventHref, start: payload.start)
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: finalContent, trigger: nil))
        if replacing {
            let center = UNUserNotificationCenter.current()
            let stale = await center.deliveredNotifications().filter { n in
                guard let p = EventAlertPayload(userInfo: n.request.content.userInfo) else { return false }
                return !p.enriched && p.accountId == pushed.accountId && p.eventHref == pushed.eventHref && p.start == pushed.start
            }.map(\.request.identifier)
            center.removeDeliveredNotifications(withIdentifiers: stale)
        }
        return true
    }

    /// Join, Email guests, or a tap on an event alert.
    func handle(action: String, event pushed: EventAlertPayload) async {
        // No account for it: a launch in the background for this action ends here.
        guard let model = await model(for: pushed) else { return await stopAfterBackgroundAction() }
        var event = model.context.eventAlertEvent(pushed)
        // An alert can come before the calendar's sync brings the event: guests and place need it.
        if event == nil, [AlertAction.emailGuests, AlertAction.runningLate, AlertAction.directions].contains(action) {
            try? await model.context.syncCalendars()
            event = model.context.eventAlertEvent(pushed)
        }
        if let minutes = EventAlertAction.snoozeMinutes(action) {
            resumeForAction()
            do {
                _ = try await model.context.snoozeEventAlert(pushed, minutes: minutes)
            } catch {
                await scheduleLocalEventSnooze(pushed, event: event, in: model, minutes: minutes)
            }
            await stopAfterBackgroundAction()
            return
        }
        switch action {
        case AlertAction.join:
            if let url = pushed.join ?? event?.join, SignInLink.clean(url.absoluteString) != nil { MeetingLink.open(url) }
        case AlertAction.emailGuests, AlertAction.runningLate:
            guard let event, !event.guests.isEmpty, let app else { return }
            app.currentId = model.id
            // Running Late is written, not sent: the user sends it from the composer.
            let body = action == AlertAction.runningLate ? "Running 5 minutes late." : ""
            app.edit(model.newDraft(to: event.guests, cc: [], subject: event.summary, body: body), in: model)
        case AlertAction.directions:
            // The event's own text as a Maps search, never a link from mail.
            guard let place = EventAlertText.place(event?.location ?? pushed.location),
                  var c = URLComponents(string: "https://maps.apple.com/") else { return }
            c.queryItems = [URLQueryItem(name: "q", value: place)]
            if let url = c.url { MeetingLink.open(url) }
        case UNNotificationDefaultActionIdentifier:
            guard let app else { return }
            app.currentId = model.id
            model.agendaFocus = pushed.start
            model.dayPanel = true
            model.dayPanelAsked += 1
        default:
            break
        }
    }

    private func scheduleLocalEventSnooze(_ pushed: EventAlertPayload, event: EventAlertEvent?, in model: AccountModel, minutes: Int) async {
        let multi = (app?.models.filter { !AppState.isSample($0.id) }.count ?? 0) > 1
        let account = multi ? model.record.name : nil
        let text: EventAlertText
        if let event {
            text = EventAlertText(event: event, account: account)
        } else {
            text = EventAlertText.served(pushed, subtitle: "Snoozed \(minutes) min", body: "", account: account)
        }
        var payload = pushed
        payload.enriched = true
        payload.localAccountId = model.id
        if let event {
            payload.join = event.join
            payload.location = event.location
            if payload.calendarColor == nil { payload.calendarColor = event.calendarColor }
        }
        let c = UNMutableNotificationContent()
        c.title = text.title
        c.subtitle = text.subtitle
        c.body = text.body
        c.categoryIdentifier = EventAlertPayload.category(join: payload.join, location: payload.location)
        c.threadIdentifier = "\(model.id)/calendar"
        c.userInfo = payload.userInfo
        c.sound = UNNotificationSound(named: UNNotificationSoundName("calendar.caf"))
        c.interruptionLevel = .timeSensitive
        let finalContent = await AlertArt.decorateAsync(c, event: payload)
        let id = "\(EventAlertPayload.notificationId(local: model.id, href: payload.eventHref, start: payload.start))/snooze-\(minutes)"
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(max(1, minutes) * 60), repeats: false)
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: finalContent, trigger: trigger))
    }
}
