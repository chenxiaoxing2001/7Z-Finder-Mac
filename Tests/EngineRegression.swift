import Foundation

// Stand-in linked only by engine-regression.sh. No installed app or engine is used.
enum SevenZipManager {
    static func resolvedExecutableURL() throws -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("adapter")
    }
}

private final class Events: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    // The engine writes on its serial queue; inspect only after done.wait().
    var result: CompressionHUDPhase?
    var moved: [String] = []
    var injected = false
}

@main
enum EngineRegression {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("cases-" + UUID().uuidString)
        func path(_ relative: String) -> URL { root.appendingPathComponent(relative) }
        func write(_ relative: String, _ text: String) throws {
            let file = path(relative)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        func assertContent(_ relative: String, _ text: String) throws {
            let data = try Data(contentsOf: path(relative))
            precondition(data == Data(text.utf8), "wrong content: \(relative)")
        }
        @discardableResult
        func run(_ name: String, _ paths: [String], mode: CompressionMode = .trashSource,
                 fails: Bool = false, moved: Int = 0, failingItem: String? = nil,
                 inject: @escaping @Sendable (CompressionHUDPhase) -> Bool = { _ in false }) -> String {
            let events = Events()
            let engine = CompressionEngine(trash: { item in
                if item.lastPathComponent == failingItem { throw CocoaError(.fileWriteNoPermission) }
                events.moved.append(item.path)
                return root.appendingPathComponent("simulatedTrash/" + item.lastPathComponent)
            })
            let job = CompressionJob(mode: mode, itemPaths: paths.map { path($0).path })
            engine.run(job: job) { phase in
                if !events.injected { events.injected = inject(phase) }
                switch phase {
                case .completed, .failed:
                    precondition(events.result == nil)
                    events.result = phase
                    events.done.signal()
                default: break
                }
            }
            precondition(events.done.wait(timeout: .now() + 20) == .success, "timeout: \(name)")
            let value: String
            switch events.result {
            case .completed(let output, let count, _):
                precondition(!fails && count == moved, "unexpected success: \(name)")
                value = output
            case .failed(let error):
                precondition(fails, "\(name): \(error)")
                value = error
            default: fatalError(name)
            }
            precondition(events.moved.count == moved, "unexpected trash count: \(name)")
            print("PASS \(name)")
            return value
        }

        for variant in ["short", "extra", "wrong", "exit", "duplicate", "ok"] {
            let dir = "stream-" + variant
            try write(dir + "/item", "abcd")
            let good = variant == "ok"
            run("stream " + variant, [dir + "/item"], fails: !good, moved: good ? 1 : 0)
            try assertContent(dir + "/item", "abcd")
            precondition(fm.fileExists(atPath: path(dir + "/item.7z").path) == good)
        }

        try write("stall/item", "keep")
        let control = JobControl()
        let stopped = Events()
        let stalled = CompressionJob(mode: .keepSource, itemPaths: [path("stall/item").path])
        CompressionEngine().run(job: stalled, control: control) { phase in
            switch phase {
            case .compressing: DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { control.cancel() }
            case .cancelled: stopped.done.signal()
            default: break
            }
        }
        precondition(stopped.done.wait(timeout: .now() + 5) == .success)
        try assertContent("stall/item", "keep")
        let contents = try fm.contentsOfDirectory(atPath: path("stall").path)
        precondition(contents == ["item"])
        print("PASS cancellation interrupts a silent engine and cleans staging")

        try write("same/A/报告.txt", "one")
        try write("same/B/报告.txt", "two")
        let pair = ["same/A/报告.txt", "same/B/报告.txt"]
        run("duplicate basenames", pair, moved: 2)
        run("round trip", ["same/A/归档.7z"], mode: .extract)
        try assertContent("same/A/归档/报告.txt", "one")
        try assertContent("same/A/归档/报告 2.txt", "two")
        run("overlap", ["same/A", pair[0]], fails: true)
        run("missing input", [pair[0], "missing.txt"], fails: true)

        try write("race/item?.txt", "one")
        let competitor = path("race/item?.7z")
        let numbered = run("atomic collision", ["race/item?.txt"], mode: .keepSource) { phase in
            guard case .staging = phase else { return false }
            try! Data("existing".utf8).write(to: competitor, options: .withoutOverwriting)
            return true
        }
        precondition(numbered == "item? 2.7z")
        try assertContent("race/item?.7z", "existing")
        let mixed = run("missing and corrupt archives", ["race/gone.7z", "race/item?.7z", "race/item? 2.7z"],
                        mode: .extract, fails: true)
        precondition(mixed.contains("1/3") && mixed.contains("gone.7z") && mixed.contains("item?.7z"))
        try assertContent("race/item? 2.txt", "one")

        try write("change/folder/sub/file", "old")
        let editing = path("change/folder/sub/file")
        run("nested source modified", ["change/folder"], fails: true) { phase in
            guard case .verifying = phase else { return false }
            try! Data("new".utf8).write(to: editing)
            return true
        }
        try assertContent("change/folder/sub/file", "new")
        run("same bytes, new identity", ["change/folder"], fails: true) { phase in
            guard case .trashing = phase else { return false }
            try! Data("new".utf8).write(to: editing, options: .atomic)
            return true
        }

        // Finder writes .DS_Store and updates extended attributes while a folder is open.
        // Those benign metadata changes must not abort compression of unchanged content.
        try write("finder/a.jpg", "photo one")
        try write("finder/sub/b.jpg", "photo two")
        let finderFolder = path("finder")
        run("finder metadata changes tolerated", ["finder"], moved: 1) { phase in
            guard case .compressing = phase else { return false }
            try! Data([0,0,0,1,66,117,100,49] + Array("view-metadata".utf8)).write(to: finderFolder.appendingPathComponent(".DS_Store"))
            try! Data([0,0,0,1,66,117,100,49] + Array("view-metadata".utf8)).write(to: finderFolder.appendingPathComponent("sub/.DS_Store"))
            setxattr(finderFolder.appendingPathComponent("a.jpg").path, "user.finder-touch", "1", 1, 0, 0)
            return true
        }
        // Real content edits during compression are still rejected.
        try write("finder-edit/a.jpg", "photo one")
        let finderEdit = path("finder-edit/a.jpg")
        run("content edit still rejected despite metadata tolerance", ["finder-edit"], fails: true) { phase in
            guard case .compressing = phase else { return false }
            try! Data("photo changed".utf8).write(to: finderEdit)
            return true
        }

        try write("incomplete/first.txt", "first")
        try write("incomplete/second.txt", "second")
        run("valid archive missing input", ["incomplete/first.txt", "incomplete/second.txt"], fails: true)
        precondition(!fm.fileExists(atPath: path("incomplete/归档.7z").path))
        try write("broken/one", "one")
        run("failed integrity test", ["broken/one"], fails: true)
        precondition(!fm.fileExists(atPath: path("broken/one.7z").path))

        try write("verbose/data", "ok")
        run("large process output", ["verbose/data"], moved: 1)
        try write("bundle/演示.app/Contents/test", "test")
        run("package compression", ["bundle/演示.app"], mode: .keepSource)
        let app = run("package extraction", ["bundle/演示.7z"], mode: .extract)
        precondition(app == "演示 2.app")
        try write("cleanup/a", "1")
        try write("cleanup/b", "2")
        try write("cleanup/c", "3")
        let partial = run("partial trash error", ["cleanup/a", "cleanup/b", "cleanup/c"],
                          fails: true, moved: 1, failingItem: "b")
        precondition(partial.contains("simulatedTrash/a") && partial.contains("cleanup/b") && partial.contains("cleanup/c"))

        try write("link/external", "private")
        try fm.createDirectory(at: path("link/folder"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: path("link/folder/ref").path, withDestinationPath: "../external")
        run("external symlink", ["link/folder"], fails: true)
        try write("restricted/App.app/main", "internal")
        try fm.createSymbolicLink(atPath: path("restricted/App.app/alias").path, withDestinationPath: "main")
        let refusal = run("link readback rejected", ["restricted/App.app"], mode: .keepSource, fails: true)
        precondition(refusal.contains("Dangerous link") && !fm.fileExists(atPath: path("restricted/App.7z").path))
        // Hold the first two workers at the preparation callback. The third
        // job must queue, and a trash job must execute completely on its own.
        let engine = CompressionEngine(trash: { _ in nil })
        let start = (0..<5).map { _ in DispatchSemaphore(value: 0) }
        let release = (0..<5).map { _ in DispatchSemaphore(value: 0) }
        let done = (0..<5).map { _ in DispatchSemaphore(value: 0) }
        for i in 0..<5 {
            let name = "parallel/f\(i).txt"
            try write(name, "data \(i)")
            let job = CompressionJob(mode: i == 3 ? .trashSource : .keepSource, itemPaths: [path(name).path])
            engine.run(job: job) { phase in
                switch phase {
                case .preparing:
                    start[i].signal()
                    precondition(release[i].wait(timeout: .now() + 20) == .success)
                case .completed: done[i].signal()
                case .failed(let message): fatalError(message)
                default: break
                }
            }
        }
        for i in 0...1 { precondition(start[i].wait(timeout: .now() + 10) == .success) }
        precondition(start[2].wait(timeout: .now() + 0.1) == .timedOut)
        release[0].signal()
        precondition(start[2].wait(timeout: .now() + 10) == .success)
        release[2].signal()
        precondition(done[2].wait(timeout: .now() + 10) == .success)
        precondition(start[3].wait(timeout: .now() + 0.1) == .timedOut)
        release[1].signal()
        precondition(start[3].wait(timeout: .now() + 10) == .success)
        precondition(start[4].wait(timeout: .now() + 0.1) == .timedOut)
        release[3].signal()
        precondition(start[4].wait(timeout: .now() + 10) == .success)
        release[4].signal()
        for i in [0,1,3,4] { precondition(done[i].wait(timeout: .now() + 10) == .success) }
        print("PASS two workers, queued progress and exclusive cleanup")
        let entries = fm.enumerator(atPath: root.path)!.allObjects.compactMap { $0 as? String }
        precondition(!entries.contains { $0.contains(".7z_") }, "leaked workspace")
    }
}
