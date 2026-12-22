import AppKit
@preconcurrency import ApplicationServices
import Darwin
import Foundation

enum ExtensionManager {
    static var extensionURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/PlugIns", isDirectory: true)
            .appendingPathComponent("7ZFinderExtension.appex", isDirectory: true)
    }

    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    @MainActor
    static func promptAccessibilityPermission() -> Bool {
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as NSString: true]
        return AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    static func openExtensionsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"),
           NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.FinderSync") {
            NSWorkspace.shared.open(fallback)
        }
    }

    // Run all pluginkit operations off the main thread. The system is the only source of truth.
    @discardableResult
    static func setContextMenuEnabled(_ enabled: Bool) -> (success: Bool, message: String) {
        if enabled {
            let registration = registerExtension()
            guard registration.success else { return registration }
        }
        let result = pluginkit(["-e", enabled ? "use" : "ignore", "-i", AppConstants.extensionBundleID])
        guard result.success else { return (false, "更新扩展失败：\(result.message)") }
        guard let state = systemState(), state.registered, state.enabled == enabled else {
            return (false, "无法确认扩展状态，请在「系统设置 → 通用 → 登录项与扩展」中确认。")
        }
        return (true, enabled ? "系统已启用访达右键扩展" : "系统已停用访达右键扩展")
    }

    static func systemState() -> (registered: Bool, enabled: Bool)? {
        let result = pluginkit(["-m", "-i", AppConstants.extensionBundleID])
        guard result.success else { return nil }
        return parseSystemState(result.message)
    }

    // A query failure or an unknown election must not be shown as a successful change.
    static func parseSystemState(_ output: String) -> (registered: Bool, enabled: Bool)? {
        let identifier = AppConstants.extensionBundleID
        let lines = output.split(whereSeparator: \.isNewline)
        for line in lines {
            let entry = line.trimmingCharacters(in: .whitespaces)
            let tag = entry.first
            let name = entry.drop(while: { "+-!?=".contains($0) || $0.isWhitespace })
            guard name.prefix(while: { !$0.isWhitespace && $0 != "(" }) == identifier else { continue }
            switch tag {
            case "+": return (true, true)
            case "?", "!": return nil
            default: return (true, false)
            }
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (false, false) : nil
    }

    static func isExtensionEnabledInSystem() -> Bool {
        systemState()?.enabled == true
    }

    static func isExtensionRegistered() -> Bool {
        systemState()?.registered == true
    }

    static func registerIfNeeded() {
        guard systemState()?.registered == false else { return }
        let result = registerExtension()
        if !result.success { NSLog("[7Z右键挂载器] %@", result.message) }
    }

    private static func registerExtension() -> (success: Bool, message: String) {
        guard FileManager.default.fileExists(atPath: extensionURL.path) else {
            return (false, "未找到内嵌访达扩展组件")
        }
        let result = pluginkit(["-a", extensionURL.path])
        guard result.success else { return (false, "注册扩展失败：\(result.message)") }
        return (true, "已提交访达扩展注册请求")
    }

    private static func pluginkit(_ arguments: [String]) -> (success: Bool, message: String) {
        // Anonymous files cannot stall a child on a full pipe. Read only a bounded prefix.
        guard let output = tmpfile() else { return (false, "无法创建临时输出文件") }
        defer { fclose(output) }
        guard let errors = tmpfile() else { return (false, "无法创建临时错误文件") }
        defer { fclose(errors) }
        let stdout = FileHandle(fileDescriptor: fileno(output), closeOnDealloc: false)
        let stderr = FileHandle(fileDescriptor: fileno(errors), closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
            if finished.wait(timeout: .now() + 5) == .timedOut {
                if process.isRunning { process.terminate() }
                if finished.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
                return (false, "查询或更新访达扩展超时")
            }
            let ok = process.terminationReason == .exit && process.terminationStatus == 0
            let handle = ok ? stdout : stderr
            try handle.seek(toOffset: 0)
            let data = try handle.read(upToCount: 16 * 1024) ?? Data()
            let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !ok && detail.isEmpty {
                return (false, "pluginkit 执行失败（退出码 \(process.terminationStatus)）")
            }
            return (ok, detail)
        } catch {
            return (false, error.localizedDescription)
        }
    }
}
