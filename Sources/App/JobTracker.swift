import Foundation

/// Only engine events change this set. HUD timers and malformed inputs never own a task.
struct JobTracker {
    private var active = Set<String>()
    var count: Int { active.count }
    var isEmpty: Bool { active.isEmpty }
    mutating func begin(_ id: String) -> Bool { active.insert(id).inserted }
    mutating func accept(_ phase: CompressionHUDPhase, for id: String) -> Bool {
        switch phase {
        case .completed, .failed, .cancelled, .skipped: return active.remove(id) != nil
        default: return active.contains(id)
        }
    }
}
