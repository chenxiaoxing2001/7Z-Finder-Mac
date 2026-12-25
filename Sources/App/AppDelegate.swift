import AppKit
import Carbon
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var settingsWindow: NSWindow?
    private var settingsViewModel: SettingsViewModel?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?

    private let compressionEngine = CompressionEngine()
    private let hudController = ProgressHUDController()
    private let logViewer = LogViewerWindowController()

    private var passwordPanel: PasswordPanel?
    private lazy var passwords = PasswordQueue { [weak self] prompt, reply in
        guard let self else { reply(nil, false); return }
        let panel = PasswordPanel(prompt: prompt, anchor: self.hudController.panelFrame) { [weak self] password, share in
            self?.passwordPanel = nil
            reply(password, share)
        }
        self.passwordPanel = panel
        panel.showPrompt()
    }
    private var jobs = JobTracker()
    private var controls = [String: JobControl]()
    private var starts = [String: Date]()
    private var sizes = [String: Int64]()
    private var results = [String: ([String], Int64)]()
    private var openedByJob = false
    private var quitWhenDone = false
    private var pendingSettingsShow: DispatchWorkItem?
    private var failures = [String]()
    private var displayingError = false
    private var extensionEnabled: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        ConfigStore.ensureDirectories()
        DispatchQueue.global(qos: .utility).async { WorkspaceLease.recover(in: WorkspaceLease.directory) }
        hudController.cancel = { [weak self] id in
            if self?.controls[id]?.cancel() == true { self?.hudController.stopping(id) }
        }
        hudController.onIdle = { [weak self] in self?.showResults() }
        updateStatusItemVisibility()
        refreshExtensionStatus()
        guard !detectLaunchedAsLoginItem(), !CommandLine.arguments.contains("--background"),
              !openedByJob else { return }
        let show = DispatchWorkItem { [weak self] in
            guard let self, !self.openedByJob, self.jobs.isEmpty else { return }
            self.showSettingsWindow()
        }
        pendingSettingsShow = show
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: show)
    }

    private func refreshExtensionStatus() {
        Task {
            extensionEnabled = await Task.detached { ExtensionManager.systemState()?.enabled }.value
        }
    }

    private func detectLaunchedAsLoginItem() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }
        guard event.eventID == AEEventID(kAEOpenApplication) else {
            return false
        }
        guard let prop = event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else {
            return false
        }
        return prop.enumCodeValue == DescType(keyAELaunchedAsLogInItem)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var archives = [String]()
        for url in urls {
            if url.scheme == AppConstants.urlScheme {
                prepareForJob()
                do { handleJob(try JobQueue.receive(url)) }
                catch {
                    let invalid = CompressionJob(mode: .keepSource, itemPaths: ["访达任务"])
                    hudController.enqueue(invalid)
                    hudController.update(id: invalid.id, phase: .failed(message: error.localizedDescription))
                    failures.append(error.localizedDescription)
                    AppLog.shared.error("任务", "无法接收访达任务", detail: "错误：\(error.localizedDescription)")
                }
            } else if url.isFileURL, !url.hasDirectoryPath, ArchiveName.supports(url.lastPathComponent) {
                archives.append(url.standardizedFileURL.path)
            }
        }
        if !archives.isEmpty {
            prepareForJob()
            handleJob(CompressionJob(mode: .extract, itemPaths: archives))
        }
    }

    private func prepareForJob() {
        pendingSettingsShow?.cancel()
        pendingSettingsShow = nil
        openedByJob = true
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        hudController.screenChanged()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettingsWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if settingsViewModel?.isInstallingSevenZip == true {
            NSAlert.showMessage("正在更新 7z 引擎", "请等更新完成后再退出。")
            return .terminateCancel
        }
        settingsViewModel?.cancelUpdate()
        guard !jobs.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "还有 \(jobs.count) 个任务正在处理"
        alert.informativeText = "等所有任务完成后再退出，可以避免压缩或解压中断。"
        alert.addButton(withTitle: "完成后退出")
        alert.addButton(withTitle: "继续运行")
        quitWhenDone = alert.runModal() == .alertFirstButtonReturn
        if quitWhenDone { DispatchQueue.main.async { self.exitIfIdle() } }
        return .terminateCancel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if settingsViewModel?.isInstallingSevenZip == true {
            NSAlert.showMessage("正在更新 7z 引擎", "请等更新完成后再关闭设置。")
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === settingsWindow else { return }
        settingsViewModel?.cancelUpdate()
        settingsWindow = nil
        settingsViewModel = nil
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.async { self.exitIfIdle() }
    }

    private func exitIfIdle() {
        guard jobs.isEmpty, !hudController.isDisplaying, !displayingError,
              settingsViewModel?.isInstallingSevenZip != true else { return }
        if quitWhenDone || (settingsWindow == nil && !ConfigStore.load().runInBackground) {
            NSApp.terminate(nil)
        }
    }

    private func updateStatusItemVisibility() {
        let config = ConfigStore.load()
        if config.showMenuBarIcon {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                if let button = item.button {
                    let img = NSImage(systemSymbolName: "archivebox.fill", accessibilityDescription: AppConstants.appName)
                    img?.isTemplate = true
                    button.image = img
                    button.toolTip = AppConstants.appName
                }
                let menu = NSMenu()
                menu.delegate = self
                item.menu = menu
                self.statusItem = item
                self.statusMenu = menu
            }
        } else {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                self.statusItem = nil
                self.statusMenu = nil
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshExtensionStatus()
        menu.removeAllItems()

        let statusTitle = currentAppStatusSummary()
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "打开设置…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let aboutItem = NSMenuItem(title: "关于 \(AppConstants.appName)", action: #selector(showAboutPanel), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "完全退出", action: #selector(forceQuitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func currentAppStatusSummary() -> String {
        if jobs.count > 0 {
            return "状态：正在处理（\(jobs.count) 个任务）"
        }
        let config = ConfigStore.load()
        if config.sevenZipArchivePath.isEmpty {
            return "状态：尚未选择 7z.mac.tar.xz"
        }
        guard let extEnabled = extensionEnabled else { return "状态：正在检查扩展…" }
        let verShort = config.sevenZipVersion.isEmpty ? "已就绪" : config.sevenZipVersion
        if extEnabled {
            return "状态：已挂载 · \(verShort)"
        } else {
            return "状态：未开启右键菜单 · \(verShort)"
        }
    }

    @MainActor @objc private func openSettingsFromMenu() {
        showSettingsWindow()
    }

    @objc private func showAboutPanel() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "\(AppConstants.appName) v\(AppConstants.appVersion)"
        alert.informativeText = """
        为 macOS 访达一级右键菜单挂载 7-Zip 快速压缩功能：
        • 压缩到.7z：单文件夹直压；散落或混合文件自动打包至「归档.7z」
        • 压缩到.7z并删除：压缩并校验完整性后，自动将源文件移至废纸篓
        • 解压 7z、7z 分卷和 RAR：自动解压到压缩包所在文件夹，同名项自动编号，不覆盖已有内容
        • 加密包可输入密码、重试、跳过或在本批复用密码
        • 支持多层中文路径、本地 .xz 候选包识别与确认安装、多屏幕半透明胶囊进度条与深浅色自适应。
        """
        alert.alertStyle = .informational
        if let icon = NSApp.applicationIconImage {
            alert.icon = icon
        }
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func forceQuitAction() {
        forceQuit()
    }

    func forceQuit() {
        NSApp.terminate(nil)
    }

    @MainActor
    func showSettingsWindow() {
        pendingSettingsShow?.cancel()
        pendingSettingsShow = nil
        openedByJob = false
        NSApp.setActivationPolicy(.regular)

        if let window = settingsWindow {
            settingsViewModel?.reloadAll()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let vm = SettingsViewModel()
        vm.onPreferencesChanged = { [weak self] in
            self?.updateStatusItemVisibility()
            self?.refreshExtensionStatus()
            self?.exitIfIdle()
        }
        vm.onForceQuit = { [weak self] in
            self?.forceQuit()
        }
        vm.onOpenLogs = { [weak self] in
            self?.logViewer.show()
        }
        self.settingsViewModel = vm

        let hosting = NSHostingController(rootView: SettingsView(viewModel: vm))
        let window = NSWindow(contentViewController: hosting)
        window.title = AppConstants.appName
        window.delegate = self
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isMovableByWindowBackground = true
        window.styleMask.insert(.resizable)
        window.contentMinSize = NSSize(width: 510, height: 360)
        let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size ?? NSSize(width: 576, height: 856)
        window.setContentSize(NSSize(width: min(576, area.width - 24), height: min(856, area.height - 32)))
        window.center()
        window.isReleasedWhenClosed = false

        self.settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func handleJob(_ request: CompressionJob) {
        let tasks = request.independentTasks
        if request.mode == .extract { passwords.register(tasks) }
        for job in tasks { submit(job) }
    }

    private func submit(_ job: CompressionJob) {
        guard jobs.begin(job.id) else { return }
        hudController.enqueue(job)
        let control = JobControl()
        controls[job.id] = control
        compressionEngine.run(job: job, options: JobOptions.current(), control: control, requestPassword: { [weak self] rejected, reply in
            DispatchQueue.main.async { [weak self] in
                guard let self, !control.cancelled else { reply(nil); return }
                self.passwords.request(job, rejected: rejected, reply: reply)
            }
        }) { [weak self] phase in
            DispatchQueue.main.async { [weak self] in
                self?.consume(phase, job: job)
            }
        }
    }

    private func consume(_ phase: CompressionHUDPhase, job: CompressionJob) {
        guard jobs.accept(phase, for: job.id) else { return }
        if case let .failed(message) = phase { failures.append("\(job.itemPaths.first ?? "")\n\(message)") }
        switch phase {
        case .plan(let total, _): sizes[job.id] = total
        case .outputs(let paths, let bytes): results[job.id] = (paths, bytes)
        case .preparing: if starts[job.id] == nil { starts[job.id] = Date() }
        case .completed, .skipped, .cancelled, .failed:
            log(phase, job: job)
            controls[job.id] = nil
            starts[job.id] = nil
            sizes[job.id] = nil
            results[job.id] = nil
        default: break
        }
        hudController.update(id: job.id, phase: phase)
        if job.mode == .extract {
            switch phase {
            case .completed: passwords.finish(job.id, success: true)
            case .failed, .skipped, .cancelled: passwords.finish(job.id, success: false)
            default: break
            }
        }
    }

    /// Persists task outcomes. Only the user-facing summaries are recorded; passwords and
    /// raw output from password-bearing 7zz runs never reach this method.
    private func log(_ phase: CompressionHUDPhase, job: CompressionJob) {
        let category = job.mode == .extract ? "解压" : "压缩"
        let name = taskDisplayName(job)
        switch phase {
        case .completed(let output, let trashedCount, let isExtract):
            let result = isExtract
                ? "输出：\(output)"
                : "输出：\(output)；移至废纸篓：\(trashedCount) 项"
            AppLog.shared.info(category, "\(name) 完成", detail: logDetail(job: job, result: result))
        case .failed(let message):
            AppLog.shared.error(category, "\(name) 失败", detail: logDetail(job: job, result: "错误：\(message)"))
        case .cancelled:
            AppLog.shared.info(category, "\(name) 已取消", detail: logDetail(job: job, result: "用户取消此项任务"))
        case .skipped:
            AppLog.shared.warning(category, "\(name) 已跳过", detail: logDetail(job: job, result: "原因：未提供密码，已跳过"))
        default:
            break
        }
    }

    private func taskDisplayName(_ job: CompressionJob) -> String {
        let first = job.itemPaths.first ?? "未知项目"
        let name = URL(fileURLWithPath: first).lastPathComponent
        return job.itemPaths.count > 1 ? "\(name) 等 \(job.itemPaths.count) 项" : name
    }

    private func logDetail(job: CompressionJob, result: String) -> String {
        var lines = ["结果：\(result)", "操作：\(job.mode.displayTitle)", "任务：\(job.id)"]
        if UserDefaults.standard.bool(forKey: "logMetrics"), let start = starts[job.id] {
            let elapsed = max(Date().timeIntervalSince(start), 0.001)
            lines.append(String(format: "任务耗时 %.2f 秒", elapsed))
            if let total = sizes[job.id], total > 0, let output = results[job.id] {
                lines.append(String(format: "全程平均 %.2f MiB/s", Double(total) / elapsed / 1048576))
                if job.mode != .extract {
                    lines.append(String(format: "压缩后占原大小 %.1f%%", Double(output.1) / Double(total) * 100))
                }
            }
        }
        if let paths = results[job.id]?.0 { lines.append(contentsOf: paths.prefix(8).map { "保存到：\($0)" }) }
        lines.append("来源（\(job.itemPaths.count) 项）")
        lines.append(contentsOf: job.itemPaths.prefix(128).map { "- \($0)" })
        if job.itemPaths.count > 128 { lines.append("其余路径已省略") }
        return lines.joined(separator: "\n")
    }

    private func showResults() {
        // Keep a readable, selectable summary even when the next job replaced a failure HUD.
        if jobs.isEmpty && !failures.isEmpty && !displayingError {
            displayingError = true
            while !failures.isEmpty && jobs.isEmpty {
                let details = failures.joined(separator: "\n\n")
                failures.removeAll()
                NSAlert.showMessage("部分任务未能完成", details)
            }
            displayingError = false
        }
        exitIfIdle()
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(title: "关于 \(AppConstants.appName)", action: #selector(showAboutPanel), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "完全退出 \(AppConstants.appName)", action: #selector(forceQuitAction), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        NSApp.mainMenu = mainMenu
    }
}

private extension NSAlert {
    @MainActor static func showMessage(_ title: String, _ details: String) {
        let alert = NSAlert()
        alert.messageText = title
        if details.count > 170 || details.contains("\n") {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: scroll.contentView.bounds)
            text.isEditable = false
            text.isSelectable = true
            text.isVerticallyResizable = true
            text.autoresizingMask = [.width]
            text.textContainer?.widthTracksTextView = true
            text.string = details
            scroll.documentView = text
            alert.accessoryView = scroll
        } else {
            alert.informativeText = details
        }
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
