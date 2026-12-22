import MailCore
import QuickLook
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// When a download asks first (design.md "Reading"): over 25 MB on a metered network.
@MainActor public enum AttachmentPolicy {
    public static var metered = false
    public static let askAbove = 25 * 1024 * 1024

    static func asks(_ a: Attachment) -> Bool { metered && a.size > askAbove }
}

/// The chips under an open message. A cloud mark means the file is not on this device yet. A click opens Quick
/// Look; nothing is ever opened in another app.
struct AttachmentChips: View {
    let model: AccountModel
    let items: [Attachment]
    /// Room for a name, which grows with the text size setting.
    @ScaledMetric(relativeTo: .subheadline) private var widest: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FlowRow(spacing: 8) {
                ForEach(items) { a in chip(a) }
                #if os(macOS)
                if items.count >= 2 {
                    Button { saveAll() } label: {
                        Label("Save All", systemImage: "arrow.down.circle")
                            .scaledFont(12, weight: .medium)
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Theme.accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .help("Save all \(items.count) attachments to Downloads")
                }
                #endif
            }
        }
    }

    private func chip(_ a: Attachment) -> some View {
        Button { model.open(a) } label: {
            HStack(spacing: 6) {
                Image(systemName: Self.icon(a)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(a.name).lineLimit(1).truncationMode(.middle)
                        #if os(iOS)
                        .scaledFont(14, weight: .medium) // under the 15 pt text, not over it
                        #endif
                    Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if model.opening.contains(a.id) {
                    ProgressView().controlSize(.small)
                } else if !model.isLocal(a) {
                    Image(systemName: "icloud.and.arrow.down").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Not downloaded")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: widest, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(a.isExecutable ? "\(a.name): courier only previews this kind of file" : a.name)
        .contextMenu {
            Button("Quick Look") { model.open(a) }
            #if os(macOS)
            Button("Show in Finder") { model.download(a) { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }
            Button("Save to Downloads") { model.download(a) { Self.saveToDownloads($0) } }
            #endif
        }
        #if os(macOS)
        .onDrag {
            if let url = localURL(for: a), let provider = NSItemProvider(contentsOf: url) {
                return provider
            }
            return NSItemProvider()
        }
        #endif
    }

    #if os(macOS)
    private func localURL(for a: Attachment) -> URL? {
        if let url = model.localFiles[a.id], FileManager.default.fileExists(atPath: url.path) { return url }
        guard let rel = a.file else { return nil }
        let url = model.context.files.appending(path: rel)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func saveAll() {
        let toSave = items
        Task { @MainActor in
            var saved: [URL] = []
            for a in toSave {
                if let url = try? await model.context.open(a),
                   let dest = Self.copyToDownloads(url) {
                    saved.append(dest)
                }
            }
            if !saved.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(saved)
                model.show(notice: "Saved \(saved.count) files to Downloads")
            }
        }
    }

    private static func copyToDownloads(_ url: URL) -> URL? {
        let fm = FileManager.default
        guard let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return nil }
        var target = downloads.appending(path: url.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: target.path) {
            target = downloads.appending(path: FileNames.numbered(url.lastPathComponent, n))
            n += 1
        }
        return (try? fm.copyItem(at: url, to: target)) != nil ? target : nil
    }
    #endif

    static func icon(_ a: Attachment) -> String {
        let t = a.type
        if a.isExecutable { return "exclamationmark.shield" }
        if t.hasPrefix("image/") { return "photo" }
        if t == "application/pdf" { return "doc.richtext" }
        if t.hasPrefix("text/calendar") { return "calendar" }
        if t.hasPrefix("audio/") { return "waveform" }
        if t.hasPrefix("video/") { return "film" }
        if t.contains("zip") || t.contains("compressed") { return "doc.zipper" }
        return "doc"
    }

    #if os(macOS)
    /// A copy keeps the quarantine attribute, so Gatekeeper still checks the file.
    static func saveToDownloads(_ url: URL) {
        if let target = copyToDownloads(url) {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
    }
    #endif
}

/// The Quick Look sheet and the metered-download question, once per thread view.
struct AttachmentPresenter: ViewModifier {
    @Bindable var model: AccountModel

    func body(content: Content) -> some View {
        content
            .quickLookPreview($model.preview)
            .alert("Download over a metered network?", isPresented: Binding(
                get: { model.confirmDownload != nil }, set: { if !$0 { model.confirmDownload = nil } }
            ), presenting: model.confirmDownload) { p in
                Button("Download") { model.confirm(p) }
                Button("Cancel", role: .cancel) {}
            } message: { p in
                Text("\(p.attachment.name) is \(ByteCountFormatter.string(fromByteCount: Int64(p.attachment.size), countStyle: .file)).")
            }
    }
}

/// Lays chips out left to right, wrapping.
public struct FlowRow: Layout {
    var spacing: CGFloat = 8

    public init(spacing: CGFloat = 8) { self.spacing = spacing }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(proposal.width ?? .infinity, subviews)
        return CGSize(width: rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(bounds.width, subviews) {
            for (i, x) in zip(row.items, row.xs) {
                subviews[i].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + row.y), proposal: .unspecified)
            }
        }
    }

    private struct Row { var items: [Int] = []; var xs: [CGFloat] = []; var width: CGFloat = 0; var height: CGFloat = 0; var y: CGFloat = 0 }

    private func arrange(_ maxWidth: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows = [Row()]
        for (i, v) in subviews.enumerated() {
            let size = v.sizeThatFits(.unspecified)
            if !rows[rows.count - 1].items.isEmpty, rows[rows.count - 1].width + spacing + size.width > maxWidth {
                let last = rows[rows.count - 1]
                rows.append(Row(y: last.y + last.height + spacing))
            }
            var r = rows[rows.count - 1]
            let x = r.items.isEmpty ? 0 : r.width + spacing
            r.items.append(i); r.xs.append(x)
            r.width = x + size.width
            r.height = max(r.height, size.height)
            rows[rows.count - 1] = r
        }
        return rows
    }
}

/// A draft's files, such as a forward's attachments: one chip each, with a button that leaves it out.
public struct DraftAttachmentChips: View {
    let session: ComposerSession

    public init(session: ComposerSession) { self.session = session }

    public var body: some View {
        if !session.attachments.isEmpty {
            FlowRow(spacing: 6) {
                // By place: two forwarded copies of one file share a blob id.
                ForEach(Array(session.attachments.enumerated()), id: \.offset) { i, f in
                    HStack(spacing: 6) {
                        Image(systemName: "paperclip").foregroundStyle(Theme.secondary)
                        Text(f.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)).foregroundStyle(Theme.secondary)
                        Button { session.remove(at: i, f) } label: {
                            Image(systemName: "xmark").scaledFont(9, weight: .semibold).foregroundStyle(Theme.secondary)
                                .frame(width: 16, height: 16).hitTarget(width: 16, height: 16)
                        }
                        .buttonStyle(.plain)
                        .disabled(session.sending)
                        .accessibilityLabel("Leave out \(f.name)")
                    }
                    .scaledFont(12.5)
                    .foregroundStyle(Theme.ink)
                    .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 4).frame(minHeight: 28)
                    .background(Theme.fill, in: Capsule())
                }
            }
        }
    }
}
