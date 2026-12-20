import Foundation

/// Inputs combined by `DirectoryRanker` to produce categorized or fuzzy-ranked folder results.
public struct RankingContext: Sendable {
    public let query: String
    public let filterMode: BarFilterMode
    public let activeAppBundleIdentifier: String?
    public let finderWindows: [String]
    public let favorites: [FavoriteFolder]
    public let globalHistory: [JumpHistoryEntry]
    public let perAppHistory: [JumpHistoryEntry]
    public let recentFinderHistory: [JumpHistoryEntry]
    public let zoxideEntries: [ZoxideEntry]
    public let tinycastDirectories: [IndexedDirectory]
    public let homeDirectory: String
    public let referenceDate: Date
    public let maxSearchResults: Int

    public init(
        query: String = "",
        filterMode: BarFilterMode = .all,
        activeAppBundleIdentifier: String? = nil,
        finderWindows: [String] = [],
        favorites: [FavoriteFolder] = [],
        globalHistory: [JumpHistoryEntry] = [],
        perAppHistory: [JumpHistoryEntry] = [],
        recentFinderHistory: [JumpHistoryEntry] = [],
        zoxideEntries: [ZoxideEntry] = [],
        tinycastDirectories: [IndexedDirectory] = [],
        homeDirectory: String = NSHomeDirectory(),
        referenceDate: Date = Date(),
        maxSearchResults: Int = 50
    ) {
        self.query = query
        self.filterMode = filterMode
        self.activeAppBundleIdentifier = activeAppBundleIdentifier
        self.finderWindows = finderWindows
        self.favorites = favorites
        self.globalHistory = globalHistory
        self.perAppHistory = perAppHistory
        self.recentFinderHistory = recentFinderHistory
        self.zoxideEntries = zoxideEntries
        self.tinycastDirectories = tinycastDirectories
        self.homeDirectory = homeDirectory
        self.referenceDate = referenceDate
        self.maxSearchResults = maxSearchResults
    }
}

/// Unified folder ranker combining Finder windows, Favorites, History, zoxide, Tinycast Index, and direct paths.
public enum DirectoryRanker {
    /// Produces display sections for either empty-query categorized mode or fuzzy-search mode.
    public static func rank(context: RankingContext, fileManager: FileManager = .default) -> [DirectorySection] {
        let trimmedQuery = context.query.trimmingCharacters(in: .whitespacesAndNewlines)

        // Precompute canonical lookup sets for Finder windows and Favorites.
        var finderOrderByCanonical: [String: Int] = [:]
        var canonicalByRaw: [String: String] = [:]
        func canon(_ raw: String) -> String {
            if let cached = canonicalByRaw[raw] { return cached }
            let c = PathUtilities.canonicalPath(raw, homeDirectory: context.homeDirectory)
            canonicalByRaw[raw] = c
            return c
        }

        for (index, rawPath) in context.finderWindows.enumerated() {
            let normalized = PathUtilities.normalizePath(rawPath, homeDirectory: context.homeDirectory)
            guard !normalized.isEmpty else { continue }
            let c = canon(normalized)
            if finderOrderByCanonical[c] == nil {
                finderOrderByCanonical[c] = index
            }
        }

        var favoriteCanonicals = Set<String>()
        for fav in context.favorites {
            favoriteCanonicals.insert(canon(fav.path))
        }

        if trimmedQuery.isEmpty {
            return rankEmptyQuery(
                context: context,
                canon: canon,
                finderOrderByCanonical: finderOrderByCanonical,
                favoriteCanonicals: favoriteCanonicals
            )
        }

        return rankSearchQuery(
            query: trimmedQuery,
            context: context,
            canon: canon,
            finderOrderByCanonical: finderOrderByCanonical,
            favoriteCanonicals: favoriteCanonicals,
            fileManager: fileManager
        )
    }

    // MARK: - Empty Query Categorized Mode

    private static func rankEmptyQuery(
        context: RankingContext,
        canon: (String) -> String,
        finderOrderByCanonical: [String: Int],
        favoriteCanonicals: Set<String>
    ) -> [DirectorySection] {
        if context.filterMode == .favorites {
            let favItems: [DirectoryItem] = context.favorites.map { fav in
                let c = canon(fav.path)
                return DirectoryItem(
                    path: fav.path,
                    canonicalPath: c,
                    name: fav.name,
                    displayParentPath: PathUtilities.abbreviatedParentPath(for: fav.path, homeDirectory: context.homeDirectory),
                    source: .favorite,
                    isFavorite: true,
                    isOpenInFinder: finderOrderByCanonical[c] != nil,
                    finderWindowIndex: finderOrderByCanonical[c]
                )
            }
            return favItems.isEmpty ? [] : [DirectorySection(kind: .favorites, items: favItems)]
        }

        if context.filterMode == .history {
            let historyItems = buildRecentAndFrequentItems(
                context: context,
                excludingCanonicals: [],
                canon: canon,
                finderOrderByCanonical: finderOrderByCanonical,
                favoriteCanonicals: favoriteCanonicals,
                limit: 30
            )
            return historyItems.isEmpty ? [] : [DirectorySection(kind: .recentAndFrequent, items: historyItems)]
        }

        var sections: [DirectorySection] = []
        var seenCanonicals = Set<String>()

        // 1. Open in Finder (frontmost first)
        var finderItems: [DirectoryItem] = []
        for (idx, rawPath) in context.finderWindows.enumerated() {
            let normalized = PathUtilities.normalizePath(rawPath, homeDirectory: context.homeDirectory)
            guard !normalized.isEmpty else { continue }
            let c = canon(normalized)
            guard seenCanonicals.insert(c).inserted else { continue }
            finderItems.append(
                DirectoryItem(
                    path: normalized,
                    canonicalPath: c,
                    displayParentPath: PathUtilities.abbreviatedParentPath(for: normalized, homeDirectory: context.homeDirectory),
                    source: .finder,
                    isFavorite: favoriteCanonicals.contains(c),
                    isOpenInFinder: true,
                    finderWindowIndex: idx,
                    score: 1000.0 - Double(idx)
                )
            )
        }
        if !finderItems.isEmpty {
            sections.append(DirectorySection(kind: .finder, items: finderItems))
        }

        // 2. Favorites
        var favItems: [DirectoryItem] = []
        for fav in context.favorites {
            let c = canon(fav.path)
            guard seenCanonicals.insert(c).inserted else { continue }
            favItems.append(
                DirectoryItem(
                    path: fav.path,
                    canonicalPath: c,
                    name: fav.name,
                    displayParentPath: PathUtilities.abbreviatedParentPath(for: fav.path, homeDirectory: context.homeDirectory),
                    source: .favorite,
                    isFavorite: true,
                    isOpenInFinder: finderOrderByCanonical[c] != nil,
                    finderWindowIndex: finderOrderByCanonical[c],
                    score: 500.0
                )
            )
        }
        if !favItems.isEmpty {
            sections.append(DirectorySection(kind: .favorites, items: favItems))
        }

        // 3. Recent & Frequent (per-app history + global history + recently active Finder + zoxide)
        let sortedFrequent = buildRecentAndFrequentItems(
            context: context,
            excludingCanonicals: seenCanonicals,
            canon: canon,
            finderOrderByCanonical: finderOrderByCanonical,
            favoriteCanonicals: favoriteCanonicals,
            limit: 20
        )

        if !sortedFrequent.isEmpty {
            sections.append(DirectorySection(kind: .recentAndFrequent, items: sortedFrequent))
        }

        return sections
    }

    private static func buildRecentAndFrequentItems(
        context: RankingContext,
        excludingCanonicals: Set<String>,
        canon: (String) -> String,
        finderOrderByCanonical: [String: Int],
        favoriteCanonicals: Set<String>,
        limit: Int
    ) -> [DirectoryItem] {
        var frequentByCanonical: [String: (path: String, source: DirectorySource, score: Double)] = [:]

        for entry in context.perAppHistory {
            let c = canon(entry.path)
            guard !excludingCanonicals.contains(c) else { continue }
            let score = 220.0 + entry.frecency(referenceDate: context.referenceDate) * 10.0
            frequentByCanonical[c] = (entry.path, .recentApp, score)
        }

        for entry in context.globalHistory {
            let c = canon(entry.path)
            guard !excludingCanonicals.contains(c) else { continue }
            let score = 120.0 + entry.frecency(referenceDate: context.referenceDate) * 6.0
            if let existing = frequentByCanonical[c] {
                frequentByCanonical[c] = (existing.path, existing.source, existing.score + score * 0.3)
            } else {
                frequentByCanonical[c] = (entry.path, .recentGlobal, score)
            }
        }

        for entry in context.recentFinderHistory {
            let c = canon(entry.path)
            guard !excludingCanonicals.contains(c) else { continue }
            let score = 85.0 + entry.frecency(referenceDate: context.referenceDate) * 4.5
            let src: DirectorySource = (finderOrderByCanonical[c] != nil) ? .finder : .recentGlobal
            if let existing = frequentByCanonical[c] {
                frequentByCanonical[c] = (existing.path, existing.source, existing.score + score * 0.25)
            } else {
                frequentByCanonical[c] = (entry.path, src, score)
            }
        }

        for entry in context.zoxideEntries {
            let c = canon(entry.path)
            guard !excludingCanonicals.contains(c) else { continue }
            let zScore = 45.0 + min(entry.score, 200.0) * 1.5
            if let existing = frequentByCanonical[c] {
                frequentByCanonical[c] = (existing.path, existing.source, existing.score + zScore * 0.25)
            } else {
                frequentByCanonical[c] = (entry.path, .zoxide, zScore)
            }
        }

        return frequentByCanonical
            .sorted { lhs, rhs in
                if lhs.value.score != rhs.value.score {
                    return lhs.value.score > rhs.value.score
                }
                return lhs.value.path < rhs.value.path
            }
            .prefix(limit)
            .map { (c, info) in
                DirectoryItem(
                    path: info.path,
                    canonicalPath: c,
                    displayParentPath: PathUtilities.abbreviatedParentPath(for: info.path, homeDirectory: context.homeDirectory),
                    source: info.source,
                    isFavorite: favoriteCanonicals.contains(c),
                    isOpenInFinder: finderOrderByCanonical[c] != nil,
                    finderWindowIndex: finderOrderByCanonical[c],
                    score: info.score
                )
            }
    }

    // MARK: - Unified Fuzzy Query Mode

    private struct CandidateAggregate {
        var path: String
        var canonicalPath: String
        var name: String
        var displayPath: String
        var displayParentPath: String
        var source: DirectorySource
        var isFavorite: Bool
        var finderWindowIndex: Int?
        var bonusScore: Double
    }

    private static func rankSearchQuery(
        query: String,
        context: RankingContext,
        canon: (String) -> String,
        finderOrderByCanonical: [String: Int],
        favoriteCanonicals: Set<String>,
        fileManager: FileManager
    ) -> [DirectorySection] {
        var sections: [DirectorySection] = []
        var directPathCanonical: String?

        // 1. Direct path entry when typing `/...` or `~/...`
        var directChildren: [String] = []
        if let direct = PathUtilities.resolveDirectPath(query, homeDirectory: context.homeDirectory, fileManager: fileManager) {
            let c = canon(direct.path)
            directPathCanonical = c
            let item = DirectoryItem(
                path: direct.path,
                canonicalPath: c,
                displayParentPath: PathUtilities.abbreviatedParentPath(for: direct.path, homeDirectory: context.homeDirectory),
                source: .directPath,
                isFavorite: favoriteCanonicals.contains(c),
                isOpenInFinder: finderOrderByCanonical[c] != nil,
                finderWindowIndex: finderOrderByCanonical[c],
                exists: direct.existsAsDirectory,
                score: 10_000.0
            )
            sections.append(DirectorySection(kind: .directPath, items: [item]))

            // Single-level direct path completion for immediate subdirectories (zero crawling).
            directChildren = immediateDirectPathCompletions(
                rawQuery: query,
                normalizedPath: direct.path,
                existsAsDirectory: direct.existsAsDirectory,
                fileManager: fileManager
            )
        }

        // Normalize full home-prefix direct paths (`/Users/<user>/...` -> `~/...`) so fuzzy matching
        // against abbreviated `displayPath` works identically for both `~/` and `/Users/<user>/`.
        let matchQuery: String
        if PathUtilities.isDirectPathQuery(query) {
            let normHome = PathUtilities.normalizePath(context.homeDirectory, homeDirectory: context.homeDirectory)
            let hadTrailingSlash = query.hasSuffix("/")
            let abbreviated = PathUtilities.abbreviateHome(query, homeDirectory: normHome)
            if hadTrailingSlash && !abbreviated.hasSuffix("/") {
                matchQuery = abbreviated + "/"
            } else {
                matchQuery = abbreviated
            }
        } else {
            matchQuery = query
        }

        // 2. Build deduplicated priority pool (Finder + Favorites + History + zoxide)
        var priorityPool: [String: CandidateAggregate] = [:]
        priorityPool.reserveCapacity(
            context.finderWindows.count + context.favorites.count + context.globalHistory.count + context.zoxideEntries.count
        )

        func mergeCandidate(path: String, source: DirectorySource, bonus: Double, finderIdx: Int? = nil, preferredName: String? = nil) {
            let normalized = PathUtilities.normalizePath(path, homeDirectory: context.homeDirectory)
            guard !normalized.isEmpty else { return }
            let c = canon(normalized)
            if c == directPathCanonical { return }

            if var existing = priorityPool[c] {
                existing.bonusScore += bonus
                if source.mergePriority > existing.source.mergePriority {
                    existing.source = source
                    existing.path = normalized
                }
                if let finderIdx, existing.finderWindowIndex == nil {
                    existing.finderWindowIndex = finderIdx
                }
                if favoriteCanonicals.contains(c) {
                    existing.isFavorite = true
                }
                priorityPool[c] = existing
            } else {
                let name = preferredName ?? PathUtilities.folderName(for: normalized)
                let displayPath = PathUtilities.abbreviateHome(normalized, homeDirectory: context.homeDirectory)
                let parent = PathUtilities.abbreviatedParentPath(for: normalized, homeDirectory: context.homeDirectory)
                priorityPool[c] = CandidateAggregate(
                    path: normalized,
                    canonicalPath: c,
                    name: name,
                    displayPath: displayPath,
                    displayParentPath: parent,
                    source: source,
                    isFavorite: favoriteCanonicals.contains(c),
                    finderWindowIndex: finderIdx ?? finderOrderByCanonical[c],
                    bonusScore: bonus
                )
            }
        }

        if context.filterMode != .favorites {
            for (idx, p) in context.finderWindows.enumerated() {
                mergeCandidate(path: p, source: .finder, bonus: 68.0 - Double(min(idx, 10)) * 3.0, finderIdx: idx)
            }
            for childPath in directChildren {
                mergeCandidate(path: childPath, source: .directPath, bonus: 45.0)
            }
        }

        if context.filterMode != .history {
            for fav in context.favorites {
                mergeCandidate(path: fav.path, source: .favorite, bonus: 58.0, preferredName: fav.name)
            }
        }

        if context.filterMode != .favorites {
            for entry in context.perAppHistory {
                let frec = min(entry.frecency(referenceDate: context.referenceDate), 80.0)
                mergeCandidate(path: entry.path, source: .recentApp, bonus: 40.0 + frec * 0.6)
            }
            for entry in context.globalHistory {
                let frec = min(entry.frecency(referenceDate: context.referenceDate), 80.0)
                mergeCandidate(path: entry.path, source: .recentGlobal, bonus: 26.0 + frec * 0.45)
            }
            for entry in context.recentFinderHistory {
                let frec = min(entry.frecency(referenceDate: context.referenceDate), 60.0)
                mergeCandidate(path: entry.path, source: .recentGlobal, bonus: 20.0 + frec * 0.35)
            }
            for entry in context.zoxideEntries {
                let zBonus = 16.0 + min(entry.score, 120.0) * 0.3
                mergeCandidate(path: entry.path, source: .zoxide, bonus: zBonus)
            }
        }

        var scored: [DirectoryItem] = []
        scored.reserveCapacity(context.maxSearchResults * 2)

        for (_, agg) in priorityPool {
            guard let m = FuzzyMatcher.match(query: matchQuery, name: agg.name, displayPath: agg.displayPath) else {
                continue
            }
            scored.append(
                DirectoryItem(
                    path: agg.path,
                    canonicalPath: agg.canonicalPath,
                    name: agg.name,
                    displayParentPath: agg.displayParentPath,
                    source: agg.source,
                    isFavorite: agg.isFavorite,
                    isOpenInFinder: agg.finderWindowIndex != nil,
                    finderWindowIndex: agg.finderWindowIndex,
                    score: m.score + agg.bonusScore,
                    matchedNameIndices: m.matchedNameIndices,
                    matchedPathIndices: m.matchedPathIndices
                )
            )
        }

        // 3. Ultra-fast scan over Tinycast FileIndex directories:
        //    Phase A: byte-level subsequence pre-filter + fast score-only pass (zero highlight allocations).
        //    Phase B: compute full character highlight indices ONLY for the top K winners!
        if context.filterMode == .all && !context.tinycastDirectories.isEmpty {
            let lowerQuery = matchQuery.lowercased()
            let tokenStrings = lowerQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let isPureASCIIQuery = lowerQuery.utf8.allSatisfy { $0 < 0x80 }
            let asciiTokens: [[UInt8]] = isPureASCIIQuery ? tokenStrings.map { Array($0.utf8) } : []
            let unicodeTokens: [[Character]] = isPureASCIIQuery ? [] : tokenStrings.map(Array.init)
            let hasSlashToken = lowerQuery.contains("/")
            let nowEpoch = context.referenceDate.timeIntervalSince1970

            let topLimit = max(context.maxSearchResults, 50)
            let dirs = context.tinycastDirectories
            // Bounded top-K buffer: avoids O(N log N) sorting & Unicode string compares across 7,000+ losers!
            var topTinycast: [(idx: Int, score: Double, pathLen: Int)] = []
            topTinycast.reserveCapacity(topLimit + 1)
            var minTopScore = -Double.infinity
            var scratch = FuzzyMatcher.ScratchBuffer()

            for i in 0..<dirs.count {
                let dir = dirs[i]
                if !priorityPool.isEmpty && priorityPool[dir.canonicalPath] != nil {
                    continue
                }
                if let directPathCanonical, dir.canonicalPath == directPathCanonical {
                    continue
                }

                let baseScore: Double
                if isPureASCIIQuery {
                    guard fastMatchesAllTokensUTF8(tokens: asciiTokens, bytes: dir.lowercaseDisplayPathUTF8) else {
                        continue
                    }
                    // UTF-8 self-synchronizing property: ASCII bytes (< 0x80) never collide with
                    // multi-byte UTF-8 sequences (>= 0x80), so byte-level fastScore works on ALL
                    // UTF-8 paths (including CJK folders) in Phase A without Character decoding!
                    guard let s = FuzzyMatcher.fastScore(
                        lowerTokensASCII: asciiTokens,
                        hasSlashToken: hasSlashToken,
                        name: dir.name,
                        displayPath: dir.displayPath,
                        scratch: &scratch
                    ) else {
                        continue
                    }
                    baseScore = s
                } else {
                    guard fastMatchesAllTokens(tokens: unicodeTokens, lowercasePath: dir.lowercaseDisplayPath) else {
                        continue
                    }
                    guard let m = FuzzyMatcher.match(query: matchQuery, name: dir.name, displayPath: dir.displayPath) else {
                        continue
                    }
                    baseScore = m.score
                }

                var recencyBoost = 0.0
                if dir.modifiedAt > 0 {
                    let ageDays = max(0, (nowEpoch - dir.modifiedAt) / 86400.0)
                    if ageDays < 1 { recencyBoost = 6.0 }
                    else if ageDays < 7 { recencyBoost = 3.5 }
                    else if ageDays < 30 { recencyBoost = 1.5 }
                }

                let totalScore = baseScore + recencyBoost
                let pathLen = dir.path.utf8.count

                // O(1) fast rejection once buffer is full and score cannot enter top-K.
                if topTinycast.count == topLimit && totalScore < minTopScore {
                    continue
                }

                // Binary insert into descending top-K buffer (max size 50 -> <= 6 comparisons).
                var lo = 0
                var hi = topTinycast.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    let existing = topTinycast[mid]
                    let isBetter: Bool
                    if totalScore != existing.score {
                        isBetter = totalScore > existing.score
                    } else if pathLen != existing.pathLen {
                        isBetter = pathLen < existing.pathLen
                    } else {
                        isBetter = dir.path < dirs[existing.idx].path
                    }
                    if isBetter {
                        hi = mid
                    } else {
                        lo = mid + 1
                    }
                }
                if lo < topLimit {
                    topTinycast.insert((idx: i, score: totalScore, pathLen: pathLen), at: lo)
                    if topTinycast.count > topLimit {
                        topTinycast.removeLast()
                    }
                    if topTinycast.count == topLimit {
                        minTopScore = topTinycast[topLimit - 1].score
                    }
                }
            }

            // Compute full highlight indices only for the surviving top candidates
            for candidate in topTinycast {
                let dir = dirs[candidate.idx]
                let m = FuzzyMatcher.match(query: matchQuery, name: dir.name, displayPath: dir.displayPath)
                scored.append(
                    DirectoryItem(
                        path: dir.path,
                        canonicalPath: dir.canonicalPath,
                        name: dir.name,
                        displayParentPath: dir.displayParentPath,
                        source: .tinycast,
                        isFavorite: false,
                        isOpenInFinder: false,
                        finderWindowIndex: nil,
                        score: candidate.score,
                        matchedNameIndices: m?.matchedNameIndices ?? [],
                        matchedPathIndices: m?.matchedPathIndices ?? []
                    )
                )
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.path.count != rhs.path.count {
                return lhs.path.count < rhs.path.count
            }
            return lhs.path < rhs.path
        }

        let limited = Array(scored.prefix(context.maxSearchResults))
        if !limited.isEmpty {
            sections.append(DirectorySection(kind: .searchResults, items: limited))
        }

        return sections
    }

    /// Performs a single-directory lookup when typing an explicit `/` or `~/` path so users get
    /// immediate subdirectory completion without any background crawler.
    private static func immediateDirectPathCompletions(
        rawQuery: String,
        normalizedPath: String,
        existsAsDirectory: Bool,
        fileManager: FileManager
    ) -> [String] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let listDir: String
        let prefixFilter: String

        if existsAsDirectory && (trimmed.hasSuffix("/") || trimmed == "~" || trimmed == "/") {
            listDir = normalizedPath
            prefixFilter = ""
        } else {
            let parent = (normalizedPath as NSString).deletingLastPathComponent
            guard !parent.isEmpty else { return [] }
            listDir = parent
            prefixFilter = (normalizedPath as NSString).lastPathComponent.lowercased()
        }

        let url = URL(fileURLWithPath: listDir)
        guard let urls = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: prefixFilter.hasPrefix(".") ? [] : [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [String] = []
        results.reserveCapacity(min(urls.count, 30))
        for childURL in urls {
            let name = childURL.lastPathComponent
            if !prefixFilter.isEmpty && !name.lowercased().hasPrefix(prefixFilter) {
                continue
            }
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: childURL.path, isDirectory: &isDir), isDir.boolValue {
                results.append(childURL.path)
                if results.count >= 30 { break }
            }
        }
        return results
    }

    @inline(__always)
    private static func fastMatchesAllTokensUTF8(tokens: [[UInt8]], bytes: [UInt8]) -> Bool {
        for token in tokens {
            let count = token.count
            guard count > 0 else { continue }
            var idx = 0
            let target = token[0]
            var cur = target
            for b in bytes {
                if b == cur {
                    idx += 1
                    if idx == count { break }
                    cur = token[idx]
                }
            }
            if idx < count {
                return false
            }
        }
        return true
    }

    @inline(__always)
    private static func fastMatchesAllTokens(tokens: [[Character]], lowercasePath: String) -> Bool {
        for token in tokens {
            var idx = 0
            let count = token.count
            guard count > 0 else { continue }
            for ch in lowercasePath {
                if ch == token[idx] {
                    idx += 1
                    if idx == count { break }
                }
            }
            if idx < count {
                return false
            }
        }
        return true
    }
}
