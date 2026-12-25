import Foundation

// Runs in the workflow suite's private directory. No source is moved to the real Trash.
enum ArchiveRegression {
    final class Result: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var terminal: CompressionHUDPhase?
        var outputs = [String]()
        var trashed = false
    }
    static func run(in parent: URL) throws {
        let root = parent.appendingPathComponent("1.1.0")
        let fm = FileManager.default
        func file(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: false) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        func launch(_ mode: CompressionMode, _ name: String, options: JobOptions = .init(),
                    free: Int64 = 1 << 35, failure: String? = nil, cancel: Bool = false) -> Result {
            let capture = Result()
            let engine = CompressionEngine(trash: { _ in capture.trashed = true; return nil }, availableSpace: { _ in free })
            let job = CompressionJob(mode: mode, itemPaths: [file(name).path]).independentTasks[0]
            let control = JobControl()
            engine.run(job: job, options: options, control: control) { phase in
                switch phase {
                case .compressing where cancel: control.cancel()
                case .outputs(let paths, _): capture.outputs = paths
                case .completed, .failed, .cancelled:
                    capture.terminal = phase
                    capture.done.signal()
                default: break
                }
            }
            precondition(capture.done.wait(timeout: .now() + 30) == .success)
            switch capture.terminal {
            case .failed(let reason):
                guard let failure, reason.contains(failure), !capture.trashed else { fatalError(reason) }
            case .completed: precondition(!cancel && failure == nil && !capture.outputs.isEmpty)
            case .cancelled: precondition(cancel && !capture.trashed)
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
        precondition(launch(.trashSource, "video.mp4", options: opts).trashed)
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
        let workspace = file(".7z_" + UUID().uuidString)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
        let ledger = file("journal")
        let receipt = WorkspaceLease(workspace)!.record(in: ledger)!
        WorkspaceLease.recover(in: ledger)
        precondition(fm.fileExists(atPath: workspace.path))
        var doc = try JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as! [String:Any]
        doc["owner"] = Int32.max
        try JSONSerialization.data(withJSONObject: doc).write(to: receipt)
        WorkspaceLease.recover(in: ledger)
        precondition(!fm.fileExists(atPath: workspace.path) && !fm.fileExists(atPath: receipt.path))
        print("PASS live workspace protected, orphan recovered")
    }
}
