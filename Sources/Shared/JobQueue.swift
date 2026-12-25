import Foundation
import Darwin

// The extension writes only to its sandbox. A URL carries a UUID, never a caller-supplied path.
struct JobQueue {
    private static let directoryName = "7z-mounter-jobs-v2"
    private static let maxBytes = 8 * 1024 * 1024
    private let directory: URL
    enum Failure: LocalizedError {
        case invalid, unavailable
        var errorDescription: String? {
            switch self {
            case .invalid: return "任务无效、已处理或已过期，请在访达重新选择。"
            case .unavailable: return "无法访问访达任务，请检查扩展是否已更新。"
            }
        }
    }

    init(tempRoot: URL) {
        directory = tempRoot.appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    static var sender: JobQueue { JobQueue(tempRoot: FileManager.default.temporaryDirectory) }

    // Sandbox temporary locations on macOS. Never search a user-provided directory.
    static func receive(_ url: URL) throws -> CompressionJob {
        let id = try identifier(in: url)
        let fm = FileManager.default
        let roots = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/\(AppConstants.extensionBundleID)/Data/tmp", isDirectory: true),
            fm.temporaryDirectory.appendingPathComponent(AppConstants.extensionBundleID, isDirectory: true)
        ]
        for root in roots {
            let queue = JobQueue(tempRoot: root)
            if let job = try? queue.take(id: id) { return job }
        }
        throw Failure.invalid
    }

    static func identifier(in url: URL) throws -> String {
        guard let id = UUID(uuidString: url.lastPathComponent)?.uuidString,
              url.absoluteString == "\(AppConstants.urlScheme)://job/\(id)" else { throw Failure.invalid }
        return id
    }

    private func openDirectory(create: Bool) throws -> Int32 {
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    func enqueue(_ job: CompressionJob) throws -> URL {
        guard UUID(uuidString: job.id)?.uuidString == job.id,
              let url = URL(string: "\(AppConstants.urlScheme)://job/\(job.id)") else { throw Failure.invalid }
        let data = try JSONEncoder().encode(job)
        guard data.count <= Self.maxBytes else { throw Failure.invalid }
        let dir = try openDirectory(create: true)
        defer { close(dir) }
        let name = "job_\(job.id).json"
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            unlinkat(dir, name, 0)
            throw error
        }
        return url
    }

    // Lock the file, inspect the opened inode, then consume the matching entry once.
    func take(id: String) throws -> CompressionJob {
        guard UUID(uuidString: id)?.uuidString == id else { throw Failure.invalid }
        let dir = try openDirectory(create: false)
        defer { close(dir) }
        let name = "job_\(id).json"
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalid }
        defer { close(fd) }
        var info = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= Self.maxBytes else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: Self.maxBytes + 1), data.count == info.st_size,
              let job = try? JSONDecoder().decode(CompressionJob.self, from: data),
              job.id == id, (-5...120).contains(-job.createdAt.timeIntervalSinceNow),
              !job.itemPaths.isEmpty, job.itemPaths.count <= 50000,
              job.itemPaths.allSatisfy({ path in
                  path.hasPrefix("/") && !path.contains("\0") && path != "/" &&
                  URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL.path == path &&
                  (job.mode != .extract || ArchiveName.supports((path as NSString).lastPathComponent))
              }) else { throw Failure.invalid }
        var entry = stat()
        guard fstatat(dir, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_ino == info.st_ino, entry.st_dev == info.st_dev,
              unlinkat(dir, name, 0) == 0 else { throw Failure.invalid }
        return job
    }
}
