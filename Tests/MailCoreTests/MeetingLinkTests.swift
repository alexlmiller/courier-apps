import Foundation
import Testing
@testable import MailCore
@testable import MailUI

@Suite("MeetingLink")
struct MeetingLinkTests {
    @Test("standard zoom.us /j/ links convert for macOS and iOS")
    func standardJoinLinks() throws {
        let plain = try #require(URL(string: "https://zoom.us/j/1234567890"))
        #expect(MeetingLink.zoomAppURL(for: plain, scheme: .desktop)?.absoluteString
            == "zoommtg://zoom.us/join?action=join&confno=1234567890")
        #expect(MeetingLink.zoomAppURL(for: plain, scheme: .mobile)?.absoluteString
            == "zoomus://zoom.us/join?action=join&confno=1234567890")

        let withPwd = try #require(URL(string: "https://us02web.zoom.us/j/81234567890?pwd=AbCdEf123_x-y.1&from=addon"))
        #expect(MeetingLink.zoomAppURL(for: withPwd, scheme: .desktop)?.absoluteString
            == "zoommtg://us02web.zoom.us/join?action=join&confno=81234567890&pwd=AbCdEf123_x-y.1")
        #expect(MeetingLink.zoomAppURL(for: withPwd, scheme: .mobile)?.absoluteString
            == "zoomus://us02web.zoom.us/join?action=join&confno=81234567890&pwd=AbCdEf123_x-y.1")
    }

    @Test("corporate subdomains, zoomgov.com, zoom.com, trailing slashes, fragments, and hyphenated IDs")
    func hostAndPathVariants() throws {
        let corp = try #require(URL(string: "https://ACME.Zoom.US/J/98765432101/?PWD=secret#success"))
        #expect(MeetingLink.zoomAppURL(for: corp, scheme: .desktop)?.absoluteString
            == "zoommtg://acme.zoom.us/join?action=join&confno=98765432101&pwd=secret")

        let gov = try #require(URL(string: "https://agency.zoomgov.com/j/1601234567?pwd=xyz"))
        #expect(MeetingLink.zoomAppURL(for: gov, scheme: .desktop)?.absoluteString
            == "zoommtg://agency.zoomgov.com/join?action=join&confno=1601234567&pwd=xyz")

        let zoomCom = try #require(URL(string: "https://zoom.com/j/123-456-7890?pwd=abc"))
        #expect(MeetingLink.zoomAppURL(for: zoomCom, scheme: .desktop)?.absoluteString
            == "zoommtg://zoom.us/join?action=join&confno=1234567890&pwd=abc")

        let wc1 = try #require(URL(string: "https://us06web.zoom.us/wc/join/81234567890?pwd=xyz"))
        #expect(MeetingLink.zoomAppURL(for: wc1, scheme: .desktop)?.absoluteString
            == "zoommtg://us06web.zoom.us/join?action=join&confno=81234567890&pwd=xyz")

        let wc2 = try #require(URL(string: "https://us06web.zoom.us/wc/81234567890/join?pwd=xyz"))
        #expect(MeetingLink.zoomAppURL(for: wc2, scheme: .desktop)?.absoluteString
            == "zoommtg://us06web.zoom.us/join?action=join&confno=81234567890&pwd=xyz")
    }

    @Test("webinar links require a registration token tk")
    func webinarHandling() throws {
        let registered = try #require(URL(string: "https://us02web.zoom.us/w/81234567890?tk=tok123&pwd=abc"))
        #expect(MeetingLink.zoomAppURL(for: registered, scheme: .desktop)?.absoluteString
            == "zoommtg://us02web.zoom.us/join?action=join&confno=81234567890&pwd=abc&tk=tok123")

        let unregistered = try #require(URL(string: "https://us02web.zoom.us/w/81234567890?pwd=abc"))
        #expect(MeetingLink.zoomAppURL(for: unregistered, scheme: .desktop) == nil)
    }

    @Test("passcodes and display names with special characters are safely percent-encoded")
    func queryEncodingSafety() throws {
        let url = try #require(URL(string: "https://zoom.us/j/1234567890?pwd=a%2Bb%26c%3Dd&uname=Alex%20Miller&empty="))
        let out = try #require(MeetingLink.zoomAppURL(for: url, scheme: .desktop))
        #expect(out.absoluteString == "zoommtg://zoom.us/join?action=join&confno=1234567890&pwd=a%2Bb%26c%3Dd&uname=Alex%20Miller")
    }

    @Test("non-join Zoom paths, non-Zoom hosts, and unsafe URLs return nil")
    func rejectedURLs() throws {
        let cases = [
            "https://meet.google.com/abc-defg-hij",
            "https://teams.microsoft.com/l/meetup-join/123",
            "https://zoom.us/my/exampleuser",
            "https://us02web.zoom.us/s/81234567890?zak=secret",
            "https://us02web.zoom.us/rec/share/abcdef",
            "https://us02web.zoom.us/meeting/register/tZabcdef",
            "https://zoom.us/j/notanumber",
            "https://zoom.us/j/12",
            "https://zoom.us/j/-1234567890",
            "https://zoom.us/j/123--4567890",
            "https://zoom.us/j/1234567890/extra",
            "https://evilzoom.us/j/1234567890",
            "https://zoom.us.evil.example/j/1234567890",
            "http://zoom.us/j/1234567890",
            "https://user@zoom.us/j/1234567890",
            "https://zoom.us:8443/j/1234567890",
        ]
        for raw in cases {
            let u = try #require(URL(string: raw))
            #expect(MeetingLink.zoomAppURL(for: u, scheme: .desktop) == nil, "Expected nil for \(raw)")
        }
    }

    @Test("Google Meet URL detection and iOS gmeet:// rewriting")
    func googleMeetURLs() throws {
        let valid = [
            ("https://meet.google.com/abc-defg-hij", "gmeet://meet.google.com/abc-defg-hij"),
            ("https://MEET.GOOGLE.COM/ABC-DEFG-HIJ?authuser=1&hs=122", "gmeet://meet.google.com/ABC-DEFG-HIJ?authuser=1&hs=122"),
            ("https://meet.google.com/lookup/a1b2c3d4e5", "gmeet://meet.google.com/lookup/a1b2c3d4e5"),
            ("https://meet.google.com/_meet/abc-defg-hij", "gmeet://meet.google.com/_meet/abc-defg-hij"),
        ]
        for (raw, expected) in valid {
            let u = try #require(URL(string: raw))
            #expect(MeetingLink.isGoogleMeetURL(u), "Expected Google Meet URL for \(raw)")
            #expect(MeetingLink.googleMeetAppURL(for: u)?.absoluteString == expected)
        }

        let invalid = [
            "https://meet.google.com/",
            "https://meet.google.com/landing?lfhs=2",
            "https://meet.google.com/about",
            "https://meet.google.com/tel/abc-defg-hij",
            "https://meet.google.com/ab-defg-hij",
            "https://meet.google.com/123-4567-890",
            "https://meet.google.com/abc-defg-hij/extra",
            "http://meet.google.com/abc-defg-hij",
            "https://user@meet.google.com/abc-defg-hij",
            "https://meet.google.com:8443/abc-defg-hij",
            "https://evilmeet.google.com/abc-defg-hij",
            "https://zoom.us/j/1234567890",
        ]
        for raw in invalid {
            let u = try #require(URL(string: raw))
            #expect(!MeetingLink.isGoogleMeetURL(u), "Expected non-Meet URL for \(raw)")
            #expect(MeetingLink.googleMeetAppURL(for: u) == nil)
        }
    }

    @Test("Google Meet macOS Chromium PWA and Safari Web App Info.plist parsing")
    func googleMeetMacAppInfo() throws {
        // Multi-profile Chrome shim (as installed in ~/Applications/Chrome Apps.localized/Google Meet.app).
        let multiProfile: [String: Any] = [
            "CrBundleIdentifier": "com.google.Chrome",
            "CrAppModeShortcutID": "kjgfgldnnfoeklkmfkjfagphfepbbdan",
            "CrAppModeShortcutURL": "https://meet.google.com/landing?lfhs=2",
        ]
        let cfg = try #require(MeetingLink.googleMeetChromiumConfig(fromInfoDictionary: multiProfile))
        #expect(cfg == MeetingLink.ChromiumPWAConfig(
            hostBundleIdentifier: "com.google.Chrome",
            appId: "kjgfgldnnfoeklkmfkjfagphfepbbdan",
            profileDirectory: nil
        ))
        let meetURL = try #require(URL(string: "https://meet.google.com/abc-defg-hij?authuser=0"))
        #expect(MeetingLink.chromiumPWALaunchArguments(for: cfg, url: meetURL) == [
            "--app-id=kjgfgldnnfoeklkmfkjfagphfepbbdan",
            "--app-launch-url-for-shortcuts-menu-item=https://meet.google.com/abc-defg-hij?authuser=0",
        ])

        // Single-profile shim passes --profile-directory.
        let singleProfile: [String: Any] = [
            "CrBundleIdentifier": "com.brave.Browser",
            "CrAppModeShortcutID": "kjgfgldnnfoeklkmfkjfagphfepbbdan",
            "CrAppModeShortcutURL": "https://meet.google.com/",
            "CrAppModeProfileDir": "Profile 1",
        ]
        let singleCfg = try #require(MeetingLink.googleMeetChromiumConfig(fromInfoDictionary: singleProfile))
        #expect(MeetingLink.chromiumPWALaunchArguments(for: singleCfg, url: meetURL) == [
            "--profile-directory=Profile 1",
            "--app-id=kjgfgldnnfoeklkmfkjfagphfepbbdan",
            "--app-launch-url-for-shortcuts-menu-item=https://meet.google.com/abc-defg-hij?authuser=0",
        ])

        // Non-Meet Chrome PWA (e.g. Gmail) is ignored.
        let gmailPWA: [String: Any] = [
            "CrBundleIdentifier": "com.google.Chrome",
            "CrAppModeShortcutID": "fmgjjmmmlfnkbppncabfkddbjimcfncm",
            "CrAppModeShortcutURL": "https://mail.google.com/mail/",
        ]
        #expect(MeetingLink.googleMeetChromiumConfig(fromInfoDictionary: gmailPWA) == nil)

        // Non-Meet URL produces no launch args.
        let nonMeet = try #require(URL(string: "https://meet.google.com/landing"))
        #expect(MeetingLink.chromiumPWALaunchArguments(for: cfg, url: nonMeet) == nil)

        // Safari Web App matching.
        let safariMeet: [String: Any] = [
            "LSTemplateApplication": true,
            "CFBundleIdentifier": "com.apple.Safari.WebApp.1234",
            "Manifest": ["start_url": "https://meet.google.com/landing?lfhs=2"],
        ]
        #expect(MeetingLink.isGoogleMeetSafariWebApp(infoDictionary: safariMeet))

        let safariOther: [String: Any] = [
            "LSTemplateApplication": true,
            "CFBundleIdentifier": "com.apple.Safari.WebApp.5678",
            "Manifest": ["start_url": "https://docs.google.com/"],
        ]
        #expect(!MeetingLink.isGoogleMeetSafariWebApp(infoDictionary: safariOther))
    }

    @Test("ICalEvent detects zoomgov.com join links")
    func zoomGovICalDetection() {
        let ics = """
        BEGIN:VCALENDAR\r
        BEGIN:VEVENT\r
        UID:gov-1\r
        DTSTART:20261210T170000Z\r
        DTEND:20261210T180000Z\r
        SUMMARY:Gov Sync\r
        LOCATION:https://agency.zoomgov.com/j/1601234567?pwd=xyz\r
        END:VEVENT\r
        END:VCALENDAR\r
        """
        let event = ICal.events(ics).first
        #expect(event?.joinURL?.absoluteString == "https://agency.zoomgov.com/j/1601234567?pwd=xyz")
    }

    @Test("opener invokes native Zoom and Google Meet apps when installed and falls back cleanly otherwise")
    func openerDispatchAndFallback() throws {
        let zoom = try #require(URL(string: "https://us02web.zoom.us/j/81234567890?pwd=xyz"))
        let meet = try #require(URL(string: "https://meet.google.com/abc-defg-hij"))
        let teams = try #require(URL(string: "https://teams.microsoft.com/l/meetup-join/123"))

        // Zoom installed -> opens zoommtg:// directly, never touches HTTPS.
        var opened: [URL] = []
        MeetingLink.open(zoom, schemes: [.desktop, .mobile], canOpen: { $0.scheme == "zoommtg" }, launch: { opened.append($0); return true })
        #expect(opened.map(\.absoluteString) == ["zoommtg://us02web.zoom.us/join?action=join&confno=81234567890&pwd=xyz"])

        // Zoom not installed -> falls back to HTTPS.
        opened = []
        MeetingLink.open(zoom, schemes: [.desktop, .mobile], canOpen: { _ in false }, launch: { opened.append($0); return true })
        #expect(opened == [zoom])

        // First Zoom scheme fails to launch -> tries fallback scheme.
        opened = []
        MeetingLink.open(zoom, schemes: [.desktop, .mobile], canOpen: { _ in true }, launch: {
            opened.append($0)
            return $0.scheme == "zoomus"
        })
        #expect(opened.map(\.scheme) == ["zoommtg", "zoomus"])

        // Google Meet installed -> invokes Meet app directly, never opens browser.
        opened = []
        var meetOpened: [URL] = []
        MeetingLink.open(
            meet,
            schemes: [.desktop, .mobile],
            canOpen: { _ in false },
            launch: { opened.append($0); return true },
            openMeetApp: { meetOpened.append($0); return true }
        )
        #expect(meetOpened == [meet])
        #expect(opened.isEmpty)

        // Google Meet not installed -> falls back to HTTPS.
        opened = []
        meetOpened = []
        MeetingLink.open(
            meet,
            schemes: [.desktop, .mobile],
            canOpen: { _ in false },
            launch: { opened.append($0); return true },
            openMeetApp: { _ in false }
        )
        #expect(opened == [meet])

        // Microsoft Teams installed -> opens msteams:// directly; not installed -> falls back to HTTPS.
        opened = []
        MeetingLink.open(
            teams,
            schemes: [.desktop, .mobile],
            canOpen: { $0.scheme == "msteams" },
            launch: { opened.append($0); return true }
        )
        #expect(opened.map(\.scheme) == ["msteams"])

        opened = []
        MeetingLink.open(
            teams,
            schemes: [.desktop, .mobile],
            canOpen: { _ in false },
            launch: { opened.append($0); return true }
        )
        #expect(opened == [teams])

        // Webex installed -> opens webex:// directly; not installed -> falls back to HTTPS.
        let webex = try #require(URL(string: "https://acme.webex.com/meet/alex"))
        opened = []
        MeetingLink.open(
            webex,
            schemes: [.desktop, .mobile],
            canOpen: { $0.scheme == "webex" },
            launch: { opened.append($0); return true }
        )
        #expect(opened.map(\.scheme) == ["webex"])

        opened = []
        MeetingLink.open(
            webex,
            schemes: [.desktop, .mobile],
            canOpen: { _ in false },
            launch: { opened.append($0); return true }
        )
        #expect(opened == [webex])

        // Other meeting link -> opens HTTPS directly without probing Zoom, Meet, Teams, or Webex.
        let other = try #require(URL(string: "https://whereby.com/courier-room"))
        opened = []
        var probed = false
        MeetingLink.open(
            other,
            schemes: [.desktop, .mobile],
            canOpen: { _ in probed = true; return true },
            launch: { opened.append($0); return true },
            openMeetApp: { _ in probed = true; return true }
        )
        #expect(!probed)
        #expect(opened == [other])

        // Disallowed scheme -> refused completely.
        let file = try #require(URL(string: "file:///etc/passwd"))
        opened = []
        MeetingLink.open(file, schemes: [.desktop, .mobile], canOpen: { _ in true }, launch: { opened.append($0); return true })
        #expect(opened.isEmpty)
    }
}
