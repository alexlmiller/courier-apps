import MailCore
import SwiftUI

/// Compact recipient autocomplete list shared by Mac `ComposerCard` and iPhone `PhoneComposer`.
public struct RecipientSuggestionsView: View {
    let suggestions: [EmailAddress]
    /// The row the arrow keys moved to (Mac), drawn selected.
    let highlighted: Int?
    let onSelect: (EmailAddress) -> Void

    public init(suggestions: [EmailAddress], highlighted: Int? = nil, onSelect: @escaping (EmailAddress) -> Void) {
        self.suggestions = suggestions
        self.highlighted = highlighted
        self.onSelect = onSelect
    }

    public var body: some View {
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(suggestions.enumerated()), id: \.element.email) { i, addr in
                    Button { onSelect(addr) } label: {
                        HStack(spacing: 8) {
                            if let name = addr.name, !name.isEmpty, name.lowercased() != addr.email.lowercased() {
                                Text(name)
                                    .scaledFont(13, weight: .medium)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Text(addr.email)
                                    .scaledFont(12.5)
                                    .foregroundStyle(Theme.secondary)
                                    .lineLimit(1)
                            } else {
                                Text(addr.email)
                                    .scaledFont(13)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        #if os(iOS)
                        .frame(minHeight: 44)
                        #endif
                        .background(highlighted == i ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline, lineWidth: 1))
        }
    }
}
