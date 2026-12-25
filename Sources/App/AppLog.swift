import Foundation

enum AppLogLevel: String, Sendable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

/// Persistent plain-text log for task results and failures.
///
/// The app writes to `Application Support/7Z右键挂载器/logs/app.log`. The file is rotated at
/// `maxBytes` to `app.log.1` so it cannot grow without bound. Reads, writes, rotation and
/// clearing are serialized on one private queue.
///
/// - Important: Never pass passwords, password-bearing 7zz output, or other credentials to
///   this logger. Callers may only pass the user-facing error summaries that the app already
///   displays in its own result windows.
final class AppLog: @unchecked Sendable {
    static let shared = AppLog(
        directory: AppConstants.appSupportDirectory.appendingPathComponent("logs", isDirectory: true)
    )
    static let didChangeNotification = Notification.Name("com.local.sevenzmounter.logDidChange")

    let directoryURL: URL
    let maxBytes: Int
    let maxReadBytes: Int
    private let queue = DispatchQueue(label: "com.local.sevenzmounter.log")
    private let fileManager = FileManager.default
    private var cached: (entries: Int, bytes: Int)?
    private var changePending = false

    init(directory: URL, maxBytes: Int = 1_048_576, maxReadBytes: Int = 256 * 1024) {
        self.directoryURL = directory
        self.maxBytes = max(1024, maxBytes)
        self.maxReadBytes = max(1024, maxReadBytes)
    }

    var fileURL: URL {
        directoryURL.appendingPathComponent("app.log", isDirectory: false)
    }

    var rotatedFileURL: URL {
        directoryURL.appendingPathComponent("app.log.1", isDirectory: false)
    }

    func info(_ category: String, _ message: String, detail: String? = nil) {
        append(level: .info, category: category, message: message, detail: detail)
    }

    func warning(_ category: String, _ message: String, detail: String? = nil) {
        append(level: .warning, category: category, message: message, detail: detail)
    }

    func error(_ category: String, _ message: String, detail: String? = nil) {
        append(level: .error, category: category, message: message, detail: detail)
    }

    func append(level: AppLogLevel, category: String, message: String, detail: String? = nil) {
        let cleanCategory = Self.singleLine(category, limit: 24)
        let cleanMessage = Self.singleLine(message, limit: 400)
        var cleanDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let detail = cleanDetail, detail.count > 16_000 {
            cleanDetail = String(detail.prefix(16_000)) + "\n……（详情过长，已截断）"
        }
        let when = Date()
        queue.async {
            var entry = "[\(Self.timestamp(when))] [\(level.rawValue)] [\(cleanCategory)] \(cleanMessage)\n"
            if let cleanDetail, !cleanDetail.isEmpty {
                let indented = cleanDetail
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "    \($0)" }
                    .joined(separator: "\n")
                entry += indented + "\n"
            }
            self.write(entry)
        }
    }

    /// Recent portion of the current log as UTF-8 text. Returns an empty string when nothing
    /// has been recorded yet.
    func recentText(maxBytes: Int? = nil) -> String {
        let limit = max(1024, maxBytes ?? maxReadBytes)
        return queue.sync {
            guard let file = try? FileHandle(forReadingFrom: fileURL) else { return "" }
            defer { try? file.close() }
            guard let length = try? file.seekToEnd() else { return "" }
            let truncated = length > UInt64(limit)
            do { try file.seek(toOffset: truncated ? length - UInt64(limit) : 0) }
            catch { return "" }
            guard let data = try? file.read(upToCount: limit) else { return "" }
            var text = String(decoding: data, as: UTF8.self)
            if truncated, let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
                return "……仅显示最近的 \(limit / 1024) KB，完整内容请查看日志文件……\n" + text
            }
            return text
        }
    }

    /// Number of log entries and byte size of the current log file.
    func summary() -> (entries: Int, bytes: Int) {
        queue.sync {
            if let cached { return cached }
            guard let data = fileManager.contents(atPath: fileURL.path) else { return (0, 0) }
            let entries = String(decoding: data, as: UTF8.self)
                .split(separator: "\n", omittingEmptySubsequences: true)
                .filter { $0.hasPrefix("[") }
                .count
            cached = (entries, data.count)
            return (entries, data.count)
        }
    }

    func summaryText() -> String {
        Self.describe(summary())
    }

    static func describe(_ value: (entries: Int, bytes: Int)) -> String {
        guard value.bytes > 0 else { return "暂无记录" }
        let size = ByteCountFormatter.string(fromByteCount: Int64(value.bytes), countStyle: .file)
        return "\(value.entries) 条记录 · \(size)"
    }

    func clear() {
        queue.sync {
            cached = nil
            try? fileManager.removeItem(at: fileURL)
            try? fileManager.removeItem(at: rotatedFileURL)
            notifyChange()
        }
    }

    // MARK: - Private

    /// Runs on `queue` only.
    private func write(_ entry: String) {
        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = Data(entry.utf8)
            if let attributes = try? fileManager.attributesOfItem(atPath: fileURL.path),
               let size = attributes[.size] as? NSNumber,
               size.intValue + data.count > maxBytes {
                if fileManager.fileExists(atPath: rotatedFileURL.path) {
                    try? fileManager.removeItem(at: rotatedFileURL)
                }
                try? fileManager.moveItem(at: fileURL, to: rotatedFileURL)
                try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rotatedFileURL.path)
            }
            if !fileManager.fileExists(atPath: fileURL.path) {
                fileManager.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            let offset = try handle.seekToEnd()
            try handle.write(contentsOf: data)
            if offset == 0 { cached = (1, data.count) }
            else if let previous = cached, previous.bytes == Int(offset) {
                cached = (previous.entries + 1, previous.bytes + data.count)
            } else { cached = nil }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            notifyChange()
        } catch {
            NSLog("[7Z右键挂载器] 写入运行日志失败: \(error.localizedDescription)")
        }
    }

    private func notifyChange() {
        guard !changePending else { return }
        changePending = true
        queue.asyncAfter(deadline: .now() + 0.25) {
            self.changePending = false
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            }
        }
    }

    private static func singleLine(_ text: String, limit: Int) -> String {
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}
