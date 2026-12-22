import AppKit

// Render offscreen. Drive only controls owned by this test process.
@main
@MainActor
enum PasswordPanelRegression {
    static func tick() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    static func main() {
        NSApplication.shared.setActivationPolicy(.accessory)
        let sample = "测试 " + UUID().uuidString
        for i in 0..<3 {
            var replies = 0
            let prompt = PasswordQueue.Prompt(path: "/sample/" + String(repeating: "长文件名", count: 12) + ".7z",
                                              rejected: i == 2, canShare: i != 0)
            let window = PasswordPanel(prompt: prompt, anchor: nil) { password, share in
                if i == 0 { precondition(password == nil && !share) }
                else { precondition(password == sample && share == (i == 1)) }
                replies += 1
            }
            window.appearance = NSAppearance(named: i == 2 ? .darkAqua : .aqua)
            let view = window.contentView!
            window.layoutIfNeeded()
            tick()
            view.layoutSubtreeIfNeeded()
            precondition(view.bounds.height > 145 && window.canBecomeKey)
            let buttons = descendants(view).compactMap { $0 as? NSButton }
            let submit = buttons.first { $0.keyEquivalent == "\r" }!
            let reuse = buttons.first { $0.title.contains("本批") }
            precondition(!submit.isEnabled)
            if i == 0 {
                precondition(reuse == nil)
                window.cancelOperation(nil)
                window.performClose(nil)
                precondition(replies == 1)
                print("PASS single panel, no reuse option, cancel exactly once")
                continue
            }
            let input = descendants(view).compactMap { $0 as? NSSecureTextField }.first!
            window.makeFirstResponder(input)
            let editor = input.currentEditor() as! NSTextView
            editor.insertText(sample, replacementRange: NSRange(location: 0, length: 0))
            tick()
            precondition(submit.isEnabled)
            let eye = buttons.first { $0.toolTip == "显示密码" }!
            eye.performClick(nil)
            tick()
            precondition(eye.toolTip == "隐藏密码")
            precondition(descendants(view).contains { ($0 as? NSTextField)?.stringValue == sample && !($0 is NSSecureTextField) })
            eye.performClick(nil)
            tick()
            precondition(eye.toolTip == "显示密码")
            precondition(descendants(view).contains { ($0 as? NSSecureTextField)?.stringValue == sample })
            precondition(reuse?.state == .off)
            if i == 1 {
                reuse?.performClick(nil)
                tick()
                precondition(reuse?.state == .on)
            }
            submit.performClick(nil)
            tick()
            precondition(replies == 1)
            print(i == 1 ? "PASS secure input, reveal and hide, opt in and submit" :
                           "PASS dark mode retry starts blank and sharing stays off")
        }
    }
}
