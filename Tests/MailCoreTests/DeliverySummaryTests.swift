import Testing
@testable import MailCore
@testable import MailUI

@Suite struct DeliverySummaryTests {
    private var order: PurchaseOrder {
        PurchaseOrder(id: "test", merchant: "MAKER | Affordable tools for every home", status: .outForDelivery, shipments: [
            .init(carrier: "USPS", tracking: "1234567890", status: .outForDelivery, eta: "Tue", estimates: ["Mon", "Tue"]),
            .init(carrier: "FedEx", tracking: "0987654321", status: .outForDelivery, eta: "December 29, 2026")
        ], messages: [])
    }

    @Test func oneStatusWithSeparateEstimates() {
        let item = order
        #expect(item.displaySeller == "MAKER")
        #expect(item.seller == "MAKER | Affordable tools for every home")
        #expect(item.deliveryHeadline == "Out for delivery")
        #expect(item.deliverySubtitle == "2 packages")
        #expect(item.packageTitle(item.shipments[0]) == "USPS")
        #expect(item.packageSummary(item.shipments[0]) == "Estimates differ")
        #expect(item.packageSummary(item.shipments[1]) == "Est. Dec 29")
        #expect(item.shipments[1].eta == "December 29, 2026")
    }

    @Test func merchantNamesAreNotSplitOnPunctuationAlone() {
        var item = order
        for name in ["North-West", "Hardware | Tools", "Design | Supply Company of New York", "A & B"] {
            item.merchant = name
            #expect(item.displaySeller == name)
        }
        item.merchant = nil
        #expect(item.displaySeller == "USPS")
    }

    @Test func partialDeliveryRequiresReliableCount() {
        var item = order
        item.status = .partiallyDelivered
        item.shipments[0].status = .delivered
        item.shipments[0].estimates = nil
        item.shipments[1].status = .inTransit
        #expect(item.deliveryHeadline == "1 of 2 delivered")
        #expect(item.deliverySubtitle == nil)
        #expect(item.packageSummary(item.shipments[0]) == "Delivered")
        #expect(item.packageSummary(item.shipments[1]) == "In transit")
        item.partial = true
        #expect(item.deliveryHeadline == "Partially delivered")
        item.partial = false
        item.truncated = true
        #expect(item.deliveryHeadline == "Partially delivered")
        item.truncated = false
        item.status = .deliveryFailed
        item.shipments[1].status = .deliveryFailed
        item.shipments[1].estimates = ["Mon", "Wed"]
        #expect(item.deliveryHeadline == "Delivery failed")
        #expect(item.packageSummary(item.shipments[1]) == "Delivery failed · Estimates differ")
    }

    @Test func repeatedCarriersStayDistinct() {
        var item = order
        item.shipments[1].carrier = "USPS"
        #expect(item.packageTitle(item.shipments[0]) == "USPS …567890")
        #expect(item.packageTitle(item.shipments[1]) == "USPS …654321")
        item.shipments[1].tracking = "4321567890"
        #expect(item.packageTitle(item.shipments[0]) != item.packageTitle(item.shipments[1]))
    }

    @Test func sparseOrdersDoNotInventTrackingOrDates() {
        var item = order
        item.shipments = []
        item.status = .shipped
        #expect(item.deliveryHeadline == "Shipped")
        #expect(item.deliverySubtitle == "No tracking details in email")
        item.eta = "2027-01-04"
        #expect(item.deliverySubtitle == "Est. Jan 4")
        item.eta = "January 4, 2027 by 8 pm"
        #expect(item.deliverySubtitle == "Est. January 4, 2027 by 8 pm")
        item.eta = "04/05"
        #expect(item.deliverySubtitle == "Est. 04/05")
        item.status = .unknown
        #expect(item.deliveryHeadline == "Expected 04/05")
        #expect(item.deliverySubtitle == nil)
    }

    @Test func identicalFinalStatesSuppressStaleEstimates() {
        var item = order
        item.shipments.removeFirst()
        item.status = .delivered
        item.shipments[0].status = .delivered
        #expect(item.deliveryHeadline == "Delivered")
        #expect(item.deliverySubtitle == "1 package")
        #expect(item.packageSummary(item.shipments[0]) == nil)
    }
}
