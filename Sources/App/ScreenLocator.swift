import AppKit
import ApplicationServices
import CoreGraphics

@MainActor
enum ScreenLocator {
    private static let containmentTolerance: CGFloat = 2.0
    private static let edgeMargin: CGFloat = 16.0

    /// Multi-screen target detection rules:
    /// 1. If the active Finder window is completely contained inside a single screen, use that screen.
    /// 2. If the window spans across multiple screens (or isn't found), switch to the click-time mouse location screen.
    /// 3. If the mouse location is also on/near a screen edge, fall back directly to the system primary screen.
    static func targetScreenForFinder(clickPoint: CGPoint? = nil) -> NSScreen {
        let primary = systemPrimaryScreen()

        // Step 1: Check if active Finder window fits entirely inside one screen.
        if let quartzRect = finderFocusedWindowQuartzRect() ?? finderTopWindowQuartzRect(),
           let appKitRect = quartzToAppKitRect(quartzRect) {
            if let containingScreen = screenFullyContaining(appKitRect) {
                return containingScreen
            }
            // Window spans multiple screens -> fall through to mouse location rule.
        }

        // Step 2: Use click-time mouse location (falling back to current mouse location).
        let point = clickPoint ?? NSEvent.mouseLocation
        if let screen = screenContainingPointAwayFromEdge(point) {
            return screen
        }

        // Step 3: Mouse is on/near edge or ambiguous -> use system primary screen.
        return primary
    }

    private static func systemPrimaryScreen() -> NSScreen {
        // In AppKit, the screen configured as Primary Display in System Settings always has origin (0, 0).
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary
        }
        return NSScreen.main ?? NSScreen.screens.first!
    }

    private static func screenFullyContaining(_ rect: CGRect) -> NSScreen? {
        for screen in NSScreen.screens {
            let paddedFrame = screen.frame.insetBy(dx: -containmentTolerance, dy: -containmentTolerance)
            if paddedFrame.contains(rect) {
                return screen
            }
        }
        return nil
    }

    private static func screenContainingPointAwayFromEdge(_ point: CGPoint) -> NSScreen? {
        for screen in NSScreen.screens {
            guard screen.frame.contains(point) else { continue }
            let innerFrame = screen.frame.insetBy(dx: edgeMargin, dy: edgeMargin)
            if innerFrame.contains(point) {
                return screen
            } else {
                // Mouse is near the screen edge -> caller will fall back to system primary screen.
                return nil
            }
        }
        return nil
    }

    /// Queries the frontmost Finder window frame via Accessibility API if trusted.
    private static func finderFocusedWindowQuartzRect() -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        guard let finderApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(finderApp.processIdentifier)
        var focusedWindowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)

        let windowElement: AXUIElement?
        if status == .success, let ref = focusedWindowRef {
            windowElement = (ref as! AXUIElement)
        } else {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let first = windows.first {
                windowElement = first
            } else {
                windowElement = nil
            }
        }

        guard let win = windowElement else { return nil }

        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef,
              let sVal = sizeRef else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(pVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sVal as! AXValue, .cgSize, &size),
              size.width > 50, size.height > 50 else {
            return nil
        }

        return CGRect(origin: origin, size: size)
    }

    /// Fallback using CoreGraphics on-screen window list (works even without Accessibility).
    private static func finderTopWindowQuartzRect() -> CGRect? {
        let finderPIDs = Set(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
                .map { Int($0.processIdentifier) }
        )
        guard !finderPIDs.isEmpty else { return nil }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowInfoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for info in windowInfoList {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int,
                  finderPIDs.contains(pid) else {
                continue
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  rect.width > 120, rect.height > 80 else {
                continue
            }

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0.05 { continue }

            return rect
        }

        return nil
    }

    private static func quartzToAppKitRect(_ quartzRect: CGRect) -> CGRect? {
        guard let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first else {
            return nil
        }
        let primaryHeight = primaryScreen.frame.height
        return CGRect(
            x: quartzRect.origin.x,
            y: primaryHeight - quartzRect.origin.y - quartzRect.height,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }
}
