import Foundation

// Uses a configured 7zz with generated archives. No Finder requests, UI or configuration writes.
@MainActor
final class PasswordRegression {
    private let engine = CompressionEngine()
    private var active = JobTracker()
    private var results: [String: CompressionHUDPhase] = [:]
    private var prompts = [PasswordQueue.Prompt]()
    private var answer: PasswordQueue.Answer?
    private lazy var queue = PasswordQueue { [unowned self] prompt, reply in
        precondition(self.answer == nil)
        self.prompts.append(prompt)
        self.answer = reply
    }

    private func wait(_ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(20)
        while !condition() {
            precondition(Date() < deadline, "timeout at line \(line), results: \(results)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func submit(_ paths: [URL]) {
        let tasks = CompressionJob(mode: .extract, itemPaths: paths.map(\.path)).independentTasks
        queue.register(tasks)
        for job in tasks {
            precondition(active.begin(job.id))
            engine.run(job: job, requestPassword: { rejected, reply in
                DispatchQueue.main.async { self.queue.request(job, rejected: rejected, reply: reply) }
            }) { phase in
                DispatchQueue.main.async {
                    precondition(self.active.accept(phase, for: job.id))
                    self.results[job.itemPaths[0]] = phase
                    var row = ProgressEntry(job)
                    row.phase = phase
                    if row.finished {
                        let success: Bool
                        if case .completed = phase { success = true } else { success = false }
                        self.queue.finish(job.id, success: success)
                    }
                }
            }
        }
    }

    private func reply(_ password: String?, share: Bool = false) {
        let respond = answer!
        answer = nil
        respond(password, share)
    }

    func run(in root: URL) throws {
        let bin = try SevenZipManager.resolvedExecutableURL()
        let secret = " 测试🔐 + " + UUID().uuidString + " "
        let other = UUID().uuidString
        let fm = FileManager.default
        let original = root.appendingPathComponent("内容.txt")
        try Data("test payload".utf8).write(to: original)
        func archive(_ name: String, _ password: String?, headers: Bool = false) throws -> URL {
            let folder = root.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name + ".7z")
            let p = Process()
            p.currentDirectoryURL = root
            p.executableURL = bin
            var args = ["a", "-t7z", "-sccUTF-8"]
            if let password {
                let pipe = Pipe()
                try pipe.fileHandleForWriting.write(contentsOf: Data((password + "\n" + password + "\n").utf8))
                try pipe.fileHandleForWriting.close()
                p.standardInput = pipe.fileHandleForReading
                args.append("-p")
                if headers { args.append("-mhe=on") }
            }
            p.arguments = args + ["--", url.path, original.lastPathComponent]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            precondition(p.terminationStatus == 0)
            return url
        }
        func extracted(_ file: URL) -> Bool {
            fm.contentsEqual(atPath: original.path, andPath: file.deletingLastPathComponent().appendingPathComponent(original.lastPathComponent).path)
        }
        let a = try archive("内容加密", secret)
        let b = try archive("文件名加密", secret, headers: true)
        let c = try archive("普通", nil)
        submit([a, b, c])
        wait { self.results[a.path] == .waitingForPassword && self.results[b.path] == .waitingForPassword && extracted(c) && self.answer != nil }
        precondition(prompts.count == 1 && prompts[0].canShare && !prompts[0].rejected)
        print("PASS two password waits free both workers and ordinary extraction continues")
        reply("invalid", share: true)
        wait { self.answer != nil }
        precondition(prompts.count == 2 && prompts[1].rejected && prompts[1].path == prompts[0].path)
        precondition(!extracted(a) && !extracted(b))
        print("PASS wrong password prompts again without publishing files or sharing the rejected input")
        reply(secret, share: true)
        wait { self.active.isEmpty || self.answer != nil }
        precondition(active.isEmpty && prompts.count == 2 && extracted(a) && extracted(b))
        print("PASS one verified password for data and header encryption, Unicode and surrounding spaces")

        let d = try archive("新批次", secret, headers: true)
        let e = try archive("不同密码", other)
        submit([d, e])
        wait { self.answer != nil }
        precondition(!prompts.last!.rejected && prompts.count == 3)
        let firstIsD = prompts.last!.path == d.path
        reply(firstIsD ? secret : other, share: true)
        wait { self.answer != nil }
        precondition(prompts.count == 4 && prompts.last!.rejected)
        reply(firstIsD ? other : secret)
        wait { self.active.isEmpty }
        precondition(extracted(d) && extracted(e))
        print("PASS batch isolation and per-archive recovery after a shared password mismatch")

        let f = try archive("跳过", secret)
        let g = try archive("继续", secret, headers: true)
        submit([f, g])
        wait { self.answer != nil }
        let skip = prompts.last!.path == f.path ? f : g
        let keep = skip == f ? g : f
        reply(nil)
        wait { self.answer != nil }
        reply(secret)
        wait { self.active.isEmpty }
        precondition(results[skip.path] == .skipped && !extracted(skip) && extracted(keep))
        print("PASS skip only one job, do not count as a failure")

        let h = try archive("未勾选一", secret)
        let i = try archive("未勾选二", secret, headers: true)
        submit([h, i])
        wait { self.answer != nil }
        reply(secret)
        wait { self.answer != nil || self.active.isEmpty }
        precondition(answer != nil && !prompts.last!.rejected)
        reply(secret)
        wait { self.active.isEmpty }
        precondition(extracted(h) && extracted(i))
        print("PASS no sharing by default even for matching passwords")
        let changed = try archive("更改", secret)
        submit([changed])
        wait { self.answer != nil }
        precondition(!prompts.last!.canShare)
        try Data("replaced".utf8).write(to: changed, options: .atomic)
        reply(secret)
        wait { self.active.isEmpty }
        guard case .failed(let message) = results[changed.path], !message.contains(secret), !extracted(changed) else { fatalError() }
        print("PASS changed archive rejected after waiting")
        let broken = root.appendingPathComponent("损坏.7z")
        try Data("not an archive".utf8).write(to: broken)
        submit([broken])
        wait { self.active.isEmpty }
        guard case .failed = results[broken.path], answer == nil else { fatalError() }
        let files = fm.enumerator(atPath: root.path)!.allObjects.compactMap { $0 as? String }
        precondition(!files.contains(where: { $0.contains(".7z_") }))
        print("PASS corrupt input does not ask for a password, no leaked workspaces")
    }
}
