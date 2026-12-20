import AppKit
@preconcurrency import ApplicationServices
import Foundation
import JumpBarCore

/// Monitors active applications, Open/Save windows & sheets, and their screen geometry
/// via `AXObserver`, `NSWorkspace`, and coalesced fallback polling for XPC file panels.
@MainActor
final class AccessibilityMonitor {
    var onDialogChanged: ((ActiveDialogSnapshot?) -> Void)?
    var onFinderActivated: ((pid_t) -> Void)?

    private let isAppIgnored: (String) -> Bool
    private var isRunning = false
    private var isPaused = false

    private var observedPID: pid_t = 0
    private var axObserver: AXObserver?
    private var observedWindowElement: AXUIElement?
    private var observedDialogElement: AXUIElement?

    private var workspaceTokens: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var pendingRefreshWork: DispatchWorkItem?
    private var lastSnapshot: ActiveDialogSnapshot?
    private var lastDialogKnownPath: [pid_t: String] = [:]

    /// Stores the last non-JumpBar frontmost host app so our non-activating panel doesn't hide
    /// itself when temporarily taking keyboard focus.
    private var activeHostPID: pid_t = 0

    init(isAppIgnored: @escaping (String) -> Bool) {
        self.isAppIgnored = isAppIgnored
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        let nc = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? 0
                let bundleID = app?.bundleIdentifier ?? ""
                Task { @MainActor [weak self] in
                    self?.handleAppActivated(pid: pid, bundleID: bundleID)
                }
            }
        )
        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let pid = app?.processIdentifier ?? 0
                Task { @MainActor [weak self] in
                    self?.lastDialogKnownPath.removeValue(forKey: pid)
                    if self?.activeHostPID == pid {
                        self?.clearActiveDialog()
                    }
                }
            }
        )
        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleCoalescedRefresh(delay: 0.05)
                }
            }
        )

        // Lightweight fallback poll catches late XPC `openAndSavePanelService` sheet attachments
        // and frame changes that apps do not always report via AXObserver.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        if let pollTimer {
            RunLoop.main.add(pollTimer, forMode: .common)
        }

        if let front = NSWorkspace.shared.frontmostApplication {
            handleAppActivated(pid: front.processIdentifier, bundleID: front.bundleIdentifier ?? "")
        }
    }

    func stop() {
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
        pendingRefreshWork?.cancel()
        pendingRefreshWork = nil
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            nc.removeObserver(token)
        }
        workspaceTokens.removeAll()
        detachObserver()
        clearActiveDialog()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            clearActiveDialog()
        } else {
            refreshNow()
        }
    }

    /// Records a path JumpBar just navigated to for a host PID so "Pin current folder" knows it accurately.
    func recordKnownDialogPath(_ path: String, for hostPID: pid_t) {
        lastDialogKnownPath[hostPID] = PathUtilities.normalizePath(path)
        refreshNow()
    }

    /// Returns the currently tracked AX dialog element if still active.
    func currentDialogElement() -> AXUIElement? {
        observedDialogElement
    }

    /// Forces an immediate AX inspection (e.g., right after app switch or permission grant).
    func refreshNow() {
        guard isRunning, !isPaused else { return }
        guard AXIsProcessTrusted() else {
            clearActiveDialog()
            return
        }

        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            clearActiveDialog()
            return
        }

        let frontBundle = frontApp.bundleIdentifier ?? ""
        let selfPID = ProcessInfo.processInfo.processIdentifier

        // When JumpBar itself is temporarily focused (e.g. clicking into the search bar),
        // keep inspecting the previous dialog host app instead of hiding the bar.
        let targetApp: NSRunningApplication
        if frontApp.processIdentifier == selfPID || frontBundle == Bundle.main.bundleIdentifier {
            if activeHostPID > 0, let host = NSRunningApplication(processIdentifier: activeHostPID), !host.isTerminated {
                targetApp = host
            } else {
                clearActiveDialog()
                return
            }
        } else {
            targetApp = frontApp
            activeHostPID = frontApp.processIdentifier
        }

        let targetBundle = targetApp.bundleIdentifier ?? ""
        if isAppIgnored(targetBundle) {
            clearActiveDialog()
            return
        }

        if targetApp.processIdentifier != observedPID {
            attachObserver(to: targetApp.processIdentifier)
        }

        if let detected = detectActiveDialog(for: targetApp) {
            attachElementMoveResizeObserver(dialogElement: detected.element, pid: targetApp.processIdentifier)
            if detected.snapshot != lastSnapshot {
                lastSnapshot = detected.snapshot
                onDialogChanged?(detected.snapshot)
            }
        } else {
            clearActiveDialog()
        }
    }

    // MARK: - App Activation & Observer Lifecycle

    private func handleAppActivated(pid: pid_t, bundleID: String) {
        guard isRunning, !isPaused else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier

        if bundleID == "com.apple.finder" && lastSnapshot != nil && lastSnapshot?.hostBundleIdentifier != "com.apple.finder" {
            onFinderActivated?(pid)
        }

        if pid != selfPID && bundleID != Bundle.main.bundleIdentifier {
            activeHostPID = pid
            attachObserver(to: pid)
        }
        scheduleCoalescedRefresh(delay: 0.03)
    }

    private func scheduleCoalescedRefresh(delay: TimeInterval) {
        pendingRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        pendingRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func clearActiveDialog() {
        observedDialogElement = nil
        observedWindowElement = nil
        if lastSnapshot != nil {
            lastSnapshot = nil
            onDialogChanged?(nil)
        }
    }

    private func attachObserver(to pid: pid_t) {
        detachObserver()
        guard AXIsProcessTrusted(), pid > 0 else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<AccessibilityMonitor>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                monitor.scheduleCoalescedRefresh(delay: 0.015)
            }
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        let appNotifications: [String] = [
            kAXWindowCreatedNotification,
            kAXSheetCreatedNotification,
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXApplicationHiddenNotification,
            kAXApplicationDeactivatedNotification
        ]
        for notif in appNotifications {
            AXObserverAddNotification(observer, appElement, notif as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.axObserver = observer
        self.observedPID = pid
    }

    private func attachElementMoveResizeObserver(dialogElement: AXUIElement, pid: pid_t) {
        guard let observer = axObserver, pid == observedPID else { return }
        if let existing = observedDialogElement, CFEqual(existing, dialogElement) {
            return
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if let prev = observedDialogElement {
            AXObserverRemoveNotification(observer, prev, kAXMovedNotification as CFString)
            AXObserverRemoveNotification(observer, prev, kAXResizedNotification as CFString)
            AXObserverRemoveNotification(observer, prev, kAXUIElementDestroyedNotification as CFString)
        }
        AXObserverAddNotification(observer, dialogElement, kAXMovedNotification as CFString, refcon)
        AXObserverAddNotification(observer, dialogElement, kAXResizedNotification as CFString, refcon)
        AXObserverAddNotification(observer, dialogElement, kAXUIElementDestroyedNotification as CFString, refcon)

        // If the dialog is a sheet attached to a parent window, also watch the parent window's movement!
        if let parent = axAttribute(dialogElement, kAXParentAttribute) as! AXUIElement?,
           axString(parent, kAXRoleAttribute) == kAXWindowRole {
            if let prevWin = observedWindowElement, !CFEqual(prevWin, parent) {
                AXObserverRemoveNotification(observer, prevWin, kAXMovedNotification as CFString)
                AXObserverRemoveNotification(observer, prevWin, kAXResizedNotification as CFString)
            }
            AXObserverAddNotification(observer, parent, kAXMovedNotification as CFString, refcon)
            AXObserverAddNotification(observer, parent, kAXResizedNotification as CFString, refcon)
            observedWindowElement = parent
        }

        observedDialogElement = dialogElement
    }

    private func detachObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        observedPID = 0
        observedDialogElement = nil
        observedWindowElement = nil
    }

    // MARK: - AX Dialog Inspection

    private func detectActiveDialog(
        for app: NSRunningApplication
    ) -> (snapshot: ActiveDialogSnapshot, element: AXUIElement)? {
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? bundleID
        let appElement = AXUIElementCreateApplication(pid)

        var candidateWindows: [AXUIElement] = []
        if let focused = axAttribute(appElement, kAXFocusedWindowAttribute) {
            candidateWindows.append(focused as! AXUIElement)
        }
        if let mainWin = axAttribute(appElement, kAXMainWindowAttribute) {
            let mw = mainWin as! AXUIElement
            if !candidateWindows.contains(where: { CFEqual($0, mw) }) {
                candidateWindows.append(mw)
            }
        }
        if let windows = axAttribute(appElement, kAXWindowsAttribute) as? [AXUIElement] {
            for w in windows where !candidateWindows.contains(where: { CFEqual($0, w) }) {
                candidateWindows.append(w)
            }
        }

        let primaryHeight = primaryScreenHeight()

        // Fast-path: check system-wide focused UI element's enclosing sheet/window first.
        // Catches sandboxed out-of-process XPC panels (WeChat, Edge, Chrome, VS Code, TextEdit)
        // even when the host app's own kAXWindowsAttribute omits the XPC panel!
        let sysWide = AXUIElementCreateSystemWide()
        if let focusedUI = axAttribute(sysWide, kAXFocusedUIElementAttribute) {
            var focusedPid: pid_t = 0
            let fe = focusedUI as! AXUIElement
            AXUIElementGetPid(fe, &focusedPid)
            let focusedApp = NSRunningApplication(processIdentifier: focusedPid)
            let isHostOrXPC = (focusedPid == pid)
                || (focusedApp?.bundleIdentifier == DialogHeuristics.xpcOpenSaveBundleID)

            if isHostOrXPC {
                var cursor: AXUIElement? = fe
                for _ in 0..<8 {
                    guard let cur = cursor else { break }
                    let r = axString(cur, kAXRoleAttribute) ?? ""
                    if r == kAXSheetRole || r == kAXWindowRole {
                        let isXPC = (focusedApp?.bundleIdentifier == DialogHeuristics.xpcOpenSaveBundleID)
                        if let result = evaluateDialogElement(
                            cur,
                            hostPID: pid,
                            bundleID: bundleID,
                            appName: appName,
                            isSheet: r == kAXSheetRole,
                            isXPC: isXPC,
                            primaryScreenHeight: primaryHeight
                        ) {
                            return result
                        }
                    }
                    cursor = axAttribute(cur, kAXParentAttribute).map { $0 as! AXUIElement }
                }
            }
        }

        for window in candidateWindows {
            // Check attached AXSheets first (NSSavePanel / NSOpenPanel sheet modals).
            if let children = axAttribute(window, kAXChildrenAttribute) as? [AXUIElement] {
                for child in children {
                    let role = axString(child, kAXRoleAttribute) ?? ""
                    guard role == kAXSheetRole else { continue }
                    if let result = evaluateDialogElement(
                        child,
                        hostPID: pid,
                        bundleID: bundleID,
                        appName: appName,
                        isSheet: true,
                        isXPC: false,
                        primaryScreenHeight: primaryHeight
                    ) {
                        return result
                    }
                }
            }

            // Check standalone AXWindow Open/Save panels.
            if let result = evaluateDialogElement(
                window,
                hostPID: pid,
                bundleID: bundleID,
                appName: appName,
                isSheet: false,
                isXPC: false,
                primaryScreenHeight: primaryHeight
            ) {
                return result
            }
        }

        // Also inspect out-of-process sandboxed `openAndSavePanelService` panels if the host app
        // didn't expose them in its own window list.
        let xpcApps = NSRunningApplication.runningApplications(withBundleIdentifier: DialogHeuristics.xpcOpenSaveBundleID)
        for xpcApp in xpcApps {
            let xpcEl = AXUIElementCreateApplication(xpcApp.processIdentifier)
            guard let xpcWindows = axAttribute(xpcEl, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for w in xpcWindows {
                if let result = evaluateDialogElement(
                    w,
                    hostPID: pid,
                    bundleID: bundleID,
                    appName: appName,
                    isSheet: false,
                    isXPC: true,
                    primaryScreenHeight: primaryHeight
                ) {
                    return result
                }
            }
        }

        return nil
    }

    private func evaluateDialogElement(
        _ element: AXUIElement,
        hostPID: pid_t,
        bundleID: String,
        appName: String,
        isSheet: Bool,
        isXPC: Bool,
        primaryScreenHeight: CGFloat
    ) -> (snapshot: ActiveDialogSnapshot, element: AXUIElement)? {
        let role = axString(element, kAXRoleAttribute) ?? ""
        let subrole = axString(element, kAXSubroleAttribute) ?? ""
        let identifier = axString(element, kAXIdentifierAttribute) ?? ""
        let title = axString(element, kAXTitleAttribute) ?? ""
        let desc = axString(element, kAXDescriptionAttribute) ?? ""

        var childIDs = Set<String>()
        var childRoles = Set<String>()
        var childTitles = Set<String>()
        var whereTitle: String?

        collectShallowSummary(
            element,
            depth: 0,
            maxDepth: 4,
            ids: &childIDs,
            roles: &childRoles,
            titles: &childTitles,
            wherePopupTitle: &whereTitle
        )

        let candidate = AXDialogCandidate(
            role: role,
            subrole: subrole,
            identifier: identifier,
            title: title,
            description: desc,
            childIdentifiers: childIDs,
            childRoles: childRoles,
            childTitles: childTitles,
            hostBundleIdentifier: bundleID,
            isXPCFilePanelProcess: isXPC
        )

        guard let kind = DialogHeuristics.classify(candidate) else { return nil }
        guard let axRect = axFrame(of: element), axRect.width >= 200, axRect.height >= 100 else { return nil }

        let cocoaFrame = DockGeometry.axRectToCocoaRect(axRect, primaryScreenHeight: primaryScreenHeight)
        let knownPath = resolveCurrentDirectory(
            dialogElement: element,
            whereTitle: whereTitle,
            hostPID: hostPID
        )

        let snapshot = ActiveDialogSnapshot(
            hostPID: hostPID,
            hostBundleIdentifier: bundleID,
            hostAppName: appName,
            dialogKind: kind,
            isSheet: isSheet,
            cocoaFrame: cocoaFrame,
            wherePopupTitle: whereTitle,
            currentDirectoryPath: knownPath
        )
        return (snapshot, element)
    }

    private func collectShallowSummary(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        ids: inout Set<String>,
        roles: inout Set<String>,
        titles: inout Set<String>,
        wherePopupTitle: inout String?
    ) {
        guard depth < maxDepth,
              let children = axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return }

        for child in children.prefix(36) {
            let role = axString(child, kAXRoleAttribute) ?? ""
            let id = axString(child, kAXIdentifierAttribute) ?? ""
            let title = axString(child, kAXTitleAttribute) ?? ""
            if !role.isEmpty { roles.insert(role) }
            if !id.isEmpty { ids.insert(id) }
            if !title.isEmpty { titles.insert(title) }

            if id == "where popup" || (role == kAXPopUpButtonRole && title == "Where:") {
                wherePopupTitle = axString(child, kAXValueAttribute)
            }

            if depth + 1 < maxDepth && (role == kAXSplitGroupRole || role == kAXGroupRole || role == kAXScrollAreaRole) {
                collectShallowSummary(
                    child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    ids: &ids,
                    roles: &roles,
                    titles: &titles,
                    wherePopupTitle: &wherePopupTitle
                )
            }
        }
    }

    private func resolveCurrentDirectory(
        dialogElement: AXUIElement,
        whereTitle: String?,
        hostPID: pid_t
    ) -> String? {
        // 1. Check kAXDocumentAttribute / kAXURLAttribute if exposed
        if let docStr = axString(dialogElement, kAXDocumentAttribute),
           let url = URL(string: docStr), url.isFileURL {
            let p = PathUtilities.normalizePath(url.path)
            if PathUtilities.directoryExists(p) { return p }
        }
        // 2. Match against path JumpBar recently navigated this host dialog to
        if let known = lastDialogKnownPath[hostPID] {
            if let whereTitle, !whereTitle.isEmpty {
                if PathUtilities.folderName(for: known) == whereTitle {
                    return known
                }
            } else {
                return known
            }
        }
        // 3. Common well-known folders matching `Where:` popup display name
        if let whereTitle, !whereTitle.isEmpty {
            let home = NSHomeDirectory()
            if whereTitle == (home as NSString).lastPathComponent || whereTitle == "Home" {
                return home
            }
            let directHomeChild = (home as NSString).appendingPathComponent(whereTitle)
            if PathUtilities.directoryExists(directHomeChild) {
                return directHomeChild
            }
        }
        return nil
    }

    // MARK: - AX Value Helpers

    private func primaryScreenHeight() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 900.0
    }

    private func axFrame(of element: AXUIElement) -> CGRect? {
        guard
            let posVal = axAttribute(element, kAXPositionAttribute),
            let sizeVal = axAttribute(element, kAXSizeAttribute)
        else { return nil }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard
            AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
            AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        else { return nil }

        return CGRect(origin: point, size: size)
    }

    private func axAttribute(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        axAttribute(element, attribute) as? String
    }
}
