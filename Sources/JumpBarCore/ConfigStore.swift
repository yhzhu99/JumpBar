import Foundation

/// Persistent JSON configuration store managing preferences, Favorites (with macOS bookmarks),
/// global/per-app jump history, and ignored applications.
public final class ConfigStore: @unchecked Sendable {
    public static let defaultConfigURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support"))
        return appSupport
            .appendingPathComponent("JumpBar", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }()

    public static let maxGlobalHistoryCount = 120
    public static let maxPerAppHistoryCount = 30
    public static let maxRecentFinderCount = 30

    private let lock = NSLock()
    /// Serial background queue guarantees strictly ordered atomic disk writes without blocking callers.
    private let writeQueue = DispatchQueue(label: "com.yhzhu99.JumpBar.ConfigStore.write", qos: .utility)
    public let configURL: URL
    private var _config: JumpBarConfig
    private let resolveBookmarks: Bool

    public init(configURL: URL = ConfigStore.defaultConfigURL, resolveBookmarks: Bool = true) {
        self.configURL = configURL
        self.resolveBookmarks = resolveBookmarks
        self._config = Self.loadFromDisk(url: configURL, resolveBookmarks: resolveBookmarks)
    }

    public var config: JumpBarConfig {
        lock.withLock { _config }
    }

    public func update(_ mutate: (inout JumpBarConfig) -> Void) {
        let url = configURL
        lock.withLock {
            mutate(&_config)
            let snapshot = _config
            // Enqueue inside `lock` so write order strictly matches mutation order.
            writeQueue.async {
                Self.write(snapshot, to: url)
            }
        }
    }

    /// Waits for all queued asynchronous config writes to finish flushing to disk.
    public func flushPendingWrites() {
        writeQueue.sync {}
    }

    // MARK: - Favorites

    /// Toggles favorite status for `path`. Returns `true` if now favorited, `false` if removed.
    @discardableResult
    public func toggleFavorite(path: String, createBookmark: Bool = true) -> Bool {
        let normalized = PathUtilities.normalizePath(path)
        let canonical = PathUtilities.canonicalPath(normalized)
        guard !normalized.isEmpty else { return false }

        var isNowFavorite = false
        update { cfg in
            if let idx = cfg.favorites.firstIndex(where: {
                PathUtilities.canonicalPath($0.path) == canonical || $0.path == normalized
            }) {
                cfg.favorites.remove(at: idx)
                isNowFavorite = false
            } else {
                var bookmarkB64: String?
                if createBookmark {
                    let url = URL(fileURLWithPath: normalized)
                    if let data = try? url.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    ) {
                        bookmarkB64 = data.base64EncodedString()
                    }
                }
                cfg.favorites.append(FavoriteFolder(path: normalized, bookmarkBase64: bookmarkB64))
                isNowFavorite = true
            }
        }
        return isNowFavorite
    }

    public func isFavorite(path: String) -> Bool {
        let canonical = PathUtilities.canonicalPath(path)
        return config.favorites.contains { PathUtilities.canonicalPath($0.path) == canonical }
    }

    public func moveFavorites(fromOffsets: IndexSet, toOffset: Int) {
        update { cfg in
            var moving: [FavoriteFolder] = []
            for idx in fromOffsets.sorted(by: >) where idx < cfg.favorites.count {
                moving.insert(cfg.favorites.remove(at: idx), at: 0)
            }
            let adjustedTarget = toOffset - fromOffsets.filter { $0 < toOffset }.count
            let clamped = max(0, min(adjustedTarget, cfg.favorites.count))
            cfg.favorites.insert(contentsOf: moving, at: clamped)
        }
    }

    // MARK: - History

    /// Records a successful jump to `path` for both global and per-app frecency history.
    public func recordJump(path: String, appBundleIdentifier: String?, timestamp: Date = Date()) {
        let normalized = PathUtilities.normalizePath(path)
        let canonical = PathUtilities.canonicalPath(normalized)
        guard !normalized.isEmpty else { return }

        update { cfg in
            Self.upsertHistory(
                &cfg.globalHistory,
                path: normalized,
                canonical: canonical,
                timestamp: timestamp,
                limit: Self.maxGlobalHistoryCount
            )
            if let bundleID = appBundleIdentifier, !bundleID.isEmpty {
                var appList = cfg.perAppHistory[bundleID] ?? []
                Self.upsertHistory(
                    &appList,
                    path: normalized,
                    canonical: canonical,
                    timestamp: timestamp,
                    limit: Self.maxPerAppHistoryCount
                )
                cfg.perAppHistory[bundleID] = appList
            }
        }
    }

    /// Passively records currently open Finder window folders so they remain available in Recent History
    /// even after the Finder window is closed.
    public func recordObservedFinderFolders(_ paths: [String], timestamp: Date = Date()) {
        let valid = paths.map { PathUtilities.normalizePath($0) }.filter { !$0.isEmpty }
        guard !valid.isEmpty else { return }

        // Only write to disk if the frontmost observed set introduced a new folder or order changed meaningfully.
        let existingTop = Set(config.recentFinderHistory.prefix(5).map { PathUtilities.canonicalPath($0.path) })
        let incomingTop = Set(valid.prefix(5).map { PathUtilities.canonicalPath($0) })
        let newestDate = config.recentFinderHistory.first?.lastVisited ?? .distantPast
        guard incomingTop != existingTop || timestamp.timeIntervalSince(newestDate) > 60 else { return }

        update { cfg in
            for raw in valid.prefix(10).reversed() {
                let canon = PathUtilities.canonicalPath(raw)
                Self.upsertHistory(
                    &cfg.recentFinderHistory,
                    path: raw,
                    canonical: canon,
                    timestamp: timestamp,
                    limit: Self.maxRecentFinderCount
                )
            }
        }
    }

    /// Removes a confirmed-missing path from `globalHistory`, `perAppHistory`, and
    /// `recentFinderHistory` without ever auto-deleting user Favorites.
    @discardableResult
    public func prunePathFromHistory(_ path: String) -> Int {
        let normalized = PathUtilities.normalizePath(path)
        let canonical = PathUtilities.canonicalPath(normalized)
        guard !normalized.isEmpty else { return 0 }

        func matches(_ entryPath: String) -> Bool {
            entryPath == normalized || PathUtilities.canonicalPath(entryPath) == canonical
        }

        var removedTotal = 0
        let url = configURL
        lock.withLock {
            let beforeGlobal = _config.globalHistory.count
            _config.globalHistory.removeAll { matches($0.path) }
            removedTotal += (beforeGlobal - _config.globalHistory.count)

            let beforeFinder = _config.recentFinderHistory.count
            _config.recentFinderHistory.removeAll { matches($0.path) }
            removedTotal += (beforeFinder - _config.recentFinderHistory.count)

            for key in Array(_config.perAppHistory.keys) {
                guard var list = _config.perAppHistory[key] else { continue }
                let before = list.count
                list.removeAll { matches($0.path) }
                let delta = before - list.count
                if delta > 0 {
                    removedTotal += delta
                    if list.isEmpty {
                        _config.perAppHistory.removeValue(forKey: key)
                    } else {
                        _config.perAppHistory[key] = list
                    }
                }
            }

            if removedTotal > 0 {
                let snapshot = _config
                writeQueue.async {
                    Self.write(snapshot, to: url)
                }
            }
        }

        if removedTotal > 0 {
            JumpBarLog.config.info("Pruned \(removedTotal, privacy: .public) stale history entries")
        }
        return removedTotal
    }

    private static func upsertHistory(
        _ list: inout [JumpHistoryEntry],
        path: String,
        canonical: String,
        timestamp: Date,
        limit: Int
    ) {
        if let idx = list.firstIndex(where: { PathUtilities.canonicalPath($0.path) == canonical }) {
            list[idx].path = path
            list[idx].visitCount += 1
            list[idx].lastVisited = timestamp
        } else {
            list.append(JumpHistoryEntry(path: path, visitCount: 1, lastVisited: timestamp))
        }
        list.sort { lhs, rhs in
            if lhs.lastVisited != rhs.lastVisited {
                return lhs.lastVisited > rhs.lastVisited
            }
            return lhs.visitCount > rhs.visitCount
        }
        if list.count > limit {
            list.removeSubrange(limit...)
        }
    }

    // MARK: - Ignored Apps

    public func isAppIgnored(bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        return config.ignoredApps.contains { $0.bundleIdentifier == bundleIdentifier }
    }

    public func addIgnoredApp(bundleIdentifier: String, displayName: String) {
        guard !bundleIdentifier.isEmpty else { return }
        update { cfg in
            guard !cfg.ignoredApps.contains(where: { $0.bundleIdentifier == bundleIdentifier }) else { return }
            cfg.ignoredApps.append(IgnoredAppEntry(bundleIdentifier: bundleIdentifier, displayName: displayName))
            cfg.ignoredApps.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        }
    }

    public func removeIgnoredApp(bundleIdentifier: String) {
        update { cfg in
            cfg.ignoredApps.removeAll { $0.bundleIdentifier == bundleIdentifier }
        }
    }

    // MARK: - Persistence

    private static func loadFromDisk(url: URL, resolveBookmarks: Bool) -> JumpBarConfig {
        guard let data = try? Data(contentsOf: url) else {
            return JumpBarConfig()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var decoded: JumpBarConfig
        do {
            decoded = try decoder.decode(JumpBarConfig.self, from: data)
        } catch {
            JumpBarLog.config.error("Failed to decode config.json (\(error.localizedDescription, privacy: .public)); backing up corrupt file before resetting to defaults")
            Self.backupCorruptConfig(data: data, originalURL: url)
            return JumpBarConfig()
        }

        if resolveBookmarks {
            var didUpdateBookmark = false
            for idx in decoded.favorites.indices {
                guard let b64 = decoded.favorites[idx].bookmarkBase64,
                      let bookmarkData = Data(base64Encoded: b64) else { continue }
                var isStale = false
                if let resolvedURL = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [.withoutUI, .withoutMounting],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ) {
                    let resolvedPath = PathUtilities.normalizePath(resolvedURL.path)
                    if !resolvedPath.isEmpty && resolvedPath != decoded.favorites[idx].path {
                        decoded.favorites[idx].path = resolvedPath
                        decoded.favorites[idx].name = PathUtilities.folderName(for: resolvedPath)
                        didUpdateBookmark = true
                    }
                    if isStale, let fresh = try? resolvedURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        decoded.favorites[idx].bookmarkBase64 = fresh.base64EncodedString()
                        didUpdateBookmark = true
                    }
                }
            }
            if didUpdateBookmark {
                Self.write(decoded, to: url)
            }
        }
        return decoded
    }

    private static func backupCorruptConfig(data: Data, originalURL: URL) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        let dir = originalURL.deletingLastPathComponent()
        let baseName = originalURL.lastPathComponent
        let fm = FileManager.default

        var candidate = dir.appendingPathComponent("\(baseName).corrupt.\(stamp).bak")
        var suffix = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName).corrupt.\(stamp)-\(suffix).bak")
            suffix += 1
        }

        do {
            try data.write(to: candidate, options: [.atomic])
            JumpBarLog.config.warning("Backed up corrupt config to \(candidate.lastPathComponent, privacy: .public)")
        } catch {
            JumpBarLog.config.error("Failed to back up corrupt config: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func write(_ cfg: JumpBarConfig, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(cfg) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}
