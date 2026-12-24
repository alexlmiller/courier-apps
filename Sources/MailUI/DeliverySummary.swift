import Foundation
import MailCore

extension PurchaseOrder {
    /// Remove a tagline only for display. The full sender name still identifies the merchant in details and search.
    var displaySeller: String {
        guard let merchant, let divider = merchant.range(of: " | ") else { return seller }
        let brand = merchant[..<divider.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let tagline = merchant[divider.upperBound...].lowercased().split(whereSeparator: \.isWhitespace)
        guard !brand.isEmpty, tagline.count >= 4, let first = tagline.first,
              ["affordable", "best", "premium", "official", "shop", "discover"].contains(String(first)) else { return seller }
        return brand
    }

    /// A partial projection can contain every *known* parcel and still omit part of the purchase.
    private var deliveredProgress: String? {
        guard status == .partiallyDelivered, partial != true, truncated != true else { return nil }
        let delivered = shipments.count { $0.status == .delivered }
        guard delivered > 0, delivered < shipments.count else { return nil }
        return "\(delivered) of \(shipments.count) delivered"
    }

    var deliveryHeadline: String { deliveredProgress ?? heading }

    var deliverySubtitle: String? {
        if shipments.isEmpty {
            if let estimate { return status == .unknown ? nil : "Est. \(estimate.deliveryDateLabel)" }
            return "No tracking details in email"
        }
        if partial == true || truncated == true { return "Some package details may be missing" }
        if deliveredProgress != nil { return nil }
        return shipments.count == 1 ? "1 package" : "\(shipments.count) packages"
    }

    func packageTitle(_ shipment: Shipment) -> String {
        let carrier = shipment.carrier.isEmpty ? "Package" : shipment.carrier
        let peers = shipments.filter { $0.carrier == shipment.carrier }
        guard peers.count > 1 else { return carrier }
        let suffix = shipment.tracking.suffix(6)
        if shipment.tracking.count > 6, !peers.contains(where: { $0.tracking != shipment.tracking && $0.tracking.suffix(6) == suffix }) {
            return "\(carrier) …\(suffix)"
        }
        guard let index = peers.firstIndex(of: shipment) else { return carrier }
        return "\(carrier) \(index + 1)"
    }

    func packageSummary(_ shipment: Shipment) -> String? {
        let mixed = shipments.contains { $0.status != shipment.status }
        let state = mixed || shipment.status != status ? shipment.status.title : nil
        if shipment.hasConflictingDates {
            return state.map { "\($0) · Estimates differ" } ?? "Estimates differ"
        }
        if let state { return state }
        guard shipment.status.acceptsEstimate, shipment.status != .delayed,
              let eta = shipment.eta, !eta.isEmpty, !(status == .unknown && eta == estimate) else { return nil }
        return "Est. \(eta.deliveryDateLabel)"
    }
}

private extension String {
    /// Shorten exact calendar dates only. Keep relative dates, windows and ambiguous numeric formats verbatim.
    var deliveryDateLabel: String {
        for format in Self.deliveryDateFormats {
            if let day = format.date(from: self), format.string(from: day) == self {
                return Self.shortDeliveryDate.string(from: day)
            }
        }
        return self
    }

    static func deliveryDateFormat(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = pattern
        return formatter
    }

    static let deliveryDateFormats = ["MMMM d, yyyy", "MMM d, yyyy", "yyyy-MM-dd", "MMMM d"].map(deliveryDateFormat)
    static let shortDeliveryDate = deliveryDateFormat("MMM d")
}
