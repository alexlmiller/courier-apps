import Foundation
import MailCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension MeetingLink {
    /// Opens a meeting or web link. Direct Zoom join URLs invoke the Zoom app when installed
    /// (`zoommtg://` on macOS, `zoomus://` on iOS), and Google Meet join URLs invoke an installed
    /// Google Meet app (macOS Chromium PWA / Safari Web App; iOS Universal Link or `gmeet://`),
    /// falling back to the original HTTPS URL otherwise. Refuses any URL that fails Courier's
    /// external link policy (`Links.action`).
    @MainActor
    public static func open(_ url: URL) {
        #if os(macOS)
        open(
            url,
            schemes: [.desktop, .mobile],
            canOpen: { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil },
            launch: { NSWorkspace.shared.open($0) },
            openMeetApp: openMacGoogleMeetApp(_:)
        )
        #else
        guard Links.action(url) == .browser(url) else { return }
        let zoomCandidates = zoomAppURLs(for: url, schemes: [.mobile, .desktop])
        if let appURL = zoomCandidates.first(where: { UIApplication.shared.canOpenURL($0) }) {
            UIApplication.shared.open(appURL, options: [:]) { opened in
                if !opened {
                    Task { @MainActor in
                        UIApplication.shared.open(url)
                    }
                }
            }
            return
        }
        if isGoogleMeetURL(url) {
            UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
                guard !opened else { return }
                Task { @MainActor in
                    if let gmeet = googleMeetAppURL(for: url), UIApplication.shared.canOpenURL(gmeet) {
                        UIApplication.shared.open(gmeet, options: [:]) { schemeOpened in
                            if !schemeOpened {
                                Task { @MainActor in
                                    UIApplication.shared.open(url)
                                }
                            }
                        }
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
            }
            return
        }
        if let nativeURL = teamsAppURL(for: url) ?? webexAppURL(for: url),
           UIApplication.shared.canOpenURL(nativeURL) {
            UIApplication.shared.open(nativeURL, options: [:]) { opened in
                if !opened {
                    Task { @MainActor in
                        UIApplication.shared.open(url)
                    }
                }
            }
            return
        }
        UIApplication.shared.open(url)
        #endif
    }

    static func open(
        _ url: URL,
        schemes: [ZoomScheme],
        canOpen: (URL) -> Bool,
        launch: (URL) -> Bool,
        openMeetApp: (URL) -> Bool = { _ in false }
    ) {
        guard Links.action(url) == .browser(url) else { return }
        for appURL in zoomAppURLs(for: url, schemes: schemes) where canOpen(appURL) {
            if launch(appURL) { return }
        }
        if isGoogleMeetURL(url), openMeetApp(url) {
            return
        }
        if let teamsURL = teamsAppURL(for: url), canOpen(teamsURL), launch(teamsURL) {
            return
        }
        if let webexURL = webexAppURL(for: url), canOpen(webexURL), launch(webexURL) {
            return
        }
        _ = launch(url)
    }

    #if os(macOS)
    private enum MacGoogleMeetApp {
        case chromiumPWA(ChromiumPWAConfig, hostBrowserURL: URL)
        case safariWebApp(URL)
    }

    /// Launches an installed macOS Google Meet PWA (Chromium-based or Safari Web App) directly at
    /// `url`. Returns `true` when an installed Meet app was found and launch was initiated (with
    /// async fallback to the default browser if launch reports an error).
    @MainActor
    private static func openMacGoogleMeetApp(_ url: URL) -> Bool {
        guard let target = findMacGoogleMeetApp() else { return false }
        switch target {
        case .chromiumPWA(let pwa, let hostBrowserURL):
            guard let args = chromiumPWALaunchArguments(for: pwa, url: url) else { return false }
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.activates = true
            config.arguments = args
            NSWorkspace.shared.openApplication(at: hostBrowserURL, configuration: config) { _, error in
                if error != nil {
                    Task { @MainActor in NSWorkspace.shared.open(url) }
                }
            }
            return true
        case .safariWebApp(let appURL):
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, error in
                if error != nil {
                    Task { @MainActor in NSWorkspace.shared.open(url) }
                }
            }
            return true
        }
    }

    private static func findMacGoogleMeetApp() -> MacGoogleMeetApp? {
        for bundleId in googleMeetChromiumBundleIDs {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId),
               let match = inspectMacGoogleMeetApp(at: appURL) {
                return match
            }
        }
        let fm = FileManager.default
        let userApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let searchDirs = [
            userApps.appendingPathComponent("Chrome Apps.localized", isDirectory: true),
            userApps.appendingPathComponent("Edge Apps.localized", isDirectory: true),
            userApps.appendingPathComponent("Brave Browser Apps.localized", isDirectory: true),
            userApps.appendingPathComponent("Web Apps", isDirectory: true),
            userApps,
            URL(fileURLWithPath: "/Applications", isDirectory: true),
        ]
        for dir in searchDirs {
            guard let entries = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                if let match = inspectMacGoogleMeetApp(at: entry) {
                    return match
                }
            }
        }
        return nil
    }

    private static func inspectMacGoogleMeetApp(at appURL: URL) -> MacGoogleMeetApp? {
        guard let info = Bundle(url: appURL)?.infoDictionary else { return nil }
        if let pwa = googleMeetChromiumConfig(fromInfoDictionary: info),
           let hostBrowserURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: pwa.hostBundleIdentifier) {
            return .chromiumPWA(pwa, hostBrowserURL: hostBrowserURL)
        }
        if isGoogleMeetSafariWebApp(infoDictionary: info) {
            return .safariWebApp(appURL)
        }
        return nil
    }
    #endif
}
