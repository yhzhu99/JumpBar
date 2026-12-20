import AppKit
import ApplicationServices
import Darwin
import Foundation
import JumpBarCore

/// Live Automation permission status for querying Finder windows.
enum FinderAutomationStatus: Equatable, Sendable {
    case granted
    case notDetermined
    case denied
    case finderNotRunning

    var label: String {
        switch self {
        case .granted: return "Granted"
        case .notDetermined: return "Needs Approval"
        case .denied: return "Denied"
        case .finderNotRunning: return "Finder Not Running"
        }
    }
}

/// Asynchronous, non-blocking Finder bridge that queries open Finder windows & tabs
/// off the main thread with strict timeout cleanup and last-good-snapshot preservation.
final class FinderBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedWindows: [String] = []
    private var lastFetchDate: Date = .distantPast
    private var lastAutomationStatus: FinderAutomationStatus = .notDetermined
    private let cacheTTL: TimeInterval

    init(cacheTTL: TimeInterval = 1.2) {
        self.cacheTTL = cacheTTL
    }

    /// Synchronous AppleEvents permission check — call ONLY off `@MainActor`.
    static func checkAutomationPermission(askUserIfNeeded: Bool = false) -> FinderAutomationStatus {
        let descriptor = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        guard let aeDesc = descriptor.aeDesc else {
            return .notDetermined
        }
        let status = AEDeterminePermissionToAutomateTarget(
            aeDesc,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )
        switch status {
        case noErr:
            return .granted
        case OSStatus(errAEEventWouldRequireUserConsent):
            return .notDetermined
        case OSStatus(errAEEventNotPermitted):
            JumpBarLog.finder.info("Finder Automation permission denied (OSStatus=\(status, privacy: .public))")
            return .denied
        case OSStatus(procNotFound):
            return .finderNotRunning
        default:
            JumpBarLog.finder.warning("Unexpected Finder Automation OSStatus=\(status, privacy: .public)")
            return .notDetermined
        }
    }

    /// Runs `AEDeterminePermissionToAutomateTarget` safely off `@MainActor`.
    static func checkAutomationPermissionAsync(askUserIfNeeded: Bool = false) async -> FinderAutomationStatus {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let status = checkAutomationPermission(askUserIfNeeded: askUserIfNeeded)
                continuation.resume(returning: status)
            }
        }
    }

    /// Opens Privacy & Security -> Automation settings so the user can approve Finder access.
    @MainActor
    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Launches Finder in the background if it is not currently running.
    @MainActor
    static func launchFinderIfNeeded() {
        if let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: finderURL, configuration: config)
        }
    }

    /// Returns the most recently observed Finder Automation status without blocking.
    func cachedAutomationStatus() -> FinderAutomationStatus {
        lock.withLock { lastAutomationStatus }
    }

    /// Refreshes and caches Finder Automation permission off `@MainActor`.
    @discardableResult
    func refreshAutomationStatus(askUserIfNeeded: Bool = false) async -> FinderAutomationStatus {
        let status = await Self.checkAutomationPermissionAsync(askUserIfNeeded: askUserIfNeeded)
        lock.withLock {
            lastAutomationStatus = status
            if status != .granted {
                cachedWindows = []
            }
        }
        return status
    }

    /// Returns the most recently cached open Finder folder paths immediately (non-blocking).
    func cachedOpenWindows() -> [String] {
        lock.withLock { cachedWindows }
    }

    /// Fetches open Finder windows (frontmost first, deduplicated, safe against virtual/network targets)
    /// off the main thread with a bounded timeout. Strictly requires `.granted` Automation permission so
    /// opening a file dialog never triggers an unsolicited macOS permission prompt. Preserves the last
    /// known-good list on transient script timeouts/errors instead of wiping healthy Finder chips.
    @discardableResult
    func fetchOpenWindows(forceRefresh: Bool = false, timeoutSeconds: TimeInterval = 1.4) async -> [String] {
        let perm = await refreshAutomationStatus(askUserIfNeeded: false)
        guard perm == .granted else {
            return []
        }

        let cachedIfFresh: [String]? = lock.withLock {
            if !forceRefresh && Date().timeIntervalSince(lastFetchDate) < cacheTTL {
                return cachedWindows
            }
            return nil
        }
        if let cachedIfFresh {
            return cachedIfFresh
        }

        if let paths = await runFinderScript(timeoutSeconds: timeoutSeconds) {
            lock.withLock {
                cachedWindows = paths
                lastFetchDate = Date()
            }
            return paths
        }

        // Preserve last known-good Finder windows on transient osascript timeout/error.
        return cachedOpenWindows()
    }

    /// Checks whether a global Cocoa screen point lies inside a visible Finder window
    /// (excluding the desktop background window so clicking empty desktop does not trigger jump).
    static func isPointInsideFinderWindow(_ cocoaPoint: CGPoint) -> Bool {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height ?? 900.0
        let cgPoint = CGPoint(x: cocoaPoint.x, y: primaryHeight - cocoaPoint.y)

        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return false
        }

        for info in list {
            guard
                let ownerName = info[kCGWindowOwnerName as String] as? String,
                let layer = info[kCGWindowLayer as String] as? Int,
                layer == 0,
                let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { continue }

            if bounds.contains(cgPoint) {
                // First topmost normal window under cursor determines what the user clicked.
                return ownerName == "Finder"
            }
        }
        return false
    }

    private func runFinderScript(timeoutSeconds: TimeInterval) async -> [String]? {
        // AppleScript enumerates every Finder window in front-to-back order (`Finder windows`
        // preserves z-order), wrapping each target in `try` so Recents/Search/Computer/broken
        // mounts are skipped gracefully instead of failing the query.
        let script = """
        set outLines to {}
        tell application "Finder"
            if not running then return ""
            repeat with w in Finder windows
                try
                    set t to target of w
                    set p to POSIX path of (t as alias)
                    set end of outLines to p
                end try
            end repeat
        end tell
        set AppleScript's text item delimiters to linefeed
        return outLines as text
        """

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let finishLock = NSLock()
                var finished = false
                func claimCompletion() -> Bool {
                    finishLock.withLock {
                        if finished { return false }
                        finished = true
                        return true
                    }
                }

                do {
                    try process.run()
                    let pid = process.processIdentifier
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler {
                        guard claimCompletion() else { return }
                        JumpBarLog.finder.warning(
                            "Finder osascript timed out after \(timeoutSeconds, format: .fixed(precision: 2))s (pid=\(pid, privacy: .public))"
                        )
                        // Terminating (and SIGKILLing if stuck) closes the child's pipe write ends so
                        // reader threads unwind cleanly on EOF without cross-thread FileHandle.close().
                        if process.isRunning {
                            process.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                if process.isRunning {
                                    _ = kill(pid, SIGKILL)
                                }
                            }
                        }
                        continuation.resume(returning: nil)
                    }
                    timer.resume()

                    let errBox = FinderDataBox()
                    let errGroup = DispatchGroup()
                    errGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        let bytes = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                        errBox.set(bytes)
                        errGroup.leave()
                    }

                    let data = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                    process.waitUntilExit()
                    timer.cancel()
                    _ = errGroup.wait(timeout: .now() + 0.1)

                    guard claimCompletion() else { return }

                    guard process.terminationStatus == 0,
                          let output = String(data: data, encoding: .utf8) else {
                        let errSnippet = String(data: errBox.get().prefix(256), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        JumpBarLog.finder.warning(
                            "Finder osascript exited with status \(process.terminationStatus, privacy: .public) (stderr: \(errSnippet, privacy: .public))"
                        )
                        continuation.resume(returning: nil)
                        return
                    }

                    var seen = Set<String>()
                    var results: [String] = []
                    for line in output.split(whereSeparator: \.isNewline) {
                        let normalized = PathUtilities.normalizePath(String(line))
                        guard !normalized.isEmpty else { continue }
                        let canon = PathUtilities.canonicalPath(normalized)
                        if seen.insert(canon).inserted {
                            results.append(normalized)
                        }
                    }
                    continuation.resume(returning: results)
                } catch {
                    if claimCompletion() {
                        JumpBarLog.finder.warning("Failed to run Finder osascript: \(error.localizedDescription, privacy: .public)")
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
}

private final class FinderDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.withLock { data = newData }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}
