import Foundation

public enum ConfigStore {
    private static let lock = NSLock()

    public static func ensureDirectories() {
        try? FileManager.default.createDirectory(at: AppConstants.binDirectoryURL,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private static func read() throws -> AppConfig {
        let path = AppConstants.configFileURL
        guard FileManager.default.fileExists(atPath: path.path) else { return AppConfig() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AppConfig.self, from: Data(contentsOf: path))
    }

    public static func load() -> AppConfig {
        lock.lock()
        defer { lock.unlock() }
        return (try? read()) ?? AppConfig()
    }

    // Settings changes can race with an install. Only update fields owned by this operation.
    @discardableResult
    public static func update(_ edit: (inout AppConfig) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureDirectories()
        do {
            var config = try read()
            edit(&config)
            config.lastUpdated = Date()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(config).write(to: AppConstants.configFileURL, options: .atomic)
            return true
        } catch {
            NSLog("[7Z右键挂载器] 保存配置失败: \(error.localizedDescription)")
            return false
        }
    }
}
