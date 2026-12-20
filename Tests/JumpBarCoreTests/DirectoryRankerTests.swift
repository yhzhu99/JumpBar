import Foundation
import Testing
@testable import JumpBarCore

@Suite("Directory Ranker")
struct DirectoryRankerTests {
    @Test("Categorizes empty query in Finder -> Favorites -> Recent & Frequent order without duplicates")
    func emptyQueryCategorization() {
        let now = Date()
        let ctx = RankingContext(
            query: "",
            activeAppBundleIdentifier: "com.apple.TextEdit",
            finderWindows: ["/Users/alice/Desktop", "/Users/alice/Downloads"],
            favorites: [
                FavoriteFolder(path: "/Users/alice/Desktop"),
                FavoriteFolder(path: "/Users/alice/Projects")
            ],
            globalHistory: [
                JumpHistoryEntry(path: "/Users/alice/Documents", visitCount: 3, lastVisited: now)
            ],
            perAppHistory: [
                JumpHistoryEntry(path: "/Users/alice/Notes", visitCount: 2, lastVisited: now)
            ],
            zoxideEntries: [
                ZoxideEntry(path: "/Users/alice/Workstation", score: 18.0)
            ],
            homeDirectory: "/Users/alice",
            referenceDate: now
        )

        let sections = DirectoryRanker.rank(context: ctx)
        #expect(sections.map(\.kind) == [.finder, .favorites, .recentAndFrequent])

        #expect(sections[0].items.map(\.name) == ["Desktop", "Downloads"])
        #expect(sections[0].items[0].isFavorite == true)
        #expect(sections[0].items[0].isOpenInFinder == true)

        #expect(sections[1].items.map(\.name) == ["Projects"])
        #expect(sections[2].items.first?.name == "Notes")
        #expect(sections[2].items.first?.source == .recentApp)
        #expect(sections[2].items.contains(where: { $0.source == .zoxide && $0.name == "Workstation" }))
    }

    @Test("History filter merges per-app, global, recently active Finder, and zoxide folders")
    func historyFilterMode() {
        let now = Date()
        let ctx = RankingContext(
            query: "",
            filterMode: .history,
            activeAppBundleIdentifier: "com.apple.TextEdit",
            globalHistory: [JumpHistoryEntry(path: "/Users/alice/Documents", visitCount: 2, lastVisited: now)],
            perAppHistory: [JumpHistoryEntry(path: "/Users/alice/Notes", visitCount: 3, lastVisited: now)],
            recentFinderHistory: [JumpHistoryEntry(path: "/Users/alice/Screenshots", visitCount: 1, lastVisited: now)],
            zoxideEntries: [ZoxideEntry(path: "/Users/alice/Workstation", score: 15.0)],
            homeDirectory: "/Users/alice",
            referenceDate: now
        )

        let sections = DirectoryRanker.rank(context: ctx)
        #expect(sections.map(\.kind) == [.recentAndFrequent])
        let names = sections[0].items.map(\.name)
        #expect(names.first == "Notes")
        #expect(names.contains("Documents"))
        #expect(names.contains("Screenshots"))
        #expect(names.contains("Workstation"))
    }

    @Test("Direct path queries synthesize Direct Path section with immediate subdirectory completions")
    func directPathDetection() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-ranker-\(UUID().uuidString)", isDirectory: true)
        let subDir = tmpDir.appendingPathComponent("AlphaFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let existingCtx = RankingContext(query: tmpDir.path + "/")
        let existingSections = DirectoryRanker.rank(context: existingCtx)
        #expect(existingSections.first?.kind == .directPath)
        #expect(existingSections.first?.items.first?.exists == true)
        let allItems = existingSections.flatMap(\.items)
        #expect(allItems.contains(where: { $0.name == "AlphaFolder" }))

        let missingCtx = RankingContext(query: tmpDir.path + "/does-not-exist-xyz")
        let missingSections = DirectoryRanker.rank(context: missingCtx)
        #expect(missingSections.first?.kind == .directPath)
        #expect(missingSections.first?.items.first?.exists == false)

        // P1-8 regression: full home-prefix direct paths (`/Users/<user>/...`) match abbreviated `~/...` completions
        let fullHomeCtx = RankingContext(
            query: tmpDir.path + "/",
            homeDirectory: tmpDir.path
        )
        let fullHomeSections = DirectoryRanker.rank(context: fullHomeCtx)
        let fullHomeItems = fullHomeSections.flatMap(\.items)
        #expect(fullHomeItems.contains(where: { $0.name == "AlphaFolder" }))

        let fullHomePrefixCtx = RankingContext(
            query: tmpDir.path + "/Alp",
            homeDirectory: tmpDir.path
        )
        let fullHomePrefixItems = DirectoryRanker.rank(context: fullHomePrefixCtx).flatMap(\.items)
        #expect(fullHomePrefixItems.contains(where: { $0.name == "AlphaFolder" }))
    }

    @Test("Single-character fuzzy query across 10,000 Tinycast directories uses fast path cleanly")
    func singleCharQueryFastPath() {
        var dirs: [IndexedDirectory] = []
        dirs.reserveCapacity(10_000)
        for i in 0..<10_000 {
            let path = (i == 5555)
                ? "/Volumes/SSD/projects/SourceTree"
                : "/Volumes/SSD/archive/bucket-\(i / 100)/folder-item-\(i)"
            dirs.append(IndexedDirectory(path: path, canonicalPath: path, homeDirectory: "/Users/alice"))
        }

        let ctx = RankingContext(query: "s", tinycastDirectories: dirs, homeDirectory: "/Users/alice")
        let sections = DirectoryRanker.rank(context: ctx)
        let items = sections.flatMap(\.items)
        #expect(!items.isEmpty)
        #expect(items.first?.matchedNameIndices.isEmpty == false)
    }

    @Test("Searches 10,000 Tinycast directories rapidly in memory")
    func searchesTenThousandTinycastDirectoriesFast() {
        var dirs: [IndexedDirectory] = []
        dirs.reserveCapacity(10_000)
        for i in 0..<10_000 {
            let path = (i == 7777)
                ? "/Volumes/SSD/projects/yhzhu99/JumpBar"
                : "/Volumes/SSD/archive/bucket-\(i / 100)/folder-item-\(i)"
            dirs.append(IndexedDirectory(path: path, canonicalPath: path, homeDirectory: "/Users/alice"))
        }

        let ctx = RankingContext(
            query: "jumpbar",
            tinycastDirectories: dirs,
            homeDirectory: "/Users/alice"
        )

        let start = CFAbsoluteTimeGetCurrent()
        let sections = DirectoryRanker.rank(context: ctx)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        #expect(sections.first?.items.first?.name == "JumpBar")
        #expect(sections.first?.items.first?.source == .tinycast)
        #expect(elapsedMs < 100.0)
    }
}
