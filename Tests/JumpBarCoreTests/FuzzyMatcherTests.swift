import Foundation
import Testing
@testable import JumpBarCore

@Suite("Fuzzy Matcher")
struct FuzzyMatcherTests {
    @Test("Ranks exact and prefix basename matches above deep path matches")
    func ranksBasenameAboveDeepPath() throws {
        let exact = try #require(FuzzyMatcher.match(
            query: "jumpbar",
            name: "JumpBar",
            displayPath: "~/projects/yhzhu99/JumpBar"
        ))
        let deep = try #require(FuzzyMatcher.match(
            query: "jumpbar",
            name: "Resources",
            displayPath: "~/projects/JumpBar/Assets/Resources"
        ))
        #expect(exact.score > deep.score)
        #expect(exact.matchedNameIndices == [0, 1, 2, 3, 4, 5, 6])
    }

    @Test("Prefers camelCase and word-boundary matches")
    func camelCaseBoundaries() throws {
        let jb = try #require(FuzzyMatcher.match(
            query: "jb",
            name: "JumpBar",
            displayPath: "~/projects/JumpBar"
        ))
        let scattered = try #require(FuzzyMatcher.match(
            query: "jb",
            name: "jubilant",
            displayPath: "~/projects/jubilant"
        ))
        #expect(jb.score > scattered.score)
        #expect(jb.matchedNameIndices == [0, 4])
    }

    @Test("Supports multi-token path queries")
    func multiTokenMatching() {
        let hit = FuzzyMatcher.match(
            query: "proj jump",
            name: "JumpBar",
            displayPath: "~/projects/yhzhu99/JumpBar"
        )
        #expect(hit != nil)
        #expect(hit?.matchedNameIndices == [0, 1, 2, 3])

        let miss = FuzzyMatcher.match(
            query: "proj nonexistent",
            name: "JumpBar",
            displayPath: "~/projects/yhzhu99/JumpBar"
        )
        #expect(miss == nil)
    }

    @Test("Exact basename matches always outrank longer substring matches even for long filenames")
    func exactMatchBeatsLongerSubstring() throws {
        let exact = try #require(FuzzyMatcher.match(
            query: "readme.md",
            name: "README.md",
            displayPath: "~/projects/JumpBar/README.md"
        ))
        let longerPrefix = try #require(FuzzyMatcher.match(
            query: "readme.md",
            name: "TRANSCRIBE_README.md",
            displayPath: "~/projects/JumpBar/TRANSCRIBE_README.md"
        ))
        let longerSuffix = try #require(FuzzyMatcher.match(
            query: "readme.md",
            name: "README_zh.md",
            displayPath: "~/projects/JumpBar/README_zh.md"
        ))
        #expect(exact.score > longerPrefix.score)
        #expect(exact.score > longerSuffix.score)
        #expect(exact.matchedNameIndices == Array(0..<9))
    }

    @Test("Returns nil when subsequence does not exist")
    func nonMatchingReturnsNil() {
        #expect(FuzzyMatcher.match(query: "xyz", name: "Desktop", displayPath: "~/Desktop") == nil)
    }
}
