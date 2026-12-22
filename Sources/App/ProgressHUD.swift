import AppKit
import SwiftUI

@MainActor
private final class HUDState: ObservableObject {
    @Published var entries: [ProgressEntry] = []
    @Published var scrolls = false
}

/// One nonactivating panel for all jobs. The live task count is owned by AppDelegate.
@MainActor
final class ProgressHUDController {
    private let state = HUDState()
    private var order: [String] = []
    private var rows: [String: ProgressEntry] = [:]
    private var panel: NSPanel?
    private var screen: NSScreen?
    private var pendingRender = false
    private var resizeNeeded = false
    private var fading = false
    private var generation = 0
    var isDisplaying: Bool { !rows.isEmpty || panel != nil }
    var panelFrame: CGRect? { panel?.frame }
    var onIdle: (() -> Void)?

    func enqueue(_ job: CompressionJob) {
        guard rows[job.id] == nil else { return }
        if rows.isEmpty {
            screen = ScreenLocator.targetScreenForFinder(clickPoint: job.clickPoint)
            generation &+= 1
            if fading {
                panel?.orderOut(nil)
                panel = nil
                fading = false
            }
        }
        order.append(job.id)
        rows[job.id] = ProgressEntry(job)
        renderSoon(resize: true)
    }

    func update(id: String, phase: CompressionHUDPhase) {
        guard var entry = rows[id], !entry.finished else { return }
        entry.phase = phase
        rows[id] = entry
        renderSoon(resize: entry.finished)
        guard entry.finished else { return }
        let delay: TimeInterval
        if case .failed = phase { delay = 3.2 } else { delay = 1.15 }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.rows[id]?.finished == true else { return }
            self.rows[id] = nil
            self.renderSoon(resize: true)
        }
    }

    func screenChanged() {
        guard !rows.isEmpty else { return }
        screen = panel?.screen ?? NSScreen.main
        renderSoon(resize: true)
    }

    private func renderSoon(resize: Bool) {
        resizeNeeded = resizeNeeded || resize
        guard !pendingRender else { return }
        pendingRender = true
        DispatchQueue.main.async { [weak self] in self?.render() }
    }

    private func render() {
        pendingRender = false
        order.removeAll { rows[$0] == nil }
        guard !order.isEmpty else { hide(); return }
        let entries = order.compactMap { rows[$0] }
        state.entries = entries
        guard resizeNeeded || panel == nil else { return }
        resizeNeeded = false
        guard let display = panel?.screen ?? screen ?? NSScreen.main else { return }
        let center = panel.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let width = entries.reduce(CGFloat.zero) { max($0, ($1.label as NSString).size(withAttributes: [.font: font]).width) }
        let layout = ProgressLayout(count: entries.count, titleWidth: width,
                                    available: display.visibleFrame, center: center)
        state.scrolls = layout.scrolls
        if let panel {
            if panel.frame != layout.frame { panel.setFrame(layout.frame, display: true) }
            return
        }
        let window = NSPanel(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                             backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        window.isMovableByWindowBackground = true
        window.hidesOnDeactivate = false
        let view = NSHostingView(rootView: CapsuleHUD(state: state))
        view.sizingOptions = []
        view.frame = CGRect(origin: .zero, size: layout.frame.size)
        view.autoresizingMask = [.width, .height]
        window.contentView = view
        panel = window
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            window.animator().alphaValue = 1
        }
    }

    private func hide() {
        guard !fading else { return }
        guard let panel else { onIdle?(); return }
        fading = true
        let token = generation
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, self.rows.isEmpty else { return }
                self.panel?.orderOut(nil)
                self.panel = nil
                self.screen = nil
                self.fading = false
                self.state.entries = []
                self.onIdle?()
            }
        })
    }
}

struct FrostedBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct CapsuleHUD: View {
    @ObservedObject var state: HUDState
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let entries = state.entries
        let waiting = entries.filter(\.waiting).count
        let done = entries.filter(\.finished).count
        let running = entries.count - waiting - done
        VStack(spacing: 0) {
            if entries.count > 1 {
                HStack(spacing: 8) {
                    Label("任务进度", systemImage: "square.stack.3d.up")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("\(running) 进行中")
                    if waiting > 0 { Text("·  \(waiting) 等待") }
                    if done > 0 { Text("·  \(done) 已结束") }
                }
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
                .frame(height: 42)
                .overlay(alignment: .bottom) { Divider().padding(.horizontal, 20) }
            }
            if state.scrolls {
                ScrollView { taskRows }
            } else {
                taskRows
            }
            if entries.count > 1 { Color.clear.frame(height: 10) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            FrostedBackground()
            Color.white.opacity(scheme == .dark ? 0.045 : 0.28)
        }
        .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 32, style: .continuous).strokeBorder(.white.opacity(0.25)))
    }

    private var taskRows: some View {
        LazyVStack(spacing: 0) {
            ForEach(state.entries) { entry in
                TaskRow(entry: entry)
                    .frame(height: ProgressLayout.rowHeight)
            }
        }
    }
}

private struct TaskRow: View {
    let entry: ProgressEntry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var appearance: (String, Color) {
        switch entry.phase {
        case .waitingForPassword: return ("lock.fill", .orange)
        case .skipped: return ("forward.end.fill", .gray)
        case .idle: return ("clock", .gray)
        case .completed: return ("checkmark", .green)
        case .failed: return ("exclamationmark", .red)
        case .trashing: return ("trash.fill", .orange)
        case .verifying: return ("checkmark.shield.fill", .teal)
        case .extracting: return ("arrow.down.doc.fill", .indigo)
        default: return ("archivebox.fill", .blue)
        }
    }

    var body: some View {
        let (icon, tint) = appearance
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 33, height: 33)
                .background(tint.gradient, in: Circle())
            VStack(spacing: 7) {
                HStack(spacing: 10) {
                    Text(verbatim: entry.label)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .font(.system(size: 13, weight: .semibold))
                        .help(entry.source)
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        Text(entry.stage)
                        if !entry.waiting, !entry.finished, let value = entry.progress {
                            Text("\(Int((value * 100).rounded()))%").monospacedDigit()
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(entry.finished ? tint : .secondary)
                    .fixedSize()
                }
                GeometryReader { geometry in
                    let width = geometry.size.width
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(0.11))
                        if let value = entry.progress {
                            Capsule().fill(tint.gradient)
                                .frame(width: max(0, width * value))
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: value)
                        } else {
                            MovingBar(tint: tint, width: width)
                        }
                    }.clipShape(Capsule())
                }.frame(height: 5)
            }
        }
        .padding(.horizontal, 20)
        .accessibilityElement(children: .combine)
    }
}

private struct MovingBar: View {
    let tint: Color
    let width: CGFloat
    @State private var end = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Capsule().fill(tint.gradient)
            .frame(width: width * 0.32)
            .offset(x: width * (end ? 0.68 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) { end = true }
            }
    }
}
