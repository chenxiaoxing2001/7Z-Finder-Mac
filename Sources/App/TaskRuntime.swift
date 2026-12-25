import Darwin
import Foundation
import Compression

/// The dispatch source is process-wide. Read its latest state at admission and during readback.
final class MemoryPressure: @unchecked Sendable {
    static let shared = MemoryPressure()
    private let lock = NSLock()
    private var limited = false
    private let source = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
    private init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let events = self.source.data
            self.lock.withLock { self.limited = !events.isDisjoint(with: [.warning, .critical]) }
        }
        source.activate()
    }
    var constrained: Bool { lock.withLock { limited } }
}

enum Packing: String, CaseIterable, Sendable {
    case smart = "智能", store = "极速打包", fast = "快速", standard = "标准", compact = "高压缩率"

    func level(files: [URL]) -> Int {
        switch self {
        case .store: return 0
        case .fast: return 1
        case .standard: return 5
        case .compact: return 7
        case .smart: break
        }
        // Both the format and a bounded sample must indicate incompressible data.
        let packed: Set<String> = ["jpg","jpeg","heic","webp","png","mp4","mov","m4v","mkv","mp3","m4a","aac","flac","zip","7z","rar","gz","xz","dmg"]
        guard !files.isEmpty, files.count <= 512,
              files.allSatisfy({ packed.contains($0.pathExtension.lowercased()) }) else { return 5 }
        for url in files.prefix(8) {
            guard let file = try? FileHandle(forReadingFrom: url) else { return 5 }
            defer { try? file.close() }
            guard let size = try? file.seekToEnd(), size >= 131072 else { return 5 }
            for offset in [UInt64(0), size / 2] {
                do { try file.seek(toOffset: offset) } catch { return 5 }
                guard let data = try? file.read(upToCount: 65536), data.count == 65536 else { return 5 }
                let compressed = data.withUnsafeBytes { bytes -> Int in
                    var output = [UInt8](repeating: 0, count: 70000)
                    return compression_encode_buffer(&output, 70000, bytes.bindMemory(to: UInt8.self).baseAddress!,
                                                      data.count, nil, COMPRESSION_LZ4)
                }
                if compressed < 64500 { return 5 }
            }
        }
        return 0
    }
}

struct JobOptions: Sendable {
    var packing: Packing = .standard
    var splitMiB = 0
    var conserveEnergy = false
    var memoryReadback = true
    var workspaceLimitMiB = 0
    var journal: URL?

    static func current() -> Self {
        let prefs = UserDefaults.standard
        let size = prefs.integer(forKey: "splitMiB")
        return .init(packing: Packing(rawValue: prefs.string(forKey: "packing") ?? "") ?? .smart,
                     splitMiB: [100, 500, 1024, 2048, 4000].contains(size) ? size : 0,
                     conserveEnergy: prefs.bool(forKey: "conserveEnergy") || ProcessInfo.processInfo.isLowPowerModeEnabled,
                     memoryReadback: prefs.object(forKey: "memoryReadback") as? Bool ?? true,
                     workspaceLimitMiB: WorkspaceBudget.resolvedLimit(
                         prefs.object(forKey: "workspaceLimitMiB") as? Int ?? -1,
                         customMiB: prefs.integer(forKey: "customWorkspaceMiB")),
                     journal: WorkspaceLease.directory)
    }
}

/// Cancellation wins until publication begins. After that, finish the transaction.
final class JobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var committed = false
    private var queued: (@Sendable () -> Void)?
    var cancelled: Bool { lock.withLock { stopped } }
    @discardableResult func cancel() -> Bool {
        lock.lock()
        guard !committed, !stopped else { lock.unlock(); return false }
        stopped = true
        let notify = queued
        queued = nil
        lock.unlock()
        notify?()
        return true
    }
    func onCancel(_ block: (@Sendable () -> Void)?) {
        lock.lock()
        let now = stopped
        queued = now ? nil : block
        lock.unlock()
        if now { block?() }
    }
    func check() throws { if cancelled { throw CancellationError() } }
    func commit() throws {
        try lock.withLock {
            if stopped { throw CancellationError() }
            committed = true
        }
    }
}

/// Only recover private workspaces with a matching recorded identity and no live owner.
struct WorkspaceLease: Codable {
    static var directory: URL { AppConstants.appSupportDirectory.appendingPathComponent("Workspaces") }
    let path: String
    let inode: UInt64
    let device: Int32
    let birth: Int
    let nanos: Int
    let owner: Int32
    let parent: String
    init?(_ root: URL) {
        var st = stat()
        guard lstat(root.path, &st) == 0, st.st_uid == geteuid(),
              st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o077 == 0,
              root.lastPathComponent.hasPrefix(".7z_"),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(4))) != nil else { return nil }
        path = root.path
        inode = st.st_ino
        device = st.st_dev
        birth = st.st_birthtimespec.tv_sec
        nanos = st.st_birthtimespec.tv_nsec
        owner = getpid()
        parent = root.deletingLastPathComponent().resolvingSymlinksInPath().path
    }
    func record(in folder: URL) -> URL? {
        let file = folder.appendingPathComponent(UUID().uuidString + ".json")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(self).write(to: file, options: .atomic)
            return file
        } catch { return nil }
    }
    static func recover(in folder: URL) {
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard file.pathExtension == "json", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  let data = try? Data(contentsOf: file), let item = try? JSONDecoder().decode(Self.self, from: data),
                  item.owner > 0, kill(item.owner, 0) != 0, errno == ESRCH else { continue }
            let root = URL(fileURLWithPath: item.path, isDirectory: true)
            guard let now = Self(root), item.parent == now.parent, item.device == now.device, item.inode == now.inode,
                  item.birth == now.birth, item.nanos == now.nanos, MemoryWorkspace.recover(root) else { continue }
            do { try fm.removeItem(at: root); try fm.removeItem(at: file) }
            catch { continue }
        }
    }
}

/// Stream the technical listing, keeping only a bounded line.
struct ArchiveListing {
    private var carry = Data()
    private(set) var bytes: Int64 = 0
    private(set) var encrypted = false
    mutating func feed(_ data: Data) throws {
        var start = data.startIndex
        for i in data.indices where data[i] == 10 {
            carry.append(data[start..<i])
            parse()
            start = i + 1
        }
        carry.append(data[start...])
        if carry.count > 1_048_576 { throw CompressionEngineError.extractionFailed("压缩包目录信息过长。") }
    }
    mutating func parse() {
        defer { carry.removeAll(keepingCapacity: true) }
        let text = String(decoding: carry, as: UTF8.self).trimmingCharacters(in: .newlines)
        if text == "Encrypted = +" { encrypted = true }
        if text.hasPrefix("Size = "), let n = Int64(text.dropFirst(7)), n >= 0 {
            bytes = CompressionPolicy.saturatedSum([bytes,n])
        }
    }
}
