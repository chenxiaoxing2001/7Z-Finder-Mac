import Foundation

@main
enum LogRegression {
    static func check(_ condition: Bool, _ label: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL \(label)\n".utf8))
            exit(1)
        }
        print("PASS \(label)")
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("7z-log-test-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let log = AppLog(directory: root.appendingPathComponent("logs", isDirectory: true))
        check(log.recentText().isEmpty && log.summary().entries == 0, "empty logger has no entries")
        check(log.summaryText() == "暂无记录", "empty summary text")

        log.info("解压", "测试压缩包.7z 完成", detail: "操作：解压.7z\n来源：\n- /tmp/测试/测试压缩包.7z\n结果：解压完成")
        log.error("解压", "坏包.7z 失败", detail: "操作：解压.7z\n错误：压缩包已损坏\n第二行细节")
        log.warning("解压", "加密包.7z 已跳过", detail: "原因：未提供密码，已跳过")
        log.append(level: .error, category: "任务", message: "多行标题\n会合并", detail: nil)

        let text = log.recentText()
        check(text.contains("[INFO] [解压] 测试压缩包.7z 完成"), "info header format")
        check(text.contains("[ERROR] [解压] 坏包.7z 失败"), "error header format")
        check(text.contains("[WARN] [解压] 加密包.7z 已跳过"), "warning header format")
        check(text.contains("    - /tmp/测试/测试压缩包.7z"), "detail lines are indented and keep unicode")
        check(text.contains("    错误：压缩包已损坏\n    第二行细节"), "multiline detail is preserved")
        check(text.contains("[ERROR] [任务] 多行标题 会合并"), "message newlines are collapsed into one header line")
        check(text.range(of: #"^\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\]"#, options: .regularExpression) != nil,
              "entries start with local timestamp")
        check(!text.contains("password=") && !text.contains("密码："), "no credential is synthesized by logger")

        let summary = log.summary()
        check(summary.entries == 4 && summary.bytes > 0, "summary counts entries and bytes")
        check(log.summaryText().hasPrefix("4 条记录"), "summary text")

        let fileAttributes = try fm.attributesOfItem(atPath: log.fileURL.path)
        check((fileAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "log file is owner-only 0600")
        let dirAttributes = try fm.attributesOfItem(atPath: log.directoryURL.path)
        check((dirAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "log directory is owner-only 0700")

        // Truncated reads keep the newest full lines and announce the cut.
        let longDetail = (1...40).map { "第 \($0) 行：" + String(repeating: "日志内容", count: 12) }.joined(separator: "\n")
        log.error("测试", "截断读取", detail: longDetail)
        let recent = log.recentText(maxBytes: 1024)
        check(recent.hasPrefix("……仅显示最近"), "large log read is truncated with notice")
        check(recent.contains("第 40 行"), "truncated read keeps newest entries")
        check(recent.split(separator: "\n").allSatisfy { $0.hasPrefix("    ") || $0.hasPrefix("[") || $0.hasPrefix("……") },
              "truncated read starts at a line boundary")

        // Rotation at the configured size keeps exactly one previous generation.
        let rotating = AppLog(directory: root.appendingPathComponent("rotating", isDirectory: true), maxBytes: 1200,
                              maxReadBytes: 100_000)
        for index in 1...20 {
            rotating.info("轮转", "第 \(index) 条记录", detail: String(repeating: "内容", count: 30))
        }
        let rotatedURL = rotating.rotatedFileURL
        let rotatingSummary = rotating.summary()
        check(fm.fileExists(atPath: rotatedURL.path), "old generation moved to app.log.1")
        let rotatedText = String(decoding: fm.contents(atPath: rotatedURL.path) ?? Data(), as: UTF8.self)
        let currentText = rotating.recentText()
        check(rotatedText.contains("第 11 条记录") && !rotatedText.contains("第 16 条记录"), "rotated file keeps the previous generation only")
        check(currentText.contains("第 16 条记录") && currentText.contains("第 20 条记录") && !currentText.contains("第 11 条记录"), "current file holds newest entries")
        check((fm.contents(atPath: rotating.fileURL.path)?.count ?? .max) <= 1200, "current file respects rotation threshold")
        check(rotatingSummary.entries > 0, "summary works after rotation")

        // Concurrent writers are serialized and never lose entries.
        let concurrent = AppLog(directory: root.appendingPathComponent("concurrent", isDirectory: true), maxBytes: 10_000_000)
        DispatchQueue.concurrentPerform(iterations: 60) { index in
            concurrent.info("并发", "第 \(index) 条")
        }
        check(concurrent.summary().entries == 60, "concurrent appends are not lost")

        // Clearing removes both generations and is reflected in reads.
        rotating.clear()
        check(!fm.fileExists(atPath: rotating.fileURL.path) && !fm.fileExists(atPath: rotatedURL.path),
              "clear removes current and rotated logs")
        check(rotating.summary().entries == 0 && rotating.recentText().isEmpty, "clear resets reads")

        print("日志回归测试全部通过")
    }
}
