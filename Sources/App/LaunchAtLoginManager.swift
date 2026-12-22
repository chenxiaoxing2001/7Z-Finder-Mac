import Foundation
import ServiceManagement

enum LaunchAtLoginManager {
    static func isEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) -> (success: Bool, message: String) {
        let app = SMAppService.mainApp
        let previous = app.status
        var failure: Error?
        do {
            if enabled {
                // Pending approval is already registered. Re-registering would produce an error.
                if previous != .enabled && previous != .requiresApproval {
                    try app.register()
                }
            } else if previous == .enabled || previous == .requiresApproval {
                try app.unregister()
            }
        } catch {
            failure = error
        }

        let current = app.status
        let saved = ConfigStore.update { $0.launchAtLogin = (current == .enabled) }
        switch current {
        case .requiresApproval:
            return (false, "开机自启等待批准，请在「系统设置 → 通用 → 登录项与扩展」允许此应用。")
        case .notFound:
            return (false, "系统未找到登录项，请确认应用位置后重试。")
        case .enabled where enabled, .notRegistered where !enabled:
            let message = enabled ? "已开启开机自启" : "已关闭开机自启"
            return saved ? (true, message) : (false, message + "，但本地配置未能保存。")
        default:
            let detail = failure?.localizedDescription ?? "请检查「系统设置 → 通用 → 登录项与扩展」。"
            return (false, "开机自启设置未生效：\(detail)")
        }
    }
}
