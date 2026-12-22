import AppKit
import SwiftUI

/// Unlike the progress HUD, this floating window can accept keyboard input.
/// It does not run a modal event loop or block other archive operations.
@MainActor
final class PasswordPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    private var answer: PasswordQueue.Answer?

    init(prompt: PasswordQueue.Prompt, anchor: CGRect?, answer: @escaping PasswordQueue.Answer) {
        self.answer = answer
        let area = NSScreen.screens.first(where: { screen in
            guard let anchor else { return false }
            return screen.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY))
        })?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        super.init(contentRect: .zero, styleMask: [.borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        isRestorable = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        title = "输入解压密码"
        let host = NSHostingView(rootView: PasswordCard(prompt: prompt, width: min(416, area.width - 24)) {
            [weak self] password, share in self?.finish(password, share)
        })
        let size = host.fittingSize
        let x = (anchor?.midX ?? area.midX) - size.width / 2
        var y = area.midY - size.height / 2
        if let anchor {
            if anchor.minY - size.height - 12 >= area.minY { y = anchor.minY - size.height - 12 }
            else if anchor.maxY + size.height + 12 <= area.maxY { y = anchor.maxY + 12 }
        }
        let origin = CGPoint(x: min(area.maxX - size.width, max(area.minX, x)), y: y)
        setFrame(CGRect(origin: origin, size: size).integral, display: false)
        contentView = host
    }

    func showPrompt() {
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    override func cancelOperation(_ sender: Any?) { finish(nil, false) }
    override func performClose(_ sender: Any?) { finish(nil, false) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w": finish(nil, false); return true
            case "v": if let editor = firstResponder as? NSText { editor.paste(nil); return true }
            case "a": if let editor = firstResponder as? NSText { editor.selectAll(nil); return true }
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func finish(_ password: String?, _ share: Bool) {
        guard let answer else { return }
        self.answer = nil
        orderOut(nil)
        contentView = nil
        close()
        answer(password, share)
    }
}

private struct PasswordCard: View {
    let prompt: PasswordQueue.Prompt
    let width: CGFloat
    let answer: (String?, Bool) -> Void
    @State private var password = ""
    @State private var visible = false
    @State private var share = false
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var scheme

    private var valid: Bool {
        CompressionEngine.acceptsPassword(password)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.indigo.gradient, in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text("输入解压密码").font(.system(size: 15, weight: .semibold))
                    Text(verbatim: (prompt.path as NSString).lastPathComponent)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary).help(prompt.path)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Group {
                    if visible { TextField("密码", text: $password) }
                    else { SecureField("密码", text: $password) }
                }
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($focused)
                .onSubmit { submit() }
                PasswordControl(kind: .visibility, isOn: $visible)
                    .frame(width: 22, height: 20)
                    .onChange(of: visible) { _, _ in
                        DispatchQueue.main.async { focused = true }
                    }
            }
            .padding(.horizontal, 12).frame(height: 38)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(
                focused ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: 1.5))
            if !password.isEmpty && !valid {
                Text("请输入单行密码，长度不超过 4095 字节。").font(.callout).foregroundStyle(.red)
            } else if prompt.rejected {
                Text("密码不正确或压缩包已损坏，请重试或跳过。").font(.callout).foregroundStyle(.red)
            }
            if prompt.canShare {
                PasswordControl(kind: .reuse, isOn: $share)
                    .fixedSize()
            }
            HStack(spacing: 10) {
                Text("密码仅用于本次解压").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("跳过此包") { password = ""; answer(nil, false) }
                    .keyboardShortcut(.cancelAction)
                Button("解压") { submit() }
                    .keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(22)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            FrostedBackground()
            Color.white.opacity(scheme == .dark ? 0.045 : 0.28)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(.white.opacity(0.25)))
        .onAppear { focused = true }
    }

    private func submit() {
        guard valid else { return }
        let entered = password
        password = ""
        answer(entered, share)
    }
}

// Keep the AppKit checkbox strictly two-state. Only the explicit "on" state
// grants permission to share, and a fresh panel always starts unchecked.
private struct PasswordControl: NSViewRepresentable {
    enum Kind { case reuse, visibility }
    let kind: Kind
    @Binding var isOn: Bool

    @MainActor
    final class Coordinator: NSObject {
        let binding: Binding<Bool>
        init(_ binding: Binding<Bool>) { self.binding = binding }
        @objc func changed(_ button: NSButton) { binding.wrappedValue = button.state == .on }
    }

    func makeCoordinator() -> Coordinator { Coordinator($isOn) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        if kind == .reuse {
            button.setButtonType(.switch)
            button.title = "将此密码应用于本批其他压缩包"
        } else {
            button.setButtonType(.pushOnPushOff)
            button.title = ""
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.contentTintColor = .secondaryLabelColor
        }
        button.allowsMixedState = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.state = isOn ? .on : .off
        if kind == .visibility {
            let title = isOn ? "隐藏密码" : "显示密码"
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.image = NSImage(systemSymbolName: isOn ? "eye.slash" : "eye", accessibilityDescription: title)
        }
    }
}
