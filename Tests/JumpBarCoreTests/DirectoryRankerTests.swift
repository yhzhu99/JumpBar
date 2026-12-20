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

    /// Helper to build a `TinycastIndexSnapshot` containing directories and files for unit testing.
    private func makeSnapshot(
        home: String = "/Users/alice",
        dirs: [String],
        files: [(dirIndex: Int, name: String)]
    ) -> TinycastIndexSnapshot {
        let indexedDirs = dirs.map { IndexedDirectory(path: $0, canonicalPath: $0, homeDirectory: home) }
        var arena: [UInt8] = []
        var indexedFiles: [IndexedFile] = []
        for (dirIdx, fileName) in files {
            let offset = Int32(arena.count)
            for byte in fileName.utf8 {
                arena.append((byte >= 65 && byte <= 90) ? (byte &+ 32) : byte)
            }
            let length = Int32(arena.count) - offset
            indexedFiles.append(
                IndexedFile(
                    parentDirIndex: Int32(dirIdx),
                    name: fileName,
                    lowerNameOffset: offset,
                    lowerNameLength: length
                )
            )
        }
        return TinycastIndexSnapshot(directories: indexedDirs, files: indexedFiles, fileLowerNameArena: arena)
    }

    @Test("Ranks exact filename matches, folder tie-breaks, slash path-fragments, multi-token, and CJK files")
    func unifiedFilesAndFoldersRanking() {
        let snap = makeSnapshot(
            dirs: [
                "/Users/alice/Documents",
                "/Users/alice/Documents/Invoices",
                "/Users/alice/projects/JumpBar",
                "/Users/alice/projects/JumpBar/docs",
                "/Users/alice/Desktop/Submissions"
            ],
            files: [
                (1, "invoice.pdf"),
                (1, "invoice-2026-draft.docx"),
                (2, "README.md"),
                (2, "JumpBar"), // Same basename as folder JumpBar to test folder tie-break
                (3, "architecture.md"),
                (4, "实验报告.pdf")
            ]
        )

        // 1. Exact filename query puts the exact file #1 with isDirectory == false
        let pdfResults = DirectoryRanker.rank(
            context: RankingContext(query: "invoice.pdf", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(pdfResults.first?.name == "invoice.pdf")
        #expect(pdfResults.first?.isDirectory == false)
        #expect(pdfResults.first?.fileExtension == "pdf")
        #expect(pdfResults.first?.enclosingDirectoryPath == "/Users/alice/Documents/Invoices")

        // 2. Folder tie-break when folder and file share identical basename
        let tieResults = DirectoryRanker.rank(
            context: RankingContext(query: "JumpBar", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(tieResults.first?.name == "JumpBar")
        #expect(tieResults.first?.isDirectory == true)

        // 3. Slash path-segment query (`docs/arch`) matches `docs/architecture.md`
        let slashResults = DirectoryRanker.rank(
            context: RankingContext(query: "docs/arch", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(slashResults.first?.name == "architecture.md")
        #expect(slashResults.first?.path == "/Users/alice/projects/JumpBar/docs/architecture.md")

        // 4. Multi-token query (`jumpbar readme`) matches parent path + filename
        let multiResults = DirectoryRanker.rank(
            context: RankingContext(query: "jumpbar readme", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(multiResults.first?.name == "README.md")
        #expect(multiResults.first?.displayParentPath == "~/projects/JumpBar")

        // 5. CJK filename query (`实验报告`) matches file cleanly
        let cjkResults = DirectoryRanker.rank(
            context: RankingContext(query: "实验报告", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(cjkResults.first?.name == "实验报告.pdf")
        #expect(cjkResults.first?.isDirectory == false)

        // 6. Empty query stays clean folders-only (never dumps cold Tinycast files)
        let emptyResults = DirectoryRanker.rank(
            context: RankingContext(query: "", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(emptyResults.allSatisfy { $0.isDirectory })
    }

    @Test("Direct path resolution supports both files and directories with completions")
    func directPathSupportsFilesAndDirectories() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-direct-file-\(UUID().uuidString)", isDirectory: true)
        let subDir = tmpDir.appendingPathComponent("SubFolder", isDirectory: true)
        let pdfFile = tmpDir.appendingPathComponent("report.pdf")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: pdfFile)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Direct path to existing regular file
        let fileCtx = RankingContext(query: pdfFile.path)
        let fileItems = DirectoryRanker.rank(context: fileCtx).flatMap(\.items)
        #expect(fileItems.first?.path == pdfFile.path)
        #expect(fileItems.first?.isDirectory == false)
        #expect(fileItems.first?.exists == true)

        // Directory listing includes both subdirectory and matching file completions
        let dirCtx = RankingContext(query: tmpDir.path + "/")
        let dirItems = DirectoryRanker.rank(context: dirCtx).flatMap(\.items)
        #expect(dirItems.contains(where: { $0.name == "SubFolder" && $0.isDirectory }))
        #expect(dirItems.contains(where: { $0.name == "report.pdf" && !$0.isDirectory }))
    }

    @Test("Deduplicates intra-index Tinycast symlinked directories and files by canonicalPath (P1-5)")
    func deduplicatesIntraIndexCanonicalPaths() {
        let dirReal = IndexedDirectory(
            path: "/Volumes/SSD/projects/JumpBar",
            canonicalPath: "/Volumes/SSD/projects/JumpBar",
            homeDirectory: "/Users/alice"
        )
        let dirSym = IndexedDirectory(
            path: "/Users/alice/LinkProjects/JumpBar",
            canonicalPath: "/Volumes/SSD/projects/JumpBar",
            homeDirectory: "/Users/alice"
        )
        var arena: [UInt8] = []
        func appendFile(dirIdx: Int32, name: String) -> IndexedFile {
            let off = Int32(arena.count)
            arena.append(contentsOf: name.lowercased().utf8)
            return IndexedFile(parentDirIndex: dirIdx, name: name, lowerNameOffset: off, lowerNameLength: Int32(arena.count) - off)
        }
        let snap = TinycastIndexSnapshot(
            directories: [dirReal, dirSym],
            files: [
                appendFile(dirIdx: 0, name: "README.md"),
                appendFile(dirIdx: 1, name: "README.md")
            ],
            fileLowerNameArena: arena
        )

        let dirResults = DirectoryRanker.rank(
            context: RankingContext(query: "JumpBar", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(dirResults.filter { $0.isDirectory && $0.name == "JumpBar" }.count == 1)

        let fileResults = DirectoryRanker.rank(
            context: RankingContext(query: "readme.md", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(fileResults.filter { !$0.isDirectory && $0.name == "README.md" }.count == 1)
    }

    @Test("Handles multi-token slash queries, non-Latin-1 uppercase Unicode, exact-folder vs partial-file slash ranking, and malformed arena slices (P1-4, P2-1..P2-3)")
    func reviewEdgeCases() {
        let dirs = [
            IndexedDirectory(path: "/Users/alice/projects/JumpBar/docs", canonicalPath: "/Users/alice/projects/JumpBar/docs", homeDirectory: "/Users/alice"),
            IndexedDirectory(path: "/Users/alice/projects/JumpBar/docs/architecture", canonicalPath: "/Users/alice/projects/JumpBar/docs/architecture", homeDirectory: "/Users/alice"),
            IndexedDirectory(path: "/Users/alice/Documents/Intl", canonicalPath: "/Users/alice/Documents/Intl", homeDirectory: "/Users/alice")
        ]
        var arena: [UInt8] = []
        func makeFile(dirIdx: Int32, name: String) -> IndexedFile {
            let off = Int32(arena.count)
            arena.append(contentsOf: name.lowercased().utf8)
            return IndexedFile(parentDirIndex: dirIdx, name: name, lowerNameOffset: off, lowerNameLength: Int32(arena.count) - off)
        }
        let snap = TinycastIndexSnapshot(
            directories: dirs,
            files: [
                makeFile(dirIdx: 0, name: "architecture.md"),
                makeFile(dirIdx: 2, name: "Привет.pdf"),
                makeFile(dirIdx: 2, name: "Αθήνα.md")
            ],
            fileLowerNameArena: arena
        )

        // P2-1: Multi-token query containing a slash token ("docs/arch md") must still find architecture.md
        let slashMulti = DirectoryRanker.rank(
            context: RankingContext(query: "docs/arch md", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(slashMulti.first?.name == "architecture.md")
        #expect(slashMulti.first?.isDirectory == false)

        // P2-2: Non-Latin-1 uppercase Unicode filenames (Cyrillic, Greek) match lowercase queries cleanly
        let cyrillic = DirectoryRanker.rank(
            context: RankingContext(query: "привет", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(cyrillic.first?.name == "Привет.pdf")

        let greek = DirectoryRanker.rank(
            context: RankingContext(query: "αθήνα", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(greek.first?.name == "Αθήνα.md")

        // P2-3: Mode 2 slash query ranks exact folder "docs/architecture" strictly above partial file "docs/architecture.md"
        let exactFolderVsPartialFile = DirectoryRanker.rank(
            context: RankingContext(query: "docs/architecture", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(exactFolderVsPartialFile.count >= 2)
        #expect(exactFolderVsPartialFile[0].name == "architecture" && exactFolderVsPartialFile[0].isDirectory)
        #expect(exactFolderVsPartialFile[1].name == "architecture.md" && !exactFolderVsPartialFile[1].isDirectory)

        // Exact file slash query ("docs/architecture.md") still puts architecture.md #1
        let exactFileSlash = DirectoryRanker.rank(
            context: RankingContext(query: "docs/architecture.md", tinycastIndex: snap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(exactFileSlash.first?.name == "architecture.md" && exactFileSlash.first?.isDirectory == false)

        // P1-4: Malformed out-of-bounds arena offsets or parentDirIndex in hand-crafted snapshots never crash
        let badSnap = TinycastIndexSnapshot(
            directories: [dirs[0]],
            files: [
                IndexedFile(parentDirIndex: 0, name: "bad.txt", lowerNameOffset: -5, lowerNameLength: 10),
                IndexedFile(parentDirIndex: 0, name: "oob.txt", lowerNameOffset: 999, lowerNameLength: 10),
                IndexedFile(parentDirIndex: 99, name: "badparent.txt", lowerNameOffset: 0, lowerNameLength: 3)
            ],
            fileLowerNameArena: Array("bad".utf8)
        )
        let safeRes = DirectoryRanker.rank(
            context: RankingContext(query: "bad", tinycastIndex: badSnap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(safeRes.allSatisfy { $0.isDirectory })

        let safeUnicodeRes = DirectoryRanker.rank(
            context: RankingContext(query: "при", tinycastIndex: badSnap, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        #expect(safeUnicodeRes.isEmpty)
    }

    @Test("Promotes Tinycast directory symlinks indexed as files to isDirectory == true and deduplicates canonical targets")
    func promotesDirectorySymlinksInTinycastHits() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-dirsym-\(UUID().uuidString)", isDirectory: true)
        let realTarget = tmpDir.appendingPathComponent("real-workstation", isDirectory: true)
        let parentDir = tmpDir.appendingPathComponent("projects", isDirectory: true)
        let symLink = parentDir.appendingPathComponent("workstation", isDirectory: false)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: realTarget)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Case 1: Only the symlink (indexed as file in Tinycast index.bin) exists in snapshot -> promoted to folder!
        let snap1 = makeSnapshot(
            home: "/Users/alice",
            dirs: [parentDir.path],
            files: [(0, "workstation")]
        )
        let results1 = DirectoryRanker.rank(
            context: RankingContext(query: "workstation", tinycastIndex: snap1, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        let hit = try #require(results1.first { $0.name == "workstation" })
        #expect(hit.isDirectory == true)
        #expect(hit.canonicalPath == PathUtilities.canonicalPath(realTarget.path))

        // Case 2: Both real target directory AND symlink-indexed-as-file exist -> deduplicated to 1 directory hit!
        let realTargetCanon = PathUtilities.canonicalPath(realTarget.path)
        let dirReal = IndexedDirectory(path: realTarget.path, canonicalPath: realTargetCanon, homeDirectory: "/Users/alice")
        let dirParent = IndexedDirectory(path: parentDir.path, canonicalPath: PathUtilities.canonicalPath(parentDir.path), homeDirectory: "/Users/alice")
        let arena = Array("workstation".utf8)
        let snap2 = TinycastIndexSnapshot(
            directories: [dirReal, dirParent],
            files: [IndexedFile(parentDirIndex: 1, name: "workstation", lowerNameOffset: 0, lowerNameLength: Int32(arena.count))],
            fileLowerNameArena: arena
        )
        let results2 = DirectoryRanker.rank(
            context: RankingContext(query: "workstation", tinycastIndex: snap2, homeDirectory: "/Users/alice")
        ).flatMap(\.items)
        let matchingCanon = results2.filter { $0.canonicalPath == realTargetCanon }
        #expect(matchingCanon.count == 1)
        #expect(matchingCanon.first?.isDirectory == true)
    }

    @Test("Direct path completions skip filesystem enumeration on TCC-protected user folders while keeping non-TCC completions (P1-4)")
    func directPathCompletionsGuardTCCFolders() throws {
        let fakeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-tcc-home-\(UUID().uuidString)", isDirectory: true)
        let desktop = fakeHome.appendingPathComponent("Desktop", isDirectory: true)
        let documents = fakeHome.appendingPathComponent("Documents", isDirectory: true)
        let downloads = fakeHome.appendingPathComponent("Downloads", isDirectory: true)
        let cloud = fakeHome.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        let projects = fakeHome.appendingPathComponent("Projects", isDirectory: true)

        try FileManager.default.createDirectory(at: desktop.appendingPathComponent("SecretDesktopDir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: documents.appendingPathComponent("SecretDocDir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloads.appendingPathComponent("SecretDlDir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cloud.appendingPathComponent("Dropbox"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("AlphaProj"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        for (query, forbiddenChild) in [
            ("~/Desktop/", "SecretDesktopDir"),
            ("~/Documents/", "SecretDocDir"),
            ("~/Downloads/", "SecretDlDir"),
            ("~/Library/CloudStorage/", "Dropbox")
        ] {
            let items = DirectoryRanker.rank(
                context: RankingContext(query: query, homeDirectory: fakeHome.path)
            ).flatMap(\.items)
            #expect(!items.contains(where: { $0.name == forbiddenChild }),
                    "Expected \(query) to skip filesystem contentsOfDirectory enumeration")
        }

        // Non-TCC directories under home still provide immediate completions
        let projectItems = DirectoryRanker.rank(
            context: RankingContext(query: "~/Projects/", homeDirectory: fakeHome.path)
        ).flatMap(\.items)
        #expect(projectItems.contains(where: { $0.name == "AlphaProj" && $0.isDirectory }))
    }
}
