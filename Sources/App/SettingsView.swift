import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var sevenZipArchivePath: String = ""
    @Published var sevenZipVersion: String = ""
    @Published var contextMenuEnabled: Bool = false
    @Published var launchAtLogin: Bool = false
    @Published var runInBackground: Bool = true
    @Published var showMenuBarIcon: Bool = true
    @Published var isAccessibilityTrusted: Bool = false
    @Published var isExtensionRegistered: Bool = false
    @Published var isDefaultArchiveOpener: Bool = false
    @Published var statusMessage: String = ""
    @Published var statusIsError: Bool = false
    @Published var isInstallingSevenZip: Bool = false
    @Published var officialRelease: OfficialRelease?
    @Published var updateMessage = ""
    @Published var updateError = false
    @Published var updateProgress: Double?
    @Published var onlineTask: Task<Void, Never>?
    @Published var logSummaryText: String = "暂无记录"
    @Published var hasLogFile: Bool = false
    private var lastCheck = Date.distantPast
    private var requestID = UUID()

    var engineBusy: Bool { isInstallingSevenZip || onlineTask != nil }
    var previousSource: URL { OfficialUpdate.destination(selectedPath: sevenZipArchivePath) }
    var locationText: String {
        previousSource.path
    }

    var officialComparison: ComparisonResult? {
        guard let release = officialRelease else { return nil }
        return OfficialUpdate.compare(installed: sevenZipVersion, latest: release.version)
    }

    var downloadTitle: String {
        switch officialComparison {
        case .orderedSame: return "重新下载…"
        case .orderedAscending: return "下载更新…"
        default: return "下载并使用…"
        }
    }

    var onPreferencesChanged: (() -> Void)?
    var onForceQuit: (() -> Void)?
    var onOpenLogs: (() -> Void)?

    @Published var candidate: URL?
    @Published var changingExtension = false
    @Published var checkingExtension = false
    private var refreshID = 0
    private var activeObserver: AnyCancellable?
    private var logObserver: AnyCancellable?

    init() {
        reloadAll()
        activeObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshPermissions() }
        logObserver = NotificationCenter.default.publisher(for: AppLog.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshLogSummary() }
        refreshLogSummary()
    }

    func reloadAll() {
        let config = ConfigStore.load()
        sevenZipArchivePath = config.sevenZipArchivePath
        runInBackground = config.runInBackground
        showMenuBarIcon = config.showMenuBarIcon
        refreshPermissions()
        refreshLogSummary()
        guard !engineBusy else { return }
        Task { [weak self] in
            let ready = await Task.detached { SevenZipManager.isReady() }.value
            let found = ready ? nil : await Task.detached { SevenZipManager.autoDiscoverLocalPackageURL() }.value
            guard let self, !self.isInstallingSevenZip, ConfigStore.load().sevenZipExecutablePath == config.sevenZipExecutablePath else { return }
            self.sevenZipVersion = ready ? config.sevenZipVersion : ""
            self.candidate = found
        }
    }

    func refreshPermissions() {
        isAccessibilityTrusted = ExtensionManager.isAccessibilityTrusted()
        isDefaultArchiveOpener = DefaultOpenManager.isDefaultOpener()
        refreshLogSummary()
        launchAtLogin = LaunchAtLoginManager.isEnabled()
        guard !changingExtension else { return }
        refreshID += 1
        let id = refreshID
        checkingExtension = true
        Task {
            let state = await Task.detached { ExtensionManager.systemState() }.value
            guard id == self.refreshID else { return }
            self.checkingExtension = false
            if let state {
                self.isExtensionRegistered = state.registered
                self.contextMenuEnabled = state.enabled
            } else {
                self.statusIsError = true
                self.statusMessage = "无法查询访达扩展状态，请在系统设置中确认。"
                self.logError("访达扩展", "无法查询访达扩展状态", detail: "请在系统设置中确认扩展是否已启用。")
            }
        }
    }

    private var logGeneration = 0
    private func refreshLogSummary() {
        logGeneration += 1
        let token = logGeneration
        Task { [weak self] in
            let summary = await Task.detached { AppLog.shared.summary() }.value
            guard let self, token == self.logGeneration else { return }
            self.logSummaryText = AppLog.describe(summary)
            self.hasLogFile = summary.bytes > 0
        }
    }

    private func logError(_ category: String, _ message: String, detail: String? = nil) {
        AppLog.shared.error(category, message, detail: detail)
    }

    func confirmInstall(from url: URL) {
        guard !engineBusy else { return }
        self.isInstallingSevenZip = true
        self.updateMessage = ""
        self.updateError = false
        self.statusIsError = false
        self.statusMessage = "正在检查 \(url.lastPathComponent)…"
        Task {
            defer {
                self.isInstallingSevenZip = false
                self.onPreferencesChanged?()
            }
            do {
                let digest = try await Task.detached { try SevenZipManager.sourceSHA256(url) }.value
                let alert = NSAlert()
                alert.messageText = "确认安装这个 7-Zip 引擎？"
                alert.informativeText = """
                安装时将运行其中的 7zz。请仅使用来自可信来源的文件，确认路径和文件指纹后再继续。
                
                \(url.path)
                
                SHA-256
                \(digest)
                """
                alert.addButton(withTitle: "取消")
                alert.addButton(withTitle: "信任并安装")
                guard alert.runModal() == .alertSecondButtonReturn else {
                    self.statusMessage = "已取消安装，原有引擎保持不变。"
                    return
                }
                self.statusMessage = "正在安装并检查版本…"
                let updated = try await Task.detached(priority: .userInitiated) {
                    try SevenZipManager.install(from: url, confirmedSHA256: digest)
                }.value
                self.candidate = nil
                self.sevenZipArchivePath = updated.sevenZipArchivePath
                self.sevenZipVersion = updated.sevenZipVersion
                self.statusIsError = false
                self.statusMessage = "已安装 \(updated.sevenZipVersion)"
                self.officialRelease = nil
            } catch {
                self.statusIsError = true
                self.statusMessage = error.localizedDescription
                self.logError("引擎", "安装 7-Zip 引擎失败", detail: "来源：\(url.path)\n错误：\(error.localizedDescription)")
            }
        }
    }

    func cancelUpdate() {
        guard !isInstallingSevenZip else { return }
        onlineTask?.cancel()
    }

    private func reportDownload(_ received: Int, total: Int?, token: UUID) {
        guard requestID == token, onlineTask != nil, !isInstallingSevenZip else { return }
        if let total, total > 0 {
            let value = min(1, Double(received) / Double(total))
            updateProgress = value
            updateMessage = "正在下载 \(Int(value * 100))%"
        } else {
            updateMessage = "已下载 \(ByteCountFormatter.string(fromByteCount: Int64(received), countStyle: .file))"
        }
    }

    func checkOfficial(download: Bool) {
        guard !engineBusy else { return }
        let token = UUID()
        requestID = token
        updateError = false
        updateMessage = "正在查询 7-Zip 官网…"
        updateProgress = nil
        onlineTask = Task {
            defer {
                self.updateProgress = nil
                self.onlineTask = nil
                self.isInstallingSevenZip = false
                self.onPreferencesChanged?()
            }
            do {
                let release: OfficialRelease
                if download, let recent = self.officialRelease, Date().timeIntervalSince(self.lastCheck) < 300 {
                    release = recent
                } else {
                    self.officialRelease = nil
                    release = try await OfficialUpdate.check()
                    try Task.checkCancellation()
                    self.officialRelease = release
                    self.lastCheck = Date()
                }
                // The version label is populated asynchronously when Settings opens.
                let config = ConfigStore.load()
                let ready = await Task.detached { SevenZipManager.isReady() }.value
                try Task.checkCancellation()
                self.sevenZipVersion = ready ? config.sevenZipVersion : ""
                let comparison = OfficialUpdate.compare(installed: self.sevenZipVersion, latest: release.version)
                switch comparison {
                case .orderedDescending:
                    self.updateMessage = "已安装版本高于官网 \(release.version)，不会降级。"
                    return
                case .orderedSame: self.updateMessage = "官网 \(release.version) · 已是最新版本"
                case .orderedAscending: self.updateMessage = "官网有新版本 \(release.version)"
                case nil: self.updateMessage = "官网最新版本 \(release.version)"
                }
                guard download else { return }
                let previous = OfficialUpdate.destination(selectedPath: config.sevenZipArchivePath)
                let target = release.target(replacing: previous)
                let fingerprint = try await Task.detached {
                    try SevenZipManager.destinationFingerprint(previous)
                }.value
                try Task.checkCancellation()
                self.updateMessage = "正在下载 \(release.version)…"
                let data = try await OfficialUpdate.download(release) { [weak self] received, total in
                    Task { @MainActor [weak self] in
                        self?.reportDownload(received, total: total, token: token)
                    }
                }
                try Task.checkCancellation()
                self.requestID = UUID()
                self.updateProgress = nil
                self.updateMessage = "正在核对下载包…"
                let fm = FileManager.default
                let folder = fm.temporaryDirectory.appendingPathComponent("sevenzip-" + UUID().uuidString, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? fm.removeItem(at: folder) }
                let source = folder.appendingPathComponent(release.url.lastPathComponent, isDirectory: false)
                let digest = try await Task.detached {
                    try data.write(to: source, options: .withoutOverwriting)
                    return try SevenZipManager.sourceSHA256(source)
                }.value
                try Task.checkCancellation()
                let alert = NSAlert()
                alert.messageText = "使用官网版 7-Zip \(release.version)？"
                var action = "验证通过后将自动选中新包，后续任务使用新引擎。"
                if fingerprint != nil {
                    if previous.path == target.path {
                        action = "将更新当前选中的同名安装包，验证失败会保留原文件。"
                    } else if ["xz", "txz"].contains(previous.pathExtension.lowercased()) {
                        action = "验证成功后自动选中新包，替换原安装包「\(previous.lastPathComponent)」。"
                    }
                }
                alert.informativeText = """
                \(action)
                来源为 7-zip.org 官网列出的 \(release.url.host ?? "") 下载链接，安装时会运行 7zz。

                保存到
                \(target.path)

                SHA-256
                \(digest)
                """
                alert.addButton(withTitle: "安装并使用")
                alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
                try Task.checkCancellation()
                self.isInstallingSevenZip = true
                self.updateMessage = "正在验证并安装 \(release.version)…"
                let result = try await Task.detached(priority: .userInitiated) {
                    try SevenZipManager.installOfficial(from: source, confirmedSHA256: digest,
                                                        version: release.version, destination: previous,
                                                        previousSHA256: fingerprint)
                }.value
                self.sevenZipArchivePath = result.sevenZipArchivePath
                self.sevenZipVersion = result.sevenZipVersion
                self.candidate = nil
                self.updateMessage = "已安装 \(release.version)，已自动选中新包"
                self.statusMessage = ""
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    self.updateMessage = "已取消，未更改当前引擎。"
                } else {
                    self.updateError = true
                    self.updateMessage = error.localizedDescription
                    self.logError("引擎", "检查或下载 7-Zip 更新失败", detail: "错误：\(error.localizedDescription)")
                }
            }
        }
    }

    func chooseSevenZipPackage() {
        let panel = NSOpenPanel()
        panel.title = "选择 7z.mac.tar.xz 或 7zz 可执行文件"
        panel.message = "支持多层子文件夹及中文路径；后续 7z 更新版本时，重新选择新包即可生效。"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.treatsFilePackagesAsDirectories = false

        if !sevenZipArchivePath.isEmpty {
            let currentDir = URL(fileURLWithPath: sevenZipArchivePath).deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: currentDir.path) {
                panel.directoryURL = currentDir
            }
        }

        if panel.runModal() == .OK, let url = panel.url {
            confirmInstall(from: url)
        }
    }

    func toggleContextMenu(_ newValue: Bool) {
        guard !changingExtension else { return }
        refreshID += 1
        changingExtension = true
        checkingExtension = false
        statusIsError = false
        statusMessage = "正在更新访达扩展…"
        Task {
            let (result, state) = await Task.detached {
                let result = ExtensionManager.setContextMenuEnabled(newValue)
                return (result, ExtensionManager.systemState())
            }.value
            if let state {
                contextMenuEnabled = state.enabled
                isExtensionRegistered = state.registered
            }
            changingExtension = false
            statusIsError = !result.success || state?.enabled != newValue
            statusMessage = result.success && statusIsError ? "请在系统设置中确认访达扩展的启用状态。" : result.message
            if statusIsError {
                AppLog.shared.error("访达扩展", "无法更新访达右键菜单状态", detail: "目标：\(newValue ? "开启" : "关闭")\n结果：\(result.message)")
            }
            onPreferencesChanged?()
        }
    }

    func toggleLaunchAtLogin(_ newValue: Bool) {
        let result = LaunchAtLoginManager.setEnabled(newValue)
        launchAtLogin = LaunchAtLoginManager.isEnabled()
        statusIsError = !result.success
        statusMessage = result.message
        if !result.success {
            AppLog.shared.error("设置", "无法更新开机自启", detail: result.message)
        }
        onPreferencesChanged?()
    }

    func toggleRunInBackground(_ newValue: Bool) {
        guard ConfigStore.update({ $0.runInBackground = newValue }) else { return saveFailed() }
        runInBackground = newValue
        statusIsError = false
        statusMessage = newValue ? "关闭设置后仍在后台运行" : "关闭设置后，所有任务完成再退出"
        onPreferencesChanged?()
    }

    func toggleShowMenuBarIcon(_ newValue: Bool) {
        guard ConfigStore.update({ $0.showMenuBarIcon = newValue }) else { return saveFailed() }
        showMenuBarIcon = newValue
        statusIsError = false
        statusMessage = newValue ? "已显示菜单栏图标" : "已隐藏菜单栏图标"
        onPreferencesChanged?()
    }

    private func saveFailed() {
        statusIsError = true
        statusMessage = "无法保存设置，请检查配置文件和目录权限。"
        AppLog.shared.error("设置", "无法保存设置", detail: "请检查配置文件和目录权限。")
    }

    func requestAccessibility() {
        if !ExtensionManager.isAccessibilityTrusted() {
            isAccessibilityTrusted = ExtensionManager.promptAccessibilityPermission()
        }
        ExtensionManager.openAccessibilitySettings()
    }

    func openExtensionsSettings() {
        ExtensionManager.openExtensionsSettings()
    }

    func setAsDefaultArchiveOpener() {
        DefaultOpenManager.setAsDefaultOpener { [weak self] error in
            guard let self else { return }
            let nowDefault = DefaultOpenManager.isDefaultOpener()
            self.isDefaultArchiveOpener = nowDefault
            if let error {
                self.statusIsError = true
                self.statusMessage = "设置默认打开程序失败：\(error.localizedDescription)"
                AppLog.shared.error("设置", "无法设为 .7z 默认打开程序", detail: error.localizedDescription)
            } else if nowDefault {
                self.statusIsError = false
                self.statusMessage = "已设为 .7z 默认打开程序：双击即可自动解压到当前文件夹"
            } else {
                self.statusIsError = true
                self.statusMessage = "未能设为默认打开程序，请在访达中右键 .7z →「显示简介」→「打开方式」里选择本应用"
                AppLog.shared.error("设置", "未能设为 .7z 默认打开程序", detail: "请在访达中右键 .7z →「显示简介」→「打开方式」里手动选择本应用。")
            }
        }
    }

    func revealArchiveInFinder() {
        let url = previousSource
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openLogs() {
        onOpenLogs?()
    }

    func revealLogInFinder() {
        let log = AppLog.shared
        if FileManager.default.fileExists(atPath: log.fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log.fileURL])
        } else if FileManager.default.fileExists(atPath: log.directoryURL.path) {
            NSWorkspace.shared.open(log.directoryURL)
        }
    }

    func confirmClearLogs() {
        guard hasLogFile else { return }
        let alert = NSAlert()
        alert.messageText = "清空全部日志？"
        alert.informativeText = "将删除 app.log 及其轮转备份 app.log.1，此操作无法撤销。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "清空").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            AppLog.shared.clear()
            refreshLogSummary()
            statusIsError = false
            statusMessage = "日志已清空"
        }
    }

    func forceQuit() {
        onForceQuit?()
    }
}

private struct WindowGlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .underWindowBackground
        nsView.state = .active
    }
}

struct SettingsView: View {
    @AppStorage("packing") private var packing = Packing.smart.rawValue
    @AppStorage("splitMiB") private var splitMiB = 0
    @AppStorage("conserveEnergy") private var conserveEnergy = false
    @AppStorage("workspaceLimitMiB") private var workspaceLimitMiB = -1
    @AppStorage("customWorkspaceMiB") private var customWorkspaceMiB = 0
    @State private var workspaceDraft = ""
    @AppStorage("memoryReadback") private var memoryReadback = true
    @AppStorage("logMetrics") private var logMetrics = false
    @ObservedObject var viewModel: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            WindowGlassBackdrop()
                .ignoresSafeArea()

            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color.cyan.opacity(0.08), Color.clear, Color.blue.opacity(0.07)]
                    : [Color.white.opacity(0.55), Color.cyan.opacity(0.04), Color.blue.opacity(0.05)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    headerSection

                    sevenZipCard

                    packingCard

                    defaultOpenCard

                    contextMenuCard

                    accessibilityCard

                    runtimeOptionsCard

                    if !viewModel.statusMessage.isEmpty {
                        statusBanner
                    }

                    logCard

                    quitButtonSection
                }
                .padding(.horizontal, 24)
                .padding(.top, 36)
                .padding(.bottom, 22)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(minWidth: 510, idealWidth: 576, minHeight: 360, idealHeight: 856)
    }

    private var headerSection: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.12, green: 0.52, blue: 0.98), Color(red: 0.08, green: 0.72, blue: 0.88)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                    .shadow(color: Color.accentColor.opacity(colorScheme == .dark ? 0.35 : 0.25), radius: 10, y: 4)

                Image(systemName: "archivebox.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(AppConstants.appName)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)

                    Text("v\(AppConstants.appVersion)")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07))
                        )
                }

                Text("访达一级右键压缩菜单 · 自动校验 · 多屏幕半透明胶囊进度")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    private var sevenZipCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("7-Zip 引擎", systemImage: "doc.zipper")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    if viewModel.isInstallingSevenZip {
                        ProgressView()
                            .controlSize(.small)
                    } else if !viewModel.sevenZipVersion.isEmpty {
                        Text(viewModel.sevenZipVersion)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.green)
                            .lineLimit(1)
                    } else {
                        Text(viewModel.sevenZipArchivePath.isEmpty ? "未安装" : "待验证")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.orange)
                    }
                }

                HStack(spacing: 10) {
                    Text(verbatim: viewModel.locationText)
                        .help(viewModel.locationText)
                        .font(.system(size: 12))
                        .foregroundStyle(viewModel.sevenZipArchivePath.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.05))
                        )

                    if viewModel.candidate == nil && !viewModel.sevenZipArchivePath.isEmpty {
                        Button {
                            viewModel.revealArchiveInFinder()
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 12.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .help("在访达中显示")
                    }

                    Button("选择文件…") {
                        viewModel.chooseSevenZipPackage()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(viewModel.engineBusy)
                }

                if let candidate = viewModel.candidate {
                    HStack {
                        Text("本地候选 · \(candidate.lastPathComponent)")
                            .lineLimit(1).truncationMode(.middle)
                            .help(candidate.path)
                        Spacer()
                        Button("查看并安装…") { viewModel.confirmInstall(from: candidate) }
                            .controlSize(.small)
                            .disabled(viewModel.engineBusy)
                    }.font(.system(size: 11))
                }

                Divider().opacity(0.4)

                HStack(spacing: 8) {
                    Image(systemName: "globe")
                        .foregroundStyle(.secondary)
                    if viewModel.onlineTask != nil && !viewModel.isInstallingSevenZip {
                        ProgressView().controlSize(.small)
                    }
                    Text(viewModel.updateMessage.isEmpty || viewModel.updateError
                         ? "7-Zip 官网" : viewModel.updateMessage)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if viewModel.onlineTask != nil && !viewModel.isInstallingSevenZip {
                        Button("取消") { viewModel.cancelUpdate() }
                    } else {
                        Button("检查更新") { viewModel.checkOfficial(download: false) }
                            .disabled(viewModel.engineBusy)
                        let unavailable = viewModel.engineBusy || viewModel.officialComparison == .orderedDescending
                        Button {
                            viewModel.checkOfficial(download: true)
                        } label: {
                            Label(viewModel.downloadTitle, systemImage: "arrow.down.circle")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background(Color(nsColor: .systemBlue).gradient, in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(.plain)
                        .opacity(unavailable ? 0.5 : 1)
                        .disabled(unavailable)
                    }
                }
                if let progress = viewModel.updateProgress {
                    ProgressView(value: progress).progressViewStyle(.linear)
                }
                if viewModel.updateError {
                    Text(viewModel.updateMessage)
                        .foregroundStyle(.red)
                        .font(.system(size: 11.5))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(viewModel.sevenZipArchivePath.isEmpty
                         ? "未选择位置时，下载到「文稿/7z引擎」，保留官网文件名。"
                         : "下载到所选文件的同一目录，保留官网文件名并自动切换。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var contextMenuCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("添加到访达右键菜单", systemImage: "cursorarrow.click.2")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("支持 7z 压缩、分卷及 RAR 解压，ZIP 保持系统设置")
                            .font(.system(size: 11.2))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Toggle("", isOn: Binding(
                        get: { viewModel.contextMenuEnabled },
                        set: { viewModel.toggleContextMenu($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(viewModel.changingExtension || viewModel.checkingExtension)
                }

                Divider()
                    .opacity(0.38)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "puzzlepiece.extension.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.accentColor)
                        Text("访达扩展安装指引")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        Text(viewModel.checkingExtension || viewModel.changingExtension ? "正在检查…" : (viewModel.isExtensionRegistered ? "已注册扩展" : "待注册扩展"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(viewModel.isExtensionRegistered ? Color.green : Color.orange)
                    }

                    Text("1. 打开上方开关后，点击右侧「扩展设置…」\n2. 进入「系统设置 → 通用 → 登录项与扩展 → 文件提供程序（点击右侧 ⓘ）」\n3. 勾选「7Z右键挂载器」，回到访达右键即可看到一级菜单")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineSpacing(2.5)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    menuRulePill(icon: "folder.fill", text: "单文件夹 → 文件夹名.7z")
                    menuRulePill(icon: "doc.on.doc.fill", text: "散落/混合 → 归档.7z")
                    Spacer()
                    Button("扩展设置…") {
                        viewModel.openExtensionsSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private static func memorySize(_ bytes: Int64) -> String {
        let mb = bytes / WorkspaceBudget.mib
        if mb < 1024 { return "\(mb) MiB" }
        if mb % 1024 == 0 { return "\(mb / 1024) GiB" }
        return String(format: "%.1f GiB", Double(mb) / 1024)
    }

    private var workspaceLimit: Int {
        WorkspaceBudget.resolvedLimit(workspaceLimitMiB, customMiB: customWorkspaceMiB)
    }

    private func applyWorkspaceLimit() {
        guard let value = WorkspaceBudget.parseGiB(workspaceDraft) else { return }
        customWorkspaceMiB = value
        workspaceDraft = String(Double(value) / 1024)
    }

    private var workspaceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("内存工作区上限", selection: $workspaceLimitMiB) {
                    ForEach(WorkspaceBudget.choices, id: \.self) { size in
                        if size == WorkspaceBudget.custom {
                            Text("自定义…").tag(size)
                        } else if size == -1 {
                            Text("自动").tag(size)
                        } else {
                            Text(size == 0 ? "关闭" : Self.memorySize(Int64(size) * WorkspaceBudget.mib)).tag(size)
                        }
                    }
                }.controlSize(.small)
                if workspaceLimitMiB == -1 {
                    Text("最高 \(Self.memorySize(WorkspaceBudget.automaticLimit()))")
                        .font(.callout).foregroundStyle(.secondary).fixedSize()
                }
            }
            if workspaceLimitMiB == WorkspaceBudget.custom {
                let parsed = WorkspaceBudget.parseGiB(workspaceDraft)
                HStack(spacing: 8) {
                    TextField("例如 24", text: $workspaceDraft)
                        .textFieldStyle(.roundedBorder).frame(width: 90)
                        .accessibilityLabel("自定义工作区上限，单位 GiB")
                        .onSubmit { applyWorkspaceLimit() }
                    Text("GiB")
                    Button("应用") { applyWorkspaceLimit() }
                        .disabled(parsed == nil || parsed == workspaceLimit)
                    Text(workspaceLimit == -1 ? "当前为自动" : "已设为 \(Self.memorySize(Int64(workspaceLimit) * WorkspaceBudget.mib))")
                        .foregroundStyle(.secondary)
                }
                .onAppear {
                    workspaceDraft = workspaceLimit == -1 ? "" : String(Double(workspaceLimit) / 1024)
                }
                if parsed == nil {
                    Text("请输入 0.125 至 \(ProcessInfo.processInfo.physicalMemory >> 30) GiB，可用小数。按回车或点「应用」保存。")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            TimelineView(.periodic(from: .now, by: 4)) { _ in
                let free = WorkspaceBudget.estimatedAvailableBytes()
                let room = MemoryWorkspace.available(limit: workspaceLimit, free: free)
                let available = free.map(Self.memorySize) ?? "未知"
                Text("系统估算可用 \(available)，工作区当前可分配 \(Self.memorySize(room))。多任务共享额度，按需分配。引擎另占内存，额度不足时改用磁盘暂存。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var packingCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 10) {
                Label("7z 压缩偏好", systemImage: "slider.horizontal.3")
                    .font(.system(size: 13.5, weight: .semibold))
                HStack(spacing: 18) {
                    Picker("模式", selection: $packing) {
                        ForEach(Packing.allCases, id: \.rawValue) { mode in
                            Text(mode.rawValue).tag(mode.rawValue)
                        }
                    }
                    Picker("分卷", selection: $splitMiB) {
                        Text("关闭").tag(0)
                        ForEach([100, 500, 1024, 2048, 4000], id: \.self) { size in
                            Text("\(size) MiB").tag(size)
                        }
                    }
                }
                .controlSize(.small)
                Text(splitMiB == 0
                     ? "智能模式会抽样判断是否值得压缩。极速打包只归档，所有模式都保留校验。"
                     : "新任务会生成 .7z.001 等分卷，整组校验后保存在同一文件夹。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                workspaceControls
                Toggle("优先在内存中回读校验", isOn: $memoryReadback)
                Text(memoryReadback
                     ? "本机内存 \(ProcessInfo.processInfo.physicalMemory >> 30) GB，比较缓冲区上限 \(CompressionPolicy.readbackBufferBytes() >> 20) MiB。压缩并删除时分块核对，内存紧张时自动缩小。含链接等特殊情况会完整解压校验。"
                     : "压缩并删除时会完整解压一份临时副本进行校验。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("节能运行，限制并发和压缩线程", isOn: $conserveEnergy)
                Toggle("在日志中记录耗时、平均速度和压缩率", isOn: $logMetrics)
            }
        }
    }

    private var defaultOpenCard: some View {
        glassCard {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "hand.tap.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("双击 .7z 自动解压")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(viewModel.isDefaultArchiveOpener
                         ? "已是默认打开程序，双击 .7z 自动解压到当前文件夹"
                         : "设为默认后，双击 .7z 即可自动解压到当前文件夹")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                if viewModel.isDefaultArchiveOpener {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                        Text("默认打开程序")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.green.opacity(colorScheme == .dark ? 0.16 : 0.11))
                    )
                } else {
                    Button("设为默认打开程序") {
                        viewModel.setAsDefaultArchiveOpener()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(DefaultOpenManager.archiveType == nil)
                    .help("把本应用设为 .7z 的默认打开程序，与右键「解压归档」效果一致")
                }
            }
        }
    }

    private var accessibilityCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    Label("辅助功能指引", systemImage: "hand.raised.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer()

                    HStack(spacing: 5) {
                        Circle()
                            .fill(viewModel.isAccessibilityTrusted ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(viewModel.isAccessibilityTrusted ? "已授权" : "未授权（可选增强）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(viewModel.isAccessibilityTrusted ? Color.green : Color.orange)
                    }
                }

                Text("授予辅助功能后可更精准识别多屏下当前访达焦点窗口位置；若菜单未出现，请在「系统设置 → 通用 → 登录项与扩展 → 文件提供程序（点击右侧 ⓘ）」勾选 7Z右键挂载器。")
                    .font(.system(size: 11.2))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button(viewModel.isAccessibilityTrusted ? "查看辅助功能设置" : "前往授权辅助功能") {
                        viewModel.requestAccessibility()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("刷新状态") {
                        viewModel.refreshPermissions()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var runtimeOptionsCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 9) {
                toggleRow(
                    title: "开机自启",
                    subtitle: "登录 macOS 时自动启动并挂载右键服务",
                    icon: "power.circle.fill",
                    isOn: Binding(
                        get: { viewModel.launchAtLogin },
                        set: { viewModel.toggleLaunchAtLogin($0) }
                    )
                )

                Divider()
                    .opacity(0.35)

                toggleRow(
                    title: "后台自动运行",
                    subtitle: "开启时关闭窗口不会退出，仅通过「完全退出」结束",
                    icon: "arrow.triangle.2.circlepath.circle.fill",
                    isOn: Binding(
                        get: { viewModel.runInBackground },
                        set: { viewModel.toggleRunInBackground($0) }
                    )
                )

                Divider()
                    .opacity(0.35)

                toggleRow(
                    title: "显示菜单栏图标",
                    subtitle: "右键菜单栏图标可查看状态、关于及完全退出",
                    icon: "menubar.rectangle",
                    isOn: Binding(
                        get: { viewModel.showMenuBarIcon },
                        set: { viewModel.toggleShowMenuBarIcon($0) }
                    )
                )
            }
        }
    }

    private var logCard: some View {
        glassCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .center, spacing: 8) {
                    Label("运行日志", systemImage: "doc.text.magnifyingglass")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer(minLength: 6)
                    Text(viewModel.logSummaryText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text("记录每次压缩、解压的结果与失败原因，不包含密码。日志自动轮转，保留最近约 1 MB。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button("查看日志…") {
                        viewModel.openLogs()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("在访达中显示") {
                        viewModel.revealLogInFinder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!viewModel.hasLogFile)

                    Spacer()

                    Button("清空日志…") {
                        viewModel.confirmClearLogs()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!viewModel.hasLogFile)
                }
            }
        }
    }

    private func toggleRow(title: String, subtitle: String, icon: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center) {
            Label {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 20)
            }

            Spacer()

            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }

    private var quitButtonSection: some View {
        Button {
            viewModel.forceQuit()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "power")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("完全退出")
                    .font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.92, green: 0.24, blue: 0.24).opacity(colorScheme == .dark ? 0.68 : 0.78),
                                Color(red: 0.78, green: 0.14, blue: 0.18).opacity(colorScheme == .dark ? 0.62 : 0.72)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.25 : 0.38), lineWidth: 0.8)
            )
            .shadow(color: Color.red.opacity(colorScheme == .dark ? 0.28 : 0.18), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }

    private var statusBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: viewModel.statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(viewModel.statusIsError ? Color.red : Color.green)
                .font(.system(size: 12))

            Text(viewModel.statusMessage)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill((viewModel.statusIsError ? Color.red : Color.green).opacity(colorScheme == .dark ? 0.16 : 0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder((viewModel.statusIsError ? Color.red : Color.green).opacity(0.28), lineWidth: 0.7)
        )
    }

    private func menuRulePill(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.accentColor)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
    }

    private func glassCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.065) : Color.white.opacity(0.62))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: colorScheme == .dark
                                ? [Color.white.opacity(0.20), Color.white.opacity(0.06)]
                                : [Color.white.opacity(0.92), Color.black.opacity(0.08)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.85
                    )
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.055), radius: 9, y: 3)
    }
}
