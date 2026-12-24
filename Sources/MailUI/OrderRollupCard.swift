import MailCore
import SwiftUI

public enum OrderDestination: Hashable, Identifiable {
    case history
    case order(String)
    public var id: Self { self }
}

extension PurchaseOrder.Status {
    var title: String {
        switch self {
        case .confirmed: "Confirmed"
        case .processing: "Processing"
        case .shipped: "Shipped"
        case .inTransit: "In transit"
        case .outForDelivery: "Out for delivery"
        case .readyForPickup: "Ready for pickup"
        case .delivered: "Delivered"
        case .delayed: "Delayed"
        case .deliveryFailed: "Delivery failed"
        case .actionRequired: "Action required"
        case .partiallyShipped: "Partially shipped"
        case .partiallyDelivered: "Partially delivered"
        case .partiallyCancelled: "Partially canceled"
        case .cancelled: "Canceled"
        case .returnRequested: "Return requested"
        case .returned: "Returned"
        case .refunded: "Refunded"
        case .unknown: "Status unknown"
        }
    }

    var symbol: String {
        switch self {
        case .delayed, .deliveryFailed, .actionRequired: "exclamationmark.triangle"
        case .delivered: "checkmark.circle"
        case .shipped, .inTransit, .outForDelivery, .partiallyShipped, .partiallyDelivered: "truck.box"
        case .cancelled, .partiallyCancelled: "minus.circle"
        case .returnRequested, .returned, .refunded: "arrow.uturn.left.circle"
        case .readyForPickup: "bag"
        default: "shippingbox"
        }
    }

    var color: Color {
        switch self {
        case .delivered: Theme.good
        case .delayed, .actionRequired, .partiallyCancelled: Theme.warning
        case .deliveryFailed: Theme.danger
        default: Theme.ink
        }
    }

    var acceptsEstimate: Bool {
        switch self {
        case .confirmed, .processing, .shipped, .inTransit, .outForDelivery, .delayed,
             .partiallyShipped, .partiallyDelivered, .unknown: true
        default: false
        }
    }
}

extension PurchaseOrder {
    var isShipment: Bool { shipmentOnly == true }
    var seller: String {
        if let merchant, !merchant.isEmpty { return merchant }
        if let carrier = shipments.first?.carrier, !carrier.isEmpty { return carrier }
        return isShipment ? "Shipment" : "Order"
    }

    var shortNumber: String? {
        guard let number = orderNumber, !number.isEmpty else { return nil }
        return number.count > 6 ? "#…\(number.suffix(4))" : "#\(number)"
    }

    static func quantity(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return count == 1 ? "1 item" : "\(count) items"
    }

    var heading: String {
        if status == .unknown { return estimate.map { "Expected \($0)" } ?? (isShipment ? "Shipment" : "Order") }
        return status.title
    }

    /// Dates in the inbox must come from a shipping estimate. Receipt time belongs to the email.
    var rowStatus: String {
        if let estimate, status == .shipped || status == .inTransit || status == .confirmed {
            return "\(heading) · \(estimate)"
        }
        return heading
    }

    var estimate: String? {
        guard status.acceptsEstimate, !shipments.contains(where: \.hasConflictingDates) else { return nil }
        return eta
    }
}

extension PurchaseOrder.Shipment {
    var hasConflictingDates: Bool { Set(estimates ?? []).count > 1 }
}

extension OrderRollup {
    var rowDescription: String {
        if let name, !name.isEmpty { return name }
        let summary = order.itemSummary ?? PurchaseOrder.quantity(order.itemCount)
        let packages = order.shipments.count > 1 ? "\(order.shipments.count) packages" : nil
        let detail = [summary ?? order.shortNumber, packages].compactMap { $0 }.joined(separator: " · ")
        return detail.isEmpty ? (order.isShipment ? "Shipping email" : "Order details") : detail
    }

    func matches(_ text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let labels = [order.seller, name, rowDescription, order.orderNumber, order.itemSummary, order.status.title]
        return labels.contains { $0?.localizedCaseInsensitiveContains(query) == true }
            || order.shipments.contains { $0.tracking.localizedCaseInsensitiveContains(query) || $0.carrier.localizedCaseInsensitiveContains(query) }
            || order.messages.contains { $0.subject.localizedCaseInsensitiveContains(query) || $0.sender?.localizedCaseInsensitiveContains(query) == true }
    }
}

enum OrderSize {
    #if os(macOS)
    static let body: CGFloat = 13, small: CGFloat = 12, hit: CGFloat = 28, heading: CGFloat = 15
    #else
    static let body: CGFloat = 15, small: CGFloat = 13, hit: CGFloat = 44, heading: CGFloat = 17
    #endif
}

/// The card is independent of the generic rules. Collapsing it keeps its mail out of the message list.
public struct OrderRollupCard: View {
    let model: AccountModel
    let selected: OrderDestination?
    let open: (OrderDestination) -> Void

    public init(model: AccountModel, selected: OrderDestination? = nil, open: @escaping (OrderDestination) -> Void) {
        self.model = model
        self.selected = selected
        self.open = open
    }

    public var body: some View {
        let active = model.orders.filter(\.active)
        let unread = active.reduce(0) { $0 + $1.unreadEmailIds.count }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { model.ordersExpanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: model.ordersExpanded ? "chevron.down" : "chevron.right")
                            .scaledFont(OrderSize.small - 2, weight: .semibold).foregroundStyle(Theme.secondary)
                        Text("Orders & deliveries")
                            .scaledFont(OrderSize.body, weight: .semibold)
                        if unread > 0 {
                            Text("\(unread) unread")
                                .scaledFont(OrderSize.small - 1, weight: .semibold)
                                .foregroundStyle(Theme.emphasis)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Theme.unreadDot.opacity(0.13), in: Capsule())
                        }
                    }
                    .frame(minHeight: OrderSize.hit).contentShape(Rectangle())
                }
                .accessibilityValue(model.ordersExpanded ? "Expanded" : "Collapsed")
                Spacer(minLength: 0)
                Button { open(.history) } label: {
                    HStack(spacing: 3) {
                        Text("View all").scaledFont(OrderSize.small, weight: .medium)
                        Image(systemName: "chevron.right").scaledFont(OrderSize.small - 3)
                    }
                    .frame(minHeight: OrderSize.hit).contentShape(Rectangle())
                }
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("View all orders and deliveries, including archived")
            }
            .padding(.horizontal, 12)
            if model.ordersExpanded {
                if active.isEmpty {
                    Text("No active deliveries")
                        .scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
                        .padding(.horizontal, 14).padding(.bottom, 8)
                }
                // The Mac card sits outside the message scroller. Bound its height on busy accounts.
                ForEach(active.prefix(4)) { item in
                    Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 10)
                    OrderRow(model: model, item: item, compact: false) { open(.order(item.id)) }
                        .padding(.leading, 6).padding(.trailing, 4)
                        .background(selected == .order(item.id) ? Theme.selection : .clear)
                }
                if active.count > 4 {
                    Button("View \(active.count - 4) more") { open(.history) }
                        .scaledFont(OrderSize.small, weight: .medium).foregroundStyle(Theme.accent)
                        .frame(minHeight: OrderSize.hit).padding(.leading, 14)
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.ink)
        .padding(.vertical, 4)
        .background(Theme.fill.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.hairline))
    }
}

struct OrderRow: View {
    let model: AccountModel
    let item: OrderRollup
    let compact: Bool
    let open: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 6) {
                    Circle().fill(item.unread ? Theme.unreadDot : .clear).frame(width: 5, height: 5)
                    Image(systemName: item.order.status.symbol)
                        .scaledFont(OrderSize.body).foregroundStyle(item.order.status == .delivered ? Theme.good : Theme.secondary)
                        .frame(width: 18).accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        #if os(macOS)
                        if !compact {
                            HStack(spacing: 10) { seller; summary; Spacer(minLength: 0); status }
                                .lineLimit(1)
                        }
                        #endif
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) { seller; Spacer(minLength: 0); status }
                            summary.lineLimit(1)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            seller.lineLimit(1)
                            summary.lineLimit(1)
                            status.fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(minHeight: OrderSize.hit)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .accessibilityValue(item.unread ? "Unread" : "Read")
            if item.active && model.access.canDismiss {
                Button { model.archiveOrder(item) } label: {
                    Image(systemName: "archivebox")
                        .scaledFont(OrderSize.body).foregroundStyle(Theme.secondary)
                        .frame(width: OrderSize.hit, height: OrderSize.hit)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Archive \(item.order.seller), \(item.rowDescription)")
                .help("Archive all inbox emails for this \(item.order.isShipment ? "shipment" : "order")")
            }
        }
        .buttonStyle(.plain)
    }

    private var weight: Font.Weight { item.unread ? .bold : .regular }

    private var seller: some View {
        Text(item.order.displaySeller).scaledFont(OrderSize.body, weight: weight).foregroundStyle(Theme.ink)
    }
    private var summary: some View {
        Text(item.rowDescription).scaledFont(OrderSize.small, weight: weight).foregroundStyle(Theme.secondary)
    }
    private var status: some View {
        Text(item.order.rowStatus).scaledFont(OrderSize.small, weight: weight).foregroundStyle(item.order.status.color)
            .layoutPriority(1)
    }
}
