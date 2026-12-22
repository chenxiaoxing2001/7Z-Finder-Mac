import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
enum DefaultOpenManager {
    static let archiveTypeIdentifier = "org.7-zip.7-zip-archive"

    // Never set the default for a generic archive type if the 7z declaration is unavailable.
    static var archiveType: UTType? {
        guard let type = UTType(archiveTypeIdentifier),
              type.isDeclared,
              type.tags[.filenameExtension]?.contains(where: { $0.lowercased() == "7z" }) == true
        else { return nil }
        return type
    }

    static func isDefaultOpener() -> Bool {
        guard let archiveType,
              let handler = NSWorkspace.shared.urlForApplication(toOpen: archiveType)
        else { return false }
        // A second copy can have the same bundle identifier but point to an older app.
        return handler.standardizedFileURL.resolvingSymlinksInPath() ==
            Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func setAsDefaultOpener(completion: @escaping @MainActor @Sendable (Error?) -> Void) {
        guard let archiveType else {
            completion(NSError(domain: AppConstants.appBundleID, code: 1, userInfo: [
                NSLocalizedDescriptionKey: "系统未识别 .7z 文件类型，已保留现有默认程序。"
            ]))
            return
        }
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: archiveType) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }
}
