import CryptoKit
import Darwin
import Foundation

enum SevenZipError: LocalizedError {
    case notConfigured
    case unsupportedFormat
    case invalidBinary(String)
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "7zz 未安装、已变更或尚未确认来源。请在设置中重新选择可信的 7-Zip 包。"
        case .unsupportedFormat:
            return "请选择官方 macOS 版 7-Zip 压缩包或名为 7zz 的可执行文件。"
        case .invalidBinary(let detail):
            return "7zz 验证失败：\(detail)"
        case .installFailed(let detail):
            return "安装未完成：\(detail)"
        }
    }
}

enum SevenZipManager {
    // Existing installations from this project had no recorded hash. Only the exact
    // previously supplied binary at its original configured path can be reused.
    private static let legacySHA256 = "56cf8eb2fdc6f9c0ac5d7a3cd238505814ac8ed6b88a7c64a7e3256036252c60"
    private static let maximumBytes = 64 * 1024 * 1024
    private static let installLock = NSLock()
    private static let archiveSuffixes = [".xz", ".txz", ".tar.gz", ".tgz", ".tar.bz2", ".tar"]

    static func isReady() -> Bool {
        (try? resolvedExecutableURL()) != nil
    }

    // An upgrade publishes a different path. A job can keep using this return value
    // for its entire lifetime, even if a different version is installed meanwhile.
    static func resolvedExecutableURL() throws -> URL {
        let config = ConfigStore.load()
        let bin = AppConstants.binDirectoryURL
        guard !config.sevenZipExecutablePath.isEmpty, !config.sevenZipVersion.isEmpty,
              isDirectory(bin) else { throw SevenZipError.notConfigured }
        // Compare exactly to the path we wrote. standardizing just one side can
        // change /private/var/... to /var/... on macOS.
        let url = URL(fileURLWithPath: config.sevenZipExecutablePath)
        guard config.sevenZipExecutablePath == url.path else { throw SevenZipError.notConfigured }
        let expected: String
        if config.sevenZipExecutableSHA256.isEmpty {
            guard url.path == AppConstants.extractedSevenZipURL.path else { throw SevenZipError.notConfigured }
            expected = legacySHA256
        } else {
            let parent = url.deletingLastPathComponent()
            guard parent.deletingLastPathComponent().path == bin.path,
                  UUID(uuidString: parent.lastPathComponent) != nil, isDirectory(parent),
                  url.lastPathComponent == "7zz" else { throw SevenZipError.notConfigured }
            expected = config.sevenZipExecutableSHA256
        }
        guard FileManager.default.isExecutableFile(atPath: url.path),
              (try? sourceSHA256(url)) == expected else { throw SevenZipError.notConfigured }
        return url
    }

    // Look only in the distribution's adjacent 7Z folder. This returns a suggestion,
    // never reads the archive contents, installs a binary or runs a subprocess.
    static func autoDiscoverLocalPackageURL() -> URL? {
        let root = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("7Z", isDirectory: true)
        guard isDirectory(root),
              let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var result: URL?
        for case let file as URL in files.prefix(128) {
            guard ["xz", "txz"].contains(file.pathExtension.lowercased()),
                  (try? checkedFile(file)) != nil else { continue }
            // Multiple candidates need a deliberate choice in the open panel.
            if result != nil { return nil }
            result = file
        }
        return result
    }

    static func sourceSHA256(_ url: URL) throws -> String {
        try checkedFile(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        var size = 0
        while let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty {
            size += block.count
            guard size <= maximumBytes else { throw SevenZipError.unsupportedFormat }
            digest.update(data: block)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct OfficialUpdate {
        let version: String
        let selected: URL
        let destination: URL
        let previousSHA256: String?
        var samePath: Bool { selected.path == destination.path }
    }

    // Foundation may spell temporary paths differently after an existing file
    // is removed. Normalize the two macOS aliases without resolving user links.
    private static func comparablePath(_ path: String) -> String {
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    // An automatic download may only replace the configured source, never the active
    // copy in Application Support, a symlink, or a caller-provided unrelated location.
    static func destinationFingerprint(_ destination: URL) throws -> String? {
        let selected = ConfigStore.load().sevenZipArchivePath
        let defaultURL = AppConstants.defaultSevenZipDirectory
        let expected = selected.isEmpty ? defaultURL.path : selected
        let path = destination.path
        guard destination.isFileURL, !path.utf8.contains(0), expected.hasPrefix("/"),
              comparablePath(path) == comparablePath(expected),
              destination.hasDirectoryPath == selected.isEmpty, !destination.pathComponents.contains("..") else {
            throw SevenZipError.installFailed("保存位置已更改，请重新检查更新。")
        }
        let parent = selected.isEmpty ? destination : destination.deletingLastPathComponent()
        let resolved = parent.resolvingSymlinksInPath().standardizedFileURL
        let support = AppConstants.binDirectoryURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard comparablePath(resolved.path) == comparablePath(parent.path),
              comparablePath(resolved.path) != comparablePath(support.path),
              !comparablePath(resolved.path).hasPrefix(comparablePath(support.path) + "/"),
              !resolved.pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) else {
            throw SevenZipError.installFailed("不能覆盖应用内部文件或经由符号链接写入，请重新选择位置。")
        }
        if selected.isEmpty { return nil }
        guard destination.lastPathComponent == "7zz" ||
              archiveSuffixes.contains(where: { destination.lastPathComponent.lowercased().hasSuffix($0) }) else {
            throw SevenZipError.installFailed("请选择 7-Zip 安装包或名为 7zz 的可执行文件。")
        }

        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw SevenZipError.installFailed("无法访问保存位置，请检查权限。") }
            return nil
        }
        return try fileFingerprint(destination)
    }

    // Include device, inode and birth time: replacing the target by another file
    // containing the same bytes after the user confirmed must also stop the update.
    private static func fileFingerprint(_ url: URL) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw SevenZipError.installFailed("仅可替换普通文件，不支持目录、符号链接或硬链接。")
        }
        let birth = info.st_birthtimespec
        let id = "\(info.st_dev):\(info.st_ino):\(birth.tv_sec):\(birth.tv_nsec):"
        let payload = id + (try sourceSHA256(url))
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func installOfficial(from tempArchive: URL, confirmedSHA256: String, version: String,
                                destination: URL, previousSHA256: String?) throws -> AppConfig {
        // The old selection supplies the folder only. Never copy its basename to a new release.
        let name = tempArchive.lastPathComponent
        guard name.utf8.count <= 255,
              name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9.+_-]*\.(?:xz|txz)\z"#, options: .regularExpression) != nil else {
            throw SevenZipError.installFailed("官网下载的包名无效。")
        }
        let parent = destination.hasDirectoryPath ? destination : destination.deletingLastPathComponent()
        let target = parent.appendingPathComponent(name, isDirectory: false)
        let update = OfficialUpdate(version: version, selected: destination, destination: target, previousSHA256: previousSHA256)
        return try performInstall(from: tempArchive, confirmedSHA256: confirmedSHA256, update: update)
    }

    static func install(from selectedURL: URL, confirmedSHA256: String) throws -> AppConfig {
        try performInstall(from: selectedURL, confirmedSHA256: confirmedSHA256, update: nil)
    }

    private static func performInstall(from selectedURL: URL, confirmedSHA256: String,
                                       update: OfficialUpdate?) throws -> AppConfig {
        installLock.lock()
        defer { installLock.unlock() }
        let fm = FileManager.default
        let source = selectedURL.standardizedFileURL
        let name = update == nil ? source.lastPathComponent.lowercased() : "download.tar.xz"
        let isArchive = archiveSuffixes.contains { name.hasSuffix($0) }
        guard isArchive || source.lastPathComponent == "7zz" else { throw SevenZipError.unsupportedFormat }
        if let update {
            guard try destinationFingerprint(update.selected) == update.previousSHA256 else {
                throw SevenZipError.installFailed("目标文件在下载期间已发生变化，未覆盖。")
            }
        }
        try checkedFile(source)
        ConfigStore.ensureDirectories()
        let bin = AppConstants.binDirectoryURL
        guard isDirectory(bin) else { throw SevenZipError.installFailed("引擎目录不可用。") }
        let folder = bin.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var committed = false
        defer { if !committed { try? fm.removeItem(at: folder) } }
        let candidate = folder.appendingPathComponent("7zz", isDirectory: false)
        let snapshot = isArchive ? folder.appendingPathComponent("source") : candidate
        try fm.copyItem(at: source, to: snapshot)
        guard try sourceSHA256(snapshot) == confirmedSHA256 else {
            throw SevenZipError.installFailed("文件在确认后发生变化，请重新选择。")
        }
        if update != nil {
            let handle = try FileHandle(forReadingFrom: snapshot)
            defer { try? handle.close() }
            guard try handle.read(upToCount: 6) == Data([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0]) else {
                throw SevenZipError.installFailed("下载的文件不是 XZ 压缩包。")
            }
        }
        if isArchive {
            let data = try extractBinary(from: snapshot, originalName: name)
            try data.write(to: candidate, options: .withoutOverwriting)
            try transferQuarantine(from: snapshot, to: candidate)
        }
        try checkedFile(candidate)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: candidate.path)
        let digest = try sourceSHA256(candidate)
        let version = try verifyAndReadVersion(executableURL: candidate)
        guard try sourceSHA256(candidate) == digest else { throw SevenZipError.invalidBinary("试运行后文件发生变化。") }

        func save() throws {
            if isArchive { try fm.removeItem(at: snapshot) }
            guard ConfigStore.update({ config in
                config.sevenZipArchivePath = update?.destination.path ?? source.path
                config.sevenZipExecutablePath = candidate.path
                config.sevenZipExecutableSHA256 = digest
                config.sevenZipVersion = version
            }) else { throw SevenZipError.installFailed("无法保存配置，已保留原引擎。") }
        }
        if let update {
            guard version.split(separator: " ").last.map(String.init) == update.version else {
                throw SevenZipError.invalidBinary("下载包版本 \(version) 与官网版本 \(update.version) 不符。")
            }
            try publish(snapshot, hash: confirmedSHA256,
                        replacing: update, commit: save)
        } else {
            try save()
        }
        committed = true
        return ConfigStore.load()
    }

    // Stage on the destination volume. A swap keeps the prior file until the new
    // configuration is durably written. A brand-new file always uses exclusive rename.
    private static func publish(_ payload: URL, hash: String, replacing update: OfficialUpdate,
                                commit: () throws -> Void) throws {
        let fm = FileManager.default
        let destination = update.destination
        let parent = destination.deletingLastPathComponent()
        if update.selected.hasDirectoryPath {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let temp = parent.appendingPathComponent(".7z-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepBackup = false
        defer { if !keepBackup { try? fm.removeItem(at: temp) } }
        let staged = temp.appendingPathComponent(destination.lastPathComponent, isDirectory: false)
        try fm.copyItem(at: payload, to: staged)
        guard try sourceSHA256(staged) == hash,
              try destinationFingerprint(update.selected) == update.previousSHA256 else {
            throw SevenZipError.installFailed("目标文件或下载内容已发生变化，未覆盖。")
        }
        if !update.samePath {
            var info = stat()
            if lstat(destination.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      try sourceSHA256(destination) == hash else {
                    throw SevenZipError.installFailed("同目录下已有不同内容的 \(destination.lastPathComponent)，未覆盖。")
                }
                // An existing identical download is reusable. Neither original is removed.
                try commit()
                return
            }
            guard errno == ENOENT else { throw SevenZipError.installFailed("无法访问目标文件。") }
        }
        let replacing = update.samePath && update.previousSHA256 != nil
        let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
        let newIdentity = try fileFingerprint(staged)
        guard renamex_np(staged.path, destination.path, flags) == 0 else {
            if errno == EEXIST { throw SevenZipError.installFailed("同目录下已存在 \(destination.lastPathComponent)，未覆盖。") }
            throw SevenZipError.installFailed("无法安全替换目标文件，已保留原引擎。\(String(cString: strerror(errno)))")
        }
        do {
            if replacing, try fileFingerprint(staged) != update.previousSHA256 {
                throw SevenZipError.installFailed("目标在替换过程中发生变化。")
            }
            guard try fileFingerprint(destination) == newIdentity else {
                throw SevenZipError.installFailed("写入后验证失败。")
            }
            try commit()
        } catch {
            // Do not remove a newer unrelated file if another writer intervened.
            guard (try? fileFingerprint(destination)) == newIdentity,
                  renamex_np(destination.path, staged.path, flags) == 0 else {
                keepBackup = replacing
                let detail = keepBackup ? "替换前文件保留在 \(staged.path)" : "请核对 \(destination.path)"
                throw SevenZipError.installFailed("无法自动还原，原引擎仍可用。\(detail)")
            }
            throw error
        }

        // A renamed official package never overwrites a sibling. Only remove the
        // selected, unchanged XZ package after configuration is committed. Standalone
        // executables and other user-provided source formats are retained.
        if !update.samePath, let previous = update.previousSHA256,
           ["xz", "txz"].contains(update.selected.pathExtension.lowercased()),
           (try? fileFingerprint(update.selected)) == previous {
            let old = temp.appendingPathComponent("previous")
            if renamex_np(update.selected.path, old.path, UInt32(RENAME_EXCL)) == 0,
               (try? fileFingerprint(old)) != previous {
                // A writer changed the old directory entry during the move.
                if renamex_np(old.path, update.selected.path, UInt32(RENAME_EXCL)) != 0 {
                    keepBackup = true
                    NSLog("[7Z右键挂载器] 原文件已变更，保留于 \(old.path)")
                }
            }
        }
    }

    private static func checkedFile(_ url: URL) throws {
        guard url.isFileURL else { throw SevenZipError.unsupportedFormat }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              (1...maximumBytes).contains(size.intValue) else {
            throw SevenZipError.installFailed("仅支持不超过 64 MB 的非空普通文件，不接受目录或符号链接。")
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    private static func extractBinary(from archive: URL, originalName: String) throws -> Data {
        // Stream only the selected entry to memory. Never materialize paths,
        // symlinks, devices, permissions or metadata supplied by an archive.
        let listing: Data
        do {
            listing = try run("/usr/bin/tar", ["-tf", archive.path], limit: 1024 * 1024)
        } catch {
            guard originalName.hasSuffix(".xz"), !originalName.hasSuffix(".tar.xz") else { throw error }
            // A standalone xz stream contains no archive entries.
            return try run("/usr/bin/compression_tool", ["-decode", "-a", "lzma", "-i", archive.path], limit: maximumBytes)
        }
        let candidates = String(decoding: listing, as: UTF8.self).split(separator: "\n").filter {
            $0 == "7zz" || $0.hasSuffix("/7zz")
        }
        guard candidates.count == 1, let item = candidates.first,
              !item.hasPrefix("/"), !item.split(separator: "/").contains(".."),
              item.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]\\")) == nil else {
            throw SevenZipError.installFailed("压缩包中需要有唯一的 7zz 普通文件。")
        }
        return try run("/usr/bin/tar", ["-xOf", archive.path, "--", String(item)], limit: maximumBytes)
    }

    private static func transferQuarantine(from source: URL, to destination: URL) throws {
        let key = "com.apple.quarantine"
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = getxattr(source.path, key, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
        if count < 0 && (errno == ENOATTR || errno == ENOTSUP) { return }
        guard count >= 0, setxattr(destination.path, key, &buffer, count, 0, XATTR_NOFOLLOW) == 0 else {
            throw SevenZipError.installFailed("无法保留系统下载隔离属性。")
        }
    }

    static func verifyAndReadVersion(executableURL: URL) throws -> String {
        try checkedFile(executableURL)
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        // An ad-hoc signature checks integrity and architecture, not the publisher.
        // Publisher trust comes from the explicit source confirmation in Settings.
        do {
            _ = try run("/usr/bin/codesign", ["--verify", "--strict", "--architecture", arch,
                        "-R=identifier \"7zz\"", executableURL.path], limit: 8192)
        } catch {
            throw SevenZipError.invalidBinary("需要当前架构（\(arch)）的有效签名，标识必须为 7zz。")
        }
        let output = try run(executableURL.path, [], limit: 256 * 1024)
        let text = String(decoding: output, as: UTF8.self)
        let pattern = #"(?m)^7-Zip(?: \([^\r\n)]{1,30}\))? [0-9]{1,3}\.[0-9]{1,3}(?:\.[0-9]+)?(?=[ \t:\r\n]|$)"#
        guard let range = text.range(of: pattern, options: .regularExpression) else {
            throw SevenZipError.invalidBinary("未识别到有效的 7-Zip 版本号。")
        }
        return String(text[range])
    }

    // One bounded stream. Unused stderr and stdin never block the child. A poll
    // deadline also covers a child which never writes or keeps its pipe open.
    private static func run(_ path: String, _ arguments: [String], limit: Int) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "en_US.UTF-8", "COPYFILE_DISABLE": "1"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try process.run()
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        var output = Data()
        let fd = pipe.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        let deadline = DispatchTime.now() + .seconds(15)
        var eof = false
        while !eof || process.isRunning {
            guard DispatchTime.now() < deadline else { throw SevenZipError.installFailed("读取或验证引擎超时。") }
            if eof { Thread.sleep(forTimeInterval: 0.01); continue }
            let ready = poll(&descriptor, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { throw SevenZipError.installFailed("无法读取工具输出。") }
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw SevenZipError.installFailed("读取工具输出失败。") }
            if count == 0 { eof = true; continue }
            guard output.count + count <= limit else { throw SevenZipError.installFailed("输出超出允许大小。") }
            output.append(buffer, count: count)
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw SevenZipError.installFailed("\(URL(fileURLWithPath: path).lastPathComponent) 运行失败，退出码 \(process.terminationStatus)。")
        }
        return output
    }
}
