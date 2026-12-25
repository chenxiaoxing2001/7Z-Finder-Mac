import Foundation

// Runs in the workflow suite's private directory. No source is moved to the real Trash.
enum ArchiveRegression {
    enum TestError: Error { case insufficientMemory }
    final class Result: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var terminal: CompressionHUDPhase?
        var outputs = [String]()
        var trashed = false
        var inMemory = false
        var onDisk = false
        var ram = false
        var attemptedRAM = false
        var diskWrite = false
    }
    static func run(in parent: URL) throws {
        let root = parent.appendingPathComponent("1.1.0")
        let fm = FileManager.default
        func file(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: false) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func launch(_ mode: CompressionMode, _ name: String, options: JobOptions = .init(),
                    free: Int64 = 1 << 35, failure: String? = nil, cancel: Bool = false,
                    stopReadback: Bool = false) -> Result {
            let capture = Result()
            let engine = CompressionEngine(trash: { _ in capture.trashed = true; return nil }, availableSpace: { _ in free })
            let job = CompressionJob(mode: mode, itemPaths: [file(name).path]).independentTasks[0]
            let control = JobControl()
            engine.run(job: job, options: options, control: control) { phase in
                switch phase {
                case .compressing(_, let detail):
                    capture.ram = detail.hasPrefix("内存压缩")
                    if capture.ram { capture.attemptedRAM = true }
                    if detail.hasPrefix("磁盘写入") { capture.diskWrite = true }
                    if cancel { control.cancel() }
                case .verifying(let fraction, let detail):
                    if detail.contains("内存") {
                        capture.inMemory = true
                        if fraction > 0.45 && stopReadback { control.cancel() }
                    }
                    if detail.contains("正在回读压缩包") { capture.onDisk = true }
                case .outputs(let paths, _): capture.outputs = paths
                case .completed, .failed, .cancelled:
                    capture.terminal = phase
                    capture.done.signal()
                default: break
                }
            }
            let timeout = options.workspaceLimitMiB >= 8192 ? 300 : 60
            precondition(capture.done.wait(timeout: .now() + .seconds(timeout)) == .success)
            switch capture.terminal {
            case .failed(let reason):
                guard let failure, reason.contains(failure), !capture.trashed else { fatalError(reason) }
            case .completed: precondition(!stopReadback && !cancel && failure == nil && !capture.outputs.isEmpty)
            case .cancelled: precondition((cancel || stopReadback) && !capture.trashed)
            default: fatalError()
            }
            return capture
        }
        func expect(_ path: String, _ data: Data) throws {
            let actual = try Data(contentsOf: file(path))
            precondition(data == actual)
        }
        // Minimal uncompressed RAR4 containing a single note.txt with a fixed CRC.
        let rar = Data(base64Encoded: "UmFyIRoHAM+QcwAADQAAAAAAAACC1HQAgCgADwAAAA8AAAADQrq3mAAAIVgUMAgApIEAAG5vdGUudHh0UkFSIHJvdW5kIHRyaXAKBLB7AAAHAA==")!
        try rar.write(to: file("样本.RAR"))
        precondition(!ArchiveName.supports("test.zip") && !ArchiveName.supports("test.zip.001"))
        precondition(ArchiveName.supports("样本.RAR") && ArchiveName.supports("ab.7Z.002"))
        _ = launch(.extract, "样本.RAR", free: 0, failure: "空间不足")
        precondition(!fm.fileExists(atPath: file("note.txt").path))
        print("PASS space preflight and ZIP exclusion")
        _ = launch(.extract, "样本.RAR")
        try expect("note.txt", Data("RAR round trip\n".utf8))
        print("PASS real RAR4 and upper-case extension")
        let rar5 = Data(base64Encoded: "UmFyIRoHAQDFGjMyAwEAACarQdwXAgIQBBCkgwJwL2rQAAEIdGVzdC50eHRSQVI1IHJvdW5kIHRyaXAKGbI6NQMFAAA=")!
        try rar5.write(to: file("新版.rar"))
        _ = launch(.extract, "新版.rar")
        try expect("test.txt", Data("RAR5 round trip\n".utf8))
        print("PASS real RAR5 stored file")
        let content = Data("preserved".utf8)
        try fm.createDirectory(at: file("资料/.DS_Store"), withIntermediateDirectories: true)
        try fm.createDirectory(at: file("资料/自建"), withIntermediateDirectories: true)
        try fm.createDirectory(at: file("资料/访达"), withIntermediateDirectories: true)
        try content.write(to: file("资料/.DS_Store/test"))
        try content.write(to: file("资料/自建/.DS_Store"))
        try Data([0,0,0,1,66,117,100,49]).write(to: file("资料/访达/.DS_Store"))
        precondition(launch(.trashSource, "资料").trashed)
        _ = launch(.extract, "资料.7z")
        try expect("资料 2/.DS_Store/test",content)
        try expect("资料 2/自建/.DS_Store",content)
        precondition(!fm.fileExists(atPath: file("资料 2/访达/.DS_Store").path))
        print("PASS Finder metadata omitted, same-named folder and custom file preserved")
        let collection = "比对资料"
        try fm.createDirectory(at: file(collection + "/空文件夹"), withIntermediateDirectories: true)
        try Data().write(to: file(collection + "/empty"))
        let block = Data((0..<65537).map { UInt8($0 % 251) })
        for i in 0..<17 {
            try block.prefix(i * 3001 + 1).write(to: file(collection + "/\(i).txt"))
        }
        var large = Data()
        for _ in 0..<193 { large.append(block) }
        try large.write(to: file(collection + "/原始数据.bin"))
        let memory = launch(.trashSource, collection, free: 0)
        precondition(memory.inMemory && !memory.onDisk && memory.trashed)
        print("PASS streaming verifies multiple files across buffer boundaries, empty files and folders without disk readback")
        let disk = JobOptions(memoryReadback: false)
        _ = launch(.trashSource, collection, options: disk, free: 0, failure: "回读校验")
        let restored = launch(.trashSource, collection, options: disk)
        precondition(!restored.inMemory && restored.onDisk && restored.trashed)
        print("PASS opt-out keeps disk space check and full disk readback")
        let stopped = launch(.trashSource, collection, stopReadback: true)
        precondition(stopped.inMemory && !stopped.trashed && !fm.fileExists(atPath: file(collection + " 3.7z").path))
        try expect(collection + "/原始数据.bin", large)
        print("PASS cancelling a running stream preserves original and publishes nothing")
        try content.write(to: file("特殊\n名称.txt"))
        let fallback = launch(.trashSource, "特殊\n名称.txt")
        precondition(fallback.onDisk && !fallback.inMemory && fallback.trashed)
        print("PASS line break in filename uses full disk readback")
        let data = Data(repeating: 42, count: 2_500_000)
        try data.write(to: file("video.mp4"))
        precondition(Packing.smart.level(files: [file("video.mp4")]) == 5)
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        let noise = try random.read(upToCount: 196608)!
        try random.close()
        try noise.write(to: file("image.jpg"))
        precondition(Packing.smart.level(files: [file("image.jpg")]) == 0)
        print("PASS smart mode samples both compressible and incompressible inputs")
        let opts = JobOptions(packing: .store, splitMiB: 1, journal: file("journal"))
        let split = launch(.trashSource, "video.mp4", options: opts, free: 0)
        precondition(split.trashed && split.inMemory && !split.onDisk)
        let base = "video 分卷/video.7z."
        let selected = [1,2,3].map { file(base + "00\($0)").path }
        precondition(CompressionJob(mode: .extract, itemPaths: selected).independentTasks.count == 1)
        _ = launch(.extract, base + "003")
        try expect("video 分卷/video.mp4", data)
        print("PASS split 7z creation, readback, grouped publication and extraction from last volume")
        try fm.moveItem(at: file(base+"002"), to:file("missing"))
        _ = launch(.extract, base+"001", failure: "002")
        try fm.moveItem(at:file("missing"), to:file(base+"002"))
        try fm.removeItem(at:file(base+"003"))
        _ = launch(.extract, base+"001", failure:"003")
        print("PASS missing middle and final volumes rejected")
        _ = launch(.trashSource, "video.mp4", cancel: true)
        precondition(!fm.fileExists(atPath: file("video.7z").path))
        print("PASS cancellation before publication, original retained")
        let long = String(repeating: "a", count: 254)
        try content.write(to: file(long))
        let output = launch(.keepSource, long).outputs[0]
        precondition((output as NSString).lastPathComponent.utf8.count <= 255)
        print("PASS long output filename fitted")
        if CommandLine.arguments.contains("--with-memory-volume") {
            let limit = JobOptions(packing: .store, splitMiB: 1, workspaceLimitMiB: 128)
            let available = MemoryWorkspace.available(limit: 128, free: WorkspaceBudget.estimatedAvailableBytes())
            print("Memory workspace budget \(available >> 20) MiB")
            let small = launch(.trashSource, "video.mp4", options: limit)
            precondition(small.ram && small.inMemory && small.trashed)
            let published = URL(fileURLWithPath: small.outputs[0])
            let volume = published.appendingPathComponent("video.7z.001")
            _ = launch(.extract, published.lastPathComponent + "/" + volume.lastPathComponent)
            try expect(published.lastPathComponent + "/video.mp4", data)
            print("PASS RAM volume split archive, verified disk copy and round trip")
            let inline = launch(.keepSource, "image.jpg", options: JobOptions(workspaceLimitMiB: -1))
            precondition(inline.ram && !inline.trashed)
            _ = launch(.extract, "image.7z")
            try expect("image 2.jpg", noise)
            print("PASS automatic memory workspace in keep mode")
            let abort = launch(.trashSource, "video.mp4", options: limit, cancel: true)
            precondition(abort.ram && !abort.trashed)
            let names = try fm.contentsOfDirectory(atPath: root.path)
            precondition(!names.contains { $0.hasPrefix(".7z_") })
            print("PASS cancelled RAM workspace released")
            try large.write(to: file("比对资料/第二份.bin"))
            let multi = launch(.trashSource, collection, options: JobOptions(workspaceLimitMiB: 128))
            precondition(multi.ram && multi.inMemory && multi.trashed)
            print("PASS streaming no longer reserves a full readback tree for folders")
            func sparse(_ name: String, size: UInt64) throws {
                let item = file(name)
                precondition(fm.createFile(atPath: item.path, contents: nil))
                let writer = try FileHandle(forWritingTo: item)
                try writer.truncate(atOffset: size)
                try writer.seek(toOffset: size - 8)
                try writer.write(contentsOf: Data("lastbyte".utf8))
                try writer.close()
            }
            let fast = JobOptions(packing: .fast, workspaceLimitMiB: 128)
            try sparse("limit.bin", size: 128 << 20)
            let close = launch(.trashSource, "limit.bin", options: fast)
            precondition(close.ram && close.inMemory && !close.onDisk && close.trashed)
            print("PASS input equal to workspace capacity compresses and streams in RAM")
            let full = launch(.trashSource, "limit.bin", options: JobOptions(packing: .fast, memoryReadback: false, workspaceLimitMiB: 128))
            precondition(full.ram && full.onDisk && full.trashed)
            print("PASS explicit full check moves only the restored tree out of a tight volume")
            let store = launch(.keepSource, "limit.bin", options: JobOptions(packing: .store, workspaceLimitMiB: 128))
            precondition(store.diskWrite && !store.attemptedRAM && !store.trashed)
            print("PASS oversized store archive bypasses a guaranteed RAM overflow")
            try sparse("over.bin", size: (128 << 20) + 1)
            let tooBig = launch(.trashSource, "over.bin", options: fast)
            precondition(!tooBig.attemptedRAM && tooBig.inMemory && tooBig.trashed)
            print("PASS over-budget task uses disk staging with streaming verification")

            let randomSource = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
            let noiseFile = file("large-noise.bin")
            precondition(fm.createFile(atPath: noiseFile.path, contents: nil))
            let writer = try FileHandle(forWritingTo: noiseFile)
            for _ in 0..<128 {
                let chunk = try randomSource.read(upToCount: 1 << 20)!
                precondition(chunk.count == 1 << 20)
                try writer.write(contentsOf: chunk)
            }
            try writer.close()
            try randomSource.close()
            let retry = launch(.trashSource, "large-noise.bin", options: JobOptions(packing: .fast, splitMiB: 16, workspaceLimitMiB: 128))
            precondition(retry.attemptedRAM && retry.diskWrite && retry.trashed && retry.inMemory)
            _ = launch(.extract, "large-noise 分卷/large-noise.7z.001")
            precondition(fm.contentsEqual(atPath: noiseFile.path, andPath: file("large-noise 分卷/large-noise.bin").path))
            print("PASS real RAM exhaustion retries on disk and verifies all split volumes")

            if CommandLine.arguments.contains("--with-8gib") {
                let big = JobOptions(packing: .fast, workspaceLimitMiB: 8192)
                try sparse("8GiB.bin", size: 8 << 30)
                for mode in [CompressionMode.keepSource, .trashSource] {
                    let budget = MemoryWorkspace.available(limit: 8192, free: WorkspaceBudget.estimatedAvailableBytes())
                    print("8 GiB test \(mode), available \(budget >> 20) MiB")
                    guard budget >= 8 << 30 else { throw TestError.insufficientMemory }
                    let result = launch(mode, "8GiB.bin", options: big)
                    precondition(result.ram && !result.diskWrite && !result.onDisk)
                    precondition(result.inMemory == (mode == .trashSource) && result.trashed == (mode == .trashSource))
                    print("PASS actual 8 GiB sparse input, 8 GiB workspace, \(mode)")
                }
            }
        }
        let workspace = file(".7z_" + UUID().uuidString)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
        let ledger = file("journal")
        let receipt = WorkspaceLease(workspace)!.record(in: ledger)!
        WorkspaceLease.recover(in: ledger)
        precondition(fm.fileExists(atPath: workspace.path))
        var doc = try JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as! [String:Any]
        doc["owner"] = Int32.max
        try JSONSerialization.data(withJSONObject: doc).write(to: receipt)
        if CommandLine.arguments.contains("--with-memory-volume") {
            guard let volume = MemoryWorkspace.create(in: workspace, bytes: 64 << 20, limit: 128) else {
                fatalError("无法创建临时内存卷")
            }
            precondition(!MemoryWorkspace.safeToRemove(workspace))
            WorkspaceLease.recover(in: ledger)
            volume.closeVolume()
            precondition(!fm.fileExists(atPath: workspace.path))
            print("PASS matched orphan RAM volume detached before deleting workspace")
        } else {
            WorkspaceLease.recover(in: ledger)
        }
        precondition(!fm.fileExists(atPath: workspace.path) && !fm.fileExists(atPath: receipt.path))
        print("PASS live workspace protected, orphan recovered")
    }
}
