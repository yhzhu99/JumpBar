import Darwin
import Foundation

/// A single directory entry reported by `zoxide query -ls`.
public struct ZoxideEntry: Equatable, Hashable, Sendable {
    public let path: String
    public let score: Double

    public init(path: String, score: Double) {
        self.path = PathUtilities.normalizePath(path)
        self.score = score
    }
}

/// Optional zero-config `zoxide` integration (`zoxide query -ls`), run asynchronously with caching.
///
/// Re-checks binary availability periodically (avoiding permanent negative caching if installed
/// after launch), preserves the last known-good snapshot on transient timeout or error, and
/// discovers standard macOS/XDG zoxide DB directories under minimal Login Item environments.
public final class ZoxideLoader: @unchecked Sendable {
    private let lock = NSLock()
    private let cacheTTL: TimeInterval
    private let binaryRecheckInterval: TimeInterval
    private let customCandidatePaths: [String]?
    private let homeDirectory: String

    private var cachedEntries: [ZoxideEntry] = []
    private var lastFetchDate: Date = .distantPast
    private var detectedBinaryPath: String?
    private var lastBinaryCheckDate: Date = .distantPast

    public init(
        cacheTTL: TimeInterval = 20.0,
        binaryRecheckInterval: TimeInterval = 60.0,
        candidateBinaryPaths: [String]? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) {
        self.cacheTTL = cacheTTL
        self.binaryRecheckInterval = binaryRecheckInterval
        self.customCandidatePaths = candidateBinaryPaths
        self.homeDirectory = homeDirectory
    }

    /// Parses output from `zoxide query -ls`, where each line has `<score> <path>`.
    /// Preserves legitimate trailing spaces in directory names.
    public static func parseOutput(_ output: String) -> [ZoxideEntry] {
        var entries: [ZoxideEntry] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let leadingTrimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            guard !leadingTrimmed.isEmpty else { continue }
            guard let firstSpace = leadingTrimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                continue
            }
            let scoreStr = String(leadingTrimmed[..<firstSpace])
            let pathSub = leadingTrimmed[firstSpace...].drop(while: { $0 == " " || $0 == "\t" })
            let pathPart = String(pathSub)
            guard let score = Double(scoreStr), !pathPart.isEmpty else {
                continue
            }
            entries.append(ZoxideEntry(path: pathPart, score: score))
        }
        return entries
    }

    /// Discovers a fallback `_ZO_DATA_DIR` containing `db.zo` or `db.txt` when running under a
    /// minimal Login Item `launchd` environment where shell exports are absent.
    public static func resolveFallbackDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> String? {
        if let explicit = environment["_ZO_DATA_DIR"], !explicit.isEmpty {
            return nil
        }

        var candidates: [String] = []
        if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            candidates.append((xdg as NSString).appendingPathComponent("zoxide"))
        }
        candidates.append((homeDirectory as NSString).appendingPathComponent("Library/Application Support/zoxide"))
        candidates.append((homeDirectory as NSString).appendingPathComponent(".local/share/zoxide"))
        candidates.append((homeDirectory as NSString).appendingPathComponent(".config/zoxide"))

        for dir in candidates {
            let dbZo = (dir as NSString).appendingPathComponent("db.zo")
            let dbTxt = (dir as NSString).appendingPathComponent("db.txt")
            if fileManager.fileExists(atPath: dbZo) || fileManager.fileExists(atPath: dbTxt) {
                return dir
            }
        }
        return nil
    }

    /// Locates the `zoxide` binary without launching a login shell.
    /// Re-checks after `binaryRecheckInterval` (or immediately when `forceRefresh == true`)
    /// so installing `zoxide` while JumpBar is running is picked up automatically.
    public func locateBinary(forceRefresh: Bool = false) -> String? {
        let now = Date()
        let cached: (hasFreshDecision: Bool, path: String?) = lock.withLock {
            if !forceRefresh {
                if let existing = detectedBinaryPath {
                    if now.timeIntervalSince(lastBinaryCheckDate) < binaryRecheckInterval {
                        return (true, existing)
                    }
                } else if now.timeIntervalSince(lastBinaryCheckDate) < binaryRecheckInterval {
                    return (true, nil)
                }
            }
            return (false, detectedBinaryPath)
        }
        if cached.hasFreshDecision {
            return cached.path
        }

        let fm = FileManager.default
        let candidates: [String]
        if let customCandidatePaths {
            candidates = customCandidatePaths
        } else {
            var defaults: [String] = [
                "/opt/homebrew/bin/zoxide",
                "/usr/local/bin/zoxide",
                (homeDirectory as NSString).appendingPathComponent(".cargo/bin/zoxide"),
                (homeDirectory as NSString).appendingPathComponent(".local/bin/zoxide"),
                "/usr/bin/zoxide"
            ]
            if let envPath = ProcessInfo.processInfo.environment["PATH"] {
                for dir in envPath.split(separator: ":") {
                    defaults.append((String(dir) as NSString).appendingPathComponent("zoxide"))
                }
            }
            candidates = defaults
        }

        let found = candidates.first { fm.isExecutableFile(atPath: $0) }
        lock.withLock {
            detectedBinaryPath = found
            lastBinaryCheckDate = now
        }
        return found
    }

    /// Returns cached zoxide entries immediately without blocking.
    public func cachedSnapshot() -> [ZoxideEntry] {
        lock.withLock { cachedEntries }
    }

    /// Refreshes zoxide entries off the main thread when cache TTL has expired.
    /// Preserves `cachedEntries` if `zoxide` fails transiently or times out.
    @discardableResult
    public func loadEntries(forceRefresh: Bool = false, timeoutSeconds: TimeInterval = 1.5) async -> [ZoxideEntry] {
        guard let binary = locateBinary(forceRefresh: forceRefresh) else {
            return cachedSnapshot()
        }

        let cachedIfFresh: [ZoxideEntry]? = lock.withLock {
            if !forceRefresh && Date().timeIntervalSince(lastFetchDate) < cacheTTL && !cachedEntries.isEmpty {
                return cachedEntries
            }
            return nil
        }
        if let cachedIfFresh {
            return cachedIfFresh
        }

        if let entries = await runZoxideQuery(binaryPath: binary, timeoutSeconds: timeoutSeconds) {
            lock.withLock {
                cachedEntries = entries
                lastFetchDate = Date()
            }
            return entries
        }

        // Transient failure/timeout: preserve the last known-good snapshot instead of wiping to `[]`.
        return cachedSnapshot()
    }

    private func runZoxideQuery(binaryPath: String, timeoutSeconds: TimeInterval) async -> [ZoxideEntry]? {
        let fallbackDataDir = Self.resolveFallbackDataDirectory(homeDirectory: homeDirectory)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binaryPath)
                process.arguments = ["query", "-ls"]

                if let fallbackDataDir {
                    var env = ProcessInfo.processInfo.environment
                    env["_ZO_DATA_DIR"] = fallbackDataDir
                    process.environment = env
                }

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
                        JumpBarLog.zoxide.warning("zoxide query timed out after \(timeoutSeconds, format: .fixed(precision: 2))s (pid=\(pid, privacy: .public))")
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

                    let errBox = LockedDataBox()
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
                    let errData = errBox.get()

                    guard process.terminationStatus == 0,
                          let text = String(data: data, encoding: .utf8) else {
                        let errSnippet = String(data: errData.prefix(256), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        JumpBarLog.zoxide.warning(
                            "zoxide exited with status \(process.terminationStatus, privacy: .public) (stderr: \(errSnippet, privacy: .public))"
                        )
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: Self.parseOutput(text))
                } catch {
                    if claimCompletion() {
                        JumpBarLog.zoxide.warning("Failed to run zoxide: \(error.localizedDescription, privacy: .public)")
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.withLock { data = newData }
    }

    func get() -> Data {
        lock.withLock { data }
    }
}
