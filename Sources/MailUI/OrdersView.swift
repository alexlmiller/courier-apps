import MailCore
import SwiftUI

private enum OrderPage: Hashable {
    case summary, details, emails
    case package(carrier: String, tracking: String)
}

private struct OrderRoute: Hashable {
    let id: String
    var page: OrderPage = .summary
}

/// Only keep stable identifiers on the stack. A sync can reorder shipments, change status
/// or reassign a tracking number while the sheet is open.
public struct OrdersView: View {
    let model: AccountModel
    let close: () -> Void
    @State private var path: [OrderRoute]
    @State private var search = ""

    public init(model: AccountModel, destination: OrderDestination, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        switch destination {
        case .history: _path = State(initialValue: [])
        case .order(let id): _path = State(initialValue: [OrderRoute(id: id)])
        }
    }

    private func open(_ id: String) {
        if let index = path.firstIndex(where: { $0.id == id }) {
            path.removeSubrange(index...)
        }
        path.append(OrderRoute(id: id))
    }

    private var backTitle: String {
        guard let parent = path.dropLast().last else { return "Orders" }
        if parent.page == .details { return "Order details" }
        guard let item = model.orders.first(where: { $0.id == parent.id }) else { return "Back" }
        return item.name ?? item.order.displaySeller
    }

    public var body: some View {
        let route = path.last
        let item = route.flatMap { route in model.orders.first { $0.id == route.id } }
        VStack(spacing: 0) {
            toolbar(item)
            ScrollView {
                if let route {
                    if let item {
                        OrderInspector(model: model, item: item, page: route.page, push: { page in
                            path.append(OrderRoute(id: item.id, page: page))
                        }, jump: open)
                        .padding(.horizontal, DeliverySize.inset)
                    } else {
                        ContentUnavailableView("Order unavailable", systemImage: "shippingbox")
                    }
                } else {
                    history
                }
            }
            .id(route)
            .scrollDismissesKeyboard(.interactively)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.ink)
        .padding(.top, 8)
    }

    private func toolbar(_ item: OrderRollup?) -> some View {
        HStack(spacing: 2) {
            if !path.isEmpty {
                Button { path.removeLast() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left").fontWeight(.semibold)
                        Text(backTitle).lineLimit(1)
                    }
                    .foregroundStyle(Theme.accent)
                    .frame(minHeight: DeliverySize.control).contentShape(Rectangle())
                }
            }
            Spacer(minLength: 6)
            if let item, model.access.canDismiss, item.active || item.canRestore {
                let label = item.active ? (item.order.isShipment ? "Archive shipment" : "Archive order") : "Move to Inbox"
                Button {
                    if item.active {
                        model.archiveOrder(item)
                        path.removeAll()
                    } else {
                        model.restoreOrder(item)
                    }
                } label: {
                    Image(systemName: item.active ? "archivebox" : "tray.and.arrow.down")
                        .scaledFont(DeliverySize.icon)
                        .frame(width: DeliverySize.control, height: DeliverySize.control)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(label).help(label)
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .scaledFont(OrderSize.small - 1, weight: .medium)
                    .foregroundStyle(Theme.secondary)
                    .frame(width: DeliverySize.close, height: DeliverySize.close)
                    .background(Theme.fill, in: Circle())
                    .frame(width: DeliverySize.control, height: DeliverySize.control)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close orders and deliveries").help("Close")
        }
        .scaledFont(DeliverySize.body, weight: .medium)
        .padding(.leading, DeliverySize.inset - 3)
        .padding(.trailing, DeliverySize.inset - 9)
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
                OrderRow(model: model, item: item, compact: true) { open(item.id) }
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

private enum DeliverySize {
    #if os(macOS)
    static let inset: CGFloat = 20, body: CGFloat = 14, title: CGFloat = 25, row: CGFloat = 51
    static let control: CGFloat = 33, close: CGFloat = 24, icon: CGFloat = 16, art: CGFloat = 56
    #else
    static let inset: CGFloat = 22, body: CGFloat = 16, title: CGFloat = 29, row: CGFloat = 60
    static let control: CGFloat = 44, close: CGFloat = 28, icon: CGFloat = 19, art: CGFloat = 64
    #endif
}

private struct OrderInspector: View {
    let model: AccountModel
    let item: OrderRollup
    let page: OrderPage
    let push: (OrderPage) -> Void
    let jump: (String) -> Void
    private var order: PurchaseOrder { item.order }
    private struct Reading: Identifiable {
        let message: PurchaseOrder.Message
        var id: String { message.emailId }
    }
    @State private var reading: Reading?
    @State private var editingName = false
    @State private var name = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: page == .summary ? 0 : 14) {
            switch page {
            case .summary: summary
            case .details: details
            case .emails:
                title(order.messages.count == 1 ? "1 email" : "\(order.messages.count) emails")
                messageList
            case .package(let carrier, let tracking):
                if let shipment = order.shipments.first(where: { $0.carrier == carrier && $0.tracking == tracking }) {
                    package(shipment)
                } else {
                    ContentUnavailableView("Package unavailable", systemImage: "shippingbox")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 22)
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

    private func title(_ text: String) -> some View {
        Text(text).scaledFont(DeliverySize.title, weight: .semibold, design: Theme.titleDesign)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private var identity: some View {
        Button { push(.details) } label: {
            HStack(spacing: 6) {
                Text(item.name ?? order.displaySeller).scaledFont(DeliverySize.body, weight: .semibold)
                    .lineLimit(1).truncationMode(.tail)
                if let number = order.shortNumber {
                    Text(number).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Image(systemName: "chevron.down").scaledFont(OrderSize.small - 3, weight: .medium)
                    .foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
                if let total = order.total {
                    Text(total).monospacedDigit().lineLimit(1).layoutPriority(1)
                }
            }
            .scaledFont(OrderSize.small + 1)
            .frame(minHeight: DeliverySize.control).contentShape(Rectangle())
        }
        .accessibilityHint("Show order details, confirmation and name")
        .help("Order details")
    }

    @ViewBuilder private var summary: some View {
        identity
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 5) {
                title(order.deliveryHeadline)
                if let subtitle = order.deliverySubtitle {
                    Text(subtitle).scaledFont(OrderSize.small + 1).foregroundStyle(Theme.secondary)
                }
            }
            Spacer(minLength: 0)
            DeliveryIllustration(status: order.status)
                .frame(width: DeliverySize.art, height: DeliverySize.art * 0.68)
                .accessibilityHidden(true)
        }
        .padding(.top, 12).padding(.bottom, 20)
        ForEach(order.shipments, id: \.self) { shipment in
            row(order.packageTitle(shipment), value: order.packageSummary(shipment),
                warning: shipment.hasConflictingDates) {
                push(.package(carrier: shipment.carrier, tracking: shipment.tracking))
            }
        }
        let count = order.messages.count
        let unread = item.unreadEmailIds.count
        row(count == 1 ? "1 email" : "\(count) emails", value: unread > 0 ? "\(unread) unread" : nil,
            mail: true) { push(.emails) }
            .padding(.top, 8)
        if !item.active {
            Text("Archived").scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
        }
    }

    private func row(_ label: String, value: String?, warning: Bool = false, mail: Bool = false,
                     perform: @escaping () -> Void) -> some View {
        let unread = mail && item.unread
        let primary = HStack(spacing: 7) {
            if unread { Circle().fill(Theme.unreadDot).frame(width: 7, height: 7) }
            Text(label).scaledFont(DeliverySize.body, weight: unread ? .bold : mail ? .regular : .semibold)
        }
        let secondary = Text(value ?? "").scaledFont(OrderSize.small + 1)
            .foregroundStyle(warning ? Theme.warning : Theme.secondary)
        return VStack(spacing: 0) {
            orderRule
            Button(action: perform) {
                HStack(spacing: 10) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            primary
                            Spacer(minLength: 0)
                            if value != nil { secondary }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            primary
                            if value != nil { secondary }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "chevron.right").scaledFont(OrderSize.small - 1, weight: .medium)
                        .foregroundStyle(Theme.secondary)
                }
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: DeliverySize.row)
                .contentShape(Rectangle())
            }
        }
    }

    @ViewBuilder private var details: some View {
        title(order.isShipment ? "Shipment details" : "Order details")
        fact(order.isShipment ? "Sender" : "Merchant", order.seller)
        if let number = order.orderNumber, !number.isEmpty {
            fact("Order", "#\(number)")
        }
        if let total = order.total { fact("Total", total) }
        if let items = order.itemSummary ?? PurchaseOrder.quantity(order.itemCount) {
            fact("Items", items)
        }
        if let eta = order.estimate { fact("Expected", eta) }
        if order.partial == true || order.truncated == true {
            Text("Some package details may be missing.").scaledFont(OrderSize.small).foregroundStyle(Theme.secondary)
        }
        action(item.name ?? "Add a name", "pencil") {
            name = item.name ?? ""
            editingName = true
        }
        if let url = order.orderLink, let host = url.host() {
            action("View on \(host)", "arrow.up.right") { openURL(url) }
        }
        if let confirmation = order.messages.last(where: { $0.status == .confirmed }) {
            action("Order confirmation", "doc.text") { reading = Reading(message: confirmation) }
        } else if order.isShipment, let message = order.messages.last {
            action("Shipping email", "envelope") { reading = Reading(message: message) }
        }
        references
    }

    private func fact(_ key: String, _ value: String) -> some View {
        VStack(spacing: 12) {
            orderRule
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(key).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text(value).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .scaledFont(DeliverySize.body - 1)
        }
    }

    @ViewBuilder private func package(_ shipment: PurchaseOrder.Shipment) -> some View {
        let events = order.messages.filter { $0.tracking?.contains(shipment.tracking) == true }
        VStack(alignment: .leading, spacing: 4) {
            title(shipment.carrier.isEmpty ? "Package" : shipment.carrier)
            Text(shipment.status.title).scaledFont(DeliverySize.body).foregroundStyle(Theme.secondary)
        }
        if !shipment.tracking.isEmpty {
            orderRule
            Button {
                Pasteboard.copy(shipment.tracking)
                model.show(notice: "Tracking number copied")
            } label: {
                HStack {
                    Text("Tracking").foregroundStyle(Theme.secondary)
                    Spacer(minLength: 0)
                    Text("…\(shipment.tracking.suffix(6))").monospacedDigit()
                    Image(systemName: "doc.on.doc").foregroundStyle(Theme.accent)
                }
                .scaledFont(DeliverySize.body - 1)
                .frame(minHeight: OrderSize.hit).contentShape(Rectangle())
            }
            .accessibilityLabel("Copy tracking number ending in \(shipment.tracking.suffix(6))")
        }
        if let items = shipment.itemSummary ?? PurchaseOrder.quantity(shipment.itemCount) {
            fact("Items", items)
        }
        if shipment.hasConflictingDates {
            OrderHeading(title: "Delivery estimates")
            ForEach(Array(Set(shipment.estimates ?? [])).sorted(), id: \.self) { estimate in
                let sources = Set(events.filter { $0.eta == estimate }.compactMap(\.sender))
                fact(sources.isEmpty ? "Estimate" : sources.sorted().joined(separator: ", "), estimate)
            }
        } else if shipment.status.acceptsEstimate, let eta = shipment.eta {
            fact("Expected", eta)
        }
        if let url = shipment.trackingLink {
            orderRule
            action("Track with \(shipment.carrier)", "arrow.up.right") { openURL(url) }
        }
        if !events.isEmpty {
            OrderHeading(title: "Package history")
            ForEach(events, id: \.emailId) { message in
                messageRow(message)
                orderRule
            }
        }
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

/// The small delivery drawing replaces the repeated status symbols on individual package rows.
private struct DeliveryIllustration: View {
    let status: PurchaseOrder.Status

    var body: some View {
        if status.symbol == "truck.box" {
            Canvas { context, size in
                context.scaleBy(x: size.width / 78, y: size.height / 54)
                let ink = GraphicsContext.Shading.color(Theme.accent)
                var lines = Path()
                lines.addLines([CGPoint(x: 13, y: 37), CGPoint(x: 13, y: 10),
                                CGPoint(x: 50, y: 10), CGPoint(x: 50, y: 37)])
                lines.addLines([CGPoint(x: 50, y: 16), CGPoint(x: 63, y: 16),
                                CGPoint(x: 71, y: 28), CGPoint(x: 71, y: 37), CGPoint(x: 13, y: 37)])
                lines.addLines([CGPoint(x: 50, y: 26), CGPoint(x: 69, y: 26)])
                lines.addLines([CGPoint(x: 58, y: 16), CGPoint(x: 58, y: 26)])
                lines.addLines([CGPoint(x: 13, y: 31), CGPoint(x: 50, y: 31)])
                lines.addLines([CGPoint(x: 25, y: 20), CGPoint(x: 37, y: 20)])
                lines.addLines([CGPoint(x: 33, y: 16), CGPoint(x: 37, y: 20), CGPoint(x: 33, y: 24)])
                context.fill(Path(CGRect(x: 16, y: 13, width: 31, height: 15)), with: .color(Theme.accent.opacity(0.22)))
                context.stroke(lines, with: ink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                for x in [22, 59] {
                    let wheel = Path(ellipseIn: CGRect(x: x - 5, y: 32, width: 10, height: 10))
                    context.fill(wheel, with: .color(Theme.ground))
                    context.stroke(wheel, with: ink, lineWidth: 1.7)
                    context.fill(Path(ellipseIn: CGRect(x: x - 1, y: 36, width: 2, height: 2)), with: ink)
                }
                var speed = Path()
                speed.addLines([CGPoint(x: 4, y: 20), CGPoint(x: 10, y: 20)])
                speed.addLines([CGPoint(x: 1, y: 26), CGPoint(x: 8, y: 26)])
                speed.addLines([CGPoint(x: 5, y: 32), CGPoint(x: 9, y: 32)])
                speed.addLines([CGPoint(x: 5, y: 44), CGPoint(x: 74, y: 44)])
                context.stroke(speed, with: .color(Theme.accent.opacity(0.45)), lineWidth: 1.5)
            }
        } else {
            Image(systemName: status.symbol)
                .resizable().scaledToFit().padding(4).fontWeight(.light)
                .foregroundStyle(status == .delivered ? Theme.good : Theme.accent)
        }
    }
}
