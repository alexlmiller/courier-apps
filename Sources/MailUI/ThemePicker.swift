import SwiftUI

/// A device choice, available without an account or a connected server.
public struct ThemePicker: View {
    public init() {}

    public var body: some View {
        let preference = ThemePreference.shared
        let selection = Binding(get: { preference.value }, set: { preference.select($0) })
        let choices = Picker("Theme", selection: selection) {
            ForEach(MailTheme.allCases, id: \.self) { theme in
                Text(theme.rawValue).tag(theme)
            }
        }
        .pickerStyle(.segmented)
        #if os(macOS)
        choices
        #else
        LabeledContent("Theme") { choices.labelsHidden().frame(maxWidth: 216) }
        #endif
    }
}

#if os(macOS)
public struct AppearanceSettings: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ThemePicker()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Important").font(.system(size: 17, weight: .bold))
                        .padding(.bottom, 7)
                        .overlay(alignment: .bottom) { Rectangle().fill(Theme.emphasis).frame(height: 2) }
                    HStack(spacing: 10) {
                        Circle().fill(Theme.unreadDot).frame(width: 6, height: 6)
                        Text("Nora Ellis").fontWeight(.semibold)
                        Spacer()
                        Text("9:32 AM").foregroundStyle(Theme.secondary)
                    }
                    Text("First light at the pass").scaledFont(23, weight: .semibold, design: Theme.titleDesign)
                    Text("I went back through the contact sheets. The second frame is the one.")
                        .foregroundStyle(Theme.secondary)
                }
                .padding(26).frame(maxWidth: .infinity, alignment: .leading)
                Rectangle().fill(Theme.hairline).frame(width: 1)
                Theme.panel.frame(width: 184)
                    .overlay(alignment: .bottom) { VellumLandscape(showsSun: true).frame(height: 132) }
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Today").fontWeight(.semibold)
                            Text("9:30 AM").font(.caption).foregroundStyle(Theme.secondary)
                            Text("Photo review")
                        }
                        .padding(24)
                    }
            }
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Theme.ink)
            .background { VellumPaper() }
            .background(Theme.ground)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.raisedEdge, lineWidth: 1))
            .accessibilityHidden(true)
            Text("Applies to all accounts on this Mac and follows light and dark appearance.")
                .foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: 560)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.page)
    }
}
#endif
