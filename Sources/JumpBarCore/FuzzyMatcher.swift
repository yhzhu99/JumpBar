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
/// Supports:
/// - Single-token subsequence matching with word-boundary, camelCase, path-separator,
///   exact prefix, consecutive run, and basename bonuses.
/// - Multi-token space-separated queries (e.g., `"proj jump"` matches `~/projects/yhzhu99/JumpBar`),
///   requiring every token to match across the path while boosting basename matches.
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

        // Multi-token query: every token must match somewhere in displayPath (or name).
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

        // Slight bonus when all tokens appear in order along the path.
        return FuzzyMatchResult(
            score: totalScore / Double(tokens.count) + Double(tokens.count - 1) * 8.0,
            matchedNameIndices: nameHitSet.sorted(),
            matchedPathIndices: pathHitSet.sorted()
        )
    }

    private static func matchSingleToken(_ token: String, name: String, displayPath: String) -> FuzzyMatchResult? {
        let qChars = Array(token.lowercased())
        guard !qChars.isEmpty else { return nil }

        let containsSlash = token.contains("/")

        var bestNameScore: Double?
        var bestNameIndices: [Int] = []

        if !containsSlash {
            if let nameRes = scoreString(queryChars: qChars, target: name, isBasename: true) {
                // Strong basename preference so typing "jump" ranks "JumpBar" above "jump/foo/bar".
                bestNameScore = nameRes.score + 42.0
                bestNameIndices = nameRes.indices
            }
        }

        let pathRes = scoreString(queryChars: qChars, target: displayPath, isBasename: false)

        guard bestNameScore != nil || pathRes != nil else {
            return nil
        }

        if let nameScore = bestNameScore {
            if let pathRes, pathRes.score > nameScore {
                return FuzzyMatchResult(
                    score: pathRes.score,
                    matchedNameIndices: projectPathMatchesToName(
                        pathIndices: pathRes.indices,
                        name: name,
                        displayPath: displayPath
                    ),
                    matchedPathIndices: pathRes.indices
                )
            }
            // Project basename indices into the end of displayPath for unified highlighting.
            let pathOffset = max(0, displayPath.count - name.count)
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
                    displayPath: displayPath
                ),
                matchedPathIndices: pathRes.indices
            )
        }

        return nil
    }

    private static func projectPathMatchesToName(
        pathIndices: [Int],
        name: String,
        displayPath: String
    ) -> [Int] {
        guard !name.isEmpty, displayPath.hasSuffix(name) else { return [] }
        let start = displayPath.count - name.count
        return pathIndices.compactMap { idx in
            idx >= start ? (idx - start) : nil
        }
    }

    /// Dynamic-programming optimal alignment scorer for subsequence matching.
    /// Runs in O(Q * T) with fast rejection check first so non-matches exit in nanoseconds.
    private static func scoreString(
        queryChars: [Character],
        target: String,
        isBasename: Bool
    ) -> (score: Double, indices: [Int])? {
        let origChars = Array(target)
        let tCount = origChars.count
        let qCount = queryChars.count
        guard qCount <= tCount, qCount > 0 else { return nil }

        let lowerChars = Array(target.lowercased())

        // Fast linear subsequence rejection gate.
        var qi = 0
        for ti in 0..<tCount where lowerChars[ti] == queryChars[qi] {
            qi += 1
            if qi == qCount { break }
        }
        guard qi == qCount else { return nil }

        // Exact match & prefix fast bonuses.
        let isExact = (qCount == tCount)
        if isExact {
            return (score: 220.0 + (isBasename ? 30.0 : 0.0), indices: Array(0..<tCount))
        }

        // Precompute per-character boundary bonus.
        var boundaryBonus = [Double](repeating: 0.0, count: tCount)
        var lastSlashIndex = -1
        for i in 0..<tCount {
            if origChars[i] == "/" {
                lastSlashIndex = i
            }
        }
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
                    // camelCase boundary (e.g., JumpBar -> 'B')
                    boundaryBonus[i] = 15.0
                } else if c.isNumber && !prev.isNumber {
                    boundaryBonus[i] = 10.0
                }
            }
            if !isBasename && i > lastSlashIndex {
                // Extra bonus for matching inside the final path segment.
                boundaryBonus[i] += 6.0
            }
        }

        // DP tables:
        // best[q][t] = best score matching query[0...q] ending at target[t]
        // consecutive[q][t] = consecutive run length ending at (q, t)
        let negInf = -1e9
        var dp = Array(repeating: Array(repeating: negInf, count: tCount), count: qCount)
        var prevIdx = Array(repeating: Array(repeating: -1, count: tCount), count: qCount)
        var runLen = Array(repeating: Array(repeating: 0, count: tCount), count: qCount)

        // Base row (q = 0)
        for t in 0..<tCount where lowerChars[t] == queryChars[0] {
            let leadPenalty = Double(t) * (isBasename ? 0.6 : 0.15)
            dp[0][t] = 12.0 + boundaryBonus[t] - leadPenalty
            runLen[0][t] = 1
        }

        // Fill remaining rows
        for q in 1..<qCount {
            let qc = queryChars[q]
            var bestPrevScore = negInf
            var bestPrevT = -1

            for t in q..<tCount {
                // Candidate from non-consecutive previous match (t - 1 already considered for bestPrev)
                let candPrevT = t - 1
                if dp[q - 1][candPrevT] > negInf {
                    let scoreAtCand = dp[q - 1][candPrevT]
                    if scoreAtCand > bestPrevScore {
                        bestPrevScore = scoreAtCand
                        bestPrevT = candPrevT
                    }
                }

                guard lowerChars[t] == qc else { continue }

                var bestHere = negInf
                var chosenPrev = -1
                var chosenRun = 1

                // Option 1: Consecutive match from (q - 1, t - 1)
                if dp[q - 1][t - 1] > negInf {
                    let nextRun = runLen[q - 1][t - 1] + 1
                    let consecBonus = 14.0 + Double(min(nextRun, 6)) * 3.0
                    let s = dp[q - 1][t - 1] + 10.0 + consecBonus + boundaryBonus[t] * 0.5
                    if s > bestHere {
                        bestHere = s
                        chosenPrev = t - 1
                        chosenRun = nextRun
                    }
                }

                // Option 2: Best earlier match (with gap penalty)
                if bestPrevT >= 0 && bestPrevT < t - 1 {
                    let gap = t - bestPrevT - 1
                    let gapPenalty = Double(gap) * (isBasename ? 1.2 : 0.45)
                    let s = bestPrevScore + 10.0 + boundaryBonus[t] - gapPenalty
                    if s > bestHere {
                        bestHere = s
                        chosenPrev = bestPrevT
                        chosenRun = 1
                    }
                }

                // Exact scan fallback when gap penalty shifts optimal predecessor from global best
                // (bounded small lookback keeps it fast and accurate for short queries)
                if bestPrevT >= 0 && t > q {
                    let scanStart = max(q - 1, t - 16)
                    for pt in scanStart..<(t - 1) where dp[q - 1][pt] > negInf {
                        let gap = t - pt - 1
                        let gapPenalty = Double(gap) * (isBasename ? 1.2 : 0.45)
                        let s = dp[q - 1][pt] + 10.0 + boundaryBonus[t] - gapPenalty
                        if s > bestHere {
                            bestHere = s
                            chosenPrev = pt
                            chosenRun = 1
                        }
                    }
                }

                dp[q][t] = bestHere
                prevIdx[q][t] = chosenPrev
                runLen[q][t] = chosenRun
            }
        }

        // Pick best ending index in final row
        var finalScore = negInf
        var endT = -1
        for t in (qCount - 1)..<tCount {
            if dp[qCount - 1][t] > finalScore {
                finalScore = dp[qCount - 1][t]
                endT = t
            }
        }
        guard endT >= 0, finalScore > negInf / 2 else { return nil }

        // Backtrack matched indices
        var indices = [Int](repeating: 0, count: qCount)
        var curT = endT
        for q in stride(from: qCount - 1, through: 0, by: -1) {
            indices[q] = curT
            curT = prevIdx[q][curT]
        }

        // Prefix bonus and shorter-name tie-breaker
        if indices.first == 0 {
            finalScore += isBasename ? 24.0 : 8.0
        }
        let unmatchedTail = tCount - qCount
        finalScore -= Double(unmatchedTail) * (isBasename ? 0.35 : 0.08)

        return (score: finalScore, indices: indices)
    }
}
