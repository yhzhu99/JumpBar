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
public final class ZoxideLoader: @unchecked Sendable {
    private let lock = NSLock()
    private let cacheTTL: TimeInterval
    private var cachedEntries: [ZoxideEntry] = []
    private var lastFetchDate: Date = .distantPast
    private var detectedBinaryPath: String?
    private var hasCheckedBinary = false

    public init(cacheTTL: TimeInterval = 20.0) {
        self.cacheTTL = cacheTTL
    }

    /// Parses output from `zoxide query -ls`, where each line has `<score> <path>`.
    public static func parseOutput(_ output: String) -> [ZoxideEntry] {
        var entries: [ZoxideEntry] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            guard let firstSpace = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                continue
            }
            let scoreStr = String(trimmed[..<firstSpace])
            let pathPart = String(trimmed[firstSpace...]).trimmingCharacters(in: .whitespaces)
            guard let score = Double(scoreStr), !pathPart.isEmpty else {
                continue
            }
            entries.append(ZoxideEntry(path: pathPart, score: score))
        }
        return entries
    }

    /// Locates the `zoxide` binary without launching a login shell.
    public func locateBinary() -> String? {
        lock.lock()
        if hasCheckedBinary {
            let cached = detectedBinaryPath
            lock.unlock()
            return cached
        }
        lock.unlock()

        let fm = FileManager.default
        let home = NSHomeDirectory()
        var candidates: [String] = [
            "/opt/homebrew/bin/zoxide",
            "/usr/local/bin/zoxide",
            (home as NSString).appendingPathComponent(".cargo/bin/zoxide"),
            (home as NSString).appendingPathComponent(".local/bin/zoxide"),
            "/usr/bin/zoxide"
        ]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                candidates.append((String(dir) as NSString).appendingPathComponent("zoxide"))
            }
        }

        let found = candidates.first { fm.isExecutableFile(atPath: $0) }
        lock.lock()
        detectedBinaryPath = found
        hasCheckedBinary = true
        lock.unlock()
        return found
    }

    /// Returns cached zoxide entries immediately without blocking.
    public func cachedSnapshot() -> [ZoxideEntry] {
        lock.lock()
        defer { lock.unlock() }
        return cachedEntries
    }

    /// Refreshes zoxide entries off the main thread when cache TTL has expired.
    @discardableResult
    public func loadEntries(forceRefresh: Bool = false, timeoutSeconds: TimeInterval = 1.5) async -> [ZoxideEntry] {
        guard let binary = locateBinary() else {
            return []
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

        let entries = await runZoxideQuery(binaryPath: binary, timeoutSeconds: timeoutSeconds)
        lock.withLock {
            cachedEntries = entries
            lastFetchDate = Date()
        }
        return entries
    }

    private func runZoxideQuery(binaryPath: String, timeoutSeconds: TimeInterval) async -> [ZoxideEntry] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binaryPath)
                process.arguments = ["query", "-ls"]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice

                let finishLock = NSLock()
                var finished = false
                func complete(_ result: [ZoxideEntry]) {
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
                          let text = String(data: data, encoding: .utf8) else {
                        complete([])
                        return
                    }
                    complete(Self.parseOutput(text))
                } catch {
                    complete([])
                }
            }
        }
    }
}
