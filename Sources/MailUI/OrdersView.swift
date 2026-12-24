import MailCore
import SwiftUI

/// Shared iPhone sheet and Mac inspector. Keep only identities in the navigation path so incoming
/// mail, archiving, and undo update an already open order without moving to a different record.
public struct OrdersView: View {
    let model: AccountModel
    let destination: OrderDestination
    let close: () -> Void
    @State private var path: [OrderDestination] = []
    @State private var search = ""

    public init(model: AccountModel, destination: OrderDestination, close: @escaping () -> Void) {
        self.model = model
        self.destination = destination
        self.close = close
    }

    private var current: OrderDestination { path.last ?? destination }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                if !path.isEmpty {
                    Button { path.removeLast() } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                } else if current != .history {
                    Button("View all") { path.append(.history) }
                }
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: OrderSize.hit, height: OrderSize.hit)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Theme.secondary)
                .accessibilityLabel("Close orders and deliveries")
            }
            .scaledFont(OrderSize.body, weight: .medium)
            .foregroundStyle(Theme.accent)
            .padding(.leading, 18).padding(.trailing, 8)
            ScrollView {
                switch current {
                case .history: history
                case .order(let id):
                    if let item = model.orders.first(where: { $0.id == id }) {
                        OrderInspector(model: model, item: item) { path.append(.order($0)) }
                            .padding(.horizontal, 18)
                    } else {
                        ContentUnavailableView("Order unavailable", systemImage: "shippingbox")
                    }
                }
            }
            .id(current)
            .scrollDismissesKeyboard(.interactively)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.ink)
        .padding(.vertical, 8)
    }

    private var history: some View {
        let matches = model.orders.filter { $0.matches(search) }
        let active = matches.filter(\.active)
        return LazyVStack(alignment: .leading, spacing: 10) {
            Text("Orders & deliveries").scaledFont(23, weight: .semibold, design: Theme.titleDesign)
                .accessibilityAddTraits(.isHeader)
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
                TextField("Search orders", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary)
                    }.accessibilityLabel("Clear search")
                }
            }
            .padding(10).background(Theme.fill, in: RoundedRectangle(cornerRadius: 9))
            if matches.isEmpty {
                Text("No matching orders").foregroundStyle(Theme.secondary)
            }
            section("Unmatched shipments", active.filter { $0.order.isShipment })
            section("Open orders", active.filter { !$0.order.isShipment && !$0.order.status.closed })
            section("Delivered", active.filter { !$0.order.isShipment && $0.order.status == .delivered })
            section("Other completed orders", active.filter { !$0.order.isShipment && $0.order.status.closed && $0.order.status != .delivered })
            section("Archived", matches.filter { !$0.active })
        }
        .padding(.horizontal, 14).padding(.bottom, 30)
    }

    @ViewBuilder private func section(_ title: String, _ rows: [OrderRollup]) -> some View {
        if !rows.isEmpty {
            OrderHeading(title: title).padding(.top, 8)
            ForEach(rows) { item in
                OrderRow(model: model, item: item, compact: true) { path.append(.order(item.id)) }
                orderRule
            }
        }
    }
}

private extension PurchaseOrder.Status {
    var closed: Bool {
        switch self {
        case .delivered, .cancelled, .returned, .refunded: true
        default: false
        }
    }
}

@MainActor private var orderRule: some View { Rectangle().fill(Theme.hairline).frame(height: 1) }

private struct OrderHeading: View {
    let title: String
    var body: some View {
        Text(title).scaledFont(OrderSize.heading, weight: .medium, design: Theme.titleDesign)
            .italic(Theme.current == .vellum)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct OrderInspector: View {
    let model: AccountModel
    let item: OrderRollup
    let jump: (String) -> Void
    private var order: PurchaseOrder { item.order }
    @State private var emails = false
    private struct Reading: Identifiable {
        let message: PurchaseOrder.Message
        var id: String { message.emailId }
    }
    @State private var reading: Reading?
    @State private var editingName = false
    @State private var name = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(macOS)
            tabs
            hero
            #else
            hero
            tabs
            #endif
            if emails { messageList } else { overview }
            if item.active && model.access.canDismiss {
                orderRule
                action(order.isShipment ? "Archive shipment" : "Archive order", "archivebox") {
                    model.archiveOrder(item)
                }
                .foregroundStyle(Theme.secondary)
                Text("Moves all related inbox emails to Archive. A new email brings it back.")
                    .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
            }
        }
        .padding(.bottom, 28)
        .sheet(item: $reading) { message in
            OrderMessageReader(model: model, item: item, event: message.message)
        }
        .alert("Personal name", isPresented: $editingName) {
            TextField("Name", text: $name)
            Button("Save") { model.nameOrder(item, name: name) }
                .disabled(name.count > 40 || name == (item.name ?? ""))
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Up to 40 characters. Saved on this device only. Leave blank to remove the name.")
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(order.seller).scaledFont(23, weight: .semibold, design: Theme.titleDesign)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                if !order.isShipment, let total = order.total {
                    Text(total).scaledFont(OrderSize.heading, weight: .medium).monospacedDigit()
                }
            }
            let details = [order.isShipment ? "Shipping email" : order.shortNumber, PurchaseOrder.quantity(order.itemCount)]
            Text(details.compactMap { $0 }.joined(separator: " · "))
                .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
            if !item.active {
                Label("Archived", systemImage: "archivebox").scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
            }
            Button {
                name = item.name ?? ""
                editingName = true
            } label: {
                Label(item.name ?? "Add a name", systemImage: "pencil")
                    .scaledFont(OrderSize.body, weight: .medium).foregroundStyle(Theme.accent)
                    .frame(minHeight: OrderSize.hit)
            }
        }
    }

    private var tabs: some View {
        Picker("Order information", selection: $emails) {
            Text(order.isShipment ? "Shipment" : "Order").tag(false)
            Text(order.messages.count == 1 ? "Email" : "Emails \(order.messages.count)").tag(true)
        }
        .labelsHidden().pickerStyle(.segmented)
    }

    @ViewBuilder private var overview: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: order.status.symbol).scaledFont(21).foregroundStyle(order.status.color)
            VStack(alignment: .leading, spacing: 4) {
                Text(order.heading).scaledFont(OrderSize.heading, weight: .semibold).foregroundStyle(order.status.color)
                if order.status != .unknown, let estimate = order.estimate {
                    Text("Expected \(estimate)").scaledFont(OrderSize.body).foregroundStyle(Theme.secondary)
                }
                if let summary = order.itemSummary { Text(summary).scaledFont(OrderSize.body) }
                if order.isShipment, let total = order.total {
                    Text("Shipment total \(total)").scaledFont(OrderSize.body)
                }
                if order.partial == true {
                    Text("This update covers part of the order.").scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
                }
            }
        }
        if let latest = order.messages.first(where: { item.unreadEmailIds.contains($0.emailId) }) {
            action("Read latest unread email", "envelope.badge") { reading = Reading(message: latest) }
        }
        if !order.shipments.isEmpty {
            OrderHeading(title: order.shipments.count == 1 ? "Shipment" : "\(order.shipments.count) packages")
            ForEach(Array(order.shipments.enumerated()), id: \.offset) { _, shipment in
                package(shipment)
                orderRule
            }
        }
        references
        if let url = order.orderLink, let host = url.host() {
            action("View on \(host)", "arrow.up.right") { openURL(url) }
        }
        if let confirmation = order.messages.last(where: { $0.status == .confirmed }) {
            action("Order confirmation", "doc.text") { reading = Reading(message: confirmation) }
        } else if order.isShipment, let message = order.messages.last {
            action("Shipping email", "envelope") { reading = Reading(message: message) }
        }
        action("\(order.messages.count) related \(order.messages.count == 1 ? "email" : "emails")", "envelope.open") { emails = true }
        if order.truncated == true {
            Text("Some package details may be missing.").scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
        }
    }

    private func package(_ shipment: PurchaseOrder.Shipment) -> some View {
        let events = order.messages.filter { $0.tracking?.contains(shipment.tracking) == true }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "shippingbox").foregroundStyle(Theme.secondary)
                Text(shipment.carrier.isEmpty ? "Package" : shipment.carrier).scaledFont(OrderSize.body, weight: .semibold)
                if !shipment.tracking.isEmpty {
                    Button {
                        Pasteboard.copy(shipment.tracking)
                        model.show(notice: "Tracking number copied")
                    } label: {
                        Text("…\(shipment.tracking.suffix(6))").monospacedDigit()
                        Image(systemName: "doc.on.doc")
                    }
                    .scaledFont(OrderSize.small).foregroundStyle(Theme.accent)
                    .frame(minHeight: OrderSize.hit)
                    .accessibilityLabel("Copy tracking number ending in \(shipment.tracking.suffix(6))")
                }
            }
            if let summary = shipment.itemSummary ?? PurchaseOrder.quantity(shipment.itemCount) {
                Text(summary).scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
            }
            Label(shipment.status == .unknown ? "Shipment" : shipment.status.title, systemImage: shipment.status.symbol)
                .scaledFont(OrderSize.body, weight: .medium).foregroundStyle(shipment.status.color)
            if shipment.hasConflictingDates {
                DisclosureGroup {
                    ForEach(shipment.estimates ?? [], id: \.self) { estimate in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(estimate).scaledFont(OrderSize.body, weight: .medium)
                            ForEach(events.filter { $0.eta == estimate }, id: \.emailId) { message in
                                messageRow(message)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } label: {
                    Label("Dates differ · Compare estimates", systemImage: "calendar")
                        .scaledFont(OrderSize.small, weight: .medium).foregroundStyle(Theme.warning)
                }
            } else if shipment.status.acceptsEstimate, let eta = shipment.eta {
                Text("Expected \(eta)").scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
            }
            if let url = shipment.trackingLink { action("Track with \(shipment.carrier)", "arrow.up.right") { openURL(url) } }
            if !events.isEmpty {
                DisclosureGroup {
                    ForEach(events, id: \.emailId) { message in messageRow(message) }
                } label: {
                    Text("Package history (\(events.count))").scaledFont(OrderSize.body, weight: .medium)
                }
            }
        }
        .tint(Theme.accent)
    }

    @ViewBuilder private var references: some View {
        if let numbers = order.possibleOrders, !numbers.isEmpty {
            DisclosureGroup {
                Text("The email lists these order numbers without matching items to each one.")
                    .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
                ForEach(numbers, id: \.self) { number in
                    let matches = model.orders.filter { order.references($0.order, number: number) }
                    let label = "#…\(number.suffix(4))"
                    if matches.count == 1, let match = matches.first {
                        action([match.name, label].compactMap { $0 }.joined(separator: " · "), "shippingbox") { jump(match.id) }
                    } else {
                        Text(label).scaledFont(OrderSize.body).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } label: {
                OrderHeading(title: "Possible orders (\(numbers.count))")
            }
        } else if !order.isShipment, let number = order.orderNumber {
            let shipments = model.orders.filter { $0.order.references(order, number: number) }
            if !shipments.isEmpty {
                OrderHeading(title: "Possible shipments")
                Text("These shipping emails mention this number but don’t identify its items.")
                    .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
                ForEach(shipments) { shipment in
                    action(shipment.rowDescription + " · " + shipment.order.heading, "shippingbox") { jump(shipment.id) }
                }
            }
        }
    }

    @ViewBuilder private var messageList: some View {
        let counts = Dictionary(grouping: item.mailboxByEmailId.values, by: { $0 }).map { "\($0.value.count) in \($0.key)" }
        Text(counts.sorted().joined(separator: " · ")).scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
        if item.unread && model.access.mayMarkRead {
            action("Mark all as read (\(item.unreadEmailIds.count))", "envelope.open") { model.markOrderRead(item) }
        }
        ForEach(order.messages, id: \.emailId) { message in
            messageRow(message)
            orderRule
        }
    }

    private func messageRow(_ message: PurchaseOrder.Message) -> some View {
        let unread = item.unreadEmailIds.contains(message.emailId)
        return Button { reading = Reading(message: message) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if unread { Circle().fill(Theme.unreadDot).frame(width: 6, height: 6) }
                    Text(message.sender ?? order.seller).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(message.receivedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                        .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
                }
                Text(message.subject.isEmpty ? "(no subject)" : message.subject)
                    .lineLimit(3)
                let source = [item.mailboxByEmailId[message.emailId], message.status == .unknown ? nil : message.status.title]
                Text(source.compactMap { $0 }.joined(separator: " · "))
                    .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
            }
            .scaledFont(OrderSize.body, weight: unread ? .bold : .regular)
            .frame(maxWidth: .infinity, minHeight: OrderSize.hit, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityValue(unread ? "Unread" : "")
    }

    private func action(_ title: String, _ symbol: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: symbol)
                .scaledFont(OrderSize.body, weight: .medium)
                .frame(maxWidth: .infinity, minHeight: OrderSize.hit, alignment: .leading)
                .contentShape(Rectangle())
        }
        .foregroundStyle(Theme.accent)
    }
}

extension PurchaseOrder {
    /// Navigation only, never a merge. The email must explicitly name an order at the same merchant.
    func references(_ candidate: PurchaseOrder, number: String) -> Bool {
        guard isShipment, !candidate.isShipment, candidate.orderNumber == number,
              let merchant, !merchant.isEmpty, merchant == candidate.merchant else { return false }
        return possibleOrders?.contains(number) == true
    }
}
