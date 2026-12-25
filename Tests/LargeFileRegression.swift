import Darwin
import Foundation

// Stand-ins linked only by large-file-regression.sh. The fake adapter writes a tiny
// placeholder archive so sparse multi-gigabyte inputs exercise staging/scheduling without
// actually running a slow compression algorithm.
enum SevenZipManager {
    static func resolvedExecutableURL() throws -> URL {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("adapter")
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: CompressionHUDPhase?
    private var trashCalls = 0

    func store(_ phase: CompressionHUDPhase) {
        lock.lock(); defer { lock.unlock() }
        stored = phase
    }

    func recordTrashCall() {
        lock.lock(); defer { lock.unlock() }
        trashCalls += 1
    }

    var result: CompressionHUDPhase? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    var trashCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return trashCalls
    }
}

@main
enum LargeFileRegression {
    static func check(_ condition: Bool, _ label: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL \(label)\n".utf8))
            exit(1)
        }
        print("PASS \(label)")
    }

    @MainActor
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("7z-large-test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // MARK: Scheduling and memory policy

        let mb = WorkspaceBudget.mib
        func capacity(_ limit: Int, _ free: Int64, _ reserved: Int64 = 0, _ pressure: Bool = false) -> Int64 {
            WorkspaceBudget.capacity(limitMiB: limit, free: free * mb, reserved: reserved * mb,
                                     physical: 48 << 30, pressure: pressure) / mb
        }
        check(capacity(0, 8192) == 0 && capacity(-1, 29491) == 8192, "48 GiB with 60 percent available allows 8 GiB")
        check(capacity(-1, 20480) == 8192 && capacity(-1, 20480, 1024) == 7168, "shared automatic allowance")
        check(WorkspaceBudget.automaticLimit(physical: 96 << 30) == 16384 * mb &&
              WorkspaceBudget.automaticLimit(physical: 192 << 30) == 32768 * mb, "automatic follows hardware above the 16 GiB preset")
        check(WorkspaceBudget.automaticLimit(physical: 24 << 30) == 4096 * mb, "24 GiB scales to 4 GiB")
        check(WorkspaceBudget.choices.contains(16384) && capacity(16384, 40960) == 16384,
              "16 GiB manual preset")
        check(WorkspaceBudget.parseGiB(" 12.5 ", physical: 48 << 30) == 12800 &&
              WorkspaceBudget.parseGiB("24", physical: 96 << 30) == 24576 &&
              WorkspaceBudget.parseGiB("0.125", physical: 48 << 30) == 128, "fractional and large custom GiB values")
        for bad in ["", "0", "-1", "0.124", "48.1", "Inf", "NaN", "abc", "1.2.3", "1e8"] {
            check(WorkspaceBudget.parseGiB(bad, physical: 48 << 30) == nil, "reject invalid custom input [\(bad)]")
        }
        check(WorkspaceBudget.resolvedLimit(-1, customMiB: 24576) == -1 &&
              WorkspaceBudget.resolvedLimit(WorkspaceBudget.custom, customMiB: 24576, physical: 96 << 30) == 24576 &&
              WorkspaceBudget.resolvedLimit(WorkspaceBudget.custom, customMiB: 24576, physical: 16 << 30) == -1,
              "custom and automatic selection stay independent across machines")
        check(WorkspaceBudget.capacity(limitMiB: 24576, free: 70 << 30, reserved: 0,
                                       physical: 128 << 30, pressure: false) == 24 << 30,
              "custom budget above presets")
        check(WorkspaceBudget.capacity(limitMiB: Int.max, free: 40 << 30, reserved: 0,
                                       physical: 48 << 30, pressure: false) == 0, "out-of-range stored number cannot overflow")
        check(WorkspaceBudget.estimatedPages(free: 100, inactive: 40, fileBacked: 30, speculative: 20) == 110 &&
              WorkspaceBudget.estimatedPages(free: 100, inactive: 40, fileBacked: 200, speculative: 20) == 140 &&
              WorkspaceBudget.estimatedPages(free: 100, inactive: 40, fileBacked: 0, speculative: 20) == 100,
              "cache estimate excludes speculative pages and bounds cache allowance")
        func plan(_ bytes: Int64, room: Int64 = 8 << 30, clone: Bool = true, restore: Bool = false) -> WorkspaceBudget.Plan? {
            WorkspaceBudget.plan(bytes: bytes, entries: 1, capacity: room, canClone: clone, fullReadback: restore)
        }
        for size: Int64 in [4 << 30, 7 << 30, (8 << 30) - 1, 8 << 30] {
            let p = plan(size)!
            check(p.bytes <= 8 << 30 && p.archiveInRAM && !p.stageInRAM,
                  "APFS snapshot leaves the RAM volume for the archive, \(size) input bytes")
        }
        check(plan(8 << 30)!.bytes == 8 << 30 && plan((8 << 30) + 1) == nil, "strict 8 GiB cap")
        check(plan(7 << 30, room: 6 << 30) == nil, "respect lower available budget")
        check(plan(5 << 30, room: 16 << 30, restore: true)!.bytes > 10 << 30, "full readback can reserve a restored tree")
        check(plan(5 << 30, room: 16 << 30)!.bytes < 6 << 30, "streaming readback does not reserve another copy")
        let nonClone = plan(7 << 30, clone: false)!
        check(nonClone.stageInRAM && !nonClone.archiveInRAM, "non-cloning disk avoids a staging write")
        check(plan(1 << 30, clone: false)!.archiveInRAM && plan(1 << 30, clone: false)!.stageInRAM,
              "non-cloning disk can still keep both copies in RAM when they fit")
        let available = WorkspaceBudget.estimatedAvailableBytes()
        let room = MemoryWorkspace.available(limit: -1, free: available)
        print("Local memory in MiB: physical \(ProcessInfo.processInfo.physicalMemory >> 20), estimated available \((available ?? 0) >> 20), automatic limit \(WorkspaceBudget.automaticLimit() >> 20), remaining \(room >> 20)")
        check(capacity(512, 8192, 128) == 384 && capacity(128, 8192, 128) == 0, "concurrent tasks share cap")
        check(capacity(8192, 10240) == 4096 && capacity(512, 4196) == 100, "free memory and headroom both limit workspace")
        check(capacity(512, 8192, 0, true) == 0 && capacity(8192, 900) == 0, "pressure and low RAM bypass memory workspace")
        check(plan(100 * mb, room: 128 * mb)!.archiveInRAM, "100 MiB source is eligible on 128 MiB")
        check(plan(.max) == nil, "huge jobs cannot overflow budget")
        let gib: Int64 = 1024 * 1024 * 1024
        let gibU: UInt64 = 1024 * 1024 * 1024
        check(CompressionPolicy.exclusiveJobBytes == 4 * gib, "large job threshold is 4 GiB")
        check(CompressionPolicy.isExclusive(mode: .keepSource, totalBytes: 4 * gib), "4 GiB keep job is exclusive")
        check(!CompressionPolicy.isExclusive(mode: .keepSource, totalBytes: 4 * gib - 1), "smaller keep job shares workers")
        check(CompressionPolicy.isExclusive(mode: .trashSource, totalBytes: 1), "trash job is always exclusive")
        check(!CompressionPolicy.isExclusive(mode: .extract, totalBytes: Int64.max), "extraction scheduling is unchanged")
        check(CompressionPolicy.threadCount(totalBytes: 0, cores: 16, memory: 48 * gibU) == 8, "48 GiB keeps 8 threads")
        check(CompressionPolicy.threadCount(totalBytes: 0, cores: 16, memory: 16 * gibU) == 8, "16 GiB keeps 8 threads")
        check(CompressionPolicy.threadCount(totalBytes: 0, cores: 16, memory: 8 * gibU) == 4, "8 GiB scales down to 4 threads")
        check(CompressionPolicy.threadCount(totalBytes: 0, cores: 16, memory: 4 * gibU) == 2, "4 GiB scales down to 2 threads")
        check(CompressionPolicy.threadCount(totalBytes: 0, cores: 1, memory: 64 * gibU) == 1, "single core stays at one thread")
        check(CompressionPolicy.threadCount(totalBytes: 0, cores: 16, memory: 1 * gibU) == 1, "very low RAM stays at one thread")
        for (ram, mib) in [(4, 1), (8, 1), (16, 2), (32, 4), (48, 4), (64, 8), (192, 8)] {
            check(CompressionPolicy.readbackBufferBytes(memory: UInt64(ram) * gibU) == mib << 20,
                  "\(ram) GiB sets comparison buffer ceiling to \(mib) MiB")
        }
        check(CompressionPolicy.readbackBufferBytes(memory: 64 * gibU, constrained: true) == 256 << 10,
              "memory pressure reduces the comparison buffer to 256 KiB")
        print("Detected \(ProcessInfo.processInfo.physicalMemory >> 30) GiB, readback cap \(CompressionPolicy.readbackBufferBytes() >> 20) MiB")
        check(CompressionPolicy.readbackRequiredBytes(for: 100 * gib) == 101 * gib + 64 * 1024 * 1024, "readback keeps margin")
        check(CompressionPolicy.readbackRequiredBytes(for: Int64.max) == Int64.max, "readback estimate saturates")
        check(CompressionPolicy.saturatedSum([Int64.max, 1]) == Int64.max, "byte sum saturates")

        // MARK: Copy-on-write staging

        let src = root.appendingPathComponent("clone-src", isDirectory: true)
        try fm.createDirectory(at: src.appendingPathComponent("sub", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("empty", isDirectory: true), withIntermediateDirectories: true)
        let original = Data((0..<(4 * 1024 * 1024)).map { UInt8(($0 * 31) & 0xff) })
        let sourceFile = src.appendingPathComponent("sub/data.bin")
        try original.write(to: sourceFile)
        try fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "sub/data.bin")

        let dst = root.appendingPathComponent("clone-dst", isDirectory: true)
        try StagingCloner.materialize(from: src, to: dst)
        check(try Data(contentsOf: dst.appendingPathComponent("sub/data.bin")) == original, "clone preserves file content")
        check(try fm.destinationOfSymbolicLink(atPath: dst.appendingPathComponent("link").path) == "sub/data.bin",
              "clone preserves internal symlinks")
        var isDirectory: ObjCBool = false
        check(fm.fileExists(atPath: dst.appendingPathComponent("empty").path, isDirectory: &isDirectory) && isDirectory.boolValue,
              "clone preserves empty folders")

        // The clone must remain the old content after the original is edited.
        try Data(repeating: 0x2B, count: 1024).write(to: sourceFile, options: .atomic)
        check(try Data(contentsOf: dst.appendingPathComponent("sub/data.bin")) == original,
              "staged clone remains an independent snapshot")

        var rejectedExisting = false
        do {
            try StagingCloner.materialize(from: src, to: dst)
        } catch {
            rejectedExisting = true
        }
        check(rejectedExisting, "staging refuses to overwrite an existing destination")

        // MARK: Multi-gigabyte sparse job

        let bigDir = root.appendingPathComponent("big", isDirectory: true)
        let smallDir = root.appendingPathComponent("small", isDirectory: true)
        try fm.createDirectory(at: bigDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: smallDir, withIntermediateDirectories: true)
        let huge = bigDir.appendingPathComponent("超大文件.bin")
        check(fm.createFile(atPath: huge.path, contents: nil), "create sparse fixture")
        let hugeSize: Int64 = 5 * gib
        let fd = open(huge.path, O_WRONLY)
        check(fd >= 0 && ftruncate(fd, off_t(hugeSize)) == 0, "size sparse fixture to 5 GiB")
        close(fd)
        let hugeAttributes = try fm.attributesOfItem(atPath: huge.path)
        check((hugeAttributes[.size] as? NSNumber)?.int64Value == hugeSize, "fixture logical size is 5 GiB")

        let smallFile = smallDir.appendingPathComponent("小文件.txt")
        try Data("small".utf8).write(to: smallFile)

        final class Events: @unchecked Sendable {
            private let lock = NSLock()
            private var bigStartedFlag = false
            private var bigCompletedAt: TimeInterval?
            private var smallPreparingAt: TimeInterval?
            var bigStarted = DispatchSemaphore(value: 0)
            var bigDone = DispatchSemaphore(value: 0)
            var smallDone = DispatchSemaphore(value: 0)
            var bigError: String?
            var smallError: String?

            func record(_ phase: CompressionHUDPhase, isBig: Bool) {
                lock.lock(); defer { lock.unlock() }
                let now = ProcessInfo.processInfo.systemUptime
                if isBig {
                    switch phase {
                    case .compressing:
                        if !bigStartedFlag { bigStartedFlag = true; bigStarted.signal() }
                    case .completed: bigCompletedAt = now; bigDone.signal()
                    case .failed(let message): bigError = message; bigCompletedAt = now; bigDone.signal()
                    default: break
                    }
                } else {
                    switch phase {
                    case .preparing: smallPreparingAt = now
                    case .completed: smallDone.signal(); smallPreparingAt = smallPreparingAt ?? now
                    case .failed(let message): smallError = message; smallDone.signal()
                    default: break
                    }
                }
            }

            var values: (TimeInterval, TimeInterval) {
                lock.lock(); defer { lock.unlock() }
                return (smallPreparingAt ?? .infinity, bigCompletedAt ?? 0)
            }
        }

        let events = Events()
        let engine = CompressionEngine(trash: { _ in nil })
        let bigJob = CompressionJob(mode: .keepSource, itemPaths: [huge.path])
        let smallJob = CompressionJob(mode: .keepSource, itemPaths: [smallFile.path])

        engine.run(job: bigJob) { events.record($0, isBig: true) }
        check(events.bigStarted.wait(timeout: .now() + 15) == .success, "5 GiB job starts compressing")
        engine.run(job: smallJob) { events.record($0, isBig: false) }

        check(events.bigDone.wait(timeout: .now() + 30) == .success, "5 GiB job finishes")
        check(events.smallDone.wait(timeout: .now() + 30) == .success, "following small job finishes")
        check(events.bigError == nil, "5 GiB job succeeds: \(events.bigError ?? "")")
        check(events.smallError == nil, "small job succeeds: \(events.smallError ?? "")")

        let (smallPreparingAt, bigCompletedAt) = events.values
        check(smallPreparingAt >= bigCompletedAt, "5 GiB job ran exclusively; next job started after completion")
        check(fm.fileExists(atPath: bigDir.appendingPathComponent("超大文件.7z").path), "5 GiB archive published")
        check(fm.fileExists(atPath: smallDir.appendingPathComponent("小文件.7z").path), "small archive published")
        let hugeAfter = try fm.attributesOfItem(atPath: huge.path)
        check((hugeAfter[.size] as? NSNumber)?.int64Value == hugeSize, "source untouched in keep mode")
        let entries = fm.enumerator(atPath: root.path)?.allObjects.compactMap { $0 as? String } ?? []
        check(!entries.contains(where: { $0.contains(".7z_") }), "no workspace leaked after large job")

        // MARK: Readback space preflight

        // An unsupported listing needs disk verification before touching the source. When the
        // volume cannot hold that copy, fail before extraction/trashing and keep the source.
        let preflight = ResultBox()
        let lowSpaceEngine = CompressionEngine(
            trash: { _ in preflight.recordTrashCall(); return nil },
            availableSpace: { _ in 100 * 1024 * 1024 }
        )
        let preflightDone = DispatchSemaphore(value: 0)
        lowSpaceEngine.run(job: CompressionJob(mode: .trashSource, itemPaths: [huge.path])) { phase in
            switch phase {
            case .completed, .failed:
                preflight.store(phase)
                preflightDone.signal()
            default: break
            }
        }
        check(preflightDone.wait(timeout: .now() + 30) == .success, "low-space delete job settles")
        if case .failed(let message) = preflight.result {
            check(message.contains("磁盘空间不足") && message.contains("回读校验"),
                  "low-space readback fails with a clear message")
        } else {
            check(false, "low-space delete job reports failure")
        }
        check(preflight.trashCallCount == 0, "nothing moves to Trash after low-space readback failure")
        check(fm.fileExists(atPath: huge.path), "source preserved after low-space readback failure")
        check(!fm.fileExists(atPath: bigDir.appendingPathComponent("超大文件 2.7z").path),
              "no partial archive is published after low-space readback failure")

        print("大文件回归测试全部通过")
    }
}
