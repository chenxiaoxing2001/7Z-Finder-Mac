import Foundation

enum AppConstants {
    static let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    static let binDirectoryURL = root.appendingPathComponent("support/bin", isDirectory: true)
    static let defaultSevenZipDirectory = root.appendingPathComponent("Documents/7z引擎", isDirectory: true)
    static let configFileURL = root.appendingPathComponent("support/config.json")
    static let extractedSevenZipURL = binDirectoryURL.appendingPathComponent("7zz")
}

@main
enum ManagerRegression {
    static func main() throws {
        func rejected(_ label: String, _ operation: () throws -> Void) {
            do { try operation(); fatalError("Unexpected success: \(label)") }
            catch { print("PASS rejected \(label)") }
        }
        func url(_ path: String) -> URL { AppConstants.root.appendingPathComponent(path) }
        @discardableResult
        func install(_ path: String) throws -> AppConfig {
            try SevenZipManager.install(from: url(path), confirmedSHA256: SevenZipManager.sourceSHA256(url(path)))
        }

        let found = SevenZipManager.autoDiscoverLocalPackageURL()
        precondition(found?.lastPathComponent == "test.xz" && !SevenZipManager.isReady())
        print("PASS discovery without installation")
        rejected("missing file") { _ = try SevenZipManager.verifyAndReadVersion(executableURL: url("missing")) }
        rejected("wrong code identifier") {
            _ = try SevenZipManager.verifyAndReadVersion(executableURL: URL(fileURLWithPath: "/usr/bin/basename"))
        }
        rejected("unconfirmed change") {
            _ = try SevenZipManager.install(from: url("fixture/GOOD/7zz"), confirmedSHA256: "mismatch")
        }
        rejected("symbolic link") { try install("fixture/7zz") }
        let fm = FileManager.default
        let defaultTarget = AppConstants.defaultSevenZipDirectory
        let download = url("fixture/子目录.tar.xz")
        let downloadDigest = try SevenZipManager.sourceSHA256(download)
        let release = url("fixture/7z2606-mac.tar.xz")
        try fm.copyItem(at: download, to: release)
        @discardableResult
        func follow(_ selected: URL, _ previous: String?, _ package: URL? = nil, version: String = "26.06") throws -> AppConfig {
            try SevenZipManager.installOfficial(from: package ?? release, confirmedSHA256: downloadDigest,
                                                version: version, destination: selected,
                                                previousSHA256: previous)
        }
        let fingerprint = try SevenZipManager.destinationFingerprint(defaultTarget)
        precondition(fingerprint == nil)
        rejected("unselected destination") { try follow(url("unknown.tar.xz"), nil) }
        rejected("wrong official version") { try follow(defaultTarget, nil, version: "26.05") }
        let defaultFile = defaultTarget.appendingPathComponent(release.lastPathComponent)
        precondition(!fm.fileExists(atPath: defaultFile.path))
        try fm.createDirectory(at: defaultTarget, withIntermediateDirectories: true)
        try Data("unrelated".utf8).write(to: defaultFile)
        rejected("unconfigured default collision") { try follow(defaultTarget, nil) }
        try fm.removeItem(at: defaultTarget)
        let installed = try follow(defaultTarget, nil)
        let savedArchive = try SevenZipManager.sourceSHA256(defaultFile)
        precondition(installed.sevenZipArchivePath == defaultFile.path && savedArchive == downloadDigest)
        print("PASS new official install into default Documents path")
        let oldHash = try SevenZipManager.destinationFingerprint(defaultFile)
        rejected("target changed while downloading") { try follow(defaultFile, "stale") }
        let initialConfig = ConfigStore.load()
        do {
            let support = AppConstants.binDirectoryURL.deletingLastPathComponent()
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: support.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path) }
            rejected("config write failure after replacement") { try follow(defaultFile, oldHash) }
        }
        let afterRollback = try SevenZipManager.destinationFingerprint(defaultFile)
        precondition(oldHash == afterRollback && ConfigStore.load() == initialConfig)
        print("PASS original target and config restored on write failure")
        let direct = url("fixture/local/7zz")
        try fm.createDirectory(at: direct.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: direct, withDestinationURL: url("fixture/GOOD/7zz"))
        precondition(ConfigStore.update { $0.sevenZipArchivePath = direct.path })
        rejected("symlink as update destination") { _ = try SevenZipManager.destinationFingerprint(direct) }
        let internalBinary = try SevenZipManager.resolvedExecutableURL()
        precondition(ConfigStore.update { $0.sevenZipArchivePath = internalBinary.path })
        rejected("internal active engine") { _ = try SevenZipManager.destinationFingerprint(internalBinary) }

        let oldName = url("packages/旧 7z 包.tar.xz")
        let newName = url("packages/7z2606-mac.tar.xz")
        try fm.createDirectory(at: oldName.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: download, to: oldName)
        try install("packages/旧 7z 包.tar.xz")
        let prev = try SevenZipManager.destinationFingerprint(oldName)
        try Data(contentsOf: oldName).write(to: oldName, options: .atomic)
        rejected("different target with identical bytes") { try follow(oldName, prev) }
        let revision = try SevenZipManager.destinationFingerprint(oldName)
        try Data("do not overwrite".utf8).write(to: newName)
        rejected("new name already in use") { try follow(oldName, revision) }
        let untouched = try Data(contentsOf: newName)
        precondition(untouched == Data("do not overwrite".utf8) && fm.fileExists(atPath: oldName.path))
        try fm.removeItem(at: newName)
        let renamed = try follow(oldName, revision)
        precondition(renamed.sevenZipArchivePath == newName.path && !fm.fileExists(atPath: oldName.path))
        print("PASS renamed package selects exact official name")
        let now = try SevenZipManager.destinationFingerprint(newName)
        let repeated = try follow(newName, now)
        precondition(repeated.sevenZipArchivePath == newName.path)
        print("PASS same-name official update")
        let officialBefore = try SevenZipManager.destinationFingerprint(newName)
        try fm.copyItem(at: download, to: oldName)
        try install("packages/旧 7z 包.tar.xz")
        let fingerprintBefore = try SevenZipManager.destinationFingerprint(oldName)
        let identical = try follow(oldName, fingerprintBefore)
        let officialAgain = try SevenZipManager.destinationFingerprint(newName)
        precondition(identical.sevenZipArchivePath == newName.path && fm.fileExists(atPath: oldName.path))
        precondition(officialAgain == officialBefore)
        print("PASS reuse identical download without overwriting either source")
        try install("fixture/GOOD/7zz")
        let exe = url("fixture/GOOD/7zz")
        let keep = try SevenZipManager.destinationFingerprint(exe)
        let directUpdate = try follow(exe, keep)
        precondition(fm.fileExists(atPath: exe.path) && directUpdate.sevenZipArchivePath == url("fixture/GOOD/7z2606-mac.tar.xz").path)
        print("PASS preserve independent 7zz and switch to package")
        try install("packages/旧 7z 包.tar.xz")
        try fm.removeItem(at: oldName)
        try fm.removeItem(at: newName)
        let replacedMissing = try follow(oldName, nil)
        precondition(replacedMissing.sevenZipArchivePath == newName.path)
        print("PASS missing selected package")
        precondition(ConfigStore.update { $0.sevenZipArchivePath = "" })
        try fm.removeItem(at: defaultTarget)
        let defaultUpdate = try follow(defaultTarget, nil)
        precondition(defaultUpdate.sevenZipArchivePath == defaultFile.path)
        print("PASS official name in new default directory")

        let config = try install("fixture/GOOD/7zz")
        precondition(config.sevenZipVersion == "7-Zip (z) 26.06" && SevenZipManager.isReady())
        let original = try SevenZipManager.resolvedExecutableURL()
        print("PASS direct executable with simultaneous large output")
        rejected("bad version") { try install("fixture/BAD/7zz") }
        rejected("nonzero exit") { try install("fixture/FAIL/7zz") }
        let afterFailure = try SevenZipManager.resolvedExecutableURL()
        precondition(original == afterFailure)
        print("PASS recovery after failed upgrade")
        for path in ["7Z/test.xz", "fixture/子目录.tar.xz", "fixture/single.xz", "fixture/大目录.tar.xz"] {
            let updated = try install(path)
            precondition(updated.sevenZipVersion == config.sevenZipVersion && SevenZipManager.isReady())
            print("PASS \(path)")
        }
        let current = try SevenZipManager.resolvedExecutableURL()
        precondition(original != current && FileManager.default.isExecutableFile(atPath: original.path))
        try Data("modified".utf8).write(to: current, options: .atomic)
        precondition(!SevenZipManager.isReady())
        print("PASS preservation of in-use paths and detection of changes")
    }
}
