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
    private let scheduler = JobScheduler()
    private let trash: TrashHandler
    private let availableSpace: AvailableSpaceProvider

    init(trash: @escaping TrashHandler = { source in
        var moved: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &moved)
        return moved as URL?
    }, availableSpace: @escaping AvailableSpaceProvider = { url in
        CompressionEngine.volumeAvailableBytes(for: url)
    }) {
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

    func run(job: CompressionJob, requestPassword: PasswordRequest? = nil, onProgress: @escaping ProgressCallback) {
        intake.async {
            do {
                // Freeze the selection once. A retry must still refer to the same archive.
                let (sources, skipped) = try self.selection(for: job)
                self.schedule(sources, skipped: skipped, mode: job.mode, input: nil,
                              request: requestPassword, progress: onProgress)
            } catch {
                onProgress(.failed(message: error.localizedDescription))
            }
        }
    }

    private func schedule(_ sources: [Source], skipped: [String], mode: CompressionMode,
                          input: PasswordInput?, request: PasswordRequest?, progress: @escaping ProgressCallback) {
        let totalBytes = CompressionPolicy.saturatedSum(sources.map(\.bytes))
        scheduler.submit(paths: sources.map { $0.url.path },
                         exclusive: CompressionPolicy.isExclusive(mode: mode, totalBytes: totalBytes)) {
            progress(.preparing)
            do {
                let tool = try SevenZipManager.resolvedExecutableURL()
                guard mode == .extract else {
                    try self.compress(sources, deleting: mode == .trashSource, using: tool,
                                      totalBytes: totalBytes, progress: progress)
                    return
                }
                let stamp = try Stamp(tool)
                if let input, input.engine != stamp {
                    throw CompressionEngineError.extractionFailed("等待密码期间引擎已更换，请重新解压。")
                }
                do {
                    try self.extract(sources, skipped: skipped, using: tool, password: input?.value, progress: progress)
                } catch is PasswordNeeded {
                    guard let request else {
                        progress(.failed(message: "此压缩包需要解压密码。"))
                        return
                    }
                    // Return the worker and path reservation while the user is typing.
                    progress(.waitingForPassword)
                    request(input != nil) { answer in
                        guard let answer else { progress(.skipped); return }
                        progress(.idle)
                        let response = PasswordInput(value: answer, engine: stamp)
                        self.schedule(sources, skipped: skipped, mode: mode, input: response,
                                      request: request, progress: progress)
                    }
                }
            } catch {
                progress(.failed(message: error.localizedDescription))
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
    }

    private func selection(for job: CompressionJob) throws -> ([Source], [String]) {
        let extracting = job.mode == .extract
        var seen: Set<Identity> = []
        var sources: [Source] = []
        var skipped: [String] = []
        for path in job.itemPaths {
            guard path.hasPrefix("/"), !path.utf8.contains(0) else {
                throw CompressionEngineError.invalidSelection(path)
            }
            let input = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
            if extracting && input.pathExtension.lowercased() != "7z" { continue }
            let parent = input.deletingLastPathComponent().resolvingSymlinksInPath()
            let url = parent.appendingPathComponent(input.lastPathComponent, isDirectory: false)
            if extracting {
                do {
                    let stamp = try Stamp(url)
                    guard stamp.isFile, seen.insert(stamp.id).inserted else {
                        throw CompressionEngineError.invalidSelection("不是普通文件或重复选择：\(path)")
                    }
                    sources.append(Source(url: url, stamp: stamp, original: nil, bytes: Int64(stamp.size)))
                } catch {
                    skipped.append(error.localizedDescription)
                }
                continue
            }
            let stamp = try Stamp(url)
            guard url.path != "/", stamp.isFile || stamp.isFolder,
                  seen.insert(stamp.id).inserted else {
                throw CompressionEngineError.invalidSelection("不能处理重复项目、链接或特殊路径：\(path)")
            }
            if stamp.isFolder, try stamp.id.device != Stamp(parent).id.device {
                throw CompressionEngineError.invalidSelection("不能压缩整个挂载卷：\(path)")
            }
            // Walking the manifest once here both validates the folder before scheduling
            // and measures its size for large-job scheduling and readback space planning.
            let bytes = stamp.isFile ? Int64(stamp.size) : logicalBytes(of: try manifest(at: url))
            sources.append(Source(url: url, stamp: stamp, original: nil, bytes: bytes))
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
        guard job.mode == .trashSource else { return (sources, skipped) }
        let recorded = try sources.map { source in
            let original = try manifest(at: source.url)
            guard original[""] == source.stamp else { throw changed(source.url) }
            return Source(url: source.url, stamp: source.stamp, original: original, bytes: source.bytes)
        }
        return (recorded, skipped)
    }

    private func logicalBytes(of manifest: Manifest) -> Int64 {
        CompressionPolicy.saturatedSum(manifest.values.compactMap { $0.isFile ? Int64($0.size) : nil })
    }

    private func changed(_ url: URL) -> CompressionEngineError {
        .verificationFailed("项目已变化或未完整归档：\(url.path)")
    }

    /// Walk real directories only. Relative, internal links are allowed for application
    /// bundles; external or absolute links and special files are never sent to the tool.
    private func manifest(at root: URL) throws -> Manifest {
        let fm = FileManager.default
        let rootStamp = try Stamp(root)
        var result: Manifest = [:]
        var pending: [(URL, String)] = [(root, "")]
        while let (item, key) = pending.popLast() {
            let stamp = try Stamp(item)
            guard stamp.id.device == rootStamp.id.device, result[key] == nil else {
                throw CompressionEngineError.invalidSelection("发现挂载点或重名路径：\(item.path)")
            }
            result[key] = stamp
            if stamp.isFolder {
                for name in try fm.contentsOfDirectory(atPath: item.path) {
                    // Finder view metadata, not user content. It can appear or be rewritten
                    // at any time while a folder is open in a Finder window.
                    if name == ".DS_Store" { continue }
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
        defer {
            if (try? Stamp(root).id) == id {
                try? FileManager.default.removeItem(at: root)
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
            index == 1 ? stem + suffix : "\(stem) \(index)\(suffix)"
        }
    }

    /// Never check-then-remove a final path. A competing writer or dangling symlink
    /// wins the name and we retry. Unsupported exclusive rename fails closed.
    private func publish(_ item: URL, as name: String, in directory: URL) throws -> URL {
        let desired = directory.appendingPathComponent(name, isDirectory: false)
        let parts = Name(desired, isFolder: try Stamp(item).isFolder)
        for index in 1...100_000 {
            let destination = directory.appendingPathComponent(parts.numbered(index), isDirectory: false)
            if renamex_np(item.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            let code = errno
            if code == EEXIST || code == ENOTEMPTY { continue }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: destination.path])
        }
        throw CompressionEngineError.invalidSelection("同名项目过多：\(desired.path)")
    }

    private func stage(_ sources: [Source], in input: URL) throws -> (copies: [URL], hasLinks: Bool) {
        let folder = sources.count == 1 ? input : try makeDirectory(AppConstants.archiveFolderName, in: input)
        var names = Set<String>()
        var hasLinks = false
        let copies = try sources.map { source in
            guard try Stamp(source.url) == source.stamp else { throw changed(source.url) }
            if source.original == nil && source.stamp.isFolder { _ = try manifest(at: source.url) }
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
            let staged = try manifest(at: target)
            if staged.values.contains(where: { $0.isLink }) { hasLinks = true }
            return target
        }
        return (copies, hasLinks)
    }

    // MARK: - Compression

    private func compress(_ sources: [Source], deleting: Bool, using tool: URL,
                          totalBytes: Int64, progress: ProgressCallback) throws {
        let first = sources[0]
        let directory = first.url.deletingLastPathComponent()
        let multiple = sources.count > 1
        let targetName = multiple ? AppConstants.archiveFolderName : first.url.lastPathComponent
        let stem = multiple ? targetName : Name(first.url, isFolder: first.stamp.isFolder).stem
        let archiveName = stem + ".7z"

        let publishedName = try inWorkspace(in: directory) { root in
            progress(.staging(detail: "正在整理 \(sources.count) 个项目…"))
            let input = try makeDirectory("input", in: root)
            let (staged, hasLinks) = try stage(sources, in: input)
            let checkReadback = deleting || hasLinks
            let temporary = root.appendingPathComponent("pending.7z", isDirectory: false)

            progress(.compressing(progress: 0, detail: archiveName))
            let threads = CompressionPolicy.threadCount(totalBytes: totalBytes)
            var compressOptions = ["a", "-t7z", "-mx=5", "-mmt=\(threads)", "-snl"]
            if sources.contains(where: { $0.stamp.isFolder }) {
                // Finder's view metadata is excluded from folder archives; it is recreated
                // automatically and must not make a running compression look "changed".
                // -spd disables wildcard expansion, so exclude the literal name recursively.
                compressOptions.append("-xr!.DS_Store")
            }
            try runTool(tool, compressOptions, [temporary.path, targetName],
                        in: input, failure: CompressionEngineError.compressionFailed) {
                progress(.compressing(progress: $0, detail: archiveName))
            }
            let compressed = try Stamp(temporary)
            guard compressed.isFile, compressed.size > 0 else {
                throw CompressionEngineError.compressionFailed("未生成有效的压缩包")
            }

            let detail = "正在校验 \(archiveName)"
            progress(.verifying(progress: 0, detail: detail))
            try runTool(tool, ["t"], [temporary.path], in: root, failure: CompressionEngineError.verificationFailed) {
                progress(.verifying(progress: checkReadback ? $0 * 0.45 : $0, detail: detail))
            }
            if checkReadback {
                // Readback extracts a complete second copy beside the pending archive.
                // Fail clearly before doing that work if the volume cannot hold it. The
                // source is still untouched, so no cleanup or rollback is needed.
                let required = CompressionPolicy.readbackRequiredBytes(for: totalBytes)
                if let available = availableSpace(root), available < required {
                    throw CompressionEngineError.insufficientSpace("""
                        回读校验约需 \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) 可用空间，\
                        当前仅剩 \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file))。\
                        源文件尚未改动，请释放磁盘空间后重试。
                        """)
                }
                // A successful 't' cannot detect a missing input. Read the archive back
                // and compare every entry (including empty directories) before publishing.
                let restored = try makeDirectory("restored", in: root)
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
            guard try Stamp(temporary) == compressed else { throw changed(temporary) }
            let archive = try publish(temporary, as: archiveName, in: directory)
            if deleting {
                progress(.trashing(detail: "正在移至废纸篓…"))
                try moveToTrash(sources, archive: archive, compressed: compressed)
            }
            return archive.lastPathComponent
        }
        progress(.completed(archiveName: publishedName, trashedCount: deleting ? sources.count : 0, isExtract: false))
    }

    /// Free space reported for the volume holding `url`, or nil when the filesystem cannot
    /// provide a reliable estimate (for example some network providers).
    static func volumeAvailableBytes(for url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage { return important }
        if let basic = values.volumeAvailableCapacity { return Int64(basic) }
        return nil
    }

    private func moveToTrash(_ sources: [Source], archive: URL, compressed: Stamp) throws {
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
                guard try manifest(at: source.url) == source.original, try Stamp(archive) == published else {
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

    private func extract(_ archives: [Source], skipped: [String], using tool: URL, password: String?, progress: ProgressCallback) throws {
        var finished = 0
        var failures = skipped
        var lastName = archives[0].url.lastPathComponent
        for source in archives {
            let archive = source.url
            let parent = archive.deletingLastPathComponent()
            var published: [String] = []
            do {
                guard try Stamp(archive) == source.stamp else {
                    throw CompressionEngineError.invalidSelection("压缩包已发生变化")
                }
                try inWorkspace(in: parent) { root in
                    progress(.extracting(progress: 0, detail: archive.lastPathComponent))
                    try unpack(archive, into: root, using: tool, interactive: archives.count == 1,
                               password: password, failure: CompressionEngineError.extractionFailed) {
                        progress(.extracting(progress: $0, detail: archive.lastPathComponent))
                    }
                    guard try Stamp(archive) == source.stamp else {
                        throw CompressionEngineError.invalidSelection("压缩包已发生变化")
                    }
                    let items = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    guard !items.isEmpty else {
                        throw CompressionEngineError.extractionFailed("空压缩包")
                    }
                    // Moving a root item can rename it. Links must remain inside their
                    // own root item even if another top-level item gets a new name.
                    for item in items { _ = try manifest(at: item) }
                    for item in items {
                        let result = try publish(item, as: item.lastPathComponent, in: parent)
                        published.append(result.path)
                        if items.count == 1 { lastName = result.lastPathComponent }
                    }
                }
                finished += 1
            } catch is PasswordNeeded {
                throw PasswordNeeded()
            } catch {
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

    /// One combined pipe is drained synchronously on the engine's worker queue. No
    /// callbacks from an earlier process can outlive its final status or the next job.
    private func runTool(_ tool: URL, _ options: [String], _ paths: [String], in directory: URL,
                         interactive: Bool = false, password: String? = nil, failure: Failure, percent: (Double) -> Void) throws {
        let child = Process()
        child.executableURL = tool
        child.arguments = options + [interactive ? "-bso1" : "-bso0", "-bsp1", "-spd", "-y", "--"] + paths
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
        child.standardError = pipe
        let pattern = try NSRegularExpression(pattern: #"(?<!\d)(\d{1,3})\s*%"#)
        do { try child.run() } catch { throw failure(error.localizedDescription) }

        var last = 0
        var tail = Data()
        var carry = ""
        var prompted = false
        var rejected = false
        let handle = pipe.fileHandleForReading
        while true {
            let data = handle.availableData
            guard !data.isEmpty else { break }
            tail.append(data)
            if tail.count > 8192 { tail.removeFirst(tail.count - 8192) }
            let chunk = carry + String(decoding: data, as: UTF8.self)
            if interactive {
                if chunk.contains("\nEnter password:") || chunk.contains("\nEnter password (will not be echoed):") {
                    prompted = true
                }
                if chunk.contains("Wrong password?") { rejected = true }
            }
            carry = String(chunk.suffix(40))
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
            if interactive, child.terminationReason == .exit, prompted,
               (password == nil && child.terminationStatus == 255) ||
               (password != nil && child.terminationStatus == 2 && rejected) {
                throw PasswordNeeded()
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
    }
}

// Only the admission queue mutates these collections. Enqueueing never waits for a worker.
// Overlapping paths and destructive tasks wait for exclusive access, in submission order.
private final class JobScheduler: @unchecked Sendable {
    private struct Request: Sendable {
        let paths: [String]
        let exclusive: Bool
        let execute: @Sendable () -> Void

        func conflicts(with other: Request) -> Bool {
            if exclusive || other.exclusive { return true }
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
    private var pending = [Request?]()
    private var head = 0

    func submit(paths: [String], exclusive: Bool, execute: @escaping @Sendable () -> Void) {
        let normalized = paths.map { $0.precomposedStringWithCanonicalMapping.lowercased() + "/" }.sorted()
        let request = Request(paths: normalized, exclusive: exclusive, execute: execute)
        admission.async {
            self.pending.append(request)
            self.startNext()
        }
    }

    private func startNext() {
        dispatchPrecondition(condition: .onQueue(admission))
        while active.count < 2 && head < pending.count {
            guard let request = pending[head] else { head += 1; continue }
            if active.values.contains(where: { $0.conflicts(with: request) }) { return }
            pending[head] = nil // Release captured credentials without waiting for queue compaction.
            head += 1
            if head == pending.count || (head >= 128 && head * 2 >= pending.count) {
                pending.removeFirst(head)
                head = 0
            }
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
