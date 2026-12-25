import Foundation
import CoreGraphics

@main
enum WorkflowRegression {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("7z-test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try testQueue(root)
        testDisplay()
        if CommandLine.arguments.contains("--with-configured-engine") {
            try realEngine(root)
            try PasswordRegression().run(in: root)
            try ArchiveRegression.run(in: root)
        }
    }

    static func testQueue(_ root: URL) throws {
        let fm = FileManager.default
        let queue = JobQueue(tempRoot: root)
        let sample = root.appendingPathComponent("普通.json")
        try Data("{}".utf8).write(to: sample)
        let job = CompressionJob(mode: .keepSource, itemPaths: [sample.path])
        let url = try queue.enqueue(job)
        let id = try JobQueue.identifier(in: url)
        let first = try queue.take(id: id)
        precondition(first.id == job.id && first.itemPaths == job.itemPaths)
        precondition((try? queue.take(id: id)) == nil)
        precondition((try? JobQueue.identifier(in: sample)) == nil)
        precondition((try? JobQueue.identifier(in: url.appendingPathComponent("other"))) == nil)
        precondition((try? queue.take(id: sample.path)) == nil)
        print("PASS one-time ticket and path rejection")

        let dir = root.appendingPathComponent("7z-mounter-jobs-v2")
        let ticket = dir.appendingPathComponent("job_\(id).json")
        _ = try queue.enqueue(job)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: ticket)) as! [String: Any]
        json["createdAt"] = Date().timeIntervalSinceReferenceDate - 300
        try JSONSerialization.data(withJSONObject: json).write(to: ticket)
        precondition((try? queue.take(id: id)) == nil)
        try fm.removeItem(at: ticket)
        try fm.createSymbolicLink(at: ticket, withDestinationURL: sample)
        precondition((try? queue.take(id: id)) == nil)
        let preserved = try Data(contentsOf: sample)
        precondition(preserved == Data("{}".utf8))
        print("PASS stale ticket, symlink and ordinary JSON preservation")
    }

    static func testDisplay() {
        let files = ["/tmp/甲.7z", "/tmp/乙.7z", "/tmp/甲.7z"]
        let tasks = CompressionJob(mode: .extract, itemPaths: files).independentTasks
        precondition(tasks.count == 2 && tasks[0].id != tasks[1].id)
        let compress = CompressionJob(mode: .keepSource, itemPaths: files)
        precondition(compress.independentTasks.count == 1)
        var active = JobTracker()
        for task in tasks { precondition(active.begin(task.id)) }
        precondition(active.count == 2)
        precondition(active.accept(.failed(message: "test"), for: tasks[1].id))
        precondition(!active.accept(.preparing, for: tasks[1].id))
        precondition(!active.accept(.failed(message: "late"), for: tasks[1].id))
        precondition(active.count == 1)
        precondition(active.accept(.completed(archiveName: "甲", trashedCount: 0, isExtract: true), for: tasks[0].id))
        precondition(active.isEmpty)
        print("PASS grouped compression, separate extractions, exactly-once completion")
        let display = CGRect(x: -1440, y: 40, width: 1440, height: 760)
        let a = ProgressLayout(count: 1, titleWidth: 60, available: display)
        let b = ProgressLayout(count: 3, titleWidth: 500, available: display)
        let c = ProgressLayout(count: 100, titleWidth: 5000, available: display, center: display.origin)
        precondition(a.frame.height == 64 && a.frame.width == 390)
        precondition(b.frame.height == 220 && b.frame.width > a.frame.width && !b.scrolls)
        precondition(c.scrolls && display.contains(c.frame))
        for n in [1,2,3,8,13,100] {
            let tiny = CGRect(x: 0, y: -500, width: 375, height: 420)
            precondition(tiny.contains(ProgressLayout(count: n, titleWidth: 900, available: tiny).frame))
        }
        print("PASS adaptive window sizing, scrolling and negative screen coordinates")
    }

    final class Capture: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var phase: CompressionHUDPhase?
        var wouldTrash = [String]()
    }

    static func realEngine(_ root: URL) throws {
        let bin = try SevenZipManager.resolvedExecutableURL()
        let version = try SevenZipManager.verifyAndReadVersion(executableURL: bin)
        let fm = FileManager.default
        let left = root.appendingPathComponent("A/文档?.txt")
        let right = root.appendingPathComponent("B/文档?.txt")
        for (i, file) in [left, right].enumerated() {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("file\(i)".utf8).write(to: file)
        }
        let capture = Capture()
        let engine = CompressionEngine(trash: { capture.wouldTrash.append($0.path); return nil })
        func run(_ mode: CompressionMode, _ items: [URL]) {
            engine.run(job: CompressionJob(mode: mode, itemPaths: items.map(\.path))) { phase in
                switch phase {
                case .completed, .failed:
                    capture.phase = phase
                    capture.done.signal()
                default: break
                }
            }
            precondition(capture.done.wait(timeout: .now() + 30) == .success)
            guard case .completed = capture.phase else { fatalError("unexpected \(String(describing: capture.phase))") }
        }
        run(.trashSource, [left, right])
        precondition(capture.wouldTrash == [left.path, right.path])
        run(.extract, [root.appendingPathComponent("A/归档.7z")])
        for (i, name) in ["文档?.txt", "文档? 2.txt"].enumerated() {
            let stored = try Data(contentsOf: root.appendingPathComponent("A/归档/" + name))
            precondition(stored == Data("file\(i)".utf8))
        }
        let unselected = root.appendingPathComponent("A/文档X.txt")
        try Data("omit".utf8).write(to: unselected)
        run(.trashSource, [left])
        run(.extract, [root.appendingPathComponent("A/文档?.7z")])
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("A/文档X 2.txt").path))
        print("PASS \(version) real compression, readback, duplicates, literal '?' and extraction, mocked Trash")
    }
}
