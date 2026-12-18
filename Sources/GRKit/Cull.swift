import Foundation

/// Cull mode's walk through the shots: like or skip each one, step back to undo.
///
/// Likes live in the journal (`Selection.liked`), so the deck takes and returns them instead of
/// owning them. Swiping around without deciding just moves `index`.
public struct CullDeck: Equatable, Sendable {
    public enum Decision: Equatable, Sendable { case liked, skipped }

    struct Step: Equatable, Sendable {
        var index: Int
        var id: String
        var decision: Decision
        /// Liked before this decision, so undoing a skip of a liked shot keeps the like.
        var wasLiked: Bool
    }

    public let ids: [String]
    /// The shot on screen; `ids.count` once every shot has been decided (the summary).
    public private(set) var index: Int
    private(set) var history: [Step] = []

    public init(ids: [String], start: Int = 0) {
        self.ids = ids
        self.index = min(max(0, start), ids.count)
    }

    public var isFinished: Bool { index >= ids.count }
    public var current: String? { isFinished ? nil : ids[index] }
    public var canGoBack: Bool { !history.isEmpty || index > 0 }

    /// Likes or skips the shot on screen and moves to the next one.
    public mutating func decide(_ decision: Decision, liked: inout Set<String>) {
        guard let id = current else { return }
        history.append(Step(index: index, id: id, decision: decision, wasLiked: liked.contains(id)))
        if decision == .liked { liked.insert(id) }
        index += 1
    }

    /// Goes back to the last decided shot and undoes that decision. Without a decision to undo,
    /// just steps back one shot.
    public mutating func back(liked: inout Set<String>) {
        if let step = history.popLast() {
            if step.decision == .liked && !step.wasLiked { liked.remove(step.id) }
            index = step.index
        } else if index > 0 {
            index -= 1
        }
    }

    /// Follows a swipe to another shot (no decision).
    public mutating func jump(to i: Int) {
        index = min(max(0, i), ids.count)
    }

    /// Shown on the summary: how many of the deck's shots are liked.
    public func likedCount(_ liked: Set<String>) -> Int {
        ids.reduce(0) { $0 + (liked.contains($1) ? 1 : 0) }
    }
}

extension Selection {
    /// The selection to plan "Import liked" with: just the liked shots, even ones you had
    /// excluded, and their RAWs too when `bringRAW`. Your other picks don't come along.
    public func likedOnly(bringRAW: Bool) -> Selection {
        var s = self
        s.shots = liked
        s.rawMarked.formIntersection(liked)   // a RAW pick puts a shot in scope too
        s.excluded.subtract(liked)
        if bringRAW {
            s.rawMarked.formUnion(liked)
            s.rawDeclined.subtract(liked)
        }
        return s
    }
}
