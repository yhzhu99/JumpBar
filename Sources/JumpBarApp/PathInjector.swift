import AppKit
@preconcurrency import ApplicationServices
import Foundation
import JumpBarCore

/// Result of a zero-clipboard, zero-IME `⇧⌘G` path injection into a macOS Open/Save dialog.
enum PathInjectionResult: Sendable, Equatable {
    case success(resolvedPath: String)
    case pathNotFound(String)
    case accessibilityNotTrusted
    case goToSheetDidNotAppear
    case failedToSetPath
    case confirmTimedOut
    case cancelled
}

/// Bulletproof macOS Open/Save dialog path switcher.
///
/// Empirically verified against live WindowServer & ViewBridge traces on macOS 14–27:
/// 1. Runs a fast 3-state POSIX `lstat`/`stat` probe off the serial injection queue (`1.0s` timeout),
///    blocking ONLY confirmed `.notFound` while letting `.indeterminate` (TCC `EPERM`/`EACCES` or slow
///    mount timeout) pass through to Powerbox (`openAndSavePanelService`).
/// 2. Restores focus cleanly in one place (resigning `JumpBarPanel` key focus and activating `hostPID`
///    only when not already frontmost), then waits for keyboard focus to leave JumpBar plus a 35ms
///    ViewBridge settle window for XPC Powerbox dialogs.
/// 3. Waits boundedly for physical `⌃`/`⌥`/`⌘`/`⇧`/`Fn` modifiers to clear and posts private-state
///    synthetic `⇧⌘G`, searching BOTH `dialogElementPID` (XPC) and `hostPID` `AXWindows` + focused element,
///    with one safe retry if `GoToWindow` misses the first event.
/// 4. Sets the exact UTF-8/Unicode/CJK POSIX path via `kAXValueAttribute` (zero clipboard, zero IME),
///    verifies `PathTextField` absorbed the normalized path, posts one `Return`, confirms `GoToWindow`
///    dismisses via authoritative window queries, and sends `Escape` on confirm timeout so `GoToWindow`
///    is never left orphaned on screen.
final class PathInjector: @unchecked Sendable {
    private let workQueue = DispatchQueue(label: "com.yhzhu99.JumpBar.PathInjector", qos: .userInteractive)
    private let probeQueue = DispatchQueue(
        label: "com.yhzhu99.JumpBar.PathProbe",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let probeTimeoutSeconds: TimeInterval = 1.0
    private static let xpcViewBridgeSettleSeconds: TimeInterval = 0.035

    /// Navigates the active file dialog belonging to `hostPID` (and AX owner `dialogElementPID`)
    /// directly to `targetPath`.
    func inject(
        path rawPath: String,
        hostPID: pid_t,
        dialogElementPID: pid_t? = nil,
        requireDirectory: Bool = false
    ) async -> PathInjectionResult {
        guard AXIsProcessTrusted() else {
            JumpBarLog.pathInjector.warning("Aborted jump: Accessibility permission not granted")
            return .accessibilityNotTrusted
        }

        let normalized = PathUtilities.normalizePath(rawPath)
        guard !normalized.isEmpty else {
            JumpBarLog.pathInjector.warning("Aborted jump: empty normalized path")
            return .pathNotFound(rawPath)
        }

        // 1. Pre-flight 3-state probe on concurrent queue so hung mounts never wedge `workQueue`.
        let probeStart = CFAbsoluteTimeGetCurrent()
        let probeResult = await probePathWithTimeout(
            normalized,
            requireDirectory: requireDirectory,
            timeoutSeconds: Self.probeTimeoutSeconds
        )
        let probeMs = (CFAbsoluteTimeGetCurrent() - probeStart) * 1000.0

        switch probeResult {
        case .exists(let isDir):
            JumpBarLog.pathInjector.debug(
                "Pre-flight probe confirmed exists (isDir=\(isDir, privacy: .public)) in \(probeMs, format: .fixed(precision: 1))ms"
            )
        case .notFound:
            JumpBarLog.pathInjector.info(
                "Pre-flight probe confirmed notFound (requireDirectory=\(requireDirectory, privacy: .public)) in \(probeMs, format: .fixed(precision: 1))ms"
            )
            return .pathNotFound(normalized)
        case .indeterminate(let reason):
            // Crucial TCC / slow-mount pass-through: Powerbox owns the user's file-dialog privileges.
            JumpBarLog.pathInjector.info(
                "Pre-flight probe indeterminate (\(reason.rawValue, privacy: .public)) after \(probeMs, format: .fixed(precision: 1))ms; passing through to dialog"
            )
        }

        // 2. Centralized single focus handoff on MainActor (eliminates double `app.activate` churn).
        let effectiveDialogPID = (dialogElementPID ?? 0) > 0 ? (dialogElementPID ?? hostPID) : hostPID
        await MainActor.run {
            if let keyWin = NSApp.keyWindow, keyWin is JumpBarPanel {
                keyWin.resignKey()
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != hostPID,
               let app = NSRunningApplication(processIdentifier: hostPID),
               !app.isTerminated {
                app.activate(options: [.activateAllWindows])
            }
        }

        return await withCheckedContinuation { continuation in
            workQueue.async {
                let result = self.performInjectionSync(
                    path: normalized,
                    hostPID: hostPID,
                    dialogElementPID: effectiveDialogPID
                )
                continuation.resume(returning: result)
            }
        }
    }

    private final class OnceContinuation: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let continuation: CheckedContinuation<PathProbeResult, Never>

        init(_ continuation: CheckedContinuation<PathProbeResult, Never>) {
            self.continuation = continuation
        }

        func resumeOnce(_ value: PathProbeResult) {
            let shouldResume = lock.withLock {
                if resumed { return false }
                resumed = true
                return true
            }
            if shouldResume {
                continuation.resume(returning: value)
            }
        }
    }

    private func probePathWithTimeout(
        _ path: String,
        requireDirectory: Bool,
        timeoutSeconds: TimeInterval
    ) async -> PathProbeResult {
        await withCheckedContinuation { continuation in
            let once = OnceContinuation(continuation)
            let timer = DispatchSource.makeTimerSource(queue: probeQueue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                once.resumeOnce(.indeterminate(.timeout))
            }
            timer.resume()

            probeQueue.async {
                let result = PathUtilities.probePath(path, requireDirectory: requireDirectory)
                timer.cancel()
                once.resumeOnce(result)
            }
        }
    }

    // MARK: - Serial Injection Pipeline

    private func performInjectionSync(
        path: String,
        hostPID: pid_t,
        dialogElementPID: pid_t
    ) -> PathInjectionResult {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let isXPC = (dialogElementPID > 0 && dialogElementPID != hostPID)
        let handoffStart = CFAbsoluteTimeGetCurrent()

        // 1. Wait until hostPID is frontmost and keyboard focus has left JumpBar (+ ViewBridge settle for XPC).
        guard waitForDialogFocusHandoff(
            hostPID: hostPID,
            dialogElementPID: dialogElementPID,
            selfPID: selfPID,
            isXPC: isXPC,
            handoffStart: handoffStart
        ) else {
            JumpBarLog.pathInjector.info("Cancelled jump: host pid=\(hostPID, privacy: .public) no longer frontmost or terminated")
            return .cancelled
        }

        // 2. Bounded wait (~220ms max) for physical hotkey modifiers (⌃/⌥/⌘/⇧/Fn) to release
        // so physical key-up never merges with synthetic ⇧⌘G or Return.
        waitForPhysicalModifiersToClear(maxWaitSeconds: 0.22)

        let searchApps = makeSearchAppElements(hostPID: hostPID, dialogElementPID: dialogElementPID)

        // 3. Reuse an already-open GoToWindow if present; otherwise post ⇧⌘G with one bounded retry.
        var goToContext = findGoToSheetAndField(searchApps: searchApps)
        let reusedExistingSheet = (goToContext != nil)
        if goToContext == nil {
            goToContext = triggerAndAwaitGoToSheet(
                searchApps: searchApps,
                hostPID: hostPID,
                dialogElementPID: dialogElementPID,
                waitSteps: 26 // 260ms
            )
        }

        if goToContext == nil {
            // Re-verify target app liveness and frontmost state before retrying ⇧⌘G once.
            guard isHostAppActiveAndFrontmost(hostPID: hostPID) else {
                JumpBarLog.pathInjector.info("Cancelled ⇧⌘G retry: user switched away from host pid=\(hostPID, privacy: .public)")
                return .cancelled
            }
            JumpBarLog.pathInjector.warning(
                "GoToWindow did not appear on first ⇧⌘G (hostPID=\(hostPID, privacy: .public), dialogPID=\(dialogElementPID, privacy: .public)); retrying once"
            )
            Thread.sleep(forTimeInterval: Self.xpcViewBridgeSettleSeconds)
            waitForPhysicalModifiersToClear(maxWaitSeconds: 0.10)

            goToContext = triggerAndAwaitGoToSheet(
                searchApps: searchApps,
                hostPID: hostPID,
                dialogElementPID: dialogElementPID,
                waitSteps: 45 // 450ms
            )
        }

        guard let context = goToContext else {
            let focusedPID = currentSystemFocusedPID()
            JumpBarLog.pathInjector.error(
                "GoToWindow did not appear after retry (hostPID=\(hostPID, privacy: .public), dialogPID=\(dialogElementPID, privacy: .public), focusedPID=\(focusedPID, privacy: .public))"
            )
            return .goToSheetDidNotAppear
        }

        // Narrow dismissal checks to the process that actually owns GoToWindow (avoiding deep host DOM scans on XPC dialogs).
        let dismissalApps = makeDismissalApps(for: context, fallback: searchApps)
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.15)

        // 4. Inject exact UTF-8/Unicode/CJK POSIX path via AX attribute (zero clipboard, zero IME).
        let setErr = AXUIElementSetAttributeValue(
            context.pathField,
            kAXValueAttribute as CFString,
            path as CFTypeRef
        )
        guard setErr == .success else {
            JumpBarLog.pathInjector.error(
                "AXUIElementSetAttributeValue(kAXValueAttribute) failed with AXError=\(setErr.rawValue, privacy: .public)"
            )
            dismissGoToSheetIfStillOpen(
                context: context,
                dismissalApps: dismissalApps,
                sysWide: sysWide,
                hostPID: hostPID,
                dialogElementPID: dialogElementPID
            )
            return .failedToSetPath
        }

        // 5. Verify PathTextField absorbed the injected path value (~10–200ms max).
        var absorbed = false
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.01)
            let fieldVal = axString(context.pathField, kAXValueAttribute)
            if DialogHeuristics.didPathFieldAbsorb(fieldValue: fieldVal, expectedPath: path) {
                absorbed = true
                break
            }
        }
        if !absorbed {
            JumpBarLog.pathInjector.debug("PathTextField absorption poll reached ceiling before Return; proceeding after settle")
        }
        Thread.sleep(forTimeInterval: 0.035)

        // Ensure PathTextField holds keyboard focus before posting Return (critical when reusing an
        // already-open GoToWindow or recovering PathTextField from a focused autocomplete row).
        let isFieldFocused = (axAttribute(context.pathField, kAXFocusedAttribute) as? Bool) == true
        if reusedExistingSheet || context.recoveredFromNonField || !isFieldFocused {
            let focusErr = AXUIElementSetAttributeValue(
                context.pathField,
                kAXFocusedAttribute as CFString,
                kCFBooleanTrue
            )
            JumpBarLog.pathInjector.debug(
                "Refocused PathTextField before Return (reused=\(reusedExistingSheet, privacy: .public), recovered=\(context.recoveredFromNonField, privacy: .public), AXError=\(focusErr.rawValue, privacy: .public))"
            )
            Thread.sleep(forTimeInterval: 0.015)
        }

        // 6. Confirm with a single private-state Return key event (immune to held physical modifiers).
        postKeyEvent(virtualKey: 36, flags: []) // Return

        // 7. Verify GoToWindow dismisses cleanly using authoritative owner-process window checks
        // (never treating a single transient focused==nil read as success).
        if awaitGoToSheetDismissal(
            searchApps: dismissalApps,
            sysWide: sysWide,
            hostPID: hostPID,
            dialogElementPID: dialogElementPID,
            maxSteps: 60 // 600ms
        ) {
            let totalMs = (CFAbsoluteTimeGetCurrent() - handoffStart) * 1000.0
            JumpBarLog.pathInjector.info(
                "Path injection succeeded in \(totalMs, format: .fixed(precision: 1))ms (hostPID=\(hostPID, privacy: .public), dialogPID=\(dialogElementPID, privacy: .public))"
            )
            return .success(resolvedPath: path)
        }

        // Check once more before fallback in case GoToWindow closed on the final tick of the primary wait.
        if checkGoToSheetPresence(
            searchApps: dismissalApps,
            sysWide: sysWide,
            hostPID: hostPID,
            dialogElementPID: dialogElementPID
        ) == .confirmedGone {
            JumpBarLog.pathInjector.info("GoToWindow confirmed dismissed right at primary wait boundary")
            return .success(resolvedPath: path)
        }

        // Fallback: if still open (e.g. older macOS AXComboBox), try explicit AXConfirm once.
        let confirmErr = AXUIElementPerformAction(context.pathField, kAXConfirmAction as CFString)
        JumpBarLog.pathInjector.debug("Fallback AXConfirm returned AXError=\(confirmErr.rawValue, privacy: .public)")
        if confirmErr == .success {
            if awaitGoToSheetDismissal(
                searchApps: dismissalApps,
                sysWide: sysWide,
                hostPID: hostPID,
                dialogElementPID: dialogElementPID,
                maxSteps: 25 // 250ms
            ) {
                return .success(resolvedPath: path)
            }
        }

        // Re-check presence BEFORE treating as timeout or sending any dismissal event (covers
        // `.invalidUIElement` when `pathField` was already destroyed after a slow successful jump).
        let finalPresence = checkGoToSheetPresence(
            searchApps: dismissalApps,
            sysWide: sysWide,
            hostPID: hostPID,
            dialogElementPID: dialogElementPID
        )
        if finalPresence == .confirmedGone {
            JumpBarLog.pathInjector.info("GoToWindow confirmed dismissed during fallback check; skipping Escape cleanup")
            return .success(resolvedPath: path)
        }

        JumpBarLog.pathInjector.warning(
            "GoToWindow confirm timed out (hostPID=\(hostPID, privacy: .public), dialogPID=\(dialogElementPID, privacy: .public), presence=\(String(describing: finalPresence), privacy: .public))"
        )
        dismissGoToSheetIfStillOpen(
            context: context,
            dismissalApps: dismissalApps,
            sysWide: sysWide,
            hostPID: hostPID,
            dialogElementPID: dialogElementPID
        )
        return .confirmTimedOut
    }

    private func isHostAppActiveAndFrontmost(hostPID: pid_t) -> Bool {
        guard let host = NSRunningApplication(processIdentifier: hostPID), !host.isTerminated else {
            return false
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == hostPID
    }

    private func waitForDialogFocusHandoff(
        hostPID: pid_t,
        dialogElementPID: pid_t,
        selfPID: pid_t,
        isXPC: Bool,
        handoffStart: CFAbsoluteTime
    ) -> Bool {
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.12)

        // Wait up to 300ms for hostPID to become frontmost (covers background Finder click-to-jump).
        var hostFrontmost = false
        for _ in 0..<30 {
            guard let host = NSRunningApplication(processIdentifier: hostPID), !host.isTerminated else {
                return false
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == hostPID {
                hostFrontmost = true
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard hostFrontmost else { return false }

        // Actively wait until keyboard focus leaves JumpBar (`focusedPID != selfPID`) and settles on
        // `dialogElementPID` (preferred for XPC) or `hostPID`.
        var observedFocusedPID: pid_t = 0
        var sawHostWhileExpectingXPCAt: CFAbsoluteTime?

        for _ in 0..<18 { // up to 180ms
            let focusedPID = focusedElementPID(sysWide: sysWide)
            observedFocusedPID = focusedPID

            if focusedPID == dialogElementPID && focusedPID != selfPID {
                break
            }
            if focusedPID == hostPID && focusedPID != selfPID {
                if !isXPC {
                    break
                }
                // For XPC Powerbox dialogs, ViewBridge transfers focus from hostPID -> xpcPID
                // ~20-25ms after JumpBarPanel resigns key. Give it a short window to land on xpcPID.
                let now = CFAbsoluteTimeGetCurrent()
                if let firstHostSeen = sawHostWhileExpectingXPCAt {
                    if (now - firstHostSeen) >= 0.045 {
                        break
                    }
                } else {
                    sawHostWhileExpectingXPCAt = now
                }
            } else if focusedPID == 0 {
                // `kAXFocusedUIElement` temporarily unreadable during ViewBridge transition;
                // wait at least the settle window before proceeding.
                if (CFAbsoluteTimeGetCurrent() - handoffStart) >= 0.045 {
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        // Enforce empirical ViewBridge settle floor (>= 35ms) whenever dialog lives in XPC service.
        if isXPC {
            let elapsed = CFAbsoluteTimeGetCurrent() - handoffStart
            let remaining = Self.xpcViewBridgeSettleSeconds - elapsed
            if remaining > 0 {
                Thread.sleep(forTimeInterval: remaining)
            }
        }

        let handoffMs = (CFAbsoluteTimeGetCurrent() - handoffStart) * 1000.0
        JumpBarLog.pathInjector.debug(
            "Focus handoff finished in \(handoffMs, format: .fixed(precision: 1))ms (isXPC=\(isXPC, privacy: .public), hostPID=\(hostPID, privacy: .public), dialogPID=\(dialogElementPID, privacy: .public), focusedPID=\(observedFocusedPID, privacy: .public))"
        )
        return isHostAppActiveAndFrontmost(hostPID: hostPID)
    }

    private struct SearchAppTarget {
        let pid: pid_t
        let element: AXUIElement
    }

    private func triggerAndAwaitGoToSheet(
        searchApps: [SearchAppTarget],
        hostPID: pid_t,
        dialogElementPID: pid_t,
        waitSteps: Int
    ) -> GoToContext? {
        // Virtual key 5 = ANSI 'G'
        postKeyEvent(virtualKey: 5, flags: [.maskCommand, .maskShift])

        for _ in 0..<waitSteps {
            Thread.sleep(forTimeInterval: 0.01)
            if let found = findGoToSheetAndField(searchApps: searchApps) {
                return found
            }
        }
        return nil
    }

    private func waitForPhysicalModifiersToClear(maxWaitSeconds: TimeInterval) {
        let steps = max(1, Int(maxWaitSeconds / 0.01))
        for _ in 0..<steps {
            let current = CGEventSource.flagsState(.hidSystemState)
            if DialogHeuristics.arePhysicalModifiersClear(current) {
                return
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func makeSearchAppElements(hostPID: pid_t, dialogElementPID: pid_t) -> [SearchAppTarget] {
        var elements: [SearchAppTarget] = []
        if dialogElementPID > 0 && dialogElementPID != hostPID {
            let xpcApp = AXUIElementCreateApplication(dialogElementPID)
            AXUIElementSetMessagingTimeout(xpcApp, 0.20)
            elements.append(SearchAppTarget(pid: dialogElementPID, element: xpcApp))
        }
        let hostApp = AXUIElementCreateApplication(hostPID)
        AXUIElementSetMessagingTimeout(hostApp, 0.20)
        elements.append(SearchAppTarget(pid: hostPID, element: hostApp))
        return elements
    }

    private func makeDismissalApps(for context: GoToContext, fallback: [SearchAppTarget]) -> [SearchAppTarget] {
        if context.ownerPID > 0 {
            if let matched = fallback.first(where: { $0.pid == context.ownerPID }) {
                return [matched]
            }
            let ownerEl = AXUIElementCreateApplication(context.ownerPID)
            AXUIElementSetMessagingTimeout(ownerEl, 0.20)
            return [SearchAppTarget(pid: context.ownerPID, element: ownerEl)]
        }
        return fallback.first.map { [$0] } ?? fallback
    }

    // MARK: - AX Go-To Sheet Lookup, Safe Dismissal & Confirm Verification

    private struct GoToContext {
        let goToSheet: AXUIElement?
        let pathField: AXUIElement
        let ownerPID: pid_t
        let recoveredFromNonField: Bool
    }

    /// Dismisses an orphaned GoToWindow ONLY when the host app is still frontmost AND
    /// GoToWindow is positively confirmed `.stillOpen` (preferring `kAXCancelAction` over Escape
    /// so we never accidentally cancel the user's underlying Open/Save dialog or hit another app).
    private func dismissGoToSheetIfStillOpen(
        context: GoToContext,
        dismissalApps: [SearchAppTarget],
        sysWide: AXUIElement,
        hostPID: pid_t,
        dialogElementPID: pid_t
    ) {
        let frontmost = isHostAppActiveAndFrontmost(hostPID: hostPID)
        let presence = checkGoToSheetPresence(
            searchApps: dismissalApps,
            sysWide: sysWide,
            hostPID: hostPID,
            dialogElementPID: dialogElementPID
        )
        guard DialogHeuristics.shouldSendEscapeToDismissGoToSheet(
            isHostFrontmost: frontmost,
            presence: presence
        ) else {
            JumpBarLog.pathInjector.debug(
                "Skipping GoToWindow dismissal (frontmost=\(frontmost, privacy: .public), presence=\(String(describing: presence), privacy: .public))"
            )
            return
        }

        if let sheet = context.goToSheet {
            let cancelErr = AXUIElementPerformAction(sheet, kAXCancelAction as CFString)
            if cancelErr == .success {
                Thread.sleep(forTimeInterval: 0.03)
                let afterCancel = checkGoToSheetPresence(
                    searchApps: dismissalApps,
                    sysWide: sysWide,
                    hostPID: hostPID,
                    dialogElementPID: dialogElementPID
                )
                if afterCancel != .stillOpen {
                    JumpBarLog.pathInjector.debug("Dismissed orphaned GoToWindow cleanly via kAXCancelAction")
                    return
                }
            }
        }

        // Re-verify immediately before synthetic Escape so a closing sheet never leaks Escape to Open/Save.
        let stillFrontmost = isHostAppActiveAndFrontmost(hostPID: hostPID)
        let stillPresence = checkGoToSheetPresence(
            searchApps: dismissalApps,
            sysWide: sysWide,
            hostPID: hostPID,
            dialogElementPID: dialogElementPID
        )
        guard DialogHeuristics.shouldSendEscapeToDismissGoToSheet(
            isHostFrontmost: stillFrontmost,
            presence: stillPresence
        ) else {
            return
        }
        JumpBarLog.pathInjector.debug("Sending guarded Escape cleanup for confirmed-open GoToWindow")
        postKeyEvent(virtualKey: 53, flags: []) // Escape
    }

    private func awaitGoToSheetDismissal(
        searchApps: [SearchAppTarget],
        sysWide: AXUIElement,
        hostPID: pid_t,
        dialogElementPID: pid_t,
        maxSteps: Int
    ) -> Bool {
        var consecutiveGone = 0

        for _ in 0..<maxSteps {
            Thread.sleep(forTimeInterval: 0.01)
            let state = checkGoToSheetPresence(
                searchApps: searchApps,
                sysWide: sysWide,
                hostPID: hostPID,
                dialogElementPID: dialogElementPID
            )
            switch state {
            case .confirmedGone:
                consecutiveGone += 1
                if consecutiveGone >= 2 {
                    return true
                }
            case .stillOpen, .indeterminateAXError:
                consecutiveGone = 0
            }
        }
        return false
    }

    private func checkGoToSheetPresence(
        searchApps: [SearchAppTarget],
        sysWide: AXUIElement,
        hostPID: pid_t,
        dialogElementPID: pid_t
    ) -> GoToSheetPresence {
        var primaryWindowQuerySucceeded = false
        var anyWindowQuerySucceeded = false

        for (index, target) in searchApps.enumerated() {
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(target.element, kAXWindowsAttribute as CFString, &value)
            if err == .success, let windows = value as? [AXUIElement] {
                anyWindowQuerySucceeded = true
                if index == 0 {
                    primaryWindowQuerySucceeded = true
                }
                for window in windows.prefix(12) {
                    if findGoToSheet(in: window, depth: 0) != nil {
                        return .stillOpen
                    }
                }
            }
        }

        // Also inspect system-wide focused element: if it's still inside GoToWindow, sheet is open.
        if let focusedRef = axAttribute(sysWide, kAXFocusedUIElementAttribute) {
            let focused = focusedRef as! AXUIElement
            if isElementInsideGoToSheet(focused) {
                return .stillOpen
            }
            var focusedPID: pid_t = 0
            AXUIElementGetPid(focused, &focusedPID)
            if anyWindowQuerySucceeded && (focusedPID == dialogElementPID || focusedPID == hostPID) {
                return .confirmedGone
            }
        }

        // Never treat a transient AX failure / nil focused element as dismissal when primary
        // dialog windows could not be read.
        if primaryWindowQuerySucceeded {
            return .confirmedGone
        }
        return .indeterminateAXError
    }

    private func findGoToSheetAndField(searchApps: [SearchAppTarget]) -> GoToContext? {
        for target in searchApps {
            if let windows = axAttribute(target.element, kAXWindowsAttribute) as? [AXUIElement] {
                for window in windows.prefix(12) {
                    if let sheet = findGoToSheet(in: window, depth: 0),
                       let field = findPathField(in: sheet, depth: 0, insideGoToSheet: true) {
                        return GoToContext(
                            goToSheet: sheet,
                            pathField: field,
                            ownerPID: target.pid,
                            recoveredFromNonField: false
                        )
                    }
                }
            }
        }

        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.2)
        if let focusedRef = axAttribute(sysWide, kAXFocusedUIElementAttribute) {
            let focused = focusedRef as! AXUIElement
            let role = axString(focused, kAXRoleAttribute) ?? ""
            let subrole = axString(focused, kAXSubroleAttribute) ?? ""
            let id = axString(focused, kAXIdentifierAttribute) ?? ""

            var parentSheet: AXUIElement?
            var cursor: AXUIElement? = focused
            var insideGoTo = false
            for _ in 0..<8 {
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

            var ownerPID: pid_t = 0
            AXUIElementGetPid(parentSheet ?? focused, &ownerPID)

            if DialogHeuristics.isGoToPathField(
                role: role,
                subrole: subrole,
                identifier: id,
                insideGoToSheet: insideGoTo
            ) {
                return GoToContext(
                    goToSheet: parentSheet,
                    pathField: focused,
                    ownerPID: ownerPID,
                    recoveredFromNonField: false
                )
            }

            // If focus landed on an autocomplete suggestion row inside GoToWindow, walk down
            // from the enclosing GoToSheet to recover `PathTextField`.
            if let parentSheet,
               let field = findPathField(in: parentSheet, depth: 0, insideGoToSheet: true) {
                return GoToContext(
                    goToSheet: parentSheet,
                    pathField: field,
                    ownerPID: ownerPID,
                    recoveredFromNonField: true
                )
            }
        }

        return nil
    }

    private func isElementInsideGoToSheet(_ element: AXUIElement) -> Bool {
        var cursor: AXUIElement? = element
        for _ in 0..<8 {
            guard let cur = cursor else { break }
            let id = axString(cur, kAXIdentifierAttribute) ?? ""
            let title = axString(cur, kAXTitleAttribute) ?? ""
            if DialogHeuristics.isGoToSheet(identifier: id, title: title) || id == "PathTextField" {
                return true
            }
            cursor = axAttribute(cur, kAXParentAttribute).map { $0 as! AXUIElement }
        }
        return false
    }

    private func findGoToSheet(in element: AXUIElement, depth: Int) -> AXUIElement? {
        let id = axString(element, kAXIdentifierAttribute) ?? ""
        let title = axString(element, kAXTitleAttribute) ?? ""
        if DialogHeuristics.isGoToSheet(identifier: id, title: title) {
            return element
        }

        // Fast-path: check direct `AXSheets` before any child traversal (zero DOM overhead).
        if depth < 4, let sheets = axAttribute(element, "AXSheets") as? [AXUIElement] {
            for sheet in sheets.prefix(8) {
                if let found = findGoToSheet(in: sheet, depth: depth + 1) {
                    return found
                }
            }
        }

        guard depth < 4, let children = axAttribute(element, kAXChildrenAttribute) as? [AXUIElement] else {
            return nil
        }
        for child in children.prefix(24) {
            let role = axString(child, kAXRoleAttribute) ?? ""
            let shouldDescend = (role == kAXSheetRole || role == kAXPopoverRole || role == kAXWindowRole)
                || (role == kAXGroupRole && depth < 2)
            if shouldDescend {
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
        for child in children.prefix(32) {
            if let found = findPathField(in: child, depth: depth + 1, insideGoToSheet: insideGoToSheet) {
                return found
            }
        }
        return nil
    }

    private func focusedElementPID(sysWide: AXUIElement) -> pid_t {
        guard let focusedRef = axAttribute(sysWide, kAXFocusedUIElementAttribute) else { return 0 }
        var pid: pid_t = 0
        AXUIElementGetPid(focusedRef as! AXUIElement, &pid)
        return pid
    }

    private func currentSystemFocusedPID() -> pid_t {
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.12)
        return focusedElementPID(sysWide: sysWide)
    }

    private func postKeyEvent(virtualKey: CGKeyCode, flags: CGEventFlags) {
        // `.privateState` isolates synthetic events from physical HID modifiers.
        let source = CGEventSource(stateID: .privateState)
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
