import Foundation

/// A mailbox-local projection from Email.triage.order. An order can span several
/// threads and carriers. Only the server decides which messages belong together.
public struct PurchaseOrder: Codable, Hashable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case confirmed, processing, shipped, inTransit, outForDelivery, delivered, delayed, deliveryFailed
        case readyForPickup, actionRequired, partiallyShipped, partiallyDelivered, partiallyCancelled
        case cancelled, returnRequested, returned, refunded, unknown

        public init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    public struct Shipment: Codable, Hashable, Sendable {
        public var carrier: String
        public var tracking: String
        public var status: Status
        public var eta: String?
        var trackingUrl: String?
        public var itemSummary: String?
        public var itemCount: Int?
        public var estimates: [String]?

        public var trackingLink: URL? {
            let hosts = ["UPS": "www.ups.com", "USPS": "tools.usps.com", "FedEx": "www.fedex.com", "DHL": "www.dhl.com"]
            guard let url = PurchaseOrder.link(trackingUrl), let host = hosts[carrier],
                  url.host()?.lowercased() == host else { return nil }
            return url
        }
    }

    public struct Message: Codable, Hashable, Sendable {
        public var emailId: String
        public var threadId: String
        public var subject: String
        public var receivedAt: Date
        public var status: Status
        public var sender: String?
        public var eta: String?
        public var tracking: [String]?
    }

    public var id: String
    public var merchant: String?
    public var orderNumber: String?
    public var status: Status
    public var itemCount: Int?
    public var total: String?
    var orderUrl: String?
    public var eta: String?
    public var shipments: [Shipment]
    public var messages: [Message]
    public var truncated: Bool?
    public var shipmentOnly: Bool?
    public var partial: Bool?
    public var itemSummary: String?
    public var possibleOrders: [String]?
    public var version: Int?

    public var orderLink: URL? { Self.link(orderUrl) }

    private static func link(_ text: String?) -> URL? {
        guard let text, text.utf8.count <= 1024, !text.contains("\\"),
              let url = URL(string: text, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              let host = url.host(), !host.contains("%"), Links.action(url) == .browser(url)
        else { return nil }
        return url
    }
}
