import Foundation
import MailCore
import SwiftUI

extension AccountModel {
    var offersMarketingRecap: Bool {
        learnsTriage && lanes.contains { $0.id == "marketing" && $0.lane.isVisible }
    }

    /// Loads the latest MarketingDigest from the server (best effort, silent when unsupported).
    public func refreshMarketingDigest() async {
        guard !AppState.isSample(id), (try? await context.storedLanes().contains { $0.id == "marketing" && $0.isVisible }) == true else {
            marketingDigest = nil
            return
        }
        if let digest = try? await context.latestMarketingDigest() {
            marketingDigest = digest
        }
    }

    /// Triggers `MarketingDigest/generate` on the server to build or refresh interest highlights now.
    public func generateMarketingDigest(windowHours: Int = 48) {
        guard offersMarketingRecap, !loadingDigest, !AppState.isSample(id) else { return }
        loadingDigest = true
        let ctx = context
        Task {
            defer { self.loadingDigest = false }
            do {
                if let digest = try await ctx.generateMarketingDigest(windowHours: windowHours) {
                    self.marketingDigest = digest
                    if digest.totalCount == 0 {
                        self.show(notice: "No marketing mail in the last \(windowHours)h")
                    } else if digest.highlights.isEmpty {
                        self.show(notice: "Nothing stood out across \(digest.totalCount) marketing email\(digest.totalCount == 1 ? "" : "s")")
                    } else {
                        self.show(notice: "\(digest.highlights.count) highlight\(digest.highlights.count == 1 ? "" : "s") worth a look")
                    }
                }
            } catch {
                self.lastError = Self.describe(error)
            }
        }
    }

    /// Dismisses the current MarketingDigest on the server so all devices hide it.
    public func dismissMarketingDigest() {
        guard let current = marketingDigest else { return }
        var updated = current
        updated.dismissed = true
        marketingDigest = updated
        let ctx = context
        Task {
            do {
                try await ctx.dismissMarketingDigest(id: current.id)
            } catch {
                self.lastError = Self.describe(error)
            }
        }
    }
}

/// Interest-based marketing highlights card shown at the top of the Marketing split on Mac and iPhone.
/// Surfaces only the few recent items likely to be genuinely interesting based on past clicks, opens,
/// and stars — never dumping a full summary of every marketing email.
public struct MarketingRecapCard: View {
    let model: AccountModel
    let open: (String) -> Void
    /// What Delete would take now, counted off the main actor as the list changes (Mac, `MainView`).
    private var clearCount: Int { model.marketingClearCount }

    public init(model: AccountModel, open: @escaping (String) -> Void) {
        self.model = model
        self.open = open
    }

    /// The iPhone draws the card at list size with targets a finger can hit; the Mac keeps it compact.
    #if os(iOS)
    private enum Size { static let up: CGFloat = 2.5, target: CGFloat = 44, itemPad: CGFloat = 9 }
    #else
    private enum Size { static let up: CGFloat = 0, target: CGFloat = 0, itemPad: CGFloat = 5 }
    #endif

    @ViewBuilder public var body: some View {
        if model.offersMarketingRecap {
            Group {
                if let digest = model.marketingDigest, !digest.dismissed, digest.totalCount > 0 {
                    if digest.highlights.isEmpty {
                        quietBar(digest)
                    } else {
                        highlightsBody(digest)
                    }
                } else {
                    collapsedBar
                }
            }
            .task(id: model.id) {
                if model.marketingDigest == nil {
                    await model.refreshMarketingDigest()
                }
            }
        } else {
            #if os(macOS)
            // Without highlights the card is only the split's Delete, as on the other bulk splits.
            if clearCount > 0 {
                HStack { deleteButton; Spacer(minLength: 0) }
            }
            #endif
        }
    }

    /// The Mac's Delete for the Marketing split (design.md "Clearing a lane"), as the Dev roll-up has: every
    /// unstarred single-message conversation listed now goes to Trash, with Undo. ⇧E does the same. The iPhone's
    /// Delete is in the split's header.
    @ViewBuilder private var deleteButton: some View {
        #if os(macOS)
        let count = clearCount
        if count > 0 {
            Button { model.clearList(.lane("marketing")) } label: {
                HStack(spacing: 6) {
                    Text("Delete \(count)").scaledFont(12, weight: .semibold).foregroundStyle(Theme.ink)
                    Text("⇧E").scaledFont(10, weight: .medium).foregroundStyle(Theme.secondary)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.edge, lineWidth: 0.75))
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Theme.ground, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.edge, lineWidth: 0.75))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(count == 1 ? "Trash the unstarred single-message conversation listed here  ⇧E"
                  : "Trash the \(count) unstarred single-message conversations listed here  ⇧E")
        }
        #endif
    }

    private var collapsedBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .scaledFont(13 + Size.up)
                .foregroundStyle(Theme.accent)
            Text("Worth a Look")
                .scaledFont(13 + Size.up, weight: .medium)
                .foregroundStyle(Theme.ink)
            Spacer(minLength: 8)
            deleteButton
            if model.loadingDigest {
                ProgressView().controlSize(.small)
            } else {
                Button("Check Highlights") { model.generateMarketingDigest() }
                    .scaledFont(12.5 + Size.up, weight: .medium)
                    .foregroundStyle(Theme.accent)
                    .frame(minHeight: Size.target).contentShape(Rectangle())
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Theme.fill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func quietBar(_ digest: MarketingDigest) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .scaledFont(12.5 + Size.up)
                .foregroundStyle(Theme.secondary)
            Text("Nothing stood out from the last 2 days")
                .scaledFont(12.5 + Size.up)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            deleteButton
            if model.loadingDigest {
                ProgressView().controlSize(.small)
            } else {
                Button { model.generateMarketingDigest() } label: {
                    Image(systemName: "arrow.clockwise")
                        .scaledFont(12 + Size.up)
                        .foregroundStyle(Theme.secondary)
                        .frame(minWidth: Size.target, minHeight: Size.target).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Refresh highlights")
            }
            Button { model.dismissMarketingDigest() } label: {
                Image(systemName: "xmark")
                    .scaledFont(11.5 + Size.up, weight: .medium)
                    .foregroundStyle(Theme.secondary)
                    .frame(minWidth: Size.target, minHeight: Size.target).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Theme.fill.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func highlightsBody(_ digest: MarketingDigest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "sparkles")
                    .scaledFont(13 + Size.up)
                    .foregroundStyle(Theme.accent)
                Text("Worth a Look")
                    .scaledFont(13.5 + Size.up, weight: .semibold)
                    .foregroundStyle(Theme.ink)
                Text("last 2 days")
                    .scaledFont(12 + Size.up)
                    .foregroundStyle(Theme.secondary)
                if digest.aiUsed {
                    Text("AI")
                        .scaledFont(10 + Size.up, weight: .semibold)
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                Spacer(minLength: 8)
                deleteButton
                if model.loadingDigest {
                    ProgressView().controlSize(.small)
                } else {
                    Button { model.generateMarketingDigest() } label: {
                        Image(systemName: "arrow.clockwise")
                            .scaledFont(12 + Size.up)
                            .foregroundStyle(Theme.secondary)
                            .frame(minWidth: Size.target, minHeight: Size.target).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Refresh highlights")
                }
                Button { model.dismissMarketingDigest() } label: {
                    Image(systemName: "xmark")
                        .scaledFont(11.5 + Size.up, weight: .medium)
                        .foregroundStyle(Theme.secondary)
                        .frame(minWidth: Size.target, minHeight: Size.target).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss highlights")
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(digest.highlights) { h in
                    Button { open(h.threadId) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(h.sender)
                                    .scaledFont(13 + Size.up, weight: .semibold)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                if !h.reason.isEmpty {
                                    Text("· \(h.reason)")
                                        .scaledFont(12 + Size.up)
                                        .foregroundStyle(Theme.accent)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            Text(h.summary)
                                .scaledFont(12.5 + Size.up)
                                .foregroundStyle(Theme.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(.vertical, Size.itemPad)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Theme.fill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}
