import AppKit
@preconcurrency import ApplicationServices
import Foundation
import JumpBarCore

/// Result of a zero-clipboard, zero-IME `⇧⌘G` path injection into a macOS Open/Save dialog.
enum PathInjectionResult: Sendable {
    case success(resolvedPath: String)
    case directoryUnavailable(String)
    case accessibilityNotTrusted
    case goToSheetDidNotAppear
    case failedToSetPath
    case confirmTimedOut
}

/// Bulletproof macOS Open/Save dialog path switcher.
///
/// Empirically verified on macOS 27.2.1 (and macOS 14–26):
/// 1. Validates directory availability (prevents hangs on disconnected external volumes).
/// 2. Ensures the target host application is frontmost/key without touching `NSPasteboard`.
/// 3. Posts `⇧⌘G` via `.cgSessionEventTap` so both in-process panels and XPC `openAndSavePanelService`
///    sheets open the native `GoToWindow` sheet.
/// 4. Polls boundedly (10ms intervals up to 650ms) via AX for `PathTextField` (with fallback to
///    focused `AXTextField`/`AXComboBox` inside a newly opened Go-To sheet).
/// 5. Sets the exact POSIX path via `AXUIElementSetAttributeValue(field, kAXValueAttribute, path)` —
///    never typing characters through IMEs (Rime/Pinyin/Japanese/Korean) and never modifying clipboard.
/// 6. Waits for `GoToWindow` to absorb the path preview, posts a single `Return` via `.cgSessionEventTap`,
///    and verifies `GoToWindow` dismisses cleanly.
final class PathInjector: @unchecked Sendable {
    private let workQueue = DispatchQueue(label: "com.yhzhu99.JumpBar.PathInjector", qos: .userInteractive)

    /// Navigates the active file dialog belonging to `hostPID` directly to `targetPath`.
    func inject(path rawPath: String, hostPID: pid_t) async -> PathInjectionResult {
        guard AXIsProcessTrusted() else {
            return .accessibilityNotTrusted
        }

        let normalized = PathUtilities.normalizePath(rawPath)
        guard !normalized.isEmpty else {
            return .directoryUnavailable(rawPath)
        }

        // Check volume/folder existence off main thread with non-blocking check.
        let exists = await checkDirectoryExists(normalized)
        guard exists else {
            return .directoryUnavailable(normalized)
        }

        // Ensure host app is frontmost before posting Shift+Cmd+G.
        await MainActor.run {
            if let app = NSRunningApplication(processIdentifier: hostPID) {
                app.activate(options: [.activateAllWindows])
            }
        }

        return await withCheckedContinuation { continuation in
            workQueue.async {
                let result = self.performInjectionSync(path: normalized, hostPID: hostPID)
                continuation.resume(returning: result)
            }
        }
    }

    private func checkDirectoryExists(_ path: String) async -> Bool {
        await withCheckedContinuation { continuation in
            workQueue.async {
                continuation.resume(returning: PathUtilities.directoryExists(path))
            }
        }
    }

    private func performInjectionSync(path: String, hostPID: pid_t) -> PathInjectionResult {
        // 1. Wait briefly until hostPID becomes frontmost (max 300ms).
        for _ in 0..<20 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == hostPID {
                break
            }
            Thread.sleep(forTimeInterval: 0.015)
        }

        let appElement = AXUIElementCreateApplication(hostPID)

        // If GoToWindow is somehow already open, reuse it; otherwise trigger Shift+Cmd+G.
        var goToContext = findGoToSheetAndField(appElement: appElement)
        if goToContext == nil {
            // Virtual key 5 = ANSI 'G'
            postKeyEvent(virtualKey: 5, flags: [.maskCommand, .maskShift])

            // Bounded poll at 10ms intervals up to 650ms.
            for _ in 0..<65 {
                Thread.sleep(forTimeInterval: 0.01)
                if let found = findGoToSheetAndField(appElement: appElement) {
                    goToContext = found
                    break
                }
            }
        }

        guard let context = goToContext else {
            return .goToSheetDidNotAppear
        }

        // 2. Inject exact UTF-8/Unicode/CJK POSIX path via AX attribute (zero clipboard, zero IME).
        let setErr = AXUIElementSetAttributeValue(
            context.pathField,
            kAXValueAttribute as CFString,
            path as CFTypeRef
        )
        guard setErr == .success else {
            return .failedToSetPath
        }

        // 3. Wait for GoToWindow's preview label/table to absorb the new path (~20–120ms max).
        if let goToSheet = context.goToSheet {
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.01)
                if hasGoToSheetAbsorbedPath(goToSheet) {
                    break
                }
            }
        }
        Thread.sleep(forTimeInterval: 0.035)

        // 4. Confirm with a single Return key event routed through the session tap (reaches XPC panels too).
        // Virtual key 36 = Return
        postKeyEvent(virtualKey: 36, flags: [])

        // 5. Verify GoToWindow dismisses cleanly (never send a blind second Return that could click Open/Save!).
        for _ in 0..<60 {
            Thread.sleep(forTimeInterval: 0.01)
            if findGoToSheetAndField(appElement: appElement) == nil {
                return .success(resolvedPath: path)
            }
        }

        // Fallback: if still open (e.g. older macOS AXComboBox), try explicit AXConfirm once.
        let confirmErr = AXUIElementPerformAction(context.pathField, kAXConfirmAction as CFString)
        if confirmErr == .success {
            for _ in 0..<25 {
                Thread.sleep(forTimeInterval: 0.01)
                if findGoToSheetAndField(appElement: appElement) == nil {
                    return .success(resolvedPath: path)
                }
            }
        }

        return .confirmTimedOut
    }

    // MARK: - AX Go-To Sheet Lookup

    private struct GoToContext {
        let goToSheet: AXUIElement?
        let pathField: AXUIElement
    }

    private func findGoToSheetAndField(appElement: AXUIElement) -> GoToContext? {
        // Primary search: scan host app windows for GoToWindow sheet + PathTextField.
        if let windows = axAttribute(appElement, kAXWindowsAttribute) as? [AXUIElement] {
            for window in windows {
                if let sheet = findGoToSheet(in: window, depth: 0) {
                    if let field = findPathField(in: sheet, depth: 0, insideGoToSheet: true) {
                        return GoToContext(goToSheet: sheet, pathField: field)
                    }
                }
            }
        }

        // Secondary search: check system-wide focused UI element (handles out-of-process XPC sheets).
        let sysWide = AXUIElementCreateSystemWide()
        if let focusedRef = axAttribute(sysWide, kAXFocusedUIElementAttribute) {
            let focused = focusedRef as! AXUIElement
            let role = axString(focused, kAXRoleAttribute) ?? ""
            let subrole = axString(focused, kAXSubroleAttribute) ?? ""
            let id = axString(focused, kAXIdentifierAttribute) ?? ""

            var parentSheet: AXUIElement?
            var cursor: AXUIElement? = focused
            var insideGoTo = false
            for _ in 0..<6 {
                guard let cur = cursor else { break }
                let curID = axString(cur, kAXIdentifierAttribute) ?? ""
                let curTitle = axString(cur, kAXTitleAttribute) ?? ""
                if DialogHeuristics.isGoToSheet(identifier: curID, title: curTitle) {
                    insideGoTo = true
                    parentSheet = cur
                    break
                }
                cursor = axAttribute(cur, kAXParentAttribute).map { $0 as! AXUIElement }
            }

            if DialogHeuristics.isGoToPathField(
                role: role,
                subrole: subrole,
                identifier: id,
                insideGoToSheet: insideGoTo
            ) {
                return GoToContext(goToSheet: parentSheet, pathField: focused)
            }
        }

        return nil
    }

    private func findGoToSheet(in element: AXUIElement, depth: Int) -> AXUIElement? {
        let id = axString(element, kAXIdentifierAttribute) ?? ""
        let title = axString(element, kAXTitleAttribute) ?? ""
        if DialogHeuristics.isGoToSheet(identifier: id, title: title) {
            return element
        }
        guard depth < 6, let children = axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] else {
            return nil
        }
        for child in children {
            let role = axString(child, kAXRoleAttribute) ?? ""
            if role == kAXSheetRole || role == kAXPopoverRole || role == kAXWindowRole || role == kAXGroupRole {
                if let found = findGoToSheet(in: child, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    private func findPathField(in element: AXUIElement, depth: Int, insideGoToSheet: Bool) -> AXUIElement? {
        let role = axString(element, kAXRoleAttribute) ?? ""
        let subrole = axString(element, kAXSubroleAttribute) ?? ""
        let id = axString(element, kAXIdentifierAttribute) ?? ""
        if DialogHeuristics.isGoToPathField(
            role: role,
            subrole: subrole,
            identifier: id,
            insideGoToSheet: insideGoToSheet
        ) {
            return element
        }
        guard depth < 6, let children = axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let found = findPathField(in: child, depth: depth + 1, insideGoToSheet: insideGoToSheet) {
                return found
            }
        }
        return nil
    }

    private func hasGoToSheetAbsorbedPath(_ goToSheet: AXUIElement) -> Bool {
        guard let children = axAttribute(goToSheet, kAXChildrenAttribute) as? [AXUIElement] else {
            return false
        }
        return children.contains { child in
            axString(child, kAXRoleAttribute) == kAXStaticTextRole &&
            (axString(child, kAXValueAttribute) ?? "").contains("/")
        }
    }

    private func postKeyEvent(virtualKey: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard
            let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false)
        else { return }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    private func axAttribute(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        axAttribute(element, attribute) as? String
    }
}
