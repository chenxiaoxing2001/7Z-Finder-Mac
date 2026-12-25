import Darwin
import Foundation

enum CompressionEngineError: LocalizedError {
    case emptySelection
    case invalidSelection(String)
    case compressionFailed(String)
    case extractionFailed(String)
    case verificationFailed(String)
    case trashFailed(String)
    case insufficientSpace(String)

    var errorDescription: String? {
        switch self {
        case .emptySelection:
            return "未选中任何文件或文件夹"
        case .invalidSelection(let detail):
            return "所选路径无效：\(detail)"
        case .compressionFailed(let detail):
            return "压缩失败：\(detail)"
        case .extractionFailed(let detail):
            return "解压失败：\(detail)"
        case .verificationFailed(let detail):
            return "校验失败，已保留源文件：\(detail)"
        case .trashFailed(let detail):
            return "压缩包已保存，未能完成清理：\(detail)"
        case .insufficientSpace(let detail):
            return "磁盘空间不足：\(detail)"
        }
    }
}

final class CompressionEngine: Sendable {
    typealias ProgressCallback = @Sendable (CompressionHUDPhase) -> Void
    typealias TrashHandler = @Sendable (URL) throws -> URL?
    typealias AvailableSpaceProvider = @Sendable (URL) -> Int64?

    private let intake = DispatchQueue(label: "com.local.sevenzmounter.selection", qos: .userInitiated)
    private let scheduler: JobScheduler
    private let control: JobControl
    private let options: JobOptions
    private let trash: TrashHandler
    private let availableSpace: AvailableSpaceProvider

    init(trash: @escaping TrashHandler = { source in
        var moved: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &moved)
        return moved as URL?
    }, availableSpace: @escaping AvailableSpaceProvider = { url in
        CompressionEngine.volumeAvailableBytes(for: url)
    }) {
        self.scheduler = JobScheduler()
        self.control = JobControl()
        self.options = JobOptions()
        self.trash = trash
        self.availableSpace = availableSpace
    }

    typealias PasswordReply = @Sendable (String?) -> Void
    typealias PasswordRequest = @Sendable (_ rejected: Bool, _ resume: @escaping PasswordReply) -> Void
    private struct PasswordNeeded: Error {}
    private struct PasswordInput: Sendable {
        let value: String
        let engine: Stamp
    }

    static func acceptsPassword(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 4095 &&
            !text.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 })
    }

    // Each invocation owns its cancellation gate and immutable preference snapshot.
    private init(parent: CompressionEngine, control: JobControl, options: JobOptions) {
        self.scheduler = parent.scheduler
        self.trash = parent.trash
        self.availableSpace = parent.availableSpace
        self.control = control
        self.options = options
    }

    func run(job: CompressionJob, options: JobOptions = .init(), control: JobControl = JobControl(),
             requestPassword: PasswordRequest? = nil, onProgress: @escaping ProgressCallback) {
        let operation = CompressionEngine(parent: self, control: control, options: options)
        intake.async {
            do {
                try control.check()
                onProgress(.scanning)
                let (sources, skipped) = try operation.selection(for: job)
                onProgress(.idle)
                operation.schedule(sources, skipped: skipped, mode: job.mode, input: nil,
                                   request: requestPassword, progress: onProgress)
            } catch {
                onProgress(control.cancelled ? .cancelled : .failed(message: error.localizedDescription))
            }
        }
    }

    private func schedule(_ sources: [Source], skipped: [String], mode: CompressionMode,
                          input: PasswordInput?, estimate: Int64? = nil, request: PasswordRequest?,
                          progress: @escaping ProgressCallback) {
        let size = CompressionPolicy.saturatedSum(sources.map(\.bytes))
        var checked = Set<dev_t>()
        let slow = sources.compactMap { source -> dev_t? in
            guard checked.insert(source.stamp.id.device).inserted else { return nil }
            let env = try? source.url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey])
            return env?.volumeIsInternal == true && env?.volumeIsLocal == true ? nil : source.stamp.id.device
        }
        let exclusive = options.conserveEnergy || CompressionPolicy.isExclusive(mode: mode, totalBytes: size)
            || (estimate ?? 0) >= CompressionPolicy.exclusiveJobBytes
        let paths = sources.flatMap { [$0.url.path] + $0.parts.keys.map(\.path) }
        scheduler.submit(paths: paths, devices: Set(slow), exclusive: exclusive, control: control,
                         cancelled: { progress(.cancelled) }) {
            do {
                try self.control.check()
                progress(.preparing)
                let tool = try SevenZipManager.resolvedExecutableURL()
                guard mode == .extract else {
                    try self.compress(sources, deleting: mode == .trashSource, using: tool,
                                      totalBytes: size, progress: progress)
                    return
                }
                let stamp = try Stamp(tool)
                if let input, input.engine != stamp {
                    throw CompressionEngineError.extractionFailed("等待密码期间引擎已更换，请重新解压。")
                }
                do {
                    if estimate == nil, sources.count == 1 {
                        let source = sources[0]
                        try self.validate(source)
                        let listing = try self.runTool(tool, ["l", "-slt", "-ba"], [source.url.path],
                            in: source.url.deletingLastPathComponent(), interactive: true,
                            password: input?.value, failure: CompressionEngineError.extractionFailed, percent: { _ in })
                        if listing.encrypted && input == nil { throw PasswordNeeded() }
                        progress(.plan(bytes: listing.bytes, readback: false))
                        progress(.idle)
                        self.schedule(sources, skipped: skipped, mode: mode, input: input, estimate: listing.bytes,
                                      request: request, progress: progress)
                        return
                    }
                    try self.extract(sources, skipped: skipped, using: tool, password: input?.value,
                                     estimate: estimate, progress: progress)
                } catch is PasswordNeeded {
                    try self.control.check()
                    guard let request else {
                        progress(.failed(message: "此压缩包需要解压密码。"))
                        return
                    }
                    progress(.waitingForPassword)
                    request(input != nil) { answer in
                        guard !self.control.cancelled else { progress(.cancelled); return }
                        guard let answer else { progress(.skipped); return }
                        progress(.idle)
                        let response = PasswordInput(value: answer, engine: stamp)
                        self.intake.async {
                            self.schedule(sources, skipped: skipped, mode: mode, input: response,
                                          request: request, progress: progress)
                        }
                    }
                }
            } catch {
                progress(self.control.cancelled ? .cancelled : .failed(message: error.localizedDescription))
            }
        }
    }

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    /// lstat keeps a link distinct from its target. Include nanosecond metadata for
    /// changes that preserve the byte count or manually reset the modification date.
    private struct Stamp: Equatable {
        let id: Identity
        let mode: mode_t
        let offline: Bool
        let size: off_t
        let mtime, mtimeNS, ctime, ctimeNS: Int

        /// Content-oriented equality used by the manifest checks.
        ///
        /// - Directory timestamps and sizes are ignored: Finder creating or updating
        ///   `.DS_Store` while the user browses a folder changes them without changing
        ///   any archived content.
        /// - `ctime` is ignored: Finder labels, Quick Look "last used" dates and other
        ///   extended-attribute updates change ctime while file content and mtime stay
        ///   identical. Both are common while a large external-drive folder is browsed.
        ///
        /// Identity, type, size and modification time are still compared for regular
        /// files and links, so content edits and atomic replacements are still detected.
        static func == (lhs: Stamp, rhs: Stamp) -> Bool {
            guard lhs.id == rhs.id, lhs.mode == rhs.mode else { return false }
            if lhs.isFolder { return true }
            return lhs.size == rhs.size && lhs.mtime == rhs.mtime && lhs.mtimeNS == rhs.mtimeNS
        }

        var isFolder: Bool { mode & S_IFMT == S_IFDIR }
        var isFile: Bool { mode & S_IFMT == S_IFREG }
        var isLink: Bool { mode & S_IFMT == S_IFLNK }

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                throw CompressionEngineError.invalidSelection("\(url.path)（\(String(cString: strerror(errno)))）")
            }
            id = Identity(device: info.st_dev, inode: info.st_ino)
            offline = (info.st_flags & UInt32(SF_DATALESS)) != 0
            mode = info.st_mode
            size = info.st_size
            mtime = info.st_mtimespec.tv_sec
            mtimeNS = info.st_mtimespec.tv_nsec
            ctime = info.st_ctimespec.tv_sec
            ctimeNS = info.st_ctimespec.tv_nsec
        }
    }

    private typealias Manifest = [String: Stamp]

    private struct Source {
        let url: URL
        let stamp: Stamp
        let original: Manifest?
        /// Total logical bytes of the file, or of all regular files below a folder.
        let bytes: Int64
        var parts: [URL: Stamp] = [:]
        var entryCount = 1
        var links = false
    }

    private func requireLocal(_ url: URL, _ stamp: Stamp) throws {
        guard !stamp.offline else {
            throw CompressionEngineError.invalidSelection("云端项目尚未下载。请在访达中选择「立即下载」后重试：\(url.path)")
        }
    }

    private func volumes(_ url: URL) throws -> [URL: Stamp] {
        guard let series = ArchiveName.series(url.lastPathComponent) else { return [:] }
        let parent = url.deletingLastPathComponent()
        var indexes = Set<Int>()
        for name in try FileManager.default.contentsOfDirectory(atPath: parent.path) {
            guard let item = ArchiveName.series(name), item.prefix == series.prefix, item.suffix == series.suffix,
                  series.name(item.index) == name else { continue }
            indexes.insert(item.index)
        }
        guard let end = indexes.max(), end <= 100_000 else {
            throw CompressionEngineError.invalidSelection("分卷缺失或数量过多，请检查首卷。")
        }
        var parts = [URL: Stamp]()
        for n in 1...end {
            try control.check()
            let name = series.name(n)
            guard indexes.contains(n) else { throw CompressionEngineError.invalidSelection("缺少分卷：\(name)") }
            let item = parent.appendingPathComponent(name, isDirectory: false)
            let stamp = try Stamp(item)
            try requireLocal(item, stamp)
            guard stamp.isFile, stamp.size > 0 else { throw CompressionEngineError.invalidSelection("分卷无效：\(name)") }
            parts[item] = stamp
        }
        return parts
    }

    private func validate(_ source: Source) throws {
        guard try Stamp(source.url) == source.stamp, try volumes(source.url) == source.parts else {
            throw CompressionEngineError.invalidSelection("压缩包或分卷已发生变化，请重新选择。")
        }
    }

    private func selection(for job: CompressionJob) throws -> ([Source], [String]) {
        let extracting = job.mode == .extract
        var seen: Set<Identity> = []
        var sources: [Source] = []
        var skipped: [String] = []
        for path in job.itemPaths {
            try control.check()
            guard path.hasPrefix("/"), !path.utf8.contains(0) else {
                throw CompressionEngineError.invalidSelection(path)
            }
            let input = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
            if extracting && !ArchiveName.supports(input.lastPathComponent) { continue }
            let parent = input.deletingLastPathComponent().resolvingSymlinksInPath()
            let url = parent.appendingPathComponent(input.lastPathComponent, isDirectory: false)
            if extracting {
                do {
                    let parts = try volumes(url)
                    let stamp = try Stamp(url)
                    try requireLocal(url, stamp)
                    guard stamp.isFile, seen.insert(stamp.id).inserted else {
                        throw CompressionEngineError.invalidSelection("不是普通文件或重复选择：\(path)")
                    }
                    sources.append(Source(url: url, stamp: stamp, original: nil, bytes: Int64(stamp.size), parts: parts))
                } catch {
                    skipped.append(error.localizedDescription)
                }
                continue
            }
            let stamp = try Stamp(url)
            try requireLocal(url, stamp)
            guard url.path != "/", stamp.isFile || stamp.isFolder,
                  seen.insert(stamp.id).inserted else {
                throw CompressionEngineError.invalidSelection("不能处理重复项目、链接或特殊路径：\(path)")
            }
            if stamp.isFolder, try stamp.id.device != Stamp(parent).id.device {
                throw CompressionEngineError.invalidSelection("不能压缩整个挂载卷：\(path)")
            }
            // Walking the manifest once here both validates the folder before scheduling
            // and measures its size for large-job scheduling and readback space planning.
            let tree = stamp.isFile ? ["": stamp] : try manifest(at: url)
            guard tree[""] == stamp else { throw changed(url) }
            let bytes = logicalBytes(of: tree)
            sources.append(Source(url: url, stamp: stamp, original: job.mode == .trashSource ? tree : nil, bytes: bytes,
                                  entryCount: tree.count, links: tree.values.contains(where: { $0.isLink })))
        }
        if sources.isEmpty && !skipped.isEmpty {
            throw CompressionEngineError.extractionFailed(skipped.joined(separator: "\n"))
        }
        guard !sources.isEmpty else { throw CompressionEngineError.emptySelection }

        // Check by file identity so aliases, case differences and path spelling cannot
        // place the output/staging directory inside another item being archived.
        if sources.contains(where: { $0.stamp.isFolder }) {
            var checked = Set<Identity>()
            for source in sources {
                var parent = source.url.deletingLastPathComponent()
                while parent.path != "/" {
                    let id = try Stamp(parent).id
                    guard !seen.contains(id) else {
                        throw CompressionEngineError.invalidSelection("请勿同时选择父文件夹和内部项目：\(source.url.path)")
                    }
                    if !checked.insert(id).inserted { break }
                    parent.deleteLastPathComponent()
                }
            }
        }
        return (sources, skipped)
    }

    private func logicalBytes(of manifest: Manifest) -> Int64 {
        CompressionPolicy.saturatedSum(manifest.values.compactMap { $0.isFile ? Int64($0.size) : nil })
    }

    private func changed(_ url: URL) -> CompressionEngineError {
        .verificationFailed("项目已变化或未完整归档：\(url.path)")
    }

    /// Walk real directories only. Relative, internal links are allowed for application
    /// bundles; external or absolute links and special files are never sent to the tool.
    // Treat only a regular Finder database as metadata, never a directory, link
    // or an arbitrary user file sharing the name. Never remove anything in the source.
    private func finderDatabase(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var header = [UInt8](repeating: 0, count: 8)
        return read(fd, &header, 8) == 8 && header == [0,0,0,1,66,117,100,49]
    }

    private func manifest(at root: URL, cleanStaged: Bool = false, preserveMetadata: Bool = false) throws -> Manifest {
        let fm = FileManager.default
        let rootStamp = try Stamp(root)
        var result: Manifest = [:]
        var pending: [(URL, String)] = [(root, "")]
        while let (item, key) = pending.popLast() {
            try control.check()
            let stamp = try Stamp(item)
            try requireLocal(item, stamp)
            if !preserveMetadata, !key.isEmpty, stamp.isFile, item.lastPathComponent == ".DS_Store",
               finderDatabase(item) {
                if cleanStaged { try fm.removeItem(at: item) }
                continue
            }
            guard stamp.id.device == rootStamp.id.device, result[key] == nil else {
                throw CompressionEngineError.invalidSelection("发现挂载点或重名路径：\(item.path)")
            }
            result[key] = stamp
            if stamp.isFolder {
                for name in try fm.contentsOfDirectory(atPath: item.path) {
                    let child = item.appendingPathComponent(name, isDirectory: false)
                    pending.append((child, key.isEmpty ? name : "\(key)/\(name)"))
                }
            } else if stamp.isLink {
                let target = try fm.destinationOfSymbolicLink(atPath: item.path)
                let resolved = item.resolvingSymlinksInPath()
                guard !target.hasPrefix("/"), resolved.path.hasPrefix(root.path + "/"),
                      fm.fileExists(atPath: resolved.path) else {
                    throw CompressionEngineError.invalidSelection("发现外部或失效的符号链接：\(item.path)")
                }
            } else if !stamp.isFile {
                throw CompressionEngineError.invalidSelection("不支持此文件类型：\(item.path)")
            }
        }
        return result
    }

    /// Compare both directions: extra entries, missing empty folders, link conversions,
    /// content changes and same-size replacements must all stop a destructive operation.
    private func compare(_ original: URL, with copy: URL, expected: Manifest? = nil) throws {
        let fm = FileManager.default
        let from = try manifest(at: original)
        let to = try manifest(at: copy)
        guard expected == nil || expected == from, from.count == to.count else { throw changed(original) }
        for (key, stamp) in from {
            try control.check()
            let a = key.isEmpty ? original : original.appendingPathComponent(key, isDirectory: false)
            let b = key.isEmpty ? copy : copy.appendingPathComponent(key, isDirectory: false)
            guard let other = to[key], other.mode & S_IFMT == stamp.mode & S_IFMT else { throw changed(a) }
            if stamp.isFile {
                guard stamp.size == other.size, fm.contentsEqual(atPath: a.path, andPath: b.path) else {
                    throw changed(a)
                }
            } else if stamp.isLink {
                guard try fm.destinationOfSymbolicLink(atPath: a.path) == fm.destinationOfSymbolicLink(atPath: b.path) else {
                    throw changed(a)
                }
            }
        }
    }

    // MARK: - Private, same-volume staging and exclusive publication

    private func inWorkspace<T>(in parent: URL, body: (URL) throws -> T) throws -> T {
        let root = parent.appendingPathComponent(".7z_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let id = try Stamp(root).id
        let receipt = options.journal.flatMap { WorkspaceLease(root)?.record(in: $0) }
        defer {
            if (try? Stamp(root).id) == id, MemoryWorkspace.safeToRemove(root) {
                do {
                    try FileManager.default.removeItem(at: root)
                    if let receipt { try? FileManager.default.removeItem(at: receipt) }
                } catch { /* Keep the receipt for next launch. */ }
            }
        }
        return try body(root)
    }

    private func makeDirectory(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return url
    }

    private static func fit(_ stem: String, ending: String) -> String {
        guard stem.utf8.count + ending.utf8.count > 255 else { return stem + ending }
        var result = ""
        for character in stem {
            guard result.utf8.count + String(character).utf8.count + ending.utf8.count <= 255 else { break }
            result.append(character)
        }
        return (result.isEmpty ? "_" : result) + ending
    }

    private struct Name {
        let stem: String
        let suffix: String

        init(_ item: URL, isFolder: Bool) {
            let package = isFolder && (item.pathExtension.lowercased() == "app" ||
                (try? item.resourceValues(forKeys: [.isPackageKey]).isPackage) == true)
            let keepExtension = !isFolder || package
            suffix = keepExtension && !item.pathExtension.isEmpty ? "." + item.pathExtension : ""
            stem = suffix.isEmpty ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
        }

        func numbered(_ index: Int) -> String {
            index == 1 ? stem + suffix : CompressionEngine.fit(stem, ending: " \(index)" + suffix)
        }
    }

    /// Never check-then-remove a final path. A competing writer or dangling symlink
    /// wins the name and we retry. Use exclusive operations only.
    private func publish(_ item: URL, as name: String, in directory: URL) throws -> URL {
        let desired = directory.appendingPathComponent(name, isDirectory: false)
        let stamp = try Stamp(item)
        let parts = Name(desired, isFolder: stamp.isFolder)
        for index in 1...100_000 {
            let destination = directory.appendingPathComponent(parts.numbered(index), isDirectory: false)
            if renamex_np(item.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            var code = errno
            // link(2) is also exclusive. Leave the staged name for workspace cleanup.
            if stamp.isFile && (code == ENOTSUP || code == EINVAL) {
                if link(item.path, destination.path) == 0 { return destination }
                code = errno
            }
            if code == EEXIST || code == ENOTEMPTY { continue }
            if code == ENOTSUP || code == EINVAL {
                throw CompressionEngineError.invalidSelection("此磁盘无法安全保存该项目，请移至本机磁盘后重试。")
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
        }
        throw CompressionEngineError.invalidSelection("同名项目过多：\(desired.path)")
    }

    private func stage(_ sources: [Source], in input: URL, readback: inout MemoryReadback?) throws -> (copies: [URL], hasLinks: Bool, level: Int) {
        let folder = sources.count == 1 ? input : try makeDirectory(AppConstants.archiveFolderName, in: input)
        var names = Set<String>()
        var hasLinks = false
        if sources.count > 1 {
            _ = readback?.include(AppConstants.archiveFolderName, folder: true, size: 0)
        }
        var candidates = [URL]()
        let copies = try sources.map { source in
            guard try Stamp(source.url) == source.stamp else { throw changed(source.url) }
            try control.check()
            let name = Name(source.url, isFolder: source.stamp.isFolder)
            var index = 1
            var target: URL
            repeat {
                let candidate = name.numbered(index)
                index += 1
                target = folder.appendingPathComponent(candidate, isDirectory: false)
                let key = candidate.precomposedStringWithCanonicalMapping
                    .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                if names.insert(key).inserted && (try? Stamp(target)) == nil { break }
            } while true
            // Prefer an APFS copy-on-write clone. The staged snapshot stays independent of
            // later edits to the source but does not require another full copy on disk.
            do {
                try StagingCloner.materialize(from: source.url, to: target)
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain &&
                        (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)) {
                throw CompressionEngineError.insufficientSpace(
                    "整理待压缩内容时空间不足。此磁盘无法使用写时复制克隆，暂存需要与源文件等量的额外空间。请释放空间后重试。"
                )
            }
            let staged = try manifest(at: target, cleanStaged: true)
            if staged.values.contains(where: { $0.isLink }) { hasLinks = true }
            if hasLinks { readback = nil }
            if let plan = readback {
                let prefix = sources.count == 1 ? "" : AppConstants.archiveFolderName + "/"
                let top = prefix + target.lastPathComponent
                for (relative, stamp) in staged {
                    let key = relative.isEmpty ? top : top + "/" + relative
                    if !plan.include(key, folder: stamp.isFolder, size: stamp.size) {
                        readback = nil
                        break
                    }
                }
            }
            if options.packing == .smart && !hasLinks && candidates.count <= 512 {
                for (relative, stamp) in staged where stamp.isFile {
                    candidates.append(relative.isEmpty ? target : target.appendingPathComponent(relative, isDirectory: false))
                    if candidates.count > 512 { break }
                }
            }
            return target
        }
        return (copies, hasLinks, options.packing.level(files: hasLinks ? [] : candidates))
    }

    // MARK: - Compression

    private func compress(_ sources: [Source], deleting: Bool, using tool: URL,
                          totalBytes: Int64, progress: ProgressCallback) throws {
        let first = sources[0]
        let directory = first.url.deletingLastPathComponent()
        let multiple = sources.count > 1
        let targetName = multiple ? AppConstants.archiveFolderName : first.url.lastPathComponent
        let stem = multiple ? targetName : Name(first.url, isFolder: first.stamp.isFolder).stem
        let split = options.splitMiB > 0
        let archiveName = Self.fit(stem, ending: split ? ".7z.001" : ".7z")
        let base = split ? String(archiveName.dropLast(4)) : archiveName
        progress(.plan(bytes: totalBytes, readback: deleting))

        let publishedName = try inWorkspace(in: directory) { diskRoot in
            var memory: MemoryWorkspace?
            var layout: WorkspaceBudget.Plan?
            if options.workspaceLimitMiB != 0 {
                let room = MemoryWorkspace.available(limit: options.workspaceLimitMiB,
                                                     free: WorkspaceBudget.estimatedAvailableBytes())
                let info = try? directory.resourceValues(forKeys: [.volumeSupportsFileCloningKey])
                let canClone = info?.volumeSupportsFileCloning == true &&
                    sources.allSatisfy { $0.stamp.id.device == first.stamp.id.device }
                let restore = (deleting && !options.memoryReadback) || sources.contains(where: { $0.links })
                layout = WorkspaceBudget.plan(bytes: totalBytes, entries: sources.reduce(0) { $0 + $1.entryCount },
                                              capacity: room, canClone: canClone, fullReadback: restore)
                if let layout {
                    memory = MemoryWorkspace.create(in: diskRoot, bytes: layout.bytes, limit: options.workspaceLimitMiB)
                }
            }
            if MemoryPressure.shared.constrained {
                memory?.closeVolume()
                memory = nil
            }
            defer { memory?.closeVolume() }
            try control.check()
            progress(.staging(detail: "正在整理 \(sources.count) 个项目…"))
            var inputRoot = layout?.stageInRAM == true ? memory?.url ?? diskRoot : diskRoot
            var input = try makeDirectory("input", in: inputRoot)
            var readback = deleting && options.memoryReadback ? MemoryReadback(input: input) : nil
            let staged: [URL], hasLinks: Bool, level: Int
            do {
                (staged, hasLinks, level) = try stage(sources, in: input, readback: &readback)
            } catch CompressionEngineError.insufficientSpace where inputRoot != diskRoot {
                // Resource forks and metadata may exceed the logical input estimate.
                try control.check()
                memory?.closeVolume()
                memory = nil
                inputRoot = diskRoot
                input = try makeDirectory("input", in: diskRoot)
                readback = deleting && options.memoryReadback ? MemoryReadback(input: input) : nil
                (staged, hasLinks, level) = try stage(sources, in: input, readback: &readback)
            }
            let checkReadback = deleting || hasLinks
            progress(.plan(bytes: totalBytes, readback: checkReadback))
            let limit = CompressionPolicy.threadCount(totalBytes: totalBytes)
            let threadCap = MemoryPressure.shared.constrained ? 1 : (options.conserveEnergy || level == 7 ? 2 : limit)
            let threads = min(limit, threadCap)
            var compressOptions = ["a", "-t7z", "-mx=\(level)", "-mmt=\(threads)", "-snl"]
            if split { compressOptions.append("-v\(options.splitMiB)m") }
            var root = layout?.archiveInRAM == true ? memory?.url ?? diskRoot : diskRoot
            // Stored data cannot shrink. Skip a doomed in-memory write when
            // the payload alone would fill the remaining filesystem.
            if root != diskRoot, level == 0, let free = Self.usableBytes(root),
               free <= totalBytes + 65536 {
                root = diskRoot
            }
            func encode(in workspace: URL) throws -> (destination: URL, temporary: URL) {
                try control.check()
                let destination = split ? try makeDirectory("parts", in: workspace) : workspace
                let temporary = destination.appendingPathComponent(split ? archiveName : "pending.7z", isDirectory: false)
                let out = split ? destination.appendingPathComponent(base, isDirectory: false) : temporary
                let detail = workspace != diskRoot ? "内存压缩：" + archiveName :
                    (memory != nil ? "磁盘写入：" + archiveName : archiveName)
                progress(.compressing(progress: 0, detail: detail))
                if workspace == diskRoot && inputRoot == diskRoot {
                    memory?.closeVolume()
                    memory = nil
                }
                try runTool(tool, compressOptions, [out.path, targetName], in: input,
                            failure: CompressionEngineError.compressionFailed) {
                    progress(.compressing(progress: $0, detail: detail))
                }
                return (destination, temporary)
            }
            let destination: URL, temporary: URL
            do {
                (destination, temporary) = try encode(in: root)
            } catch CompressionEngineError.insufficientSpace where root != diskRoot {
                // Only retry an out-of-space error during creation, never a
                // verification or publication error. Reuse the identical snapshot.
                try control.check()
                root = diskRoot
                (destination, temporary) = try encode(in: diskRoot)
            }
            let archiveInRAM = root != diskRoot
            let components = split ? try volumes(temporary) : [:]
            let compressed = try Stamp(temporary)
            guard compressed.isFile, compressed.size > 0 else {
                throw CompressionEngineError.compressionFailed("未生成有效的压缩包")
            }

            let detail = "正在校验 \(archiveName)"
            progress(.verifying(progress: 0, detail: detail))
            try runTool(tool, ["t"], [temporary.path], in: root, failure: CompressionEngineError.verificationFailed) {
                progress(.verifying(progress: checkReadback ? $0 * 0.45 : $0, detail: detail))
            }
            var verifiedInMemory = false
            if let plan = readback {
                do {
                    progress(.verifying(progress: 0.45, detail: "正在核对回读清单…"))
                    try runTool(tool, ["l", "-slt", "-ba", "-sccUTF-8"], [temporary.path], in: root,
                                readback: plan, failure: CompressionEngineError.verificationFailed) { _ in }
                    try plan.finishListing()
                    progress(.verifying(progress: 0.45, detail: "正在内存中回读…"))
                    try runTool(tool, ["x", "-so"], [temporary.path], in: root, readback: plan,
                                failure: CompressionEngineError.verificationFailed) {
                        progress(.verifying(progress: 0.45 + 0.45 * $0, detail: "正在内存中回读…"))
                    }
                    try plan.finish()
                    verifiedInMemory = true
                } catch is MemoryReadback.Unsupported {
                    // Unrecognized technical listing. Retain the complete disk check.
                }
                readback = nil
            }
            if checkReadback && !verifiedInMemory {
                try control.check()
                // Only a full readback requires space for an entire restored copy.
                let required = CompressionPolicy.readbackRequiredBytes(for: totalBytes)
                // A listing can turn out to require a full check after creation.
                // Route only that restored tree to disk if the RAM volume is tight.
                let restoreRoot = archiveInRAM && (Self.usableBytes(root) ?? 0) >= required ? root : diskRoot
                if let available = availableSpace(restoreRoot), available < required {
                    throw CompressionEngineError.insufficientSpace("""
                        回读校验约需 \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) 可用空间，\
                        当前仅剩 \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file))。\
                        源文件尚未改动，请释放磁盘空间后重试。
                        """)
                }
                // A successful 't' cannot detect a missing input. Read the archive back
                // and compare every entry (including empty directories) before publishing.
                let restored = try makeDirectory("restored", in: restoreRoot)
                progress(.verifying(progress: 0.45, detail: "正在回读压缩包…"))
                // 7zz can create a link that its own extraction policy rejects. Keep
                // its link protections enabled and refuse to publish such an archive.
                let failedReadback: Failure = { detail in
                    .verificationFailed((hasLinks ? "含符号链接的压缩包无法安全解压。\n" : "") + detail)
                }
                try unpack(temporary, into: restored, using: tool, failure: failedReadback) {
                    progress(.verifying(progress: 0.45 + 0.4 * $0, detail: "正在回读压缩包…"))
                }
                progress(.verifying(progress: 0.85, detail: "正在核对压缩包内容…"))
                try compare(input, with: restored)
            }
            if deleting {
                progress(.verifying(progress: 0.95, detail: "正在复核源文件…"))
                for (source, copy) in zip(sources, staged) {
                    try compare(source.url, with: copy, expected: source.original)
                }
            }
            guard try Stamp(temporary) == compressed, try (!split || volumes(temporary) == components) else {
                throw changed(temporary)
            }
            var publishItem = split ? destination : temporary
            var finalStamp = compressed
            var finalParts = components
            if archiveInRAM {
                // Only the checked archive crosses onto the destination filesystem.
                // Recheck the copy before publishing and bind trash guards to its new identity.
                try control.check()
                let copy = diskRoot.appendingPathComponent(split ? "parts" : "pending.7z", isDirectory: split)
                do {
                    try FileManager.default.copyItem(at: publishItem, to: copy)
                } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                    throw CompressionEngineError.insufficientSpace("目标磁盘无法容纳最终压缩包，已保留源文件。")
                }
                let lead = split ? copy.appendingPathComponent(archiveName, isDirectory: false) : copy
                finalStamp = try Stamp(lead)
                if split { finalParts = try volumes(lead) }
                try compare(publishItem, with: copy)
                guard try Stamp(lead) == finalStamp, try (!split || volumes(lead) == finalParts) else {
                    throw changed(lead)
                }
                publishItem = copy
            }
            try control.commit()
            progress(.finishing)
            // A directory gives a set of split volumes one atomic publication point.
            let archive = try publish(publishItem,
                                      as: split ? Self.fit(stem, ending: " 分卷") : archiveName, in: directory)
            let outputSize = split ? logicalBytes(of: Dictionary(uniqueKeysWithValues: components.map { ($0.key.path, $0.value) })) : Int64(compressed.size)
            progress(.outputs(paths: [archive.path], bytes: outputSize))
            if deleting {
                progress(.trashing(detail: "正在移至废纸篓…"))
                let lead = split ? archive.appendingPathComponent(archiveName) : archive
                let expected = Dictionary(uniqueKeysWithValues: finalParts.map {
                    (archive.appendingPathComponent($0.key.lastPathComponent, isDirectory: false), $0.value)
                })
                try moveToTrash(sources, archive: lead, compressed: finalStamp, parts: expected)
            }
            return archive.lastPathComponent
        }
        progress(.completed(archiveName: publishedName, trashedCount: deleting ? sources.count : 0, isExtract: false))
    }

    private static func usableBytes(_ root: URL) -> Int64? {
        var info = statfs()
        guard statfs(root.path, &info) == 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    /// Free space reported for the volume holding `url`, or nil when the filesystem cannot
    /// provide a reliable estimate (for example some network providers).
    static func volumeAvailableBytes(for url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else { return nil }
        let available = [values.volumeAvailableCapacityForImportantUsage, values.volumeAvailableCapacity.map(Int64.init)].compactMap { $0 }
        if let usable = available.filter({ $0 > 0 }).min() { return usable }
        return available.contains(0) ? 0 : nil
    }

    private func moveToTrash(_ sources: [Source], archive: URL, compressed: Stamp, parts: [URL: Stamp]) throws {
        let published = try Stamp(archive)
        // A rename changes ctime, but must not change the file or its contents.
        guard published.id == compressed.id, published.size == compressed.size,
              published.mtime == compressed.mtime, published.mtimeNS == compressed.mtimeNS else {
            throw changed(archive)
        }
        for source in sources {
            guard try manifest(at: source.url) == source.original else { throw changed(source.url) }
        }
        var moved: [String] = []
        for (index, source) in sources.enumerated() {
            do {
                guard try manifest(at: source.url) == source.original, try Stamp(archive) == published, try volumes(archive) == parts else {
                    throw CompressionEngineError.invalidSelection("源文件或压缩包已发生变化")
                }
                let destination = try trash(source.url)
                moved.append("\(source.url.path) → \(destination?.path ?? "废纸篓")")
            } catch {
                let remaining = sources.dropFirst(index + 1).map { $0.url.path }
                throw CompressionEngineError.trashFailed("""
                    \(source.url.path)（\(error.localizedDescription)）
                    压缩包：\(archive.path)
                    已移动 \(moved.count) 项，若要恢复请从废纸篓放回：\(moved.joined(separator: "\n"))
                    尚未处理 \(remaining.count) 项：\(remaining.joined(separator: "\n"))
                    """)
            }
        }
    }

    // MARK: - Extraction

    private func extract(_ archives: [Source], skipped: [String], using tool: URL, password: String?, estimate: Int64?, progress: ProgressCallback) throws {
        var finished = 0
        var failures = skipped
        var lastName = archives[0].url.lastPathComponent
        for source in archives {
            let archive = source.url
            let parent = archive.deletingLastPathComponent()
            var published: [String] = []
            do {
                try validate(source)
                if let bytes = estimate, bytes > 0, let free = availableSpace(parent) {
                    let need = CompressionPolicy.saturatedSum([bytes, min(64 * 1024 * 1024, bytes / 100 + 65536)])
                    guard free >= need else {
                        throw CompressionEngineError.insufficientSpace("解压预计需要 \(ByteCountFormatter.string(fromByteCount: need, countStyle: .file))，当前可用 \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))。")
                    }
                }
                try inWorkspace(in: parent) { root in
                    progress(.extracting(progress: 0, detail: archive.lastPathComponent))
                    try unpack(archive, into: root, using: tool, interactive: archives.count == 1,
                               password: password, failure: CompressionEngineError.extractionFailed) {
                        progress(.extracting(progress: $0, detail: archive.lastPathComponent))
                    }
                    try validate(source)
                    let items = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    guard !items.isEmpty else {
                        throw CompressionEngineError.extractionFailed("空压缩包")
                    }
                    // Moving a root item can rename it. Links must remain inside their
                    // own root item even if another top-level item gets a new name.
                    for item in items { _ = try manifest(at: item, preserveMetadata: true) }
                    try control.commit()
                    progress(.finishing)
                    for item in items {
                        let result = try publish(item, as: item.lastPathComponent, in: parent)
                        published.append(result.path)
                        if items.count == 1 { lastName = result.lastPathComponent }
                    }
                }
                progress(.outputs(paths: published, bytes: estimate ?? 0))
                finished += 1
            } catch is PasswordNeeded {
                throw PasswordNeeded()
            } catch {
                if control.cancelled { throw CancellationError() }
                // Keep already published results. Never move them back or delete
                // something another process might have opened or replaced.
                if !published.isEmpty { progress(.outputs(paths: published, bytes: 0)) }
                let partial = published.isEmpty ? "" : "\n已经解出：\(published.joined(separator: "\n"))"
                failures.append("\(archive.path)：\(error.localizedDescription)\(partial)")
            }
        }
        if !failures.isEmpty {
            throw CompressionEngineError.extractionFailed("完成 \(finished)/\(archives.count + skipped.count) 个压缩包\n" +
                                                          failures.joined(separator: "\n"))
        }
        let summary = archives.count == 1 ? lastName : "\(finished) 个压缩包"
        progress(.completed(archiveName: summary, trashedCount: 0, isExtract: true))
    }

    private typealias Failure = (String) -> CompressionEngineError

    private func unpack(_ archive: URL, into destination: URL, using tool: URL, interactive: Bool = false,
                        password: String? = nil, failure: Failure, percent: (Double) -> Void) throws {
        try runTool(tool, ["x", "-aou", "-o\(destination.path)"], [archive.path], in: destination,
                    interactive: interactive, password: password, failure: failure, percent: percent)
    }

    /// Drain synchronously. Binary readback must never mix stdout with diagnostics. No
    /// callbacks from an earlier process can outlive its final status or the next job.
    @discardableResult
    private func runTool(_ tool: URL, _ options: [String], _ paths: [String], in directory: URL,
                         interactive: Bool = false, password: String? = nil, readback: MemoryReadback? = nil,
                         failure: Failure, percent: (Double) -> Void) throws -> ArchiveListing {
        try control.check()
        let listing = options.first == "l"
        var metadata = ArchiveListing()
        let parentID = try Stamp(directory).id
        let child = Process()
        child.executableURL = tool
        let stdout = interactive || (listing && readback != nil) ? "-bso1" : "-bso0"
        let reporting = listing || readback != nil ? "-bsp0" : "-bsp1"
        child.arguments = options + [stdout, reporting, "-spd", "-y", "--"] + paths
        child.currentDirectoryURL = directory
        if let password {
            guard interactive, Self.acceptsPassword(password) else {
                throw failure("密码过长或含换行等不支持的字符。")
            }
            // A single bounded line fits in a fresh macOS pipe. Fill before launch
            // to avoid a broken pipe if 7zz exits without reading its input.
            let input = Pipe()
            try input.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
            try input.fileHandleForWriting.close()
            child.standardInput = input.fileHandleForReading
            child.arguments?.insert("-sccUTF-8", at: 1)
        } else {
            child.standardInput = FileHandle.nullDevice
        }
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = readback == nil ? pipe : FileHandle.nullDevice
        let pattern = try NSRegularExpression(pattern: #"(?<!\d)(\d{1,3})\s*%"#)
        do { try child.run() } catch { throw failure(error.localizedDescription) }

        var last = 0
        var tail = Data()
        var carry = ""
        var prompted = false
        var rejected = false
        let handle = pipe.fileHandleForReading
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 65536)
        var lastCheck = Date()
        var eof = false
        defer {
            if child.isRunning {
                child.terminate()
                for _ in 0..<10 where child.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
            }
        }
        while !eof || child.isRunning {
            try control.check()
            if Date().timeIntervalSince(lastCheck) >= 3 {
                guard (try? Stamp(directory).id) == parentID else {
                    throw failure("工作目录不可用，请检查移动磁盘或网络连接。")
                }
                lastCheck = Date()
            }
            if eof { Thread.sleep(forTimeInterval: 0.04); continue }
            let ready = poll(&descriptor, 1, 200)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw failure("读取引擎输出失败。") }
            let count = read(handle.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw failure("读取引擎输出失败。") }
            if count == 0 { eof = true; continue }
            if let readback {
                try buffer.withUnsafeBytes { storage in
                    let bytes = UnsafeRawBufferPointer(rebasing: storage.prefix(count))
                    if listing { try readback.listing(bytes) }
                    else { try readback.compare(bytes) }
                }
                if !listing && readback.total > 0 {
                    let value = Int(Double(readback.processed) / Double(readback.total) * 100)
                    if value > last { last = value; percent(Double(value) / 100) }
                }
                continue
            }
            let data = Data(buffer.prefix(count))
            if listing { try metadata.feed(data) }
            tail.append(data)
            if tail.count > 8192 { tail.removeFirst(tail.count - 8192) }
            let chunk = carry + String(decoding: data, as: UTF8.self)
            if interactive {
                if chunk.contains("\nEnter password:") || chunk.contains("\nEnter password (will not be echoed):") {
                    prompted = true
                }
                if chunk.localizedCaseInsensitiveContains("Wrong password") { rejected = true }
            }
            carry = String(chunk.suffix(40))
            if listing { continue }
            let range = NSRange(chunk.startIndex..<chunk.endIndex, in: chunk)
            if let match = pattern.matches(in: chunk, range: range).last,
               let number = Range(match.range(at: 1), in: chunk),
               let value = Int(chunk[number]), value > last, value <= 100 {
                last = value
                percent(Double(value) / 100)
            }
        }
        child.waitUntilExit()
        guard child.terminationReason == .exit, child.terminationStatus == 0 else {
            if readback != nil {
                throw failure("内存回读未完成（退出码 \(child.terminationStatus)）。请检查压缩包和引擎。")
            }
            if interactive, child.terminationReason == .exit, prompted,
               (password == nil && child.terminationStatus == 255) ||
               (password != nil && child.terminationStatus == 2 && rejected) {
                throw PasswordNeeded()
            }
            let diagnostics = String(decoding: tail, as: UTF8.self)
            if diagnostics.localizedCaseInsensitiveContains("not enough space") ||
               diagnostics.localizedCaseInsensitiveContains("no space left") ||
               diagnostics.localizedCaseInsensitiveContains("disk full") {
                throw CompressionEngineError.insufficientSpace("请释放空间后重试。")
            }
            if let file = paths.first, let series = ArchiveName.series((file as NSString).lastPathComponent),
               diagnostics.localizedCaseInsensitiveContains("unexpected end") ||
               diagnostics.localizedCaseInsensitiveContains("missing volume") {
                let count = (try? volumes(URL(fileURLWithPath: file, isDirectory: false)).count) ?? 0
                throw failure("分卷不完整或已损坏，请确认是否缺少 \(series.name(count + 1))，并检查已下载的各卷。")
            }
            // Do not forward diagnostics from a password-bearing invocation.
            if password != nil {
                throw failure("无法完成解压，请检查文件完整性、目录权限和剩余空间（退出码 \(child.terminationStatus)）。")
            }
            let error = String(decoding: tail, as: UTF8.self)
                .components(separatedBy: .controlCharacters)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.suffix(4).joined(separator: " ")
            if error.localizedCaseInsensitiveContains("No space left on device") ||
                error.localizedCaseInsensitiveContains("not enough space") ||
                error.localizedCaseInsensitiveContains("There is not enough space on the disk") {
                throw failure("磁盘空间不足，无法完成写入。请释放磁盘空间后重试。")
            }
            throw failure(error.isEmpty ? "退出码 \(child.terminationStatus)" : error)
        }
        metadata.parse()
        return metadata
    }
}

// Only the admission queue mutates these collections. Enqueueing never waits for a worker.
// Overlapping paths and destructive tasks wait for exclusive access, in submission order.
private final class JobScheduler: @unchecked Sendable {
    private struct Request: Sendable {
        let paths: [String]
        let exclusive: Bool
        let devices: Set<dev_t>
        let control: JobControl
        let cancelled: @Sendable () -> Void
        let execute: @Sendable () -> Void

        func conflicts(with other: Request) -> Bool {
            if exclusive || other.exclusive || !devices.isDisjoint(with: other.devices) { return true }
            var a = 0, b = 0
            while a < paths.count && b < other.paths.count {
                let left = paths[a], right = other.paths[b]
                if left.hasPrefix(right) || right.hasPrefix(left) { return true }
                if left < right { a += 1 } else { b += 1 }
            }
            return false
        }
    }

    private let admission = DispatchQueue(label: "com.local.sevenzmounter.admission", qos: .userInitiated)
    private let workers = DispatchQueue(label: "com.local.sevenzmounter.workers", qos: .userInitiated, attributes: .concurrent)
    private var active = [UUID: Request]()
    private var pending = [Request]()
    private var bypasses = 0

    func submit(paths: [String], devices: Set<dev_t>, exclusive: Bool, control: JobControl,
                cancelled: @escaping @Sendable () -> Void, execute: @escaping @Sendable () -> Void) {
        let normalized = paths.map { $0.precomposedStringWithCanonicalMapping.lowercased() + "/" }.sorted()
        let request = Request(paths: normalized, exclusive: exclusive, devices: devices,
                              control: control, cancelled: cancelled, execute: execute)
        admission.async {
            self.pending.append(request)
            control.onCancel { [weak self, weak control] in
                guard let owner = self, let token = control else { return }
                owner.admission.async {
                    if let i = owner.pending.firstIndex(where: { $0.control === token }) {
                        owner.pending.remove(at: i).cancelled()
                        owner.startNext()
                    }
                }
            }
            self.startNext()
        }
    }

    private func startNext() {
        dispatchPrecondition(condition: .onQueue(admission))
        let pressure = ProcessInfo.processInfo.thermalState
        let slots = MemoryPressure.shared.constrained || pressure == .serious || pressure == .critical || ProcessInfo.processInfo.physicalMemory < (6 << 30) ? 1 : 2
        while active.count < slots && !pending.isEmpty {
            var index = 0
            while active.values.contains(where: { $0.conflicts(with: pending[index]) }) ||
                  pending.prefix(index).contains(where: { $0.conflicts(with: pending[index]) }) {
                if pending[index].exclusive || bypasses >= 3 || index >= 15 || index + 1 == pending.count { return }
                index += 1
            }
            bypasses = index == 0 ? 0 : bypasses + 1
            let request = pending.remove(at: index)
            request.control.onCancel(nil)
            let token = UUID()
            active[token] = request
            workers.async {
                request.execute()
                self.admission.async {
                    self.active[token] = nil
                    self.startNext()
                }
            }
        }
    }
}
