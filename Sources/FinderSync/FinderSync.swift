import Cocoa
import FinderSync

final class FinderSync: FIFinderSync {
    private let volumeObserver = NSWorkspace.shared.notificationCenter

    override init() {
        super.init()
        configureMonitoredDirectories()
        observeVolumeChanges()
    }

    deinit {
        volumeObserver.removeObserver(self)
    }

    @objc private func volumesChanged(_ notification: Notification) {
        configureMonitoredDirectories()
    }

    private func configureMonitoredDirectories() {
        var dirs: Set<URL> = [URL(fileURLWithPath: "/", isDirectory: true)]
        if let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: [.skipHiddenVolumes]
        ) {
            for url in mounted {
                dirs.insert(url)
            }
        }
        FIFinderSyncController.default().directoryURLs = dirs
    }

    private func observeVolumeChanges() {
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            volumeObserver.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }
    }

    private func isArchive(_ url: URL) -> Bool {
        url.isFileURL && !url.hasDirectoryPath && ArchiveName.supports(url.lastPathComponent)
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems else {
            return nil
        }

        // Finder loads this extension according to the system switch.
        guard let items = FIFinderSyncController.default().selectedItemURLs(), !items.isEmpty else {
            return nil
        }

        let menu = NSMenu(title: "")

        let hasArchive = items.contains(where: isArchive)
        if hasArchive {
            let extractItem = NSMenuItem(
                title: AppConstants.menuTitleExtract,
                action: #selector(extractSevenZip(_:)),
                keyEquivalent: ""
            )
            extractItem.target = self
            extractItem.image = NSImage(systemSymbolName: "arrow.down.doc.fill", accessibilityDescription: AppConstants.menuTitleExtract)
            menu.addItem(extractItem)
        }

        let compressItem = NSMenuItem(
            title: AppConstants.menuTitleCompress,
            action: #selector(compressKeepSource(_:)),
            keyEquivalent: ""
        )
        compressItem.target = self
        compressItem.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: AppConstants.menuTitleCompress)
        menu.addItem(compressItem)

        let compressTrashItem = NSMenuItem(
            title: AppConstants.menuTitleCompressAndTrash,
            action: #selector(compressAndTrashSource(_:)),
            keyEquivalent: ""
        )
        compressTrashItem.target = self
        compressTrashItem.image = NSImage(systemSymbolName: "archivebox.fill", accessibilityDescription: AppConstants.menuTitleCompressAndTrash)
        menu.addItem(compressTrashItem)

        return menu
    }

    @objc private func extractSevenZip(_ sender: AnyObject?) {
        dispatchJob(mode: .extract)
    }

    @objc private func compressKeepSource(_ sender: AnyObject?) {
        dispatchJob(mode: .keepSource)
    }

    @objc private func compressAndTrashSource(_ sender: AnyObject?) {
        dispatchJob(mode: .trashSource)
    }

    private func dispatchJob(mode: CompressionMode) {
        guard let selected = FIFinderSyncController.default().selectedItemURLs(), !selected.isEmpty else {
            return
        }

        let chosen = mode == .extract ? selected.filter(isArchive) : selected
        guard !chosen.isEmpty, chosen.allSatisfy({ $0.isFileURL }) else { return }
        let paths = chosen.map { $0.standardizedFileURL.path }
        let clickPoint = NSEvent.mouseLocation
        let job = CompressionJob(mode: mode, itemPaths: paths, clickPoint: clickPoint)

        do {
            guard let appURL = resolveMainAppURL() else { throw JobQueue.Failure.unavailable }
            let launchURL = try JobQueue.sender.enqueue(job)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.createsNewApplicationInstance = false
            NSWorkspace.shared.open([launchURL], withApplicationAt: appURL, configuration: config) { _, error in
                if let error {
                    _ = try? JobQueue.sender.take(id: job.id)
                    NSLog("[7Z右键挂载器扩展] 打开应用失败: \(error.localizedDescription)")
                }
            }
        } catch {
            NSLog("[7Z右键挂载器扩展] 创建压缩任务失败: \(error.localizedDescription)")
        }
    }

    private func resolveMainAppURL() -> URL? {
        // Extension resides at: 7Z右键挂载器.app/Contents/PlugIns/7ZFinderExtension.appex
        let bundleURL = Bundle.main.bundleURL
        let appURL = bundleURL
            .deletingLastPathComponent() // PlugIns
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // 7Z右键挂载器.app
        if appURL.pathExtension == "app" && FileManager.default.fileExists(atPath: appURL.path) {
            return appURL
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppConstants.appBundleID)
    }
}
