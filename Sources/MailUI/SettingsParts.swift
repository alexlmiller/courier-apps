import MailCore
import SwiftUI

/// A settings field with its label above it, so the label stays once something is typed.
public struct SettingsField<Content: View>: View {
    let title: String
    let content: Content

    public init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(Theme.secondary)
            content.labelsHidden()
        }
        .padding(.vertical, 2)
    }
}

/// A settings text field with its label above it and a neutral example as its prompt.
public struct SettingsTextField: View {
    let title: String
    let example: String
    @Binding var text: String
    var monospaced = false

    public init(_ title: String, example: String = "", text: Binding<String>, monospaced: Bool = false) {
        self.title = title
        self.example = example
        _text = text
        self.monospaced = monospaced
    }

    public var body: some View {
        SettingsField(title) {
            TextField(title, text: $text, prompt: example.isEmpty ? nil : Text(example), axis: monospaced ? .vertical : .horizontal)
                .font(monospaced ? .system(.callout, design: .monospaced) : .body)
                .lineLimit(monospaced ? 1...6 : 1...1)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
        }
    }
}

/// A pane that couldn't read what it shows: the reason and Retry.
public struct SettingsProblem: View {
    let text: String
    let retry: () -> Void

    public init(_ text: String, retry: @escaping () -> Void) {
        self.text = text
        self.retry = retry
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger).accessibilityHidden(true)
            Text(text).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Retry", action: retry)
        }
    }
}

/// The Undo offered after a settings delete, for 8 seconds.
@MainActor @Observable public final class SettingsUndo {
    public private(set) var text: String?
    private var restore: (() -> Void)?
    private var timer: Task<Void, Never>?

    public init() {}

    public func offer(_ text: String, restore: @escaping () -> Void) {
        self.text = text
        self.restore = restore
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.text = nil
            self?.restore = nil
        }
    }

    public func undo() {
        restore?()
        dismiss()
    }

    public func dismiss() {
        timer?.cancel()
        text = nil
        restore = nil
    }
}

/// The bar that shows a `SettingsUndo`, at the bottom of the pane.
public struct SettingsUndoBar: View {
    let undo: SettingsUndo

    public init(_ undo: SettingsUndo) { self.undo = undo }

    public var body: some View {
        if let text = undo.text {
            HStack(spacing: 12) {
                Text(text).foregroundStyle(Theme.onStrip).lineLimit(2)
                Spacer(minLength: 8)
                Button("Undo") { undo.undo() }
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.onStrip)
                    .frame(minHeight: 44)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 52)
            .stripSurface(RoundedRectangle(cornerRadius: 26))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: 460)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
