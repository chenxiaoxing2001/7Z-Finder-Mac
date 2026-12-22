import Foundation

/// One prompt at a time, across all batches. Only a successful extraction can
/// promote a candidate to a shared password within its original Finder request.
@MainActor
final class PasswordQueue {
    struct Prompt {
        let path: String
        let rejected: Bool
        let canShare: Bool
    }

    typealias Answer = @MainActor (String?, Bool) -> Void
    typealias Present = @MainActor (Prompt, @escaping Answer) -> Void

    private final class Batch {
        var remaining: Int
        var candidate: (id: String, password: String)?
        var verified: String?

        init(count: Int) { remaining = count }
    }

    private struct Pending {
        let id: String
        let path: String
        let rejected: Bool
        let reply: CompressionEngine.PasswordReply
    }

    private let present: Present
    private var batches = [String: Batch]()
    private var pending = [Pending]()
    private var current: UUID?

    init(present: @escaping Present) { self.present = present }

    func register(_ jobs: [CompressionJob]) {
        let batch = Batch(count: jobs.count)
        for job in jobs { batches[job.id] = batch }
    }

    func request(_ job: CompressionJob, rejected: Bool, reply: @escaping CompressionEngine.PasswordReply) {
        guard let batch = batches[job.id], let path = job.itemPaths.first else { reply(nil); return }
        if batch.candidate?.id == job.id { batch.candidate = nil }
        let entry = Pending(id: job.id, path: path, rejected: rejected, reply: reply)
        if rejected { pending.insert(entry, at: 0) } else { pending.append(entry) }
        drain()
    }

    func finish(_ id: String, success: Bool) {
        guard let batch = batches.removeValue(forKey: id) else { return }
        batch.remaining -= 1
        if let candidate = batch.candidate, candidate.id == id {
            if success { batch.verified = candidate.password }
            batch.candidate = nil
        }
        if batch.remaining == 0 { batch.verified = nil }
        drain()
    }

    private func drain() {
        // Auto-resume verified siblings even if another batch has a panel open.
        var index = 0
        while index < pending.count {
            let entry = pending[index]
            guard let batch = batches[entry.id] else { pending.remove(at: index); continue }
            if batch.candidate != nil { index += 1; continue }
            if !entry.rejected, let password = batch.verified {
                pending.remove(at: index)
                entry.reply(password)
                continue
            }
            guard current == nil else { index += 1; continue }
            pending.remove(at: index)
            let token = UUID()
            current = token
            let prompt = Prompt(path: entry.path, rejected: entry.rejected, canShare: batch.remaining > 1)
            present(prompt) { [weak self] password, share in
                guard let self, self.current == token else { return }
                self.current = nil
                if let password, share, batch.remaining > 1 {
                    batch.candidate = (entry.id, password)
                }
                entry.reply(password)
                self.drain()
            }
            return
        }
    }
}
