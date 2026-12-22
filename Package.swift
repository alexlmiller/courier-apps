// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "courier",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "PushCrypto", targets: ["PushCrypto"]),
        .library(name: "MailCore", targets: ["MailCore"]),
        .library(name: "MailUI", targets: ["MailUI"]),
        .executable(name: "CourierMac", targets: ["CourierMac"]),
        .executable(name: "CourieriOS", targets: ["CourieriOS"]),
        .executable(name: "CourierNotifications", targets: ["CourierNotifications"]),
        .executable(name: "CourierNotificationContent", targets: ["CourierNotificationContent"]),
        .executable(name: "courier-bench", targets: ["CourierBench"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        .target(name: "PushCrypto", dependencies: ["MailCore"]),
        .target(name: "MailCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "MailUI", dependencies: ["MailCore", "PushCrypto"]),
        .executableTarget(name: "CourierMac", dependencies: ["MailCore", "MailUI"]),
        .executableTarget(name: "CourieriOS", dependencies: ["MailCore", "MailUI"]),
        .executableTarget(name: "CourierNotifications", dependencies: ["MailCore", "PushCrypto"]),
        // NSExtensionMain finds the content extension's context class in UserNotificationsUI only if it is linked.
        .executableTarget(name: "CourierNotificationContent", dependencies: ["MailCore"],
                          linkerSettings: [.linkedFramework("UserNotificationsUI", .when(platforms: [.iOS]))]),
        .executableTarget(name: "CourierBench", dependencies: ["MailCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "MailCoreTests", dependencies: [
            "MailCore", "MailUI", "PushCrypto", .target(name: "CourierMac", condition: .when(platforms: [.macOS])),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
