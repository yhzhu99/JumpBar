import Foundation

/// Result of matching a fuzzy query against a folder name and/or display path.
public struct FuzzyMatchResult: Equatable, Sendable {
    public let score: Double
    /// Character indices matched within the folder's basename (`name`).
    public let matchedNameIndices: [Int]
    /// Character indices matched within the full abbreviated display path.
    public let matchedPathIndices: [Int]

    public init(score: Double, matchedNameIndices: [Int], matchedPathIndices: [Int]) {
        self.score = score
        self.matchedNameIndices = matchedNameIndices
        self.matchedPathIndices = matchedPathIndices
    }
}

/// High-speed Sublime/fzf/Listary-grade fuzzy matcher optimized for directory names and paths.
///
/// Performance design:
/// - Zero-allocation fast path for 1-character queries (O(T) linear scan, ~100 ns per candidate).
/// - Pure-ASCII UTF-8 byte path with flat 1D buffers for `qCount >= 2` (eliminates nested 2D arrays
///   and `Character` grapheme overhead on the 99% ASCII path case).
/// - Full Unicode `Character` fallback when non-ASCII bytes are present (CJK/accented paths).
/// - Supports multi-token space-separated queries (`"proj jump"` -> `~/projects/yhzhu99/JumpBar`).
public enum FuzzyMatcher {
    /// Scores `query` against a directory's basename and abbreviated display path.
    /// Returns `nil` when the query does not match.
    public static func match(query: String, name: String, displayPath: String) -> FuzzyMatchResult? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return FuzzyMatchResult(score: 0, matchedNameIndices: [], matchedPathIndices: [])
        }

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return nil }

        if tokens.count == 1 {
            return matchSingleToken(tokens[0], name: name, displayPath: displayPath)
        }

        var totalScore: Double = 0
        var pathHitSet = Set<Int>()
        var nameHitSet = Set<Int>()

        for token in tokens {
            guard let res = matchSingleToken(token, name: name, displayPath: displayPath) else {
                return nil
            }
            totalScore += res.score
            pathHitSet.formUnion(res.matchedPathIndices)
            nameHitSet.formUnion(res.matchedNameIndices)
        }

        return FuzzyMatchResult(
            score: totalScore / Double(tokens.count) + Double(tokens.count - 1) * 8.0,
            matchedNameIndices: nameHitSet.sorted(),
            matchedPathIndices: pathHitSet.sorted()
        )
    }

    /// Reusable scratch buffers avoiding per-candidate heap allocations when scoring thousands of folders.
    public struct ScratchBuffer {
        var prevDP: [Double] = []
        var currDP: [Double] = []
        var prevRun: [Int] = []
        var currRun: [Int] = []
        var prevFirstZero: [Bool] = []
        var currFirstZero: [Bool] = []

        public init() {}

        mutating func prepare(capacity: Int) {
            if prevDP.count < capacity {
                prevDP = [Double](repeating: -1e9, count: capacity)
                currDP = [Double](repeating: -1e9, count: capacity)
                prevRun = [Int](repeating: 0, count: capacity)
                currRun = [Int](repeating: 0, count: capacity)
                prevFirstZero = [Bool](repeating: false, count: capacity)
                currFirstZero = [Bool](repeating: false, count: capacity)
            }
        }
    }

    /// Ultra-fast score-only path used to pre-rank thousands of Tinycast directories before computing
    /// matched character highlight indices only for the top visible results.
    public static func fastScore(
        lowerTokensASCII: [[UInt8]],
        hasSlashToken: Bool,
        name: String,
        displayPath: String,
        scratch: inout ScratchBuffer
    ) -> Double? {
        if lowerTokensASCII.count == 1 {
            return fastScoreSingleASCII(
                queryBytes: lowerTokensASCII[0],
                containsSlash: hasSlashToken,
                name: name,
                displayPath: displayPath,
                scratch: &scratch
            )
        }

        var totalScore: Double = 0
        for tokenBytes in lowerTokensASCII {
            let containsSlash = tokenBytes.contains(0x2F)
            guard let s = fastScoreSingleASCII(
                queryBytes: tokenBytes,
                containsSlash: containsSlash,
                name: name,
                displayPath: displayPath,
                scratch: &scratch
            ) else {
                return nil
            }
            totalScore += s
        }
        return totalScore / Double(lowerTokensASCII.count) + Double(lowerTokensASCII.count - 1) * 8.0
    }

    private static func fastScoreSingleASCII(
        queryBytes: [UInt8],
        containsSlash: Bool,
        name: String,
        displayPath: String,
        scratch: inout ScratchBuffer
    ) -> Double? {
        let qCount = queryBytes.count
        guard qCount > 0 else { return nil }

        var bestNameScore: Double?
        if !containsSlash {
            if let ns = scoreASCIIScoreOnly(query: queryBytes, target: name, isBasename: true, scratch: &scratch) {
                bestNameScore = ns + 42.0
            }
        }
        let pathScore = scoreASCIIScoreOnly(query: queryBytes, target: displayPath, isBasename: false, scratch: &scratch)

        if let ns = bestNameScore, let ps = pathScore {
            return max(ns, ps)
        }
        return bestNameScore ?? pathScore
    }

    private static func matchSingleToken(_ token: String, name: String, displayPath: String) -> FuzzyMatchResult? {
        let containsSlash = token.contains("/")

        let isAllASCII = token.utf8.allSatisfy { $0 < 0x80 }
            && name.utf8.allSatisfy { $0 < 0x80 }
            && displayPath.utf8.allSatisfy { $0 < 0x80 }

        if isAllASCII {
            let qBytes = Array(token.utf8).map(asciiLower)
            guard !qBytes.isEmpty else { return nil }

            var bestNameScore: Double?
            var bestNameIndices: [Int] = []
            if !containsSlash, let nameRes = scoreASCIIWithIndices(query: qBytes, target: name, isBasename: true) {
                bestNameScore = nameRes.score + 42.0
                bestNameIndices = nameRes.indices
            }
            let pathRes = scoreASCIIWithIndices(query: qBytes, target: displayPath, isBasename: false)
            return combineNameAndPath(
                bestNameScore: bestNameScore,
                bestNameIndices: bestNameIndices,
                pathRes: pathRes,
                nameCount: name.utf8.count,
                displayPathCount: displayPath.utf8.count,
                name: name,
                displayPath: displayPath
            )
        }

        // Full Unicode fallback for CJK / accented folder names & queries
        let qChars = Array(token.lowercased())
        guard !qChars.isEmpty else { return nil }

        var bestNameScore: Double?
        var bestNameIndices: [Int] = []
        if !containsSlash, let nameRes = scoreUnicodeString(queryChars: qChars, target: name, isBasename: true) {
            bestNameScore = nameRes.score + 42.0
            bestNameIndices = nameRes.indices
        }
        let pathRes = scoreUnicodeString(queryChars: qChars, target: displayPath, isBasename: false)
        return combineNameAndPath(
            bestNameScore: bestNameScore,
            bestNameIndices: bestNameIndices,
            pathRes: pathRes,
            nameCount: name.count,
            displayPathCount: displayPath.count,
            name: name,
            displayPath: displayPath
        )
    }

    private static func combineNameAndPath(
        bestNameScore: Double?,
        bestNameIndices: [Int],
        pathRes: (score: Double, indices: [Int])?,
        nameCount: Int,
        displayPathCount: Int,
        name: String,
        displayPath: String
    ) -> FuzzyMatchResult? {
        guard bestNameScore != nil || pathRes != nil else { return nil }

        if let nameScore = bestNameScore {
            if let pathRes, pathRes.score > nameScore {
                return FuzzyMatchResult(
                    score: pathRes.score,
                    matchedNameIndices: projectPathMatchesToName(
                        pathIndices: pathRes.indices,
                        name: name,
                        displayPath: displayPath,
                        nameCount: nameCount,
                        displayPathCount: displayPathCount
                    ),
                    matchedPathIndices: pathRes.indices
                )
            }
            let pathOffset = max(0, displayPathCount - nameCount)
            let projectedPath = bestNameIndices.map { $0 + pathOffset }
            return FuzzyMatchResult(
                score: nameScore,
                matchedNameIndices: bestNameIndices,
                matchedPathIndices: projectedPath
            )
        } else if let pathRes {
            return FuzzyMatchResult(
                score: pathRes.score,
                matchedNameIndices: projectPathMatchesToName(
                    pathIndices: pathRes.indices,
                    name: name,
                    displayPath: displayPath,
                    nameCount: nameCount,
                    displayPathCount: displayPathCount
                ),
                matchedPathIndices: pathRes.indices
            )
        }
        return nil
    }

    private static func projectPathMatchesToName(
        pathIndices: [Int],
        name: String,
        displayPath: String,
        nameCount: Int,
        displayPathCount: Int
    ) -> [Int] {
        guard !name.isEmpty, displayPath.hasSuffix(name) else { return [] }
        let start = displayPathCount - nameCount
        return pathIndices.compactMap { idx in
            idx >= start ? (idx - start) : nil
        }
    }

    // MARK: - ASCII Fast Path (Zero 2D Arrays, Zero-Alloc 1-Char Path)

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b &+ 32) : b
    }

    @inline(__always)
    private static func isASCIIUpper(_ b: UInt8) -> Bool {
        b >= 65 && b <= 90
    }

    @inline(__always)
    private static func isASCIILower(_ b: UInt8) -> Bool {
        b >= 97 && b <= 122
    }

    @inline(__always)
    private static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 48 && b <= 57
    }

    @inline(__always)
    private static func asciiBoundaryBonus(at i: Int, byte c: UInt8, prev: UInt8, isBasename: Bool, lastSlash: Int) -> Double {
        var bonus = 0.0
        if i == 0 {
            bonus = 20.0
        } else if prev == 0x2F { // '/'
            bonus = 24.0
        } else if prev == 0x2D || prev == 0x5F || prev == 0x20 || prev == 0x2E { // '-', '_', ' ', '.'
            bonus = 16.0
        } else if isASCIIUpper(c) && isASCIILower(prev) {
            bonus = 15.0
        } else if isASCIIDigit(c) && !isASCIIDigit(prev) {
            bonus = 10.0
        }
        if !isBasename && i > lastSlash {
            bonus += 6.0
        }
        return bonus
    }

    /// Zero-allocation ASCII score-only scorer reusing caller's `ScratchBuffer`.
    private static func scoreASCIIScoreOnly(
        query: [UInt8],
        target: String,
        isBasename: Bool,
        scratch: inout ScratchBuffer
    ) -> Double? {
        if let result = target.utf8.withContiguousStorageIfAvailable({ tBuf in
            scoreASCIIScoreOnlyBuffer(query: query, tBuf: tBuf, isBasename: isBasename, scratch: &scratch)
        }) {
            return result
        }
        var copy = target
        return copy.withUTF8 { tBuf in
            scoreASCIIScoreOnlyBuffer(query: query, tBuf: tBuf, isBasename: isBasename, scratch: &scratch)
        }
    }

    private static func scoreASCIIScoreOnlyBuffer(
        query: [UInt8],
        tBuf: UnsafeBufferPointer<UInt8>,
        isBasename: Bool,
        scratch: inout ScratchBuffer
    ) -> Double? {
        let qCount = query.count
        let tCount = tBuf.count
        guard qCount > 0, qCount <= tCount else { return nil }

        // Zero-allocation 1-character fast path
        if qCount == 1 {
            let q0 = query[0]
            var lastSlash = -1
            if !isBasename {
                for i in 0..<tCount where tBuf[i] == 0x2F { lastSlash = i }
            }
            var best = -1e9
            var matched = false
            for i in 0..<tCount {
                let c = tBuf[i]
                if asciiLower(c) == q0 {
                    matched = true
                    let prev: UInt8 = (i > 0) ? tBuf[i - 1] : 0
                    let b = asciiBoundaryBonus(at: i, byte: c, prev: prev, isBasename: isBasename, lastSlash: lastSlash)
                    let leadPenalty = Double(i) * (isBasename ? 0.6 : 0.15)
                    var s = 12.0 + b - leadPenalty
                    if i == 0 { s += isBasename ? 24.0 : 8.0 }
                    if s > best { best = s }
                }
            }
            guard matched else { return nil }
            if tCount == 1 { return 220.0 + (isBasename ? 30.0 : 0.0) }
            return best - Double(tCount - 1) * (isBasename ? 0.35 : 0.08)
        }

        // Fast linear subsequence rejection gate
        var qi = 0
        for ti in 0..<tCount where asciiLower(tBuf[ti]) == query[qi] {
            qi += 1
            if qi == qCount { break }
        }
        guard qi == qCount else { return nil }

        if qCount == tCount {
            return 220.0 + (isBasename ? 30.0 : 0.0)
        }

        var lastSlash = -1
        if !isBasename {
            for i in 0..<tCount where tBuf[i] == 0x2F { lastSlash = i }
        }

        scratch.prepare(capacity: tCount)
        let negInf = -1e9
        let q0 = query[0]
        for t in 0..<tCount {
            let c = tBuf[t]
            if asciiLower(c) == q0 {
                let prevByte: UInt8 = (t > 0) ? tBuf[t - 1] : 0
                let b = asciiBoundaryBonus(at: t, byte: c, prev: prevByte, isBasename: isBasename, lastSlash: lastSlash)
                scratch.prevDP[t] = 12.0 + b - Double(t) * (isBasename ? 0.6 : 0.15)
                scratch.prevRun[t] = 1
                scratch.prevFirstZero[t] = (t == 0)
            } else {
                scratch.prevDP[t] = negInf
                scratch.prevRun[t] = 0
                scratch.prevFirstZero[t] = false
            }
        }

        let gapWeight = isBasename ? 1.2 : 0.45

        for q in 1..<qCount {
            let qc = query[q]
            for i in 0..<tCount {
                scratch.currDP[i] = negInf
                scratch.currRun[i] = 0
                scratch.currFirstZero[i] = false
            }

            var bestPrevScore = negInf
            var bestPrevT = -1

            for t in q..<tCount {
                let candPrevT = t - 1
                if scratch.prevDP[candPrevT] > bestPrevScore {
                    bestPrevScore = scratch.prevDP[candPrevT]
                    bestPrevT = candPrevT
                }

                guard asciiLower(tBuf[t]) == qc else { continue }

                let prevByte: UInt8 = (t > 0) ? tBuf[t - 1] : 0
                let b = asciiBoundaryBonus(at: t, byte: tBuf[t], prev: prevByte, isBasename: isBasename, lastSlash: lastSlash)

                var bestHere = negInf
                var chosenRun = 1
                var chosenFirstZero = false

                if scratch.prevDP[t - 1] > negInf {
                    let nextRun = scratch.prevRun[t - 1] + 1
                    let consecBonus = 14.0 + Double(min(nextRun, 6)) * 3.0
                    let s = scratch.prevDP[t - 1] + 10.0 + consecBonus + b * 0.5
                    if s > bestHere {
                        bestHere = s
                        chosenRun = nextRun
                        chosenFirstZero = scratch.prevFirstZero[t - 1]
                    }
                }

                if bestPrevT >= 0 && bestPrevT < t - 1 {
                    let gap = t - bestPrevT - 1
                    let s = bestPrevScore + 10.0 + b - Double(gap) * gapWeight
                    if s > bestHere {
                        bestHere = s
                        chosenRun = 1
                        chosenFirstZero = scratch.prevFirstZero[bestPrevT]
                    }
                }

                if bestPrevT >= 0 && t > q {
                    let scanStart = max(q - 1, t - 12)
                    for pt in scanStart..<(t - 1) where scratch.prevDP[pt] > negInf {
                        let gap = t - pt - 1
                        let s = scratch.prevDP[pt] + 10.0 + b - Double(gap) * gapWeight
                        if s > bestHere {
                            bestHere = s
                            chosenRun = 1
                            chosenFirstZero = scratch.prevFirstZero[pt]
                        }
                    }
                }

                scratch.currDP[t] = bestHere
                scratch.currRun[t] = chosenRun
                scratch.currFirstZero[t] = chosenFirstZero
            }

            swap(&scratch.prevDP, &scratch.currDP)
            swap(&scratch.prevRun, &scratch.currRun)
            swap(&scratch.prevFirstZero, &scratch.currFirstZero)
        }

        var finalScore = negInf
        var startedAtZero = false
        for t in (qCount - 1)..<tCount {
            if scratch.prevDP[t] > finalScore {
                finalScore = scratch.prevDP[t]
                startedAtZero = scratch.prevFirstZero[t]
            }
        }
        guard finalScore > negInf / 2 else { return nil }

        if startedAtZero {
            finalScore += isBasename ? 24.0 : 8.0
        }
        finalScore -= Double(tCount - qCount) * (isBasename ? 0.35 : 0.08)
        return finalScore
    }

    /// Flat 1D ASCII scorer returning optimal matched character indices for UI highlights.
    private static func scoreASCIIWithIndices(
        query: [UInt8],
        target: String,
        isBasename: Bool
    ) -> (score: Double, indices: [Int])? {
        let qCount = query.count
        var targetUTF8 = target
        return targetUTF8.withUTF8 { tBuf -> (score: Double, indices: [Int])? in
            let tCount = tBuf.count
            guard qCount > 0, qCount <= tCount else { return nil }

            // Zero-allocation 1-character fast path
            if qCount == 1 {
                let q0 = query[0]
                var lastSlash = -1
                if !isBasename {
                    for i in 0..<tCount where tBuf[i] == 0x2F { lastSlash = i }
                }
                var bestScore = -1e9
                var bestIndex = -1
                for i in 0..<tCount {
                    let c = tBuf[i]
                    if asciiLower(c) == q0 {
                        let prev: UInt8 = (i > 0) ? tBuf[i - 1] : 0
                        let b = asciiBoundaryBonus(at: i, byte: c, prev: prev, isBasename: isBasename, lastSlash: lastSlash)
                        let leadPenalty = Double(i) * (isBasename ? 0.6 : 0.15)
                        var s = 12.0 + b - leadPenalty
                        if i == 0 { s += isBasename ? 24.0 : 8.0 }
                        if s > bestScore {
                            bestScore = s
                            bestIndex = i
                        }
                    }
                }
                guard bestIndex >= 0 else { return nil }
                if tCount == 1 { return (220.0 + (isBasename ? 30.0 : 0.0), [0]) }
                return (bestScore - Double(tCount - 1) * (isBasename ? 0.35 : 0.08), [bestIndex])
            }

            // Fast rejection gate
            var qi = 0
            for ti in 0..<tCount where asciiLower(tBuf[ti]) == query[qi] {
                qi += 1
                if qi == qCount { break }
            }
            guard qi == qCount else { return nil }

            if qCount == tCount {
                return (220.0 + (isBasename ? 30.0 : 0.0), Array(0..<tCount))
            }

            var lastSlash = -1
            if !isBasename {
                for i in 0..<tCount where tBuf[i] == 0x2F { lastSlash = i }
            }

            let negInf = -1e9
            var prevDP = [Double](repeating: negInf, count: tCount)
            var currDP = [Double](repeating: negInf, count: tCount)
            var prevRun = [Int](repeating: 0, count: tCount)
            var currRun = [Int](repeating: 0, count: tCount)
            var prevIdx = [Int](repeating: -1, count: qCount * tCount)

            let q0 = query[0]
            for t in 0..<tCount where asciiLower(tBuf[t]) == q0 {
                let prevByte: UInt8 = (t > 0) ? tBuf[t - 1] : 0
                let b = asciiBoundaryBonus(at: t, byte: tBuf[t], prev: prevByte, isBasename: isBasename, lastSlash: lastSlash)
                prevDP[t] = 12.0 + b - Double(t) * (isBasename ? 0.6 : 0.15)
                prevRun[t] = 1
            }

            let gapWeight = isBasename ? 1.2 : 0.45

            for q in 1..<qCount {
                let qc = query[q]
                let rowOffset = q * tCount
                for i in 0..<tCount {
                    currDP[i] = negInf
                    currRun[i] = 0
                }

                var bestPrevScore = negInf
                var bestPrevT = -1

                for t in q..<tCount {
                    let candPrevT = t - 1
                    if prevDP[candPrevT] > bestPrevScore {
                        bestPrevScore = prevDP[candPrevT]
                        bestPrevT = candPrevT
                    }

                    guard asciiLower(tBuf[t]) == qc else { continue }

                    let prevByte: UInt8 = (t > 0) ? tBuf[t - 1] : 0
                    let b = asciiBoundaryBonus(at: t, byte: tBuf[t], prev: prevByte, isBasename: isBasename, lastSlash: lastSlash)

                    var bestHere = negInf
                    var chosenPrev = -1
                    var chosenRun = 1

                    if prevDP[t - 1] > negInf {
                        let nextRun = prevRun[t - 1] + 1
                        let consecBonus = 14.0 + Double(min(nextRun, 6)) * 3.0
                        let s = prevDP[t - 1] + 10.0 + consecBonus + b * 0.5
                        if s > bestHere {
                            bestHere = s
                            chosenPrev = t - 1
                            chosenRun = nextRun
                        }
                    }

                    if bestPrevT >= 0 && bestPrevT < t - 1 {
                        let gap = t - bestPrevT - 1
                        let s = bestPrevScore + 10.0 + b - Double(gap) * gapWeight
                        if s > bestHere {
                            bestHere = s
                            chosenPrev = bestPrevT
                            chosenRun = 1
                        }
                    }

                    if bestPrevT >= 0 && t > q {
                        let scanStart = max(q - 1, t - 16)
                        for pt in scanStart..<(t - 1) where prevDP[pt] > negInf {
                            let gap = t - pt - 1
                            let s = prevDP[pt] + 10.0 + b - Double(gap) * gapWeight
                            if s > bestHere {
                                bestHere = s
                                chosenPrev = pt
                                chosenRun = 1
                            }
                        }
                    }

                    currDP[t] = bestHere
                    currRun[t] = chosenRun
                    prevIdx[rowOffset + t] = chosenPrev
                }

                swap(&prevDP, &currDP)
                swap(&prevRun, &currRun)
            }

            var finalScore = negInf
            var endT = -1
            for t in (qCount - 1)..<tCount {
                if prevDP[t] > finalScore {
                    finalScore = prevDP[t]
                    endT = t
                }
            }
            guard endT >= 0, finalScore > negInf / 2 else { return nil }

            var indices = [Int](repeating: 0, count: qCount)
            var curT = endT
            for q in stride(from: qCount - 1, through: 0, by: -1) {
                indices[q] = curT
                curT = prevIdx[q * tCount + curT]
            }

            if indices.first == 0 {
                finalScore += isBasename ? 24.0 : 8.0
            }
            finalScore -= Double(tCount - qCount) * (isBasename ? 0.35 : 0.08)
            return (score: finalScore, indices: indices)
        }
    }

    // MARK: - Unicode Fallback (Flat 1D Buffers)

    private static func scoreUnicodeString(
        queryChars: [Character],
        target: String,
        isBasename: Bool
    ) -> (score: Double, indices: [Int])? {
        let origChars = Array(target)
        let tCount = origChars.count
        let qCount = queryChars.count
        guard qCount <= tCount, qCount > 0 else { return nil }

        let lowerChars = Array(target.lowercased())

        var qi = 0
        for ti in 0..<tCount where lowerChars[ti] == queryChars[qi] {
            qi += 1
            if qi == qCount { break }
        }
        guard qi == qCount else { return nil }

        if qCount == tCount {
            return (score: 220.0 + (isBasename ? 30.0 : 0.0), indices: Array(0..<tCount))
        }

        var lastSlashIndex = -1
        if !isBasename {
            for i in 0..<tCount where origChars[i] == "/" { lastSlashIndex = i }
        }

        var boundaryBonus = [Double](repeating: 0.0, count: tCount)
        for i in 0..<tCount {
            let c = origChars[i]
            if i == 0 {
                boundaryBonus[i] = 20.0
            } else {
                let prev = origChars[i - 1]
                if prev == "/" {
                    boundaryBonus[i] = 24.0
                } else if prev == "-" || prev == "_" || prev == " " || prev == "." {
                    boundaryBonus[i] = 16.0
                } else if c.isUppercase && prev.isLowercase {
                    boundaryBonus[i] = 15.0
                } else if c.isNumber && !prev.isNumber {
                    boundaryBonus[i] = 10.0
                }
            }
            if !isBasename && i > lastSlashIndex {
                boundaryBonus[i] += 6.0
            }
        }

        if qCount == 1 {
            var bestScore = -1e9
            var bestIdx = -1
            for t in 0..<tCount where lowerChars[t] == queryChars[0] {
                var s = 12.0 + boundaryBonus[t] - Double(t) * (isBasename ? 0.6 : 0.15)
                if t == 0 { s += isBasename ? 24.0 : 8.0 }
                if s > bestScore {
                    bestScore = s
                    bestIdx = t
                }
            }
            guard bestIdx >= 0 else { return nil }
            return (bestScore - Double(tCount - 1) * (isBasename ? 0.35 : 0.08), [bestIdx])
        }

        let negInf = -1e9
        var prevDP = [Double](repeating: negInf, count: tCount)
        var currDP = [Double](repeating: negInf, count: tCount)
        var prevRun = [Int](repeating: 0, count: tCount)
        var currRun = [Int](repeating: 0, count: tCount)
        var prevIdx = [Int](repeating: -1, count: qCount * tCount)

        for t in 0..<tCount where lowerChars[t] == queryChars[0] {
            prevDP[t] = 12.0 + boundaryBonus[t] - Double(t) * (isBasename ? 0.6 : 0.15)
            prevRun[t] = 1
        }

        let gapWeight = isBasename ? 1.2 : 0.45

        for q in 1..<qCount {
            let qc = queryChars[q]
            let rowOffset = q * tCount
            for i in 0..<tCount {
                currDP[i] = negInf
                currRun[i] = 0
            }

            var bestPrevScore = negInf
            var bestPrevT = -1

            for t in q..<tCount {
                let candPrevT = t - 1
                if prevDP[candPrevT] > bestPrevScore {
                    bestPrevScore = prevDP[candPrevT]
                    bestPrevT = candPrevT
                }
                guard lowerChars[t] == qc else { continue }

                var bestHere = negInf
                var chosenPrev = -1
                var chosenRun = 1

                if prevDP[t - 1] > negInf {
                    let nextRun = prevRun[t - 1] + 1
                    let consecBonus = 14.0 + Double(min(nextRun, 6)) * 3.0
                    let s = prevDP[t - 1] + 10.0 + consecBonus + boundaryBonus[t] * 0.5
                    if s > bestHere {
                        bestHere = s
                        chosenPrev = t - 1
                        chosenRun = nextRun
                    }
                }

                if bestPrevT >= 0 && bestPrevT < t - 1 {
                    let gap = t - bestPrevT - 1
                    let s = bestPrevScore + 10.0 + boundaryBonus[t] - Double(gap) * gapWeight
                    if s > bestHere {
                        bestHere = s
                        chosenPrev = bestPrevT
                        chosenRun = 1
                    }
                }

                if bestPrevT >= 0 && t > q {
                    let scanStart = max(q - 1, t - 16)
                    for pt in scanStart..<(t - 1) where prevDP[pt] > negInf {
                        let gap = t - pt - 1
                        let s = prevDP[pt] + 10.0 + boundaryBonus[t] - Double(gap) * gapWeight
                        if s > bestHere {
                            bestHere = s
                            chosenPrev = pt
                            chosenRun = 1
                        }
                    }
                }

                currDP[t] = bestHere
                currRun[t] = chosenRun
                prevIdx[rowOffset + t] = chosenPrev
            }

            swap(&prevDP, &currDP)
            swap(&prevRun, &currRun)
        }

        var finalScore = negInf
        var endT = -1
        for t in (qCount - 1)..<tCount {
            if prevDP[t] > finalScore {
                finalScore = prevDP[t]
                endT = t
            }
        }
        guard endT >= 0, finalScore > negInf / 2 else { return nil }

        var indices = [Int](repeating: 0, count: qCount)
        var curT = endT
        for q in stride(from: qCount - 1, through: 0, by: -1) {
            indices[q] = curT
            curT = prevIdx[q * tCount + curT]
        }

        if indices.first == 0 {
            finalScore += isBasename ? 24.0 : 8.0
        }
        finalScore -= Double(tCount - qCount) * (isBasename ? 0.35 : 0.08)
        return (score: finalScore, indices: indices)
    }
}
