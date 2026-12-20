import Foundation

/// Inputs combined by `DirectoryRanker` to produce categorized or fuzzy-ranked file & folder results.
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
    public let tinycastIndex: TinycastIndexSnapshot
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
        tinycastIndex: TinycastIndexSnapshot = .empty,
        tinycastDirectories: [IndexedDirectory]? = nil,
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
        if let dirs = tinycastDirectories, tinycastIndex.isEmpty {
            self.tinycastIndex = TinycastIndexSnapshot(directories: dirs, files: [], fileLowerNameArena: [])
        } else {
            self.tinycastIndex = tinycastIndex
        }
        self.homeDirectory = homeDirectory
        self.referenceDate = referenceDate
        self.maxSearchResults = maxSearchResults
    }
}

/// Unified ranker combining Finder windows, Favorites, History, zoxide, Tinycast Files + Folders, and direct paths.
public enum DirectoryRanker {
    /// Produces display sections for either empty-query categorized mode or fuzzy-search mode.
    public static func rank(context: RankingContext, fileManager: FileManager = .default) -> [DirectorySection] {
        let whitespaceTrimmed = context.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeQuery = PathUtilities.isDirectPathQuery(context.query)
            ? context.query.trimmingCharacters(in: .newlines)
            : whitespaceTrimmed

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

        if whitespaceTrimmed.isEmpty {
            return rankEmptyQuery(
                context: context,
                canon: canon,
                finderOrderByCanonical: finderOrderByCanonical,
                favoriteCanonicals: favoriteCanonicals
            )
        }

        return rankSearchQuery(
            query: activeQuery,
            context: context,
            canon: canon,
            finderOrderByCanonical: finderOrderByCanonical,
            favoriteCanonicals: favoriteCanonicals,
            fileManager: fileManager
        )
    }

    // MARK: - Empty Query Categorized Mode (Curated Folders Only)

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
                    isDirectory: true,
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
                    isDirectory: true,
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
                    isDirectory: true,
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
                    isDirectory: true,
                    source: info.source,
                    isFavorite: favoriteCanonicals.contains(c),
                    isOpenInFinder: finderOrderByCanonical[c] != nil,
                    finderWindowIndex: finderOrderByCanonical[c],
                    score: info.score
                )
            }
    }

    // MARK: - Unified Files + Folders Fuzzy Query Mode

    private struct CandidateAggregate {
        var path: String
        var canonicalPath: String
        var name: String
        var displayPath: String
        var displayParentPath: String
        var isDirectory: Bool
        var source: DirectorySource
        var isFavorite: Bool
        var finderWindowIndex: Int?
        var bonusScore: Double
    }

    private struct TopHit {
        let isFile: Bool
        let index: Int
        let score: Double
        let pathLen: Int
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

        // 1. Direct path entry when typing `/...` or `~/...` (resolves both directories and files)
        var directChildren: [(path: String, isDirectory: Bool)] = []
        if let direct = PathUtilities.resolveDirectPath(query, homeDirectory: context.homeDirectory, fileManager: fileManager) {
            let c = canon(direct.path)
            directPathCanonical = c
            let existsAny = direct.existsAsDirectory || direct.existsAsFile || direct.isIndeterminate
            let isDir = direct.existsAsFile ? false : true
            let item = DirectoryItem(
                path: direct.path,
                canonicalPath: c,
                displayParentPath: PathUtilities.abbreviatedParentPath(for: direct.path, homeDirectory: context.homeDirectory),
                isDirectory: isDir,
                source: .directPath,
                isFavorite: isDir && favoriteCanonicals.contains(c),
                isOpenInFinder: isDir && finderOrderByCanonical[c] != nil,
                finderWindowIndex: isDir ? finderOrderByCanonical[c] : nil,
                exists: existsAny,
                score: 10_000.0
            )
            sections.append(DirectorySection(kind: .directPath, items: [item]))

            directChildren = immediateDirectPathCompletions(
                rawQuery: query,
                normalizedPath: direct.path,
                existsAsDirectory: direct.existsAsDirectory,
                homeDirectory: context.homeDirectory,
                fileManager: fileManager
            )
        }

        // Normalize full home-prefix direct paths (`/Users/<user>/...` -> `~/...`)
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

        // 2. Build deduplicated priority pool (Finder + Favorites + History + zoxide + direct children)
        var priorityPool: [String: CandidateAggregate] = [:]
        priorityPool.reserveCapacity(
            context.finderWindows.count + context.favorites.count + context.globalHistory.count
                + context.zoxideEntries.count + directChildren.count
        )

        func mergeCandidate(
            path: String,
            isDirectory: Bool = true,
            source: DirectorySource,
            bonus: Double,
            finderIdx: Int? = nil,
            preferredName: String? = nil
        ) {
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
                if isDirectory && favoriteCanonicals.contains(c) {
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
                    isDirectory: isDirectory,
                    source: source,
                    isFavorite: isDirectory && favoriteCanonicals.contains(c),
                    finderWindowIndex: isDirectory ? (finderIdx ?? finderOrderByCanonical[c]) : nil,
                    bonusScore: bonus
                )
            }
        }

        if context.filterMode != .favorites {
            for (idx, p) in context.finderWindows.enumerated() {
                mergeCandidate(path: p, isDirectory: true, source: .finder, bonus: 68.0 - Double(min(idx, 10)) * 3.0, finderIdx: idx)
            }
            for child in directChildren {
                mergeCandidate(
                    path: child.path,
                    isDirectory: child.isDirectory,
                    source: .directPath,
                    bonus: child.isDirectory ? 46.0 : 42.0
                )
            }
        }

        if context.filterMode != .history {
            for fav in context.favorites {
                mergeCandidate(path: fav.path, isDirectory: true, source: .favorite, bonus: 58.0, preferredName: fav.name)
            }
        }

        if context.filterMode != .favorites {
            for entry in context.perAppHistory {
                let frec = min(entry.frecency(referenceDate: context.referenceDate), 80.0)
                mergeCandidate(path: entry.path, isDirectory: true, source: .recentApp, bonus: 40.0 + frec * 0.6)
            }
            for entry in context.globalHistory {
                let frec = min(entry.frecency(referenceDate: context.referenceDate), 80.0)
                mergeCandidate(path: entry.path, isDirectory: true, source: .recentGlobal, bonus: 26.0 + frec * 0.45)
            }
            for entry in context.recentFinderHistory {
                let frec = min(entry.frecency(referenceDate: context.referenceDate), 60.0)
                mergeCandidate(path: entry.path, isDirectory: true, source: .recentGlobal, bonus: 20.0 + frec * 0.35)
            }
            for entry in context.zoxideEntries {
                let zBonus = 16.0 + min(entry.score, 120.0) * 0.3
                mergeCandidate(path: entry.path, isDirectory: true, source: .zoxide, bonus: zBonus)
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
                    isDirectory: agg.isDirectory,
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

        // 3. Blazing-fast unified Tinycast scan over ALL 65k+ directories AND files (< 10–15 ms!).
        let tcIndex = context.tinycastIndex
        if context.filterMode == .all && !tcIndex.isEmpty {
            let topLimit = max(context.maxSearchResults, 50)
            let dirs = tcIndex.directories
            let files = tcIndex.files
            let arena = tcIndex.fileLowerNameArena

            let lowerQuery = matchQuery.lowercased()
            let tokenStrings = lowerQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let isPureASCIIQuery = lowerQuery.utf8.allSatisfy { $0 < 0x80 }
            let tokenUTF8: [[UInt8]] = tokenStrings.map { Array($0.utf8) }
            let tokenScalars: [[UInt32]] = isPureASCIIQuery ? [] : tokenStrings.map { $0.unicodeScalars.map(\.value) }
            let tokenScalarUTF8Runs: [[[UInt8]]] = isPureASCIIQuery ? [] : tokenStrings.map { tok in
                tok.unicodeScalars.map { Array(String($0).utf8) }
            }
            let hasSlashToken = lowerQuery.contains("/")
            let nowEpoch = context.referenceDate.timeIntervalSince1970

            var topHits: [TopHit] = []
            topHits.reserveCapacity(topLimit + 1)
            var minTopScore = -Double.infinity
            var scratch = FuzzyMatcher.ScratchBuffer()

            @inline(__always)
            func recencyBonus(mtime: TimeInterval) -> Double {
                guard mtime > 0 else { return 0 }
                let ageDays = max(0, (nowEpoch - mtime) / 86400.0)
                if ageDays < 1 { return 6.0 }
                if ageDays < 7 { return 3.5 }
                if ageDays < 30 { return 1.5 }
                return 0
            }

            @inline(__always)
            func insertTopHit(_ hit: TopHit) {
                if topHits.count == topLimit && hit.score < minTopScore {
                    return
                }
                var lo = 0
                var hi = topHits.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    let existing = topHits[mid]
                    let isBetter: Bool
                    if hit.score != existing.score {
                        isBetter = hit.score > existing.score
                    } else if hit.isFile != existing.isFile {
                        // Gentle tie-break favoring folders when scores tie exactly
                        isBetter = !hit.isFile
                    } else if hit.pathLen != existing.pathLen {
                        isBetter = hit.pathLen < existing.pathLen
                    } else {
                        isBetter = hit.index < existing.index
                    }
                    if isBetter { hi = mid } else { lo = mid + 1 }
                }
                if lo < topLimit {
                    topHits.insert(hit, at: lo)
                    if topHits.count > topLimit {
                        topHits.removeLast()
                    }
                    if topHits.count == topLimit {
                        minTopScore = topHits[topLimit - 1].score
                    }
                }
            }

            // 3A. Score all Tinycast directories (~7.8k) — gentle +2.0 tie-break bonus over cold files.
            let hasPriority = !priorityPool.isEmpty
            for i in 0..<dirs.count {
                let dir = dirs[i]
                if hasPriority && priorityPool[dir.canonicalPath] != nil { continue }
                if let directPathCanonical, dir.canonicalPath == directPathCanonical { continue }

                let baseScore: Double
                if isPureASCIIQuery {
                    guard fastMatchesAllTokensUTF8(tokens: tokenUTF8, bytes: dir.lowercaseDisplayPathUTF8) else {
                        continue
                    }
                    guard let s = FuzzyMatcher.fastScore(
                        lowerTokensASCII: tokenUTF8,
                        hasSlashToken: hasSlashToken,
                        name: dir.name,
                        displayPath: dir.displayPath,
                        scratch: &scratch
                    ) else { continue }
                    baseScore = s
                } else {
                    guard fastMatchesAllTokensScalarRuns(tokenRuns: tokenScalarUTF8Runs, bytes: dir.lowercaseDisplayPathUTF8) else {
                        continue
                    }
                    guard let s = FuzzyMatcher.fastScoreUnicode(
                        lowerTokenScalars: tokenScalars,
                        hasSlashToken: hasSlashToken,
                        name: dir.name,
                        displayPath: dir.displayPath,
                        scratch: &scratch
                    ) else { continue }
                    baseScore = s
                }

                let total = baseScore + recencyBonus(mtime: dir.modifiedAt) + 2.0
                insertTopHit(TopHit(isFile: false, index: i, score: total, pathLen: dir.path.utf8.count))
            }

            // 3B. Score all Tinycast files (~57.9k) using cache-friendly arena + parent-dir pre-filtering!
            if !files.isEmpty && !tokenUTF8.isEmpty {
                arena.withUnsafeBufferPointer { arenaBuf in
                    if tokenStrings.count == 1 && !hasSlashToken {
                        // Fast Mode 1: Single-token filename query (e.g., "s", "pdf", "invoice", "readme")
                        let qBytes = tokenUTF8[0]
                        if isPureASCIIQuery {
                            for i in 0..<files.count {
                                let f = files[i]
                                let off = Int(f.lowerNameOffset)
                                let len = Int(f.lowerNameLength)
                                guard fastMatchesSliceUTF8(token: qBytes, arena: arenaBuf, offset: off, length: len) else {
                                    continue
                                }
                                guard let s = FuzzyMatcher.fastScoreBasenameASCII(
                                    queryBytes: qBytes,
                                    name: f.name,
                                    scratch: &scratch
                                ) else { continue }
                                let total = s + recencyBonus(mtime: f.modifiedAt)
                                if topHits.count == topLimit && total < minTopScore { continue }
                                let pIdx = Int(f.parentDirIndex)
                                guard pIdx >= 0, pIdx < dirs.count else { continue }
                                let parentLen = dirs[pIdx].path.utf8.count
                                insertTopHit(TopHit(isFile: true, index: i, score: total, pathLen: parentLen + 1 + f.name.utf8.count))
                            }
                        } else {
                            // Unicode single-token query (e.g., CJK or accented filenames) —
                            // contiguous per-scalar UTF-8 pre-filter + zero-alloc scalar scorer (< 3 ms across 57k files!).
                            let qScalarRuns = tokenScalarUTF8Runs[0]
                            let qScalars = tokenScalars[0]
                            let minByteLen = qBytes.count
                            for i in 0..<files.count {
                                let f = files[i]
                                let off = Int(f.lowerNameOffset)
                                let len = Int(f.lowerNameLength)
                                guard len >= minByteLen,
                                      fastMatchesSliceScalarRuns(scalarRuns: qScalarRuns, arena: arenaBuf, offset: off, length: len) else {
                                    continue
                                }
                                guard let s = FuzzyMatcher.fastScoreBasenameUnicode(
                                    queryScalars: qScalars,
                                    name: f.name,
                                    scratch: &scratch
                                ) else { continue }
                                let total = s + recencyBonus(mtime: f.modifiedAt)
                                if topHits.count == topLimit && total < minTopScore { continue }
                                let pIdx = Int(f.parentDirIndex)
                                guard pIdx >= 0, pIdx < dirs.count else { continue }
                                let parentLen = dirs[pIdx].path.utf8.count
                                insertTopHit(TopHit(isFile: true, index: i, score: total, pathLen: parentLen + 1 + f.name.utf8.count))
                            }
                        }
                    } else if tokenStrings.count == 1 && hasSlashToken {
                        // Fast Mode 2: Slash path-segment query (e.g., "docs/arch", "yhzhu/readme", "~/Desktop/rep")
                        // Pre-score matching parent directories ONCE (<1.5ms), then score matching filenames without
                        // allocating per-file displayPath strings or re-scoring the parent directory!
                        let rawToken = tokenStrings[0]
                        if let slashIdx = rawToken.lastIndex(of: "/") {
                            let parentPart = String(rawToken[..<slashIdx])
                            let leafPart = String(rawToken[rawToken.index(after: slashIdx)...])
                            let parentBytes = Array(parentPart.utf8)
                            let leafBytes = Array(leafPart.utf8)
                            let parentIsASCII = parentPart.utf8.allSatisfy { $0 < 0x80 }
                            let leafIsASCII = leafPart.utf8.allSatisfy { $0 < 0x80 }
                            let parentScalars: [UInt32] = parentIsASCII ? [] : parentPart.unicodeScalars.map(\.value)
                            let parentScalarRuns: [[UInt8]] = parentIsASCII ? [] : parentPart.unicodeScalars.map { Array(String($0).utf8) }
                            let leafScalars: [UInt32] = leafIsASCII ? [] : leafPart.unicodeScalars.map(\.value)
                            let leafScalarRuns: [[UInt8]] = leafIsASCII ? [] : leafPart.unicodeScalars.map { Array(String($0).utf8) }

                            // Pre-filter parent dirs cheaply (<0.3 ms), then lazily compute & cache parent
                            // DP score ONLY for directories that actually contain a file matching `leafPart`!
                            var dirMatchesParent = [Bool](repeating: false, count: dirs.count)
                            var matchedDirCount = 0
                            for dIdx in 0..<dirs.count {
                                if parentBytes.isEmpty {
                                    dirMatchesParent[dIdx] = true
                                    matchedDirCount += 1
                                } else if parentIsASCII {
                                    if fastMatchesSingleUTF8(token: parentBytes, bytes: dirs[dIdx].lowercaseDisplayPathUTF8) {
                                        dirMatchesParent[dIdx] = true
                                        matchedDirCount += 1
                                    }
                                } else {
                                    if fastMatchesScalarRuns(scalarRuns: parentScalarRuns, bytes: dirs[dIdx].lowercaseDisplayPathUTF8) {
                                        dirMatchesParent[dIdx] = true
                                        matchedDirCount += 1
                                    }
                                }
                            }

                            if matchedDirCount > 0 {
                                // Sentinel: -2e9 = uncomputed, -1e9 = did not match
                                var dirParentScore = [Double](repeating: -2e9, count: dirs.count)

                                @inline(__always)
                                func parentScore(for dIdx: Int) -> Double {
                                    let cached = dirParentScore[dIdx]
                                    if cached > -1.5e9 { return cached }
                                    if parentBytes.isEmpty {
                                        dirParentScore[dIdx] = 0
                                        return 0
                                    }
                                    let d = dirs[dIdx]
                                    let computed: Double?
                                    // Always score parent as a path segment (`hasSlashToken: true`) so
                                    // Mode 2 never double-dips basename exact-match bonuses against exact folders.
                                    if parentIsASCII {
                                        computed = FuzzyMatcher.fastScore(
                                            lowerTokensASCII: [parentBytes],
                                            hasSlashToken: true,
                                            name: d.name,
                                            displayPath: d.displayPath,
                                            scratch: &scratch
                                        )
                                    } else {
                                        computed = FuzzyMatcher.fastScoreUnicode(
                                            lowerTokenScalars: [parentScalars],
                                            hasSlashToken: true,
                                            name: d.name,
                                            displayPath: d.displayPath,
                                            scratch: &scratch
                                        )
                                    }
                                    let val = computed ?? -1e9
                                    dirParentScore[dIdx] = val
                                    return val
                                }

                                for i in 0..<files.count {
                                    let f = files[i]
                                    let pIdx = Int(f.parentDirIndex)
                                    guard pIdx >= 0, pIdx < dirs.count, dirMatchesParent[pIdx] else { continue }

                                    let combined: Double
                                    if leafBytes.isEmpty {
                                        let pScore = parentScore(for: pIdx)
                                        guard pScore > -1e8 else { continue }
                                        combined = pScore * 0.90 + recencyBonus(mtime: f.modifiedAt)
                                    } else {
                                        let off = Int(f.lowerNameOffset)
                                        let len = Int(f.lowerNameLength)
                                        let leafScore: Double
                                        if leafIsASCII {
                                            guard fastMatchesSliceUTF8(token: leafBytes, arena: arenaBuf, offset: off, length: len) else {
                                                continue
                                            }
                                            guard let ls = FuzzyMatcher.fastScoreBasenameASCII(
                                                queryBytes: leafBytes,
                                                name: f.name,
                                                scratch: &scratch
                                            ) else { continue }
                                            leafScore = ls
                                        } else {
                                            guard fastMatchesSliceScalarRuns(scalarRuns: leafScalarRuns, arena: arenaBuf, offset: off, length: len) else {
                                                continue
                                            }
                                            guard let ls = FuzzyMatcher.fastScoreBasenameUnicode(
                                                queryScalars: leafScalars,
                                                name: f.name,
                                                scratch: &scratch
                                            ) else { continue }
                                            leafScore = ls
                                        }
                                        let pScore = parentScore(for: pIdx)
                                        guard pScore > -1e8 else { continue }
                                        combined = leafScore + pScore * 0.30 + recencyBonus(mtime: f.modifiedAt)
                                    }
                                    if topHits.count == topLimit && combined < minTopScore { continue }
                                    let parentLen = dirs[pIdx].path.utf8.count
                                    insertTopHit(TopHit(isFile: true, index: i, score: combined, pathLen: parentLen + 1 + f.name.utf8.count))
                                }
                            }
                        }
                    } else {
                        // Fast Mode 3: Multi-token query (e.g., "wx readme", "docs/arch md", "jumpbar swift")
                        // Supports both slash tokens (splitting parentPart / leafPart) and Unicode scalar-run prefilters.
                        let tCount = min(tokenUTF8.count, 32)
                        let fullMask: UInt32 = (tCount == 32) ? UInt32.max : ((UInt32(1) << tCount) &- 1)

                        var isSlashTok = [Bool](repeating: false, count: tCount)
                        var slashParentUTF8 = [[UInt8]](repeating: [], count: tCount)
                        var slashLeafUTF8 = [[UInt8]](repeating: [], count: tCount)
                        var slashParentRuns = [[[UInt8]]](repeating: [], count: tCount)
                        var slashLeafRuns = [[[UInt8]]](repeating: [], count: tCount)

                        for tk in 0..<tCount {
                            let tok = tokenStrings[tk]
                            if let slashIdx = tok.lastIndex(of: "/") {
                                isSlashTok[tk] = true
                                let pStr = String(tok[..<slashIdx])
                                let lStr = String(tok[tok.index(after: slashIdx)...])
                                slashParentUTF8[tk] = Array(pStr.utf8)
                                slashLeafUTF8[tk] = Array(lStr.utf8)
                                if !isPureASCIIQuery {
                                    slashParentRuns[tk] = pStr.unicodeScalars.map { Array(String($0).utf8) }
                                    slashLeafRuns[tk] = lStr.unicodeScalars.map { Array(String($0).utf8) }
                                }
                            }
                        }

                        var dirMask = [UInt32](repeating: 0, count: dirs.count)
                        var dirSlashParentMask = [UInt32](repeating: 0, count: dirs.count)
                        for dIdx in 0..<dirs.count {
                            let dBytes = dirs[dIdx].lowercaseDisplayPathUTF8
                            var mask: UInt32 = 0
                            var sMask: UInt32 = 0
                            for tk in 0..<tCount {
                                let matchedFull: Bool
                                if isPureASCIIQuery {
                                    matchedFull = fastMatchesSingleUTF8(token: tokenUTF8[tk], bytes: dBytes)
                                } else {
                                    matchedFull = fastMatchesScalarRuns(scalarRuns: tokenScalarUTF8Runs[tk], bytes: dBytes)
                                }
                                if matchedFull {
                                    mask |= (UInt32(1) << tk)
                                }
                                if isSlashTok[tk] {
                                    let pMatched: Bool
                                    if slashParentUTF8[tk].isEmpty {
                                        pMatched = true
                                    } else if isPureASCIIQuery {
                                        pMatched = fastMatchesSingleUTF8(token: slashParentUTF8[tk], bytes: dBytes)
                                    } else {
                                        pMatched = fastMatchesScalarRuns(scalarRuns: slashParentRuns[tk], bytes: dBytes)
                                    }
                                    if pMatched {
                                        sMask |= (UInt32(1) << tk)
                                    }
                                }
                            }
                            dirMask[dIdx] = mask
                            dirSlashParentMask[dIdx] = sMask
                        }

                        @inline(__always)
                        func matchesFilenameToken(_ tk: Int, off: Int, len: Int) -> Bool {
                            if isSlashTok[tk] {
                                if slashLeafUTF8[tk].isEmpty { return true }
                                if isPureASCIIQuery {
                                    return fastMatchesSliceUTF8(token: slashLeafUTF8[tk], arena: arenaBuf, offset: off, length: len)
                                }
                                return fastMatchesSliceScalarRuns(scalarRuns: slashLeafRuns[tk], arena: arenaBuf, offset: off, length: len)
                            } else {
                                if isPureASCIIQuery {
                                    return fastMatchesSliceUTF8(token: tokenUTF8[tk], arena: arenaBuf, offset: off, length: len)
                                }
                                return fastMatchesSliceScalarRuns(scalarRuns: tokenScalarUTF8Runs[tk], arena: arenaBuf, offset: off, length: len)
                            }
                        }

                        // Evaluate files: any token not already matched by parent directory MUST match via filename
                        // (or parentPart + leafPart for slash tokens).
                        for i in 0..<files.count {
                            let f = files[i]
                            let pIdx = Int(f.parentDirIndex)
                            guard pIdx >= 0, pIdx < dirs.count else { continue }
                            let missingMask = fullMask & ~dirMask[pIdx]
                            let off = Int(f.lowerNameOffset)
                            let len = Int(f.lowerNameLength)

                            if missingMask != 0 {
                                var allMissingMatched = true
                                var mBits = missingMask
                                while mBits != 0 {
                                    let tk = mBits.trailingZeroBitCount
                                    mBits &= (mBits &- 1)
                                    if isSlashTok[tk] && ((dirSlashParentMask[pIdx] & (UInt32(1) << tk)) == 0) {
                                        allMissingMatched = false
                                        break
                                    }
                                    if !matchesFilenameToken(tk, off: off, len: len) {
                                        allMissingMatched = false
                                        break
                                    }
                                }
                                guard allMissingMatched else { continue }
                            } else {
                                // All tokens already matched parent dir: require the last token (or its leaf)
                                // to also hit the filename so folder-pair queries don't flood unrelated sibling files.
                                guard matchesFilenameToken(tCount - 1, off: off, len: len) else {
                                    continue
                                }
                            }

                            let displayPath = tcIndex.displayPath(for: f)
                            let s: Double
                            if isPureASCIIQuery {
                                guard let fs = FuzzyMatcher.fastScore(
                                    lowerTokensASCII: tokenUTF8,
                                    hasSlashToken: hasSlashToken,
                                    name: f.name,
                                    displayPath: displayPath,
                                    scratch: &scratch
                                ) else { continue }
                                s = fs
                            } else {
                                guard let fs = FuzzyMatcher.fastScoreUnicode(
                                    lowerTokenScalars: tokenScalars,
                                    hasSlashToken: hasSlashToken,
                                    name: f.name,
                                    displayPath: displayPath,
                                    scratch: &scratch
                                ) else { continue }
                                s = fs
                            }
                            let total = s + recencyBonus(mtime: f.modifiedAt)
                            if topHits.count == topLimit && total < minTopScore { continue }
                            let parentLen = dirs[pIdx].path.utf8.count
                            insertTopHit(TopHit(isFile: true, index: i, score: total, pathLen: parentLen + 1 + f.name.utf8.count))
                        }
                    }
                }
            }

            // 3C. Materialize full paths & character highlight indices ONLY for the top <= 50 winners,
            // deduplicating intra-index canonical paths (e.g., symlinked roots pointing to the same tree).
            var seenTinycastCanonicals = Set<String>()
            seenTinycastCanonicals.reserveCapacity(topHits.count)
            for hit in topHits {
                if !hit.isFile {
                    let dir = dirs[hit.index]
                    guard seenTinycastCanonicals.insert(dir.canonicalPath).inserted else { continue }
                    let m = FuzzyMatcher.match(query: matchQuery, name: dir.name, displayPath: dir.displayPath)
                    scored.append(
                        DirectoryItem(
                            path: dir.path,
                            canonicalPath: dir.canonicalPath,
                            name: dir.name,
                            displayParentPath: dir.displayParentPath,
                            isDirectory: true,
                            source: .tinycast,
                            isFavorite: false,
                            isOpenInFinder: false,
                            finderWindowIndex: nil,
                            score: hit.score,
                            matchedNameIndices: m?.matchedNameIndices ?? [],
                            matchedPathIndices: m?.matchedPathIndices ?? []
                        )
                    )
                } else {
                    let f = files[hit.index]
                    let fullPath = tcIndex.fullPath(for: f)
                    var isDir = false
                    var canonPath = tcIndex.canonicalPath(for: f)
                    // Promote symlinks pointing to directories (which Tinycast indexes as non-dir nodes)
                    // without touching TCC-protected user folders during passive search typing.
                    if !PathUtilities.isTCCProtectedUserPath(fullPath, homeDirectory: context.homeDirectory)
                        && PathUtilities.isSymlinkToDirectory(fullPath) {
                        isDir = true
                        canonPath = PathUtilities.canonicalPath(fullPath, homeDirectory: context.homeDirectory)
                    }
                    if hasPriority && priorityPool[canonPath] != nil { continue }
                    if let directPathCanonical, canonPath == directPathCanonical { continue }
                    guard seenTinycastCanonicals.insert(canonPath).inserted else { continue }
                    let parentDisplay = dirs[Int(f.parentDirIndex)].displayPath
                    let displayPath = tcIndex.displayPath(for: f)
                    let m = FuzzyMatcher.match(query: matchQuery, name: f.name, displayPath: displayPath)
                    scored.append(
                        DirectoryItem(
                            path: fullPath,
                            canonicalPath: canonPath,
                            name: f.name,
                            displayParentPath: parentDisplay,
                            isDirectory: isDir,
                            source: .tinycast,
                            isFavorite: isDir && favoriteCanonicals.contains(canonPath),
                            isOpenInFinder: isDir && finderOrderByCanonical[canonPath] != nil,
                            finderWindowIndex: isDir ? finderOrderByCanonical[canonPath] : nil,
                            score: hit.score,
                            matchedNameIndices: m?.matchedNameIndices ?? [],
                            matchedPathIndices: m?.matchedPathIndices ?? []
                        )
                    )
                }
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            if lhs.path.utf8.count != rhs.path.utf8.count {
                return lhs.path.utf8.count < rhs.path.utf8.count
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
    /// immediate subdirectory AND file completions without any background crawler.
    private static func immediateDirectPathCompletions(
        rawQuery: String,
        normalizedPath: String,
        existsAsDirectory: Bool,
        homeDirectory: String,
        fileManager: FileManager
    ) -> [(path: String, isDirectory: Bool)] {
        let trimmed = rawQuery.trimmingCharacters(in: .newlines)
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

        // Never enumerate TCC-protected user directories (`~/Desktop`, `~/Documents`, `~/Downloads`,
        // `~/Library/CloudStorage`) mid-typing so ungranted builds never pop blocking TCC modals.
        // Tinycast's in-memory index still surfaces matching entries inside these directories.
        guard !PathUtilities.isTCCProtectedUserPath(listDir, homeDirectory: homeDirectory) else {
            return []
        }

        let url = URL(fileURLWithPath: listDir)
        guard let urls = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: prefixFilter.hasPrefix(".") ? [] : [.skipsHiddenFiles]
        ) else {
            return []
        }

        var dirResults: [(path: String, isDirectory: Bool)] = []
        var fileResults: [(path: String, isDirectory: Bool)] = []
        for childURL in urls {
            let name = childURL.lastPathComponent
            if !prefixFilter.isEmpty && !name.lowercased().hasPrefix(prefixFilter) {
                continue
            }
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: childURL.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    dirResults.append((childURL.path, true))
                } else {
                    fileResults.append((childURL.path, false))
                }
            }
            if dirResults.count + fileResults.count >= 40 { break }
        }
        return Array((dirResults + fileResults).prefix(35))
    }

    // MARK: - Byte-Level Subsequence Helpers

    @inline(__always)
    private static func fastMatchesSingleUTF8(token: [UInt8], bytes: [UInt8]) -> Bool {
        let count = token.count
        guard count > 0 else { return true }
        var idx = 0
        var cur = token[0]
        for b in bytes {
            if b == cur {
                idx += 1
                if idx == count { return true }
                cur = token[idx]
            }
        }
        return false
    }

    @inline(__always)
    private static func fastMatchesSliceUTF8(
        token: [UInt8],
        arena: UnsafeBufferPointer<UInt8>,
        offset: Int,
        length: Int
    ) -> Bool {
        let count = token.count
        guard count > 0 else { return true }
        guard offset >= 0, length >= 0, offset <= arena.count, length <= arena.count - offset else {
            return false
        }
        guard count <= length else { return false }
        var idx = 0
        var cur = token[0]
        let end = offset + length
        var pos = offset
        while pos < end {
            if arena[pos] == cur {
                idx += 1
                if idx == count { return true }
                cur = token[idx]
            }
            pos &+= 1
        }
        return false
    }

    @inline(__always)
    private static func fastMatchesAllTokensUTF8(tokens: [[UInt8]], bytes: [UInt8]) -> Bool {
        for token in tokens {
            if !fastMatchesSingleUTF8(token: token, bytes: bytes) {
                return false
            }
        }
        return true
    }

    @inline(__always)
    private static func fastMatchesScalarRuns(scalarRuns: [[UInt8]], bytes: [UInt8]) -> Bool {
        let bCount = bytes.count
        var pos = 0
        for run in scalarRuns {
            let rLen = run.count
            guard rLen > 0 else { continue }
            let first = run[0]
            var found = false
            while pos + rLen <= bCount {
                if bytes[pos] == first {
                    var ok = true
                    var k = 1
                    while k < rLen {
                        if bytes[pos + k] != run[k] { ok = false; break }
                        k &+= 1
                    }
                    if ok {
                        pos &+= rLen
                        found = true
                        break
                    }
                }
                pos &+= 1
            }
            if !found { return false }
        }
        return true
    }

    @inline(__always)
    private static func fastMatchesSliceScalarRuns(
        scalarRuns: [[UInt8]],
        arena: UnsafeBufferPointer<UInt8>,
        offset: Int,
        length: Int
    ) -> Bool {
        guard offset >= 0, length >= 0, offset <= arena.count, length <= arena.count - offset else {
            return false
        }
        let end = offset + length
        var pos = offset
        for run in scalarRuns {
            let rLen = run.count
            guard rLen > 0 else { continue }
            let first = run[0]
            var found = false
            while pos + rLen <= end {
                if arena[pos] == first {
                    var ok = true
                    var k = 1
                    while k < rLen {
                        if arena[pos + k] != run[k] { ok = false; break }
                        k &+= 1
                    }
                    if ok {
                        pos &+= rLen
                        found = true
                        break
                    }
                }
                pos &+= 1
            }
            if !found { return false }
        }
        return true
    }

    @inline(__always)
    private static func fastMatchesAllTokensScalarRuns(tokenRuns: [[[UInt8]]], bytes: [UInt8]) -> Bool {
        for runs in tokenRuns {
            if !fastMatchesScalarRuns(scalarRuns: runs, bytes: bytes) {
                return false
            }
        }
        return true
    }
}
