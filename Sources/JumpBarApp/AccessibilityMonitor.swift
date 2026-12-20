import AppKit
@preconcurrency import ApplicationServices
import Foundation
import JumpBarCore

/// Immutable `Sendable` wrapper around CoreFoundation `AXUIElement` (thread-safe for AX IPC).
private final class SendableAXElement: @unchecked Sendable {
    let element: AXUIElement

    init(_ element: AXUIElement) {
        self.element = element
    }
}

/// Snapshot of `@MainActor` AppKit/screen state handed to the background AX inspection queue.
private struct AXPollRequest: Sendable {
    let generation: UInt64
    let hostPID: pid_t
    let hostBundleID: String
    let hostAppName: String
    let selfPID: pid_t
    let isJumpBarPanelKey: Bool
    let observedXPCPID: pid_t
    let primaryScreenHeight: CGFloat
    let knownDialogPath: String?
    let xpcCandidatePIDs: [pid_t]
    let trackedElement: SendableAXElement?
    let trackedSnapshot: ActiveDialogSnapshot?
    let preferLightweightTrackedCheck: Bool
}

/// Result produced off `@MainActor` by `AXDialogInspector` containing the snapshot and observer targets.
private struct AXPollResult: Sendable {
    let snapshot: ActiveDialogSnapshot
    let dialogElement: SendableAXElement
    let dialogElementPID: pid_t
    let parentWindowElement: SendableAXElement?
    let parentWindowPID: pid_t
}

/// Monitors active applications, Open/Save windows & sheets, and their screen geometry
/// via `AXObserver` (with separate observers for host app, XPC `openAndSavePanelService`, and
/// cross-PID parent windows), `NSWorkspace` (including sleep/wake recovery), and background-queue
/// coalesced inspection with consecutive-miss hysteresis.
@MainActor
final class AccessibilityMonitor {
    var onDialogChanged: ((ActiveDialogSnapshot?) -> Void)?
    var onFinderActivated: ((pid_t) -> Void)?

    private let isAppIgnored: (String) -> Bool
    private let axQueue = DispatchQueue(label: "com.yhzhu99.JumpBar.AXMonitor", qos: .userInitiated)

    private var isRunning = false
    private var isPaused = false
    private var isJumpInProgress = false

    // Host app AXObserver
    private var observedPID: pid_t = 0
    private var axObserver: AXObserver?

    // Dedicated XPC `openAndSavePanelService` AXObserver
    private var observedXPCPID: pid_t = 0
    private var xpcObserver: AXObserver?

    // Dedicated parent-window AXObserver so cross-PID parent windows never clobber `xpcObserver`
    private var observedParentPID: pid_t = 0
    private var parentWindowObserver: AXObserver?

    // Tracked dialog/parent elements + which observer PID owns their move/resize subscriptions
    private var observedDialogElement: AXUIElement?
    private var observedDialogObserverPID: pid_t = 0
    private var observedWindowElement: AXUIElement?
    private var observedWindowObserverPID: pid_t = 0

    private var workspaceTokens: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var isActiveDialogHeartbeat = false
    private var pendingRefreshWork: DispatchWorkItem?
    private var pendingRequiresFullScan = false
    private var lastSnapshot: ActiveDialogSnapshot?
    private var lastDialogKnownPath: [pid_t: String] = [:]
    private var hysteresis = DialogPresenceHysteresis(missThreshold: 2, gracePeriod: 0.40)

    /// Generation & coalescing state for asynchronous background AX polls.
    private var pollGeneration: UInt64 = 0
    private var isPollInFlight = false
    private var needsFollowUpPoll = false
    private var followUpRequiresFullScan = false

    /// Stores the last non-JumpBar frontmost host app so our non-activating panel doesn't hide
    /// itself when `JumpBarPanel` temporarily takes keyboard focus.
    private var activeHostPID: pid_t = 0

    private static let idlePollInterval: TimeInterval = 0.65
    private static let activeDialogHeartbeatInterval: TimeInterval = 0.80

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
                    self?.handleAppTerminated(pid: pid)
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
                    self?.scheduleCoalescedRefresh(delay: 0.05, requireFullScan: true)
                }
            }
        )
        workspaceTokens.append(
            nc.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemDidWake()
                }
            }
        )

        reschedulePollTimer(activeDialog: false)

        if let front = NSWorkspace.shared.frontmostApplication {
            handleAppActivated(pid: front.processIdentifier, bundleID: front.bundleIdentifier ?? "")
        }
    }

    func stop() {
        isRunning = false
        pollGeneration &+= 1
        pollTimer?.invalidate()
        pollTimer = nil
        pendingRefreshWork?.cancel()
        pendingRefreshWork = nil
        pendingRequiresFullScan = false
        isPollInFlight = false
        needsFollowUpPoll = false
        followUpRequiresFullScan = false

        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            nc.removeObserver(token)
        }
        workspaceTokens.removeAll()

        clearActiveDialog()
        detachHostObserver()
        detachXPCObserver()
        detachParentWindowObserver()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        pollGeneration &+= 1
        if paused {
            pendingRefreshWork?.cancel()
            pendingRefreshWork = nil
            pendingRequiresFullScan = false
            clearActiveDialog()
        } else {
            refreshNow(requireFullScan: true)
        }
    }

    /// Pauses AX polling completely while `PathInjector` executes `⇧⌘G` so AX probes never
    /// contend with ViewBridge or transiently hide the bar during `GoToWindow` transitions.
    func setJumpInProgress(_ inProgress: Bool) {
        guard isJumpInProgress != inProgress else { return }
        isJumpInProgress = inProgress
        pollGeneration &+= 1
        hysteresis.reset()

        if inProgress {
            pendingRefreshWork?.cancel()
            pendingRefreshWork = nil
            pendingRequiresFullScan = false
            needsFollowUpPoll = false
            followUpRequiresFullScan = false
        } else {
            scheduleCoalescedRefresh(delay: 0.08, requireFullScan: false)
        }
    }

    /// Records a path JumpBar just navigated to for a host PID so "Pin current folder" knows it accurately.
    func recordKnownDialogPath(_ path: String, for hostPID: pid_t) {
        lastDialogKnownPath[hostPID] = PathUtilities.normalizePath(path)
        scheduleCoalescedRefresh(delay: 0.05, requireFullScan: false)
    }

    /// Schedules an immediate background AX inspection without blocking `@MainActor`.
    func refreshNow(requireFullScan: Bool = true) {
        guard isRunning, !isPaused, !isJumpInProgress else { return }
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

        // Self-window guard: ONLY preserve `activeHostPID` when JumpBar's own `JumpBarPanel`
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

        let targetPID = targetApp.processIdentifier
        if targetPID != observedPID {
            attachHostObserver(to: targetPID)
        }

        // Coalesce overlapping requests while an off-main-actor AX inspection is already in flight.
        if isPollInFlight {
            needsFollowUpPoll = true
            if requireFullScan {
                followUpRequiresFullScan = true
            }
            return
        }

        let xpcPIDs = NSRunningApplication
            .runningApplications(withBundleIdentifier: DialogHeuristics.xpcOpenSaveBundleID)
            .map(\.processIdentifier)

        let trackedEl = observedDialogElement.map(SendableAXElement.init)
        let preferLightweight = (!requireFullScan && trackedEl != nil && lastSnapshot?.hostPID == targetPID)

        let request = AXPollRequest(
            generation: pollGeneration,
            hostPID: targetPID,
            hostBundleID: targetBundle,
            hostAppName: targetApp.localizedName ?? targetBundle,
            selfPID: selfPID,
            isJumpBarPanelKey: NSApp.keyWindow is JumpBarPanel,
            observedXPCPID: observedXPCPID,
            primaryScreenHeight: primaryScreenHeight(),
            knownDialogPath: lastDialogKnownPath[targetPID],
            xpcCandidatePIDs: xpcPIDs,
            trackedElement: trackedEl,
            trackedSnapshot: lastSnapshot,
            preferLightweightTrackedCheck: preferLightweight
        )

        isPollInFlight = true
        axQueue.async { [weak self] in
            let result = AXDialogInspector.inspect(request: request)
            Task { @MainActor [weak self] in
                self?.finishBackgroundPoll(request: request, result: result)
            }
        }
    }

    private func finishBackgroundPoll(request: AXPollRequest, result: AXPollResult?) {
        isPollInFlight = false

        let runFollowUp = needsFollowUpPoll
        let followUpFull = followUpRequiresFullScan
        needsFollowUpPoll = false
        followUpRequiresFullScan = false

        guard isRunning, !isPaused, !isJumpInProgress, request.generation == pollGeneration else {
            if runFollowUp && isRunning && !isPaused && !isJumpInProgress {
                refreshNow(requireFullScan: followUpFull)
            }
            return
        }

        if let detected = result {
            hysteresis.reset()
            attachElementMoveResizeObserver(
                dialogElement: detected.dialogElement.element,
                dialogElementPID: detected.dialogElementPID,
                parentWindowElement: detected.parentWindowElement?.element,
                parentWindowPID: detected.parentWindowPID
            )
            reschedulePollTimer(activeDialog: true)
            if detected.snapshot != lastSnapshot {
                lastSnapshot = detected.snapshot
                onDialogChanged?(detected.snapshot)
            }
        } else {
            if let existing = lastSnapshot {
                // App switch to a different host clears immediately; same-host misses use hysteresis
                // so a single transient 150ms AX hiccup never blinks JumpBar or wipes typed queries.
                if request.hostPID != existing.hostPID {
                    clearActiveDialog()
                } else {
                    let shouldClear = hysteresis.recordMiss(now: Date(), isJumpInProgress: isJumpInProgress)
                    if shouldClear {
                        JumpBarLog.accessibility.debug(
                            "Clearing active dialog after \(self.hysteresis.consecutiveMisses, privacy: .public) consecutive misses (hostPID=\(existing.hostPID, privacy: .public))"
                        )
                        clearActiveDialog()
                    } else {
                        JumpBarLog.accessibility.debug(
                            "Transient dialog miss #\(self.hysteresis.consecutiveMisses, privacy: .public); holding active bar and scheduling quick verify"
                        )
                        scheduleCoalescedRefresh(delay: 0.20, requireFullScan: true)
                    }
                }
            } else {
                reschedulePollTimer(activeDialog: false)
            }
        }

        if runFollowUp {
            refreshNow(requireFullScan: followUpFull)
        }
    }

    // MARK: - Polling, App Events & Sleep/Wake Recovery

    private func reschedulePollTimer(activeDialog: Bool) {
        guard isRunning else { return }
        if pollTimer != nil && isActiveDialogHeartbeat == activeDialog { return }
        pollTimer?.invalidate()
        isActiveDialogHeartbeat = activeDialog
        let interval = activeDialog ? Self.activeDialogHeartbeatInterval : Self.idlePollInterval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Active heartbeat stays lightweight (skips sysWide.kAXFocusedUIElement while tracked);
                // idle poll runs full discovery to catch new dialogs.
                self.refreshNow(requireFullScan: !self.isActiveDialogHeartbeat)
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
        scheduleCoalescedRefresh(delay: 0.03, requireFullScan: true)
    }

    private func handleAppTerminated(pid: pid_t) {
        lastDialogKnownPath.removeValue(forKey: pid)
        if activeHostPID == pid || lastSnapshot?.hostPID == pid || lastSnapshot?.dialogElementPID == pid {
            clearActiveDialog()
        }
        if observedPID == pid {
            detachHostObserver()
        }
        if observedXPCPID == pid {
            detachXPCObserver()
        }
        if observedParentPID == pid {
            detachParentWindowObserver()
        }
    }

    private func handleSystemDidWake() {
        guard isRunning else { return }
        JumpBarLog.accessibility.info("System woke from sleep; resetting AX observers")
        pollGeneration &+= 1
        hysteresis.reset()
        removeTrackedElementNotifications()
        detachHostObserver()
        detachXPCObserver()
        detachParentWindowObserver()

        if !isPaused, let front = NSWorkspace.shared.frontmostApplication {
            let pid = front.processIdentifier
            let bundleID = front.bundleIdentifier ?? ""
            if pid != ProcessInfo.processInfo.processIdentifier && bundleID != Bundle.main.bundleIdentifier {
                activeHostPID = pid
                attachHostObserver(to: pid)
            }
            scheduleCoalescedRefresh(delay: 0.25, requireFullScan: true)
        }
    }

    private func scheduleCoalescedRefresh(delay: TimeInterval, requireFullScan: Bool) {
        guard isRunning, !isPaused, !isJumpInProgress else { return }
        // Sticky-OR ensures a lightweight move/resize callback never downgrades a pending full scan.
        pendingRequiresFullScan = pendingRequiresFullScan || requireFullScan
        pendingRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let fullScan = self.pendingRequiresFullScan
                self.pendingRequiresFullScan = false
                self.pendingRefreshWork = nil
                self.refreshNow(requireFullScan: fullScan)
            }
        }
        pendingRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func clearActiveDialog() {
        hysteresis.reset()
        removeTrackedElementNotifications()
        reschedulePollTimer(activeDialog: false)
        if lastSnapshot != nil {
            lastSnapshot = nil
            onDialogChanged?(nil)
        }
    }

    // MARK: - Isolated AXObserver Management (Host, XPC, Parent)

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
        if pid == observedParentPID { return parentWindowObserver }
        return nil
    }

    private func attachHostObserver(to pid: pid_t) {
        removeTrackedElementNotifications()
        detachHostObserver()
        guard AXIsProcessTrusted(), pid > 0 else { return }

        guard let observer = createObserver(for: pid, requireFullScanOnCallback: true) else { return }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AXDialogInspector.axTimeoutSeconds)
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
        guard let observer = createObserver(for: pid, requireFullScanOnCallback: false) else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.xpcObserver = observer
        self.observedXPCPID = pid
        return observer
    }

    private func ensureParentWindowObserver(for pid: pid_t) -> AXObserver? {
        if observedParentPID == pid, let existing = parentWindowObserver {
            return existing
        }
        detachParentWindowObserver()
        guard AXIsProcessTrusted(), pid > 0 else { return nil }
        guard let observer = createObserver(for: pid, requireFullScanOnCallback: false) else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        self.parentWindowObserver = observer
        self.observedParentPID = pid
        return observer
    }

    private func createObserver(for pid: pid_t, requireFullScanOnCallback: Bool) -> AXObserver? {
        var observer: AXObserver?
        let callback: AXObserverCallback
        if requireFullScanOnCallback {
            callback = { _, _, notification, refcon in
                guard let refcon else { return }
                let notifStr = notification as String
                let isMoveOrResize = (notifStr == kAXMovedNotification || notifStr == kAXResizedNotification)
                let monitor = Unmanaged<AccessibilityMonitor>.fromOpaque(refcon).takeUnretainedValue()
                Task { @MainActor in
                    monitor.scheduleCoalescedRefresh(delay: 0.015, requireFullScan: !isMoveOrResize)
                }
            }
        } else {
            callback = { _, _, notification, refcon in
                guard let refcon else { return }
                let notifStr = notification as String
                let isDestroyed = (notifStr == kAXUIElementDestroyedNotification)
                let monitor = Unmanaged<AccessibilityMonitor>.fromOpaque(refcon).takeUnretainedValue()
                Task { @MainActor in
                    monitor.scheduleCoalescedRefresh(delay: 0.015, requireFullScan: isDestroyed)
                }
            }
        }

        let err = AXObserverCreate(pid, callback, &observer)
        if err != .success {
            JumpBarLog.accessibility.debug("AXObserverCreate failed for pid=\(pid, privacy: .public) (AXError=\(err.rawValue, privacy: .public))")
            return nil
        }
        return observer
    }

    private func attachElementMoveResizeObserver(
        dialogElement: AXUIElement,
        dialogElementPID: pid_t,
        parentWindowElement: AXUIElement?,
        parentWindowPID: pid_t
    ) {
        if let existing = observedDialogElement, CFEqual(existing, dialogElement) {
            return
        }

        removeTrackedElementNotifications()

        let dialogObs: AXObserver?
        if dialogElementPID == observedPID {
            dialogObs = axObserver
        } else {
            dialogObs = ensureXPCObserver(for: dialogElementPID)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        if let dialogObs {
            AXObserverAddNotification(dialogObs, dialogElement, kAXMovedNotification as CFString, refcon)
            AXObserverAddNotification(dialogObs, dialogElement, kAXResizedNotification as CFString, refcon)
            AXObserverAddNotification(dialogObs, dialogElement, kAXUIElementDestroyedNotification as CFString, refcon)
            observedDialogElement = dialogElement
            observedDialogObserverPID = dialogElementPID
        }

        // Subscribe to parent window move/resize using a dedicated observer slot whenever its PID
        // differs from both `observedPID` and `observedXPCPID` (never clobbering `xpcObserver`).
        if let parent = parentWindowElement, parentWindowPID > 0 {
            let parentObs: AXObserver?
            if parentWindowPID == observedPID {
                parentObs = axObserver
            } else if parentWindowPID == observedXPCPID {
                parentObs = xpcObserver
            } else {
                parentObs = ensureParentWindowObserver(for: parentWindowPID)
            }
            if let parentObs {
                AXObserverAddNotification(parentObs, parent, kAXMovedNotification as CFString, refcon)
                AXObserverAddNotification(parentObs, parent, kAXResizedNotification as CFString, refcon)
                observedWindowElement = parent
                observedWindowObserverPID = parentWindowPID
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

    private func detachParentWindowObserver() {
        if let observer = parentWindowObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        parentWindowObserver = nil
        observedParentPID = 0
    }

    private func primaryScreenHeight() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 900.0
    }
}

// MARK: - Off-MainActor Background AX Dialog Inspector

private enum AXDialogInspector {
    /// Short AX messaging timeout so hung/unresponsive apps never wedge the serial AX worker queue.
    static let axTimeoutSeconds: Float = 0.15

    static func inspect(request: AXPollRequest) -> AXPollResult? {
        // 0. Lightweight tracked-element fast path: verifies geometry & on-screen liveness of an
        // already-tracked dialog WITHOUT hammering `sysWide.kAXFocusedUIElement` (eliminating 200ms VBWAIT!).
        if request.preferLightweightTrackedCheck,
           let trackedBox = request.trackedElement,
           let prev = request.trackedSnapshot,
           let fastResult = inspectTrackedElementLightweight(
               trackedBox.element,
               previous: prev,
               request: request
           ) {
            return fastResult
        }

        // Full dialog discovery path
        return detectActiveDialog(request: request)
    }

    /// Verifies that an already-tracked dialog is still live, unminimized, and properly positioned
    /// without invoking `sysWide.kAXFocusedUIElement`. Falls back to full discovery if anything looks stale.
    private static func inspectTrackedElementLightweight(
        _ element: AXUIElement,
        previous: ActiveDialogSnapshot,
        request: AXPollRequest
    ) -> AXPollResult? {
        AXUIElementSetMessagingTimeout(element, axTimeoutSeconds)
        guard !isMinimized(element) else { return nil }

        let role = axString(element, kAXRoleAttribute) ?? ""
        guard role == kAXWindowRole || role == kAXSheetRole else { return nil }
        let id = axString(element, kAXIdentifierAttribute) ?? ""
        let title = axString(element, kAXTitleAttribute) ?? ""
        if DialogHeuristics.isGoToSheet(identifier: id, title: title) {
            return nil
        }

        guard let axRect = axFrame(of: element), axRect.width >= 200, axRect.height >= 100 else {
            return nil
        }

        let onScreenWindows = fetchOnScreenWindowOrder()
        let isXPC = (previous.dialogElementPID != previous.hostPID)
        if isXPC {
            let attributed = DialogHeuristics.isXPCWindowAttributedToHost(
                xpcPID: previous.dialogElementPID,
                axRect: axRect,
                hostPID: request.hostPID,
                selfPID: request.selfPID,
                onScreenWindows: onScreenWindows,
                isFocusedXPC: false,
                isJumpBarPanelKey: request.isJumpBarPanelKey,
                observedXPCPID: request.observedXPCPID
            )
            guard attributed else { return nil }
        } else if !previous.isSheet {
            // Catch apps that order out and reuse a cached NSOpenPanel without destroying its AXUIElement.
            let isStillOnScreen = onScreenWindows.contains { win in
                win.ownerPID == previous.dialogElementPID &&
                abs(win.bounds.origin.x - axRect.origin.x) <= 24 &&
                abs(win.bounds.origin.y - axRect.origin.y) <= 24 &&
                abs(win.bounds.width - axRect.width) <= 24 &&
                abs(win.bounds.height - axRect.height) <= 24
            }
            guard isStillOnScreen else { return nil }
        }

        let cocoaFrame = DockGeometry.axRectToCocoaRect(axRect, primaryScreenHeight: request.primaryScreenHeight)
        let rawWindowID = resolveWindowIdentity(
            element: element,
            elementPID: previous.dialogElementPID,
            axRect: axRect,
            onScreenWindows: onScreenWindows
        )
        let windowID = DialogHeuristics.stabilizeTrackedWindowIdentity(
            previousIdentity: previous.windowIdentity,
            resolvedIdentity: rawWindowID
        )

        var whereTitle = previous.wherePopupTitle
        var whereElement: AXUIElement?
        if let foundWhere = findWherePopup(in: element, depth: 0, maxDepth: 4) {
            whereElement = foundWhere
            whereTitle = axString(foundWhere, kAXValueAttribute)
        }

        let currentPath = resolveCurrentDirectory(
            dialogElement: element,
            wherePopupElement: whereElement,
            whereTitle: whereTitle,
            knownDialogPath: request.knownDialogPath
        )

        let snapshot = ActiveDialogSnapshot(
            hostPID: request.hostPID,
            dialogElementPID: previous.dialogElementPID,
            windowIdentity: windowID,
            hostBundleIdentifier: request.hostBundleID,
            hostAppName: request.hostAppName,
            dialogKind: previous.dialogKind,
            isSheet: previous.isSheet,
            cocoaFrame: cocoaFrame,
            wherePopupTitle: whereTitle,
            currentDirectoryPath: currentPath
        )

        let (parentEl, parentPID) = resolveParentWindow(of: element, fallbackPID: request.hostPID)
        return AXPollResult(
            snapshot: snapshot,
            dialogElement: SendableAXElement(element),
            dialogElementPID: previous.dialogElementPID,
            parentWindowElement: parentEl.map(SendableAXElement.init),
            parentWindowPID: parentPID
        )
    }

    private static func detectActiveDialog(request: AXPollRequest) -> AXPollResult? {
        let pid = request.hostPID
        let appElement = makeAppElement(pid: pid)
        var cachedOnScreenWindows: [OnScreenWindowSnapshot]?
        func onScreenWindows() -> [OnScreenWindowSnapshot] {
            if let existing = cachedOnScreenWindows { return existing }
            let fetched = fetchOnScreenWindowOrder()
            cachedOnScreenWindows = fetched
            return fetched
        }

        // 1. Fast-path: check system-wide focused UI element's enclosing sheet/window first.
        // Catches sandboxed out-of-process XPC panels (WeChat, Edge, Chrome, VS Code, TextEdit)
        // with zero DOM traversal on unrelated windows.
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, axTimeoutSeconds)
        if let focusedUI = axAttribute(sysWide, kAXFocusedUIElementAttribute) {
            var focusedPid: pid_t = 0
            let fe = focusedUI as! AXUIElement
            AXUIElementGetPid(fe, &focusedPid)
            let isXPC = request.xpcCandidatePIDs.contains(focusedPid)
                || (NSRunningApplication(processIdentifier: focusedPid)?.bundleIdentifier == DialogHeuristics.xpcOpenSaveBundleID)
            let isHostOrXPC = (focusedPid == pid) || isXPC

            if isHostOrXPC {
                var cursor: AXUIElement? = fe
                for _ in 0..<8 {
                    guard let cur = cursor else { break }
                    let r = axString(cur, kAXRoleAttribute) ?? ""
                    if r == kAXSheetRole || r == kAXWindowRole {
                        let windows = onScreenWindows()
                        if let result = evaluateDialogElement(
                            cur,
                            request: request,
                            isSheet: r == kAXSheetRole,
                            isXPC: isXPC,
                            onScreenWindows: windows
                        ) {
                            if !isXPC || DialogHeuristics.isXPCWindowAttributedToHost(
                                xpcPID: focusedPid,
                                axRect: axFrame(of: cur) ?? .zero,
                                hostPID: pid,
                                selfPID: request.selfPID,
                                onScreenWindows: windows,
                                isFocusedXPC: true,
                                isJumpBarPanelKey: request.isJumpBarPanelKey,
                                observedXPCPID: request.observedXPCPID
                            ) {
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

            // Fast-path: check `AXSheets` directly instead of scanning all DOM children.
            if let sheets = axAttribute(window, "AXSheets") as? [AXUIElement], !sheets.isEmpty {
                for sheet in sheets {
                    if let result = evaluateDialogElement(
                        sheet,
                        request: request,
                        isSheet: true,
                        isXPC: false,
                        onScreenWindows: onScreenWindows()
                    ) {
                        return result
                    }
                }
            }

            let winID = axString(window, kAXIdentifierAttribute) ?? ""
            let winSubrole = axString(window, kAXSubroleAttribute) ?? ""
            let looksPotentiallyDialog = (winID == "open-panel" || winID == "save-panel"
                || winID == "NSOpenPanel" || winID == "NSSavePanel"
                || winSubrole == kAXDialogSubrole || winSubrole == kAXSystemDialogSubrole
                || winSubrole == kAXSheetRole)

            if looksPotentiallyDialog {
                if let result = evaluateDialogElement(
                    window,
                    request: request,
                    isSheet: false,
                    isXPC: false,
                    onScreenWindows: onScreenWindows()
                ) {
                    return result
                }
            } else if let topChildren = axAttribute(window, kAXChildrenAttribute) as? [AXUIElement] {
                var hasImmediateSheet = false
                var hasDialogTopControl = false
                for child in topChildren.prefix(24) {
                    let r = axString(child, kAXRoleAttribute) ?? ""
                    if r == kAXSheetRole {
                        hasImmediateSheet = true
                        if let result = evaluateDialogElement(
                            child,
                            request: request,
                            isSheet: true,
                            isXPC: false,
                            onScreenWindows: onScreenWindows()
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
                        request: request,
                        isSheet: false,
                        isXPC: false,
                        onScreenWindows: onScreenWindows()
                    ) {
                        return result
                    }
                }
            }
        }

        // 3. Strict on-screen & z-order attributed XPC `openAndSavePanelService` lookup.
        let windows = onScreenWindows()
        for xpcPID in request.xpcCandidatePIDs {
            guard DialogHeuristics.hasUnoccludedOnScreenXPCWindow(
                xpcPID: xpcPID,
                selfPID: request.selfPID,
                onScreenWindows: windows
            ) else {
                continue
            }
            let xpcEl = makeAppElement(pid: xpcPID)
            guard let xpcWindows = axAttribute(xpcEl, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for w in xpcWindows {
                if isMinimized(w) { continue }
                guard let rect = axFrame(of: w),
                      DialogHeuristics.isXPCWindowAttributedToHost(
                          xpcPID: xpcPID,
                          axRect: rect,
                          hostPID: pid,
                          selfPID: request.selfPID,
                          onScreenWindows: windows,
                          isFocusedXPC: false,
                          isJumpBarPanelKey: request.isJumpBarPanelKey,
                          observedXPCPID: request.observedXPCPID
                      ) else {
                    continue
                }
                if let result = evaluateDialogElement(
                    w,
                    request: request,
                    isSheet: false,
                    isXPC: true,
                    onScreenWindows: windows
                ) {
                    return result
                }
            }
        }

        return nil
    }

    // MARK: - Element Evaluation & Safe Directory Resolution

    private static func evaluateDialogElement(
        _ element: AXUIElement,
        request: AXPollRequest,
        isSheet: Bool,
        isXPC: Bool,
        onScreenWindows: [OnScreenWindowSnapshot]
    ) -> AXPollResult? {
        AXUIElementSetMessagingTimeout(element, axTimeoutSeconds)

        let role = axString(element, kAXRoleAttribute) ?? ""
        let subrole = axString(element, kAXSubroleAttribute) ?? ""
        let identifier = axString(element, kAXIdentifierAttribute) ?? ""
        let title = axString(element, kAXTitleAttribute) ?? ""
        let desc = axString(element, kAXDescriptionAttribute) ?? ""

        var childIDs = Set<String>()
        var childRoles = Set<String>()
        var childTitles = Set<String>()
        var whereTitle: String?
        var whereElement: AXUIElement?
        var okButtonTitle = ""

        if let defaultBtnRef = axAttribute(element, kAXDefaultButtonAttribute) {
            let defaultBtn = defaultBtnRef as! AXUIElement
            if let title = axString(defaultBtn, kAXTitleAttribute), !title.isEmpty {
                okButtonTitle = title
            }
        }

        collectShallowSummary(
            element,
            depth: 0,
            maxDepth: 4,
            ids: &childIDs,
            roles: &childRoles,
            titles: &childTitles,
            wherePopupTitle: &whereTitle,
            wherePopupElement: &whereElement,
            okButtonTitle: &okButtonTitle
        )

        let candidate = AXDialogCandidate(
            role: role,
            subrole: subrole,
            identifier: identifier,
            title: title,
            description: desc,
            okButtonTitle: okButtonTitle,
            childIdentifiers: childIDs,
            childRoles: childRoles,
            childTitles: childTitles,
            hostBundleIdentifier: request.hostBundleID,
            isXPCFilePanelProcess: isXPC
        )

        guard let kind = DialogHeuristics.classify(candidate) else { return nil }
        guard let axRect = axFrame(of: element), axRect.width >= 200, axRect.height >= 100 else { return nil }

        var rawElementPID: pid_t = 0
        AXUIElementGetPid(element, &rawElementPID)
        let dialogElementPID = (rawElementPID > 0) ? rawElementPID : request.hostPID

        let rawWindowID = resolveWindowIdentity(
            element: element,
            elementPID: dialogElementPID,
            axRect: axRect,
            onScreenWindows: onScreenWindows
        )
        let windowIdentity: String
        if let tracked = request.trackedElement,
           let prevSnap = request.trackedSnapshot,
           CFEqual(tracked.element, element) {
            windowIdentity = DialogHeuristics.stabilizeTrackedWindowIdentity(
                previousIdentity: prevSnap.windowIdentity,
                resolvedIdentity: rawWindowID
            )
        } else {
            windowIdentity = rawWindowID
        }

        let cocoaFrame = DockGeometry.axRectToCocoaRect(axRect, primaryScreenHeight: request.primaryScreenHeight)
        let knownPath = resolveCurrentDirectory(
            dialogElement: element,
            wherePopupElement: whereElement,
            whereTitle: whereTitle,
            knownDialogPath: request.knownDialogPath
        )

        let snapshot = ActiveDialogSnapshot(
            hostPID: request.hostPID,
            dialogElementPID: dialogElementPID,
            windowIdentity: windowIdentity,
            hostBundleIdentifier: request.hostBundleID,
            hostAppName: request.hostAppName,
            dialogKind: kind,
            isSheet: isSheet,
            cocoaFrame: cocoaFrame,
            wherePopupTitle: whereTitle,
            currentDirectoryPath: knownPath
        )

        let (parentEl, parentPID) = resolveParentWindow(of: element, fallbackPID: request.hostPID)
        return AXPollResult(
            snapshot: snapshot,
            dialogElement: SendableAXElement(element),
            dialogElementPID: dialogElementPID,
            parentWindowElement: parentEl.map(SendableAXElement.init),
            parentWindowPID: parentPID
        )
    }

    private static func resolveParentWindow(
        of dialogElement: AXUIElement,
        fallbackPID: pid_t
    ) -> (AXUIElement?, pid_t) {
        guard let parentRef = axAttribute(dialogElement, kAXParentAttribute) else {
            return (nil, 0)
        }
        let parent = parentRef as! AXUIElement
        guard axString(parent, kAXRoleAttribute) == kAXWindowRole else {
            return (nil, 0)
        }
        var pid: pid_t = 0
        AXUIElementGetPid(parent, &pid)
        return (parent, pid > 0 ? pid : fallbackPID)
    }

    private static func resolveWindowIdentity(
        element: AXUIElement,
        elementPID: pid_t,
        axRect: CGRect,
        onScreenWindows: [OnScreenWindowSnapshot]
    ) -> String {
        if let matched = onScreenWindows.first(where: { win in
            win.ownerPID == elementPID &&
            win.windowNumber > 0 &&
            abs(win.bounds.origin.x - axRect.origin.x) <= 24 &&
            abs(win.bounds.origin.y - axRect.origin.y) <= 24 &&
            abs(win.bounds.width - axRect.width) <= 24 &&
            abs(win.bounds.height - axRect.height) <= 24
        }) {
            return "pid:\(elementPID):win:\(matched.windowNumber)"
        }
        return "pid:\(elementPID):ax:\(CFHash(element))"
    }

    private static func fetchOnScreenWindowOrder() -> [OnScreenWindowSnapshot] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return []
        }
        var out: [OnScreenWindowSnapshot] = []
        out.reserveCapacity(list.count)
        for info in list {
            guard
                let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                let layer = info[kCGWindowLayer as String] as? Int,
                let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                bounds.width >= 100, bounds.height >= 80
            else { continue }
            let winNum = (info[kCGWindowNumber as String] as? Int) ?? 0
            out.append(OnScreenWindowSnapshot(ownerPID: ownerPID, layer: layer, bounds: bounds, windowNumber: winNum))
        }
        return out
    }

    private static func findWherePopup(in element: AXUIElement, depth: Int, maxDepth: Int) -> AXUIElement? {
        guard depth < maxDepth,
              let children = axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] else {
            return nil
        }
        for child in children.prefix(36) {
            let role = axString(child, kAXRoleAttribute) ?? ""
            let id = axString(child, kAXIdentifierAttribute) ?? ""
            let title = axString(child, kAXTitleAttribute) ?? ""
            if id == "where popup" || (role == kAXPopUpButtonRole && title == "Where:") {
                return child
            }
            if depth + 1 < maxDepth && (role == kAXSplitGroupRole || role == kAXGroupRole || role == kAXScrollAreaRole) {
                if let found = findWherePopup(in: child, depth: depth + 1, maxDepth: maxDepth) {
                    return found
                }
            }
        }
        return nil
    }

    private static func collectShallowSummary(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        ids: inout Set<String>,
        roles: inout Set<String>,
        titles: inout Set<String>,
        wherePopupTitle: inout String?,
        wherePopupElement: inout AXUIElement?,
        okButtonTitle: inout String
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
                wherePopupElement = child
            }
            if id == "OKButton", !title.isEmpty {
                okButtonTitle = title
            }

            if depth + 1 < maxDepth && (role == kAXSplitGroupRole || role == kAXGroupRole || role == kAXScrollAreaRole) {
                collectShallowSummary(
                    child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    ids: &ids,
                    roles: &roles,
                    titles: &titles,
                    wherePopupTitle: &wherePopupTitle,
                    wherePopupElement: &wherePopupElement,
                    okButtonTitle: &okButtonTitle
                )
            }
        }
    }

    /// Resolves the dialog's current directory ONLY from corroborated sources (AX document/URL
    /// attributes, JumpBar's recorded navigation path matching `whereTitle`, or an explicit POSIX path)
    /// — never blindly guessing `~/<whereTitle>` (which misattributes nested folders named Desktop/Documents).
    private static func resolveCurrentDirectory(
        dialogElement: AXUIElement,
        wherePopupElement: AXUIElement?,
        whereTitle: String?,
        knownDialogPath: String?
    ) -> String? {
        if let docURL = extractFileURL(from: dialogElement, attribute: kAXDocumentAttribute)
            ?? extractFileURL(from: dialogElement, attribute: kAXURLAttribute)
            ?? (wherePopupElement.flatMap { extractFileURL(from: $0, attribute: kAXURLAttribute) }) {
            let normalized = PathUtilities.normalizePath(docURL.path)
            if !normalized.isEmpty && !PathUtilities.probePath(normalized, requireDirectory: true).isConfirmedMissing {
                return normalized
            }
        }

        if let known = knownDialogPath, !known.isEmpty {
            if let whereTitle, !whereTitle.isEmpty {
                if PathUtilities.folderName(for: known) == whereTitle {
                    return known
                }
            } else {
                return known
            }
        }

        if let whereTitle, PathUtilities.isDirectPathQuery(whereTitle) {
            let normalized = PathUtilities.normalizePath(whereTitle)
            if !normalized.isEmpty && !PathUtilities.probePath(normalized, requireDirectory: true).isConfirmedMissing {
                return normalized
            }
        }

        return nil
    }

    private static func extractFileURL(from element: AXUIElement, attribute: String) -> URL? {
        guard let raw = axAttribute(element, attribute) else { return nil }
        if let url = raw as? URL, url.isFileURL {
            return url
        }
        if let str = raw as? String, let url = URL(string: str), url.isFileURL {
            return url
        }
        return nil
    }

    // MARK: - AX Value Helpers

    private static func makeAppElement(pid: pid_t) -> AXUIElement {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        return el
    }

    private static func isMinimized(_ element: AXUIElement) -> Bool {
        (axAttribute(element, kAXMinimizedAttribute) as? Bool) == true
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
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

    private static func axAttribute(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        axAttribute(element, attribute) as? String
    }
}
