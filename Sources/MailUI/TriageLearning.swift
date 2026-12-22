import Foundation
import MailCore
import SwiftUI

/// Teaching the server's triage from a thread (design.md "Lanes", "Teaching triage"): Move to a lane, for the
/// message or for everything from its sender.
extension AccountModel {
    /// A lane a thread can be moved to, and whether that takes it out of Important instead.
    public struct LaneMove: Identifiable, Sendable, Equatable {
        public var lane: Lane
        public var move: TriageMove
        public var id: String { lane.id }
        public var title: String { move == .notImportant ? "Not Important" : lane.name }
    }

    /// Where the thread can be taught to go, the message and sender a move corrects (captured as the menu opens,
    /// so a reply arriving meanwhile doesn't change whose mail is taught). Nil where the server doesn't learn
    /// (`learnsTriage`), or the thread has no inbox message from someone else.
    public func laneMoves(for threadId: String) -> (target: TriageTarget, sender: String, moves: [LaneMove])? {
        guard learnsTriage, let found = try? context.mail.read({ db -> (TriageTarget, [TriageOption])? in
            guard let t = try db.triageTarget(inThread: threadId) else { return nil }
            return (t, try db.triageOptions(for: t, inThread: threadId))
        }) else { return nil }
        let moves = found.1.map { LaneMove(lane: $0.lane, move: $0.move) }
        return moves.isEmpty ? nil : (found.0, found.0.sender, moves)
    }

    /// Moves the thread to `move`'s lane immediately client-side, then persists the correction to the server in the
    /// background (rolling back locally if the server refuses). If `target` is in Trash and moved to a visible split,
    /// restores it to Inbox too.
    public func teach(_ move: LaneMove, target: TriageTarget, forSender: Bool) {
        let context = context
        let effective = move.move.effective(for: target)
        let rescued = target.inTrash && effective.category != "newsletter" && !target.threadId.isEmpty
        let snapshot = target.threadId.isEmpty ? nil : (try? context.applyLocalTriage(threadId: target.threadId, emailId: target.emailId,
                                                                                      move: effective, restoreFromTrash: rescued))
        if selectedMailbox.isLane, !target.threadId.isEmpty {
            advanceSelectionPast([target.threadId])
        }
        if move.lane.id == Lane.newslettersTraining.id {
            show(notice: forSender ? "Mail from \(target.sender) moved to Newsletters" : "Moved to Newsletters (trains sorting)")
        } else if rescued {
            show(notice: "Moved to \(move.title) and restored to Inbox")
        } else {
            show(notice: forSender ? "Mail from \(target.sender) goes to \(move.title)" : "Moved to \(move.title)")
        }
        Task {
            do {
                try await context.correctTriage(emailId: target.emailId, effective, forSender: forSender)
                if rescued {
                    _ = try? await context.moveToInbox(threadIds: [target.threadId])
                }
            } catch let e as TriageLearningError {
                if let snapshot { context.rollbackLocalTriage(snapshot) }
                lastError = e.message
            } catch {
                if let snapshot { context.rollbackLocalTriage(snapshot) }
                lastError = Self.describe(error)
            }
        }
    }

    /// Every split a bulk selection can be moved to (category lanes + Newsletters training + Important + Not Important).
    public func bulkLaneMoves() -> [LaneMove] {
        guard learnsTriage else { return [] }
        let allLanes = ((try? context.mail.read { try $0.lanes() }) ?? Lane.defaults) + [Lane.other]
        var moves: [LaneMove] = []
        var seen = Set<String>()
        for lane in allLanes where lane.isVisible {
            guard let m = lane.triageMove, seen.insert(lane.id).inserted else { continue }
            moves.append(LaneMove(lane: lane, move: m))
        }
        if allLanes.contains(where: { $0.enabled && $0.id == Lane.newslettersTraining.id && $0.canonicalCategory == "newsletter" }), seen.insert(Lane.newslettersTraining.id).inserted {
            moves.append(LaneMove(lane: Lane.newslettersTraining, move: TriageMove(category: "newsletter", importance: "low")))
        }
        if let imp = allLanes.first(where: { $0.isVisible && $0.id == "important" }) {
            moves.append(LaneMove(lane: Lane(id: "not-important", name: "Not Important", rule: imp.rule, kind: .attention),
                                  move: .notImportant))
        }
        return moves
    }

    /// Moves every thread in `threadIds` to `move`'s lane immediately client-side, then persists each correction
    /// to the server in the background (rolling back any thread the server refuses).
    public func teachBulk(_ move: LaneMove, threadIds: [String]) {
        guard learnsTriage, !threadIds.isEmpty else { return }
        let ctx = context
        let targets: [TriageTarget] = (try? ctx.mail.read { db in
            try threadIds.compactMap { try db.triageTarget(inThread: $0) }
        }) ?? []
        guard !targets.isEmpty else { return }
        var plan: [(target: TriageTarget, effective: TriageMove, rescued: Bool, snapshot: LocalTriageSnapshot?)] = []
        for t in targets {
            let effective = move.move.effective(for: t)
            let rescued = t.inTrash && effective.category != "newsletter" && !t.threadId.isEmpty
            let snap = t.threadId.isEmpty ? nil : (try? ctx.applyLocalTriage(threadId: t.threadId, emailId: t.emailId,
                                                                             move: effective, restoreFromTrash: rescued))
            plan.append((t, effective, rescued, snap))
        }
        let rescuedAny = plan.contains(where: \.rescued)
        let count = plan.count
        if selectedMailbox.isLane {
            advanceSelectionPast(Set(plan.map(\.target.threadId)))
        }
        if move.lane.id == Lane.newslettersTraining.id {
            show(notice: count == 1 ? "Moved to Newsletters (trains sorting)" : "Moved \(count) conversations to Newsletters")
        } else if rescuedAny {
            show(notice: count == 1 ? "Moved to \(move.title) and restored to Inbox" : "Moved \(count) conversations to \(move.title) and restored to Inbox")
        } else {
            show(notice: count == 1 ? "Moved to \(move.title)" : "Moved \(count) conversations to \(move.title)")
        }
        Task {
            var toRestore: [String] = []
            for (index, item) in plan.enumerated() {
                do {
                    try await ctx.correctTriage(emailId: item.target.emailId, item.effective, forSender: false)
                    if item.rescued { toRestore.append(item.target.threadId) }
                } catch let e as TriageLearningError {
                    for rest in plan[index...] { if let s = rest.snapshot { ctx.rollbackLocalTriage(s) } }
                    lastError = e.message
                    break
                } catch {
                    for rest in plan[index...] { if let s = rest.snapshot { ctx.rollbackLocalTriage(s) } }
                    lastError = Self.describe(error)
                    break
                }
            }
            if !toRestore.isEmpty {
                _ = try? await ctx.moveToInbox(threadIds: toRestore)
            }
        }
    }

    /// After Sign In Again: what launch reads once the account is signed in, which a signed-out launch skipped.
    func signedInAgain() {
        Task {
            _ = try? await context.serverSettings()
            await context.syncLanesFromServer()
            await context.syncCalendarSettingsFromServer()
            await context.syncQuickActionsFromServer()
            await checkLearnsTriage()
            await checkServerParityCapabilities()
            await refreshMarketingDigest()
        }
    }

    /// Reads whether the server learns from corrections, once its session is known.
    public func checkLearnsTriage() async {
        guard !AppState.isSample(id) else { return }
        let learns = await context.learnsTriage()
        if learns != learnsTriage { learnsTriage = learns }
    }
}

/// Move to a lane (design.md "Teaching triage"): one click moves the message and records a
/// correction that trains the server's sorting over time.
public struct LaneMoveMenu: View {
    let model: AccountModel
    /// The message and sender the menu names, as it opened.
    let target: TriageTarget
    let sender: String
    let moves: [AccountModel.LaneMove]
    let compact: Bool

    public init(model: AccountModel, target: TriageTarget, sender: String, moves: [AccountModel.LaneMove], compact: Bool = false) {
        self.model = model
        self.target = target
        self.sender = sender
        self.moves = moves
        self.compact = compact
    }

    public var body: some View {
        Menu {
            ForEach(moves) { m in
                Button(m.title) { model.teach(m, target: target, forSender: false) }
            }
            if !sender.isEmpty {
                Divider()
                Menu("Always for \(sender)") {
                    ForEach(moves) { m in
                        Button(m.title) { model.teach(m, target: target, forSender: true) }
                    }
                }
            }
        } label: {
            if compact {
                Image(systemName: "tray.and.arrow.down")
                    .scaledFont(13)
                    .foregroundStyle(Theme.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            } else {
                Label("Move to Split", systemImage: "tray.and.arrow.down")
            }
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        #endif
    }
}
