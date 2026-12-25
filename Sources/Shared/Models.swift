import Foundation

public enum AppConstants {
    public static let appName = "7Z右键挂载器"
    public static let appBundleID = "com.local.sevenzmounter"
    public static let extensionBundleID = "com.local.sevenzmounter.findersync"
    public static let urlScheme = "sevenzmounter"
    public static let fallbackVersion = "1.1.1"

    public static let menuTitleExtract = "解压归档"
    public static let menuTitleCompress = "压缩到.7z"
    public static let menuTitleCompressAndTrash = "压缩到.7z并删除"
    public static let archiveFolderName = "归档"

    public static let appSupportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent(appName, isDirectory: true)
    }()

    public static var defaultSevenZipDirectory: URL {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        return documents.appendingPathComponent("7z引擎", isDirectory: true)
    }

    public static var configFileURL: URL {
        appSupportDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public static var binDirectoryURL: URL {
        appSupportDirectory.appendingPathComponent("bin", isDirectory: true)
    }

    public static var extractedSevenZipURL: URL {
        binDirectoryURL.appendingPathComponent("7zz", isDirectory: false)
    }

    public static var appVersion: String {
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !version.isEmpty {
            return version
        }
        return fallbackVersion
    }

}

public enum CompressionMode: String, Codable, Sendable {
    case extract = "extract"
    case keepSource = "keep"
    case trashSource = "trash"

    public var displayTitle: String {
        switch self {
        case .extract: return AppConstants.menuTitleExtract
        case .keepSource: return AppConstants.menuTitleCompress
        case .trashSource: return AppConstants.menuTitleCompressAndTrash
        }
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public var sevenZipArchivePath: String
    public var sevenZipExecutablePath: String
    public var sevenZipVersion: String
    public var sevenZipExecutableSHA256: String
    public var launchAtLogin: Bool
    public var runInBackground: Bool
    public var showMenuBarIcon: Bool
    public var lastUpdated: Date

    public init(
        sevenZipArchivePath: String = "",
        sevenZipExecutablePath: String = "",
        sevenZipVersion: String = "",
        sevenZipExecutableSHA256: String = "",
        launchAtLogin: Bool = false,
        runInBackground: Bool = true,
        showMenuBarIcon: Bool = true,
        lastUpdated: Date = Date()
    ) {
        self.sevenZipArchivePath = sevenZipArchivePath
        self.sevenZipExecutablePath = sevenZipExecutablePath
        self.sevenZipVersion = sevenZipVersion
        self.sevenZipExecutableSHA256 = sevenZipExecutableSHA256
        self.launchAtLogin = launchAtLogin
        self.runInBackground = runInBackground
        self.showMenuBarIcon = showMenuBarIcon
        self.lastUpdated = lastUpdated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sevenZipArchivePath = try container.decodeIfPresent(String.self, forKey: .sevenZipArchivePath) ?? ""
        sevenZipExecutablePath = try container.decodeIfPresent(String.self, forKey: .sevenZipExecutablePath) ?? ""
        sevenZipExecutableSHA256 = try container.decodeIfPresent(String.self, forKey: .sevenZipExecutableSHA256) ?? ""
        sevenZipVersion = try container.decodeIfPresent(String.self, forKey: .sevenZipVersion) ?? ""
        launchAtLogin = try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        runInBackground = try container.decodeIfPresent(Bool.self, forKey: .runInBackground) ?? true
        showMenuBarIcon = try container.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? true
        lastUpdated = try container.decodeIfPresent(Date.self, forKey: .lastUpdated) ?? Date()
    }
}

public struct CompressionJob: Codable, Sendable {
    public let id: String
    public let mode: CompressionMode
    public let itemPaths: [String]
    public let clickPointX: Double?
    public let clickPointY: Double?
    public let createdAt: Date

    public init(mode: CompressionMode, itemPaths: [String], clickPoint: CGPoint? = nil) {
        self.id = UUID().uuidString
        self.mode = mode
        self.itemPaths = itemPaths
        self.clickPointX = clickPoint.map { Double($0.x) }
        self.clickPointY = clickPoint.map { Double($0.y) }
        self.createdAt = Date()
    }

    public var clickPoint: CGPoint? {
        guard let x = clickPointX, let y = clickPointY else { return nil }
        return CGPoint(x: x, y: y)
    }
}

public enum CompressionHUDPhase: Equatable, Sendable {
    case idle
    case waitingForPassword
    case skipped
    case scanning
    case cancelled
    case finishing
    case plan(bytes: Int64, readback: Bool)
    case outputs(paths: [String], bytes: Int64)
    case preparing
    case staging(detail: String)
    case compressing(progress: Double, detail: String)
    case extracting(progress: Double, detail: String)
    case verifying(progress: Double, detail: String)
    case trashing(detail: String)
    case completed(archiveName: String, trashedCount: Int, isExtract: Bool = false)
    case failed(message: String)
}

enum ArchiveName {
    struct Series {
        let prefix: String
        let digits: Int
        let suffix: String
        let index: Int
        func name(_ n: Int) -> String { prefix + String(format: "%0*d", digits, n) + suffix }
    }

    static func series(_ name: String) -> Series? {
        let rar = name.lowercased().hasSuffix(".rar")
        let base = rar ? String(name.dropLast(4)) : name
        let number = String(base.reversed().prefix(while: { $0.isASCII && $0.isNumber }).reversed())
        let prefix = String(base.dropLast(number.count))
        guard (rar ? prefix.lowercased().hasSuffix(".part") :
               prefix.lowercased().hasSuffix(".7z.") && number.count >= 3),
              number.count <= 7, let index = Int(number), index > 0 else { return nil }
        return Series(prefix: prefix, digits: rar ? number.count : 3,
                      suffix: rar ? String(name.suffix(4)) : "", index: index)
    }

    static func supports(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "7z" || ext == "rar" || series(name) != nil
    }

    static func firstPath(_ path: String) -> String {
        let file = URL(fileURLWithPath: path, isDirectory: false)
        guard let part = series(file.lastPathComponent) else { return path }
        return file.deletingLastPathComponent().appendingPathComponent(part.name(1), isDirectory: false).path
    }
}
