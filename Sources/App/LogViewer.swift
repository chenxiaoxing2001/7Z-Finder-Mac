import AppKit
import Combine
import SwiftUI

@MainActor
final class LogViewerModel: ObservableObject {
    @Published private(set) var text: String = ""
    @Published private(set) var summary: String = ""

    private var observer: AnyCancellable?
    private let log: AppLog

    init(log: AppLog = .shared) {
        self.log = log
        observer = NotificationCenter.default.publisher(for: AppLog.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
        reload()
    }

    @Published private(set) var hasLog = false
    private var generation = 0

    func reload() {
        generation += 1
        let token = generation
        Task { [weak self, log] in
            let (recent, count) = await Task.detached { (log.recentText(), log.summary()) }.value
            guard let self, token == self.generation else { return }
            text = recent.isEmpty ? "暂无日志记录。\n\n压缩、解压完成或失败后，这里会自动留下记录。" : recent
            summary = AppLog.describe(count)
            hasLog = count.bytes > 0
        }
    }

    func revealInFinder() {
        let fm = FileManager.default
        if fm.fileExists(atPath: log.fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([log.fileURL])
        } else if fm.fileExists(atPath: log.directoryURL.path) {
            NSWorkspace.shared.open(log.directoryURL)
        }
    }

    func confirmClear() {
        guard hasLog else { return }
        let alert = NSAlert()
        alert.messageText = "清空全部日志？"
        alert.informativeText = "将删除 app.log 及其轮转备份 app.log.1，此操作无法撤销。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "清空").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            log.clear()
            reload()
        }
    }
}

struct LogViewerView: View {
    @ObservedObject var model: LogViewerModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("运行日志", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(model.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                Text(model.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.055) : Color.white.opacity(0.7))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8)
            )

            HStack(spacing: 10) {
                Text("仅记录任务结果与错误，不包含密码 · 自动轮转保留最近约 1 MB")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 6)
                Button("在访达中显示") { model.revealInFinder() }
                    .controlSize(.small)
                Button("清空日志…") { model.confirmClear() }
                    .controlSize(.small)
                    .disabled(!model.hasLog)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .frame(minWidth: 480, minHeight: 320)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor
final class LogViewerWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model = LogViewerModel()

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: LogViewerView(model: model))
            let panel = NSWindow(contentViewController: hosting)
            panel.title = "运行日志 — \(AppConstants.appName)"
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            panel.setContentSize(NSSize(width: 720, height: 520))
            panel.contentMinSize = NSSize(width: 480, height: 320)
            panel.center()
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            window = panel
        }
        model.reload()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
