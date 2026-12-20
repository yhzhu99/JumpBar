import AppKit
import ApplicationServices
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
        case .notDetermined: return "Not Yet Requested"
        case .denied: return "Denied"
        case .finderNotRunning: return "Finder Not Running"
        }
    }
}

/// Asynchronous, non-blocking Finder bridge that queries open Finder windows & tabs
/// off the main thread with a strict timeout so slow network shares never hang the UI.
final class FinderBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedWindows: [String] = []
    private var lastFetchDate: Date = .distantPast
    private let cacheTTL: TimeInterval

    init(cacheTTL: TimeInterval = 1.2) {
        self.cacheTTL = cacheTTL
    }

    /// Checks Finder AppleEvents Automation permission without popping a system prompt unless `askUserIfNeeded` is true.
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
            return .denied
        case OSStatus(procNotFound):
            return .finderNotRunning
        default:
            return .notDetermined
        }
    }

    /// Returns the most recently cached open Finder folder paths immediately (non-blocking).
    func cachedOpenWindows() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return cachedWindows
    }

    /// Fetches open Finder windows (frontmost first, deduplicated, safe against virtual/network targets)
    /// off the main thread with a bounded timeout. Strictly requires `.granted` Automation permission so
    /// opening a file dialog never triggers an unsolicited macOS permission prompt (P1-7).
    @discardableResult
    func fetchOpenWindows(forceRefresh: Bool = false, timeoutSeconds: TimeInterval = 1.4) async -> [String] {
        let perm = Self.checkAutomationPermission(askUserIfNeeded: false)
        guard perm == .granted else {
            lock.withLock {
                cachedWindows = []
            }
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

        let paths = await runFinderScript(timeoutSeconds: timeoutSeconds)
        lock.withLock {
            cachedWindows = paths
            lastFetchDate = Date()
        }
        return paths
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
                // First topmost normal window under cursor determines what the user clicked!
                return ownerName == "Finder"
            }
        }
        return false
    }

    private func runFinderScript(timeoutSeconds: TimeInterval) async -> [String] {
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

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                let finishLock = NSLock()
                var finished = false
                func complete(_ result: [String]) {
                    finishLock.lock()
                    defer { finishLock.unlock() }
                    guard !finished else { return }
                    finished = true
                    continuation.resume(returning: result)
                }

                do {
                    try process.run()
                    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler {
                        if process.isRunning {
                            process.terminate()
                        }
                        complete([])
                    }
                    timer.resume()

                    let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                    process.waitUntilExit()
                    timer.cancel()
                    guard process.terminationStatus == 0,
                          let output = String(data: data, encoding: .utf8) else {
                        complete([])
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
                    complete(results)
                } catch {
                    complete([])
                }
            }
        }
    }
}
