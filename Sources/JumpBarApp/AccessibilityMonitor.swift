import AppKit
@preconcurrency import ApplicationServices
import Foundation
import JumpBarCore

/// Monitors active applications, Open/Save windows & sheets, and their screen geometry
/// via `AXObserver` (including a dedicated observer for XPC `openAndSavePanelService` panels),
/// `NSWorkspace`, and adaptive coalesced fallback polling.
@MainActor
final class AccessibilityMonitor {
    var onDialogChanged: ((ActiveDialogSnapshot?) -> Void)?
    var onFinderActivated: ((pid_t) -> Void)?

    private let isAppIgnored: (String) -> Bool
    private var isRunning = false
    private var isPaused = false

    // Host app AXObserver
    private var observedPID: pid_t = 0
    private var axObserver: AXObserver?

    // Dedicated XPC `openAndSavePanelService` AXObserver (prevents kAXErrorInvalidUIElementObserver)
    private var observedXPCPID: pid_t = 0
    private var xpcObserver: AXObserver?

    // Tracked dialog/parent elements + which observer owns their move/resize subscriptions
    private var observedDialogElement: AXUIElement?
    private var observedDialogObserverPID: pid_t = 0
    private var observedWindowElement: AXUIElement?
    private var observedWindowObserverPID: pid_t = 0

    private var workspaceTokens: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var isFastPolling = false
    private var pendingRefreshWork: DispatchWorkItem?
    private var lastSnapshot: ActiveDialogSnapshot?
    private var lastDialogKnownPath: [pid_t: String] = [:]

    /// Stores the last non-JumpBar frontmost host app so our non-activating panel doesn't hide
    /// itself when `JumpBarPanel` temporarily takes keyboard focus.
    private var activeHostPID: pid_t = 0

    /// Short AX messaging timeout so hung/unresponsive apps never stall `@MainActor`.
    private static let axTimeoutSeconds: Float = 0.15
    private static let idlePollInterval: TimeInterval = 0.65
    private static let activeDialogPollInterval: TimeInterval = 0.20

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
                    if self?.observedXPCPID == pid {
                        self?.detachXPCObserver()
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

        reschedulePollTimer(fast: false)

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
        clearActiveDialog()
        detachHostObserver()
        detachXPCObserver()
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

    /// Forces an immediate AX inspection.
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

        // Self-window guard (P0-1): ONLY preserve `activeHostPID` when JumpBar's own `JumpBarPanel`
        // is key. If JumpBar Preferences, Onboarding, or a Preferences NSOpenPanel is focused,
        // hide the companion bar immediately.
        let targetApp: NSRunningApplication
        if frontApp.processIdentifier == selfPID || frontBundle == Bundle.main.bundleIdentifier {
            guard NSApp.keyWindow is JumpBarPanel else {
                clearActiveDialog()
                return
            }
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
            attachHostObserver(to: targetApp.processIdentifier)
        }

        if let detected = detectActiveDialog(for: targetApp) {
            attachElementMoveResizeObserver(dialogElement: detected.element, hostPID: targetApp.processIdentifier)
            reschedulePollTimer(fast: true)
            if detected.snapshot != lastSnapshot {
                lastSnapshot = detected.snapshot
                onDialogChanged?(detected.snapshot)
            }
        } else {
            clearActiveDialog()
        }
    }

    // MARK: - Polling & Observer Lifecycle

    private func reschedulePollTimer(fast: Bool) {
        guard isRunning else { return }
        if pollTimer != nil && isFastPolling == fast { return }
        pollTimer?.invalidate()
        isFastPolling = fast
        let interval = fast ? Self.activeDialogPollInterval : Self.idlePollInterval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func handleAppActivated(pid: pid_t, bundleID: String) {
        guard isRunning, !isPaused else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier

        if bundleID == "com.apple.finder" && lastSnapshot != nil && lastSnapshot?.hostBundleIdentifier != "com.apple.finder" {
            onFinderActivated?(pid)
        }

        if pid != selfPID && bundleID != Bundle.main.bundleIdentifier {
            activeHostPID = pid
            attachHostObserver(to: pid)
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
        removeTrackedElementNotifications()
        reschedulePollTimer(fast: false)
        if lastSnapshot != nil {
            lastSnapshot = nil
            onDialogChanged?(nil)
        }
    }

    private func removeTrackedElementNotifications() {
        if let prevDialog = observedDialogElement {
            if let obs = observer(for: observedDialogObserverPID) {
                AXObserverRemoveNotification(obs, prevDialog, kAXMovedNotification as CFString)
                AXObserverRemoveNotification(obs, prevDialog, kAXResizedNotification as CFString)
                AXObserverRemoveNotification(obs, prevDialog, kAXUIElementDestroyedNotification as CFString)
            }
            observedDialogElement = nil
            observedDialogObserverPID = 0
        }

        if let prevWin = observedWindowElement {
            if let obs = observer(for: observedWindowObserverPID) {
                AXObserverRemoveNotification(obs, prevWin, kAXMovedNotification as CFString)
                AXObserverRemoveNotification(obs, prevWin, kAXResizedNotification as CFString)
            }
            observedWindowElement = nil
            observedWindowObserverPID = 0
        }
    }

    private func observer(for pid: pid_t) -> AXObserver? {
        if pid == observedPID { return axObserver }
        if pid == observedXPCPID { return xpcObserver }
        return nil
    }

    private func attachHostObserver(to pid: pid_t) {
        removeTrackedElementNotifications()
        detachHostObserver()
        guard AXIsProcessTrusted(), pid > 0 else { return }

        guard let observer = createObserver(for: pid) else { return }
        let appElement = makeAppElement(pid: pid)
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

    private func ensureXPCObserver(for pid: pid_t) -> AXObserver? {
        if observedXPCPID == pid, let existing = xpcObserver {
            return existing
        }
        detachXPCObserver()
        guard AXIsProcessTrusted(), pid > 0 else { return nil }
        guard let observer = createObserver(for: pid) else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.xpcObserver = observer
        self.observedXPCPID = pid
        return observer
    }

    private func createObserver(for pid: pid_t) -> AXObserver? {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<AccessibilityMonitor>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                monitor.scheduleCoalescedRefresh(delay: 0.015)
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success else { return nil }
        return observer
    }

    private func attachElementMoveResizeObserver(dialogElement: AXUIElement, hostPID: pid_t) {
        if let existing = observedDialogElement, CFEqual(existing, dialogElement) {
            return
        }

        // Remove prior element & parent window subscriptions cleanly before subscribing new ones.
        removeTrackedElementNotifications()

        var elementPID: pid_t = 0
        AXUIElementGetPid(dialogElement, &elementPID)
        let targetPID = (elementPID > 0) ? elementPID : hostPID

        // Subscribe on the observer matching the element's actual owning PID (host OR XPC service!).
        let dialogObs: AXObserver?
        if targetPID == observedPID {
            dialogObs = axObserver
        } else {
            dialogObs = ensureXPCObserver(for: targetPID)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if let dialogObs {
            AXObserverAddNotification(dialogObs, dialogElement, kAXMovedNotification as CFString, refcon)
            AXObserverAddNotification(dialogObs, dialogElement, kAXResizedNotification as CFString, refcon)
            AXObserverAddNotification(dialogObs, dialogElement, kAXUIElementDestroyedNotification as CFString, refcon)
            observedDialogElement = dialogElement
            observedDialogObserverPID = targetPID
        }

        // If the dialog is a sheet attached to a parent window, watch the parent window's move/resize too.
        if let parent = axAttribute(dialogElement, kAXParentAttribute).map({ $0 as! AXUIElement }),
           axString(parent, kAXRoleAttribute) == kAXWindowRole {
            var parentPID: pid_t = 0
            AXUIElementGetPid(parent, &parentPID)
            let pTarget = (parentPID > 0) ? parentPID : hostPID
            let parentObs = (pTarget == observedPID) ? axObserver : ensureXPCObserver(for: pTarget)
            if let parentObs {
                AXObserverAddNotification(parentObs, parent, kAXMovedNotification as CFString, refcon)
                AXObserverAddNotification(parentObs, parent, kAXResizedNotification as CFString, refcon)
                observedWindowElement = parent
                observedWindowObserverPID = pTarget
            }
        }
    }

    private func detachHostObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        observedPID = 0
    }

    private func detachXPCObserver() {
        if let observer = xpcObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        xpcObserver = nil
        observedXPCPID = 0
    }

    // MARK: - AX Dialog Inspection (Fast-Path + Strict XPC Attribution)

    private func detectActiveDialog(
        for app: NSRunningApplication
    ) -> (snapshot: ActiveDialogSnapshot, element: AXUIElement)? {
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? bundleID
        let appElement = makeAppElement(pid: pid)
        let primaryHeight = primaryScreenHeight()

        // 1. Fast-path: check system-wide focused UI element's enclosing sheet/window first.
        // Catches sandboxed out-of-process XPC panels (WeChat, Edge, Chrome, VS Code, TextEdit)
        // with zero DOM traversal on unrelated windows.
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, Self.axTimeoutSeconds)
        if let focusedUI = axAttribute(sysWide, kAXFocusedUIElementAttribute) {
            var focusedPid: pid_t = 0
            let fe = focusedUI as! AXUIElement
            AXUIElementGetPid(fe, &focusedPid)
            let focusedApp = NSRunningApplication(processIdentifier: focusedPid)
            let isXPC = (focusedApp?.bundleIdentifier == DialogHeuristics.xpcOpenSaveBundleID)
            let isHostOrXPC = (focusedPid == pid) || isXPC

            if isHostOrXPC {
                var cursor: AXUIElement? = fe
                for _ in 0..<8 {
                    guard let cur = cursor else { break }
                    let r = axString(cur, kAXRoleAttribute) ?? ""
                    if r == kAXSheetRole || r == kAXWindowRole {
                        if let result = evaluateDialogElement(
                            cur,
                            hostPID: pid,
                            bundleID: bundleID,
                            appName: appName,
                            isSheet: r == kAXSheetRole,
                            isXPC: isXPC,
                            primaryScreenHeight: primaryHeight
                        ) {
                            if !isXPC || isXPCWindowOnScreenWithHost(xpcPID: focusedPid, axRect: axFrame(of: cur), hostPID: pid) {
                                return result
                            }
                        }
                    }
                    cursor = axAttribute(cur, kAXParentAttribute).map { $0 as! AXUIElement }
                }
            }
        }

        // 2. Inspect host app's focused/main/visible windows using lightweight sheet & identifier checks first.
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
            for w in windows.prefix(6) where !candidateWindows.contains(where: { CFEqual($0, w) }) {
                candidateWindows.append(w)
            }
        }

        for window in candidateWindows {
            if isMinimized(window) { continue }

            // Fast-path: check `AXSheets` directly instead of scanning all DOM children!
            if let sheets = axAttribute(window, "AXSheets") as? [AXUIElement], !sheets.isEmpty {
                for sheet in sheets {
                    if let result = evaluateDialogElement(
                        sheet,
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

            // Fast-path gate before deep child traversal: avoid activating heavy Chromium/Electron DOM trees
            // on ordinary browser/editor document windows!
            let winID = axString(window, kAXIdentifierAttribute) ?? ""
            let winSubrole = axString(window, kAXSubroleAttribute) ?? ""
            let looksPotentiallyDialog = (winID == "open-panel" || winID == "save-panel"
                || winID == "NSOpenPanel" || winID == "NSSavePanel"
                || winSubrole == kAXDialogSubrole || winSubrole == kAXSystemDialogSubrole
                || winSubrole == kAXSheetRole)

            if looksPotentiallyDialog {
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
            } else {
                // Lightweight check for direct AXSheet children or open/save panels whose subrole is AXStandardWindow
                // without walking deep DOM trees.
                if let topChildren = axAttribute(window, kAXChildrenAttribute) as? [AXUIElement] {
                    var hasImmediateSheet = false
                    var hasDialogTopControl = false
                    for child in topChildren.prefix(24) {
                        let r = axString(child, kAXRoleAttribute) ?? ""
                        if r == kAXSheetRole {
                            hasImmediateSheet = true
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
                        } else if !hasDialogTopControl {
                            let cid = axString(child, kAXIdentifierAttribute) ?? ""
                            if cid == "where popup" || cid == "OKButton" || cid == "CancelButton" || cid == "saveAsNameTextField" {
                                hasDialogTopControl = true
                            }
                        }
                    }
                    if !hasImmediateSheet && hasDialogTopControl {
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
                }
            }
        }

        // 3. Strict on-screen & z-order attributed XPC `openAndSavePanelService` lookup (P0-1):
        // ONLY accept an XPC window that is currently on-screen in the active Space AND positioned
        // above/with `targetApp`'s windows in CGWindowList z-order (never hijacking unrelated apps!).
        let onScreenWindows = Self.fetchOnScreenWindowOrder()
        let xpcApps = NSRunningApplication.runningApplications(withBundleIdentifier: DialogHeuristics.xpcOpenSaveBundleID)
        for xpcApp in xpcApps {
            let xpcPID = xpcApp.processIdentifier
            // Quick skip if this XPC PID has zero on-screen windows above unrelated apps
            guard Self.isXPCPIDFrontmostOrPairedWithHost(xpcPID: xpcPID, hostPID: pid, onScreenWindows: onScreenWindows) else {
                continue
            }
            let xpcEl = makeAppElement(pid: xpcPID)
            guard let xpcWindows = axAttribute(xpcEl, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for w in xpcWindows {
                if isMinimized(w) { continue }
                guard let rect = axFrame(of: w),
                      Self.isXPCFrameOnScreenWithHost(xpcPID: xpcPID, axRect: rect, hostPID: pid, onScreenWindows: onScreenWindows) else {
                    continue
                }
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

    // MARK: - On-Screen Z-Order Attribution (P0-1)

    private struct OnScreenWindowInfo {
        let ownerPID: pid_t
        let layer: Int
        let bounds: CGRect
    }

    private static func fetchOnScreenWindowOrder() -> [OnScreenWindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return []
        }
        var out: [OnScreenWindowInfo] = []
        out.reserveCapacity(list.count)
        for info in list {
            guard
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                let layer = info[kCGWindowLayer as String] as? Int,
                let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                bounds.width >= 100, bounds.height >= 80
            else { continue }
            out.append(OnScreenWindowInfo(ownerPID: ownerPID, layer: layer, bounds: bounds))
        }
        return out
    }

    private func isXPCWindowOnScreenWithHost(xpcPID: pid_t, axRect: CGRect?, hostPID: pid_t) -> Bool {
        guard let axRect else { return false }
        let onScreen = Self.fetchOnScreenWindowOrder()
        return Self.isXPCFrameOnScreenWithHost(xpcPID: xpcPID, axRect: axRect, hostPID: hostPID, onScreenWindows: onScreen)
    }

    private static func isXPCPIDFrontmostOrPairedWithHost(
        xpcPID: pid_t,
        hostPID: pid_t,
        onScreenWindows: [OnScreenWindowInfo]
    ) -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for win in onScreenWindows where win.layer == 0 {
            if win.ownerPID == selfPID { continue }
            if win.ownerPID == xpcPID { return true }
            if win.ownerPID == hostPID {
                // Host is frontmost; check whether an XPC sheet/panel is immediately adjacent
                return onScreenWindows.contains(where: { $0.ownerPID == xpcPID && ($0.layer == 0 || $0.layer == 8) })
            }
            // Another unrelated normal app window is on top -> this XPC process belongs to a background app!
            return false
        }
        return false
    }

    private static func isXPCFrameOnScreenWithHost(
        xpcPID: pid_t,
        axRect: CGRect,
        hostPID: pid_t,
        onScreenWindows: [OnScreenWindowInfo]
    ) -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier

        // Locate the matching on-screen CGWindow for this XPC panel.
        guard let xpcIndex = onScreenWindows.firstIndex(where: { win in
            win.ownerPID == xpcPID &&
            abs(win.bounds.origin.x - axRect.origin.x) <= 24 &&
            abs(win.bounds.origin.y - axRect.origin.y) <= 24 &&
            abs(win.bounds.width - axRect.width) <= 24 &&
            abs(win.bounds.height - axRect.height) <= 24
        }) else {
            return false
        }

        // Confirm no unrelated normal (layer == 0) application window sits ABOVE this XPC panel!
        for i in 0..<xpcIndex {
            let above = onScreenWindows[i]
            if above.layer != 0 { continue }
            if above.ownerPID == selfPID || above.ownerPID == xpcPID || above.ownerPID == hostPID {
                continue
            }
            return false
        }

        // Confirm that the host app itself has an on-screen window or is genuinely frontmost
        // (and that no different normal app sits strictly between this XPC panel and `hostPID`).
        for i in (xpcIndex + 1)..<onScreenWindows.count {
            let below = onScreenWindows[i]
            if below.layer != 0 { continue }
            if below.ownerPID == selfPID || below.ownerPID == xpcPID { continue }
            return below.ownerPID == hostPID
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == hostPID
    }

    // MARK: - Element Evaluation

    private func evaluateDialogElement(
        _ element: AXUIElement,
        hostPID: pid_t,
        bundleID: String,
        appName: String,
        isSheet: Bool,
        isXPC: Bool,
        primaryScreenHeight: CGFloat
    ) -> (snapshot: ActiveDialogSnapshot, element: AXUIElement)? {
        AXUIElementSetMessagingTimeout(element, Self.axTimeoutSeconds)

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
        if let docStr = axString(dialogElement, kAXDocumentAttribute),
           let url = URL(string: docStr), url.isFileURL {
            let p = PathUtilities.normalizePath(url.path)
            if PathUtilities.directoryExists(p) { return p }
        }
        if let known = lastDialogKnownPath[hostPID] {
            if let whereTitle, !whereTitle.isEmpty {
                if PathUtilities.folderName(for: known) == whereTitle {
                    return known
                }
            } else {
                return known
            }
        }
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

    private func makeAppElement(pid: pid_t) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, Self.axTimeoutSeconds)
        return el
    }

    private func isMinimized(_ element: AXUIElement) -> Bool {
        (axAttribute(element, kAXMinimizedAttribute) as? Bool) == true
    }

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
