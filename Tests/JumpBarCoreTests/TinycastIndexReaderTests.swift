import Foundation
import Testing
@testable import JumpBarCore

@Suite("Tinycast Binary Index Reader & Store")
struct TinycastIndexReaderTests {
    private struct SyntheticNode {
        let name: String
        let isDir: Bool
        let mtime: UInt32
        let flags: UInt8
        let children: [SyntheticNode]

        init(name: String, isDir: Bool, mtime: UInt32 = 1_750_000_000, flags: UInt8 = 0, children: [SyntheticNode] = []) {
            self.name = name
            self.isDir = isDir
            self.mtime = mtime
            self.flags = flags
            self.children = children
        }
    }

    private func buildIndexData(
        roots: [SyntheticNode],
        version: UInt32 = 2,
        updatedAt: Double = 1_797_185_300.0
    ) -> Data {
        struct FlatNode {
            let name: String
            let isDir: Bool
            let mtime: UInt32
            let flags: UInt8
            var firstChild: UInt32 = 0
            var childCount: UInt32 = 0
        }

        var flat: [FlatNode] = []
        var queue: [(idx: Int, src: SyntheticNode)] = []

        for r in roots {
            let idx = flat.count
            flat.append(FlatNode(name: r.name, isDir: r.isDir, mtime: r.mtime, flags: r.flags))
            queue.append((idx, r))
        }

        var qHead = 0
        while qHead < queue.count {
            let (parentIdx, src) = queue[qHead]
            qHead += 1
            if src.isDir && !src.children.isEmpty {
                flat[parentIdx].firstChild = UInt32(flat.count)
                flat[parentIdx].childCount = UInt32(src.children.count)
                for child in src.children {
                    let cIdx = flat.count
                    flat.append(FlatNode(name: child.name, isDir: child.isDir, mtime: child.mtime, flags: child.flags))
                    queue.append((cIdx, child))
                }
            }
        }

        var nameToID: [String: UInt32] = [:]
        var names: [String] = []
        var nameIDs: [UInt32] = []
        for node in flat {
            if let existing = nameToID[node.name] {
                nameIDs.append(existing)
            } else {
                let id = UInt32(names.count)
                nameToID[node.name] = id
                names.append(node.name)
                nameIDs.append(id)
            }
        }

        var stringBlob = Data()
        var nameEndOffsets: [UInt32] = []
        for name in names {
            stringBlob.append(contentsOf: name.utf8)
            nameEndOffsets.append(UInt32(stringBlob.count))
        }

        let nodeCount = flat.count
        let bitsetWords = (nodeCount + 63) / 64
        var isDirWords = [UInt64](repeating: 0, count: bitsetWords)
        var dirRankPrefix = [UInt32](repeating: 0, count: bitsetWords)
        var firstChild: [UInt32] = []
        var childCount: [UInt32] = []
        var subtreeEnd: [UInt32] = []
        var nonEmptyStarts: [UInt32] = []
        var nonEmptyNodes: [UInt32] = []

        var runningDirs: UInt32 = 0
        for w in 0..<bitsetWords {
            dirRankPrefix[w] = runningDirs
            var word: UInt64 = 0
            for b in 0..<64 {
                let idx = w * 64 + b
                if idx >= nodeCount { break }
                if flat[idx].isDir {
                    word |= (UInt64(1) << b)
                    runningDirs += 1
                    firstChild.append(flat[idx].firstChild)
                    childCount.append(flat[idx].childCount)
                    subtreeEnd.append(flat[idx].firstChild + flat[idx].childCount)
                    if flat[idx].childCount > 0 {
                        nonEmptyStarts.append(flat[idx].firstChild)
                        nonEmptyNodes.append(UInt32(idx))
                    }
                }
            }
            isDirWords[w] = word
        }

        let dirCount = Int(runningDirs)
        var out = Data()
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            out.append(contentsOf: withUnsafeBytes(of: &le) { Array($0) })
        }
        func appendU64(_ v: UInt64) {
            var le = v.littleEndian
            out.append(contentsOf: withUnsafeBytes(of: &le) { Array($0) })
        }
        func pad8() {
            let rem = out.count & 7
            if rem != 0 {
                out.append(contentsOf: [UInt8](repeating: 0, count: 8 - rem))
            }
        }

        out.append(contentsOf: "TCFIDX01".utf8)
        appendU32(version)
        appendU32(UInt32(roots.count))
        appendU64(UInt64(nodeCount))
        appendU64(UInt64(dirCount))
        appendU64(UInt64(nonEmptyStarts.count))
        appendU64(UInt64(names.count))
        appendU64(UInt64(stringBlob.count))
        appendU64(42)
        appendU64(0xCAFEBABE)
        appendU64(updatedAt.bitPattern)
        appendU64(0)
        appendU64(0)
        precondition(out.count == 96)

        for v in nameIDs { appendU32(v) }; pad8()
        for n in flat { appendU32(n.mtime) }; pad8()
        for n in flat { out.append(n.flags) }; pad8()
        for w in isDirWords { appendU64(w) }; pad8()
        for r in dirRankPrefix { appendU32(r) }; pad8()
        for v in firstChild { appendU32(v) }; pad8()
        for v in childCount { appendU32(v) }; pad8()
        for v in subtreeEnd { appendU32(v) }; pad8()
        for v in nonEmptyStarts { appendU32(v) }; pad8()
        for v in nonEmptyNodes { appendU32(v) }; pad8()
        for v in nameEndOffsets { appendU32(v) }; pad8()
        for _ in 0..<names.count { appendU64(0) }; pad8()
        out.append(stringBlob); pad8()

        return out
    }

    @Test("Parses valid multi-root tree with both directories and files, handling spaces and Unicode")
    func parsesValidSyntheticIndex() throws {
        let data = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Desktop", isDir: true, children: [
                SyntheticNode(name: "notes.txt", isDir: false),
                SyntheticNode(name: "Project Alpha", isDir: true, children: [
                    SyntheticNode(name: "README.md", isDir: false),
                    SyntheticNode(name: "测试目录", isDir: true, children: [
                        SyntheticNode(name: "实验报告.pdf", isDir: false)
                    ])
                ])
            ]),
            SyntheticNode(name: "/Volumes/SSD/projects", isDir: true, children: [
                SyntheticNode(name: "JumpBar", isDir: true, children: [
                    SyntheticNode(name: "Sources", isDir: true),
                    SyntheticNode(name: "Package.swift", isDir: false)
                ])
            ])
        ])

        let parsed = try TinycastIndexReader.parseIndex(from: data, homeDirectory: "/Users/alice")
        #expect(parsed.header.version == 2)
        #expect(parsed.header.rootCount == 2)
        #expect(parsed.header.directoryCount == 6)
        #expect(parsed.header.nodeCount == 10)
        #expect(parsed.directories.count == 6)
        #expect(parsed.files.count == 4)

        let dirPaths = Set(parsed.directories.map(\.path))
        #expect(dirPaths == Set([
            "/Users/alice/Desktop",
            "/Users/alice/Desktop/Project Alpha",
            "/Users/alice/Desktop/Project Alpha/测试目录",
            "/Volumes/SSD/projects",
            "/Volumes/SSD/projects/JumpBar",
            "/Volumes/SSD/projects/JumpBar/Sources"
        ]))

        let filePaths = Set(parsed.files.map { parsed.index.fullPath(for: $0) })
        #expect(filePaths == Set([
            "/Users/alice/Desktop/notes.txt",
            "/Users/alice/Desktop/Project Alpha/README.md",
            "/Users/alice/Desktop/Project Alpha/测试目录/实验报告.pdf",
            "/Volumes/SSD/projects/JumpBar/Package.swift"
        ]))

        let alpha = parsed.directories.first { $0.name == "Project Alpha" }
        #expect(alpha?.displayPath == "~/Desktop/Project Alpha")
        #expect(alpha?.displayParentPath == "~/Desktop")

        let report = try #require(parsed.files.first { $0.name == "实验报告.pdf" })
        #expect(parsed.index.displayPath(for: report) == "~/Desktop/Project Alpha/测试目录/实验报告.pdf")
        #expect(parsed.directories[Int(report.parentDirIndex)].displayPath == "~/Desktop/Project Alpha/测试目录")

        // Verify caseless CJK fast path and full Unicode fallback (Greek/Cyrillic/accented Latin) match exact lowercasing
        let intlData = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Café测试", isDir: true, children: [
                SyntheticNode(name: "2026实验REPORT.PDF", isDir: false),
                SyntheticNode(name: "Αθήνα.md", isDir: false),
                SyntheticNode(name: "Привет.pdf", isDir: false)
            ])
        ])
        let intlParsed = try TinycastIndexReader.parseIndex(from: intlData, homeDirectory: "/Users/alice")
        let cafeDir = try #require(intlParsed.directories.first)
        #expect(String(decoding: cafeDir.lowercaseDisplayPathUTF8, as: UTF8.self) == "~/café测试")
        for expected in ["2026实验report.pdf", "αθήνα.md", "привет.pdf"] {
            let match = intlParsed.files.contains { f in
                let start = Int(f.lowerNameOffset)
                let end = start + Int(f.lowerNameLength)
                let arenaStr = String(decoding: intlParsed.index.fileLowerNameArena[start..<end], as: UTF8.self)
                return arenaStr == expected
            }
            #expect(match, "Expected lowercased arena entry \(expected)")
        }
    }

    @Test("Handles > 64 nodes spanning multiple bitset words with rank table")
    func spansMultipleBitsetWords() throws {
        var children: [SyntheticNode] = []
        for i in 0..<150 {
            if i % 3 == 0 {
                children.append(SyntheticNode(name: "dir-\(i)", isDir: true, children: [
                    SyntheticNode(name: "nested-\(i)", isDir: true),
                    SyntheticNode(name: "file-\(i).txt", isDir: false)
                ]))
            } else {
                children.append(SyntheticNode(name: "doc-\(i).pdf", isDir: false))
            }
        }
        let data = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Work", isDir: true, children: children)
        ])

        let parsed = try TinycastIndexReader.parseIndex(from: data, homeDirectory: "/Users/alice")
        #expect(parsed.directories.count == 101)
        #expect(parsed.files.count == 150)
        #expect(parsed.directories.contains(where: { $0.path == "/Users/alice/Work/dir-147/nested-147" }))
        #expect(parsed.files.contains(where: { parsed.index.fullPath(for: $0) == "/Users/alice/Work/dir-147/file-147.txt" }))
    }

    @Test("Rejects invalid magic, tiny files, unsupported version, and truncated sections")
    func boundsChecksCorruptFiles() {
        #expect(throws: TinycastIndexError.fileTooSmall) {
            try TinycastIndexReader.parseDirectories(from: Data([0x01, 0x02, 0x03]))
        }

        var badMagic = Data(repeating: 0, count: 96)
        badMagic.replaceSubrange(0..<8, with: "BADMAGIC".utf8)
        #expect(throws: TinycastIndexError.invalidMagic) {
            try TinycastIndexReader.parseDirectories(from: badMagic)
        }

        let v3Data = buildIndexData(roots: [SyntheticNode(name: "/tmp", isDir: true)], version: 3)
        #expect(throws: TinycastIndexError.unsupportedVersion(3)) {
            try TinycastIndexReader.parseDirectories(from: v3Data)
        }

        let valid = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Docs", isDir: true, children: [
                SyntheticNode(name: "Sub", isDir: true)
            ])
        ])
        let truncated = valid.prefix(valid.count - 12)
        #expect(throws: TinycastIndexError.self) {
            try TinycastIndexReader.parseDirectories(from: Data(truncated))
        }

        // Corrupt root's nameID (offset 96) to exceed nameCount
        var corruptNameID = valid
        var hugeID = UInt32(9999).littleEndian
        withUnsafeBytes(of: &hugeID) { bytes in
            corruptNameID.replaceSubrange(96..<100, with: bytes)
        }
        #expect(throws: TinycastIndexError.self) {
            try TinycastIndexReader.parseDirectories(from: corruptNameID)
        }

        // P0-2 regression: huge nodeCount near Int.max must throw corruptHeader instead of SIGTRAP overflow
        var overflowHeader = Data(repeating: 0, count: 96)
        overflowHeader.replaceSubrange(0..<8, with: "TCFIDX01".utf8)
        var ver = UInt32(2).littleEndian
        var rootC = UInt32(1).littleEndian
        var hugeNodes = UInt64(Int.max - 10).littleEndian
        var one = UInt64(1).littleEndian
        withUnsafeBytes(of: &ver) { overflowHeader.replaceSubrange(8..<12, with: $0) }
        withUnsafeBytes(of: &rootC) { overflowHeader.replaceSubrange(12..<16, with: $0) }
        withUnsafeBytes(of: &hugeNodes) { overflowHeader.replaceSubrange(16..<24, with: $0) }
        withUnsafeBytes(of: &one) { overflowHeader.replaceSubrange(24..<32, with: $0) }
        #expect(throws: TinycastIndexError.self) {
            try TinycastIndexReader.parseDirectories(from: overflowHeader)
        }

        // P1-4 regression: directoryCount > Int32.max must throw corruptHeader instead of Int32 trap
        var dirOverflowHeader = Data(repeating: 0, count: 96)
        dirOverflowHeader.replaceSubrange(0..<8, with: "TCFIDX01".utf8)
        var hugeDirs = UInt64(Int(Int32.max) + 1).littleEndian
        withUnsafeBytes(of: &ver) { dirOverflowHeader.replaceSubrange(8..<12, with: $0) }
        withUnsafeBytes(of: &rootC) { dirOverflowHeader.replaceSubrange(12..<16, with: $0) }
        withUnsafeBytes(of: &hugeDirs) { dirOverflowHeader.replaceSubrange(16..<24, with: $0) }
        withUnsafeBytes(of: &hugeDirs) { dirOverflowHeader.replaceSubrange(24..<32, with: $0) }
        #expect(throws: TinycastIndexError.self) {
            try TinycastIndexReader.parseIndex(from: dirOverflowHeader)
        }
    }

    @Test("Resolves symlinked root canonicalPath onto descendants for symlink deduplication")
    func resolvesSymlinkedRootCanonicalPath() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-sym-\(UUID().uuidString)", isDirectory: true)
        let realRoot = tmpDir.appendingPathComponent("RealRoot", isDirectory: true)
        let sub = realRoot.appendingPathComponent("SubDir", isDirectory: true)
        let symLink = tmpDir.appendingPathComponent("LinkRoot", isDirectory: false)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: realRoot)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let data = buildIndexData(roots: [
            SyntheticNode(name: symLink.path, isDir: true, children: [
                SyntheticNode(name: "SubDir", isDir: true)
            ])
        ])
        let parsed = try TinycastIndexReader.parseDirectories(from: data)
        let subEntry = try #require(parsed.directories.first { $0.name == "SubDir" })
        let expectedCanon = PathUtilities.canonicalPath(sub.path)
        #expect(subEntry.canonicalPath == expectedCanon)
    }

    @Test("TinycastIndexStore generation guard prevents stale reloads from clobbering configure(enabled: false)")
    func storeGenerationGuardUnderConcurrency() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let indexURL = tmpDir.appendingPathComponent("index.bin")
        let data = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Docs", isDir: true, children: [
                SyntheticNode(name: "Sub", isDir: true)
            ])
        ])
        try data.write(to: indexURL)

        let store = TinycastIndexStore(indexPath: indexURL.path, enabled: true, minStatInterval: 0)
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                _ = store.refreshIfNeeded(force: true)
                group.leave()
            }
        }
        store.configure(enabled: false, indexPath: indexURL.path)
        group.wait()

        let finalSnap = store.snapshot()
        #expect(finalSnap.status == .disabled(indexPath: indexURL.path))
        #expect(finalSnap.index.directories.isEmpty)
        #expect(finalSnap.index.files.isEmpty)
    }

    @Test("TinycastIndexStore lazily reloads on mtime/size change and reports folder + file counts cleanly")
    func storeLazyReload() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-tc-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let indexURL = tmpDir.appendingPathComponent("index.bin")
        let store = TinycastIndexStore(
            indexPath: indexURL.path,
            enabled: true,
            homeDirectory: "/Users/alice",
            minStatInterval: 0
        )

        let s0 = store.refreshIfNeeded()
        #expect(s0 == .notFound(expectedPath: indexURL.path))
        #expect(store.snapshot().index.isEmpty)

        let d1 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/First", isDir: true, children: [
                SyntheticNode(name: "alpha.pdf", isDir: false)
            ])
        ])
        try d1.write(to: indexURL)
        let s1 = store.refreshIfNeeded()
        #expect(s1.isConnected)
        #expect(s1.directoryCount == 1)
        #expect(s1.fileCount == 1)
        #expect(s1.totalCount == 2)
        #expect(store.snapshot().index.directories.map(\.name) == ["First"])
        #expect(store.snapshot().index.files.map(\.name) == ["alpha.pdf"])

        let d2 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/First", isDir: true, children: [
                SyntheticNode(name: "Second", isDir: true),
                SyntheticNode(name: "alpha.pdf", isDir: false),
                SyntheticNode(name: "beta.md", isDir: false)
            ])
        ])
        try d2.write(to: indexURL)
        let s2 = store.refreshIfNeeded()
        #expect(s2.isConnected)
        #expect(s2.directoryCount == 2)
        #expect(s2.fileCount == 2)
        #expect(Set(store.snapshot().index.directories.map(\.name)) == Set(["First", "Second"]))
        #expect(Set(store.snapshot().index.files.map(\.name)) == Set(["alpha.pdf", "beta.md"]))

        store.configure(enabled: false, indexPath: indexURL.path)
        let s3 = store.refreshIfNeeded()
        #expect(s3 == .disabled(indexPath: indexURL.path))
        #expect(store.snapshot().index.isEmpty)
    }

    @Test("TinycastIndexStore preserves last known-good cache on transient corrupt writes and reloads on atomic rename via watcher")
    func storePreservesCacheOnTransientErrorAndWatchesAtomicRename() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-tc-resilient-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let indexURL = tmpDir.appendingPathComponent("index.bin")
        let valid1 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Work", isDir: true, children: [
                SyntheticNode(name: "Docs", isDir: true),
                SyntheticNode(name: "paper.pdf", isDir: false)
            ])
        ])
        try valid1.write(to: indexURL)

        let store = TinycastIndexStore(
            indexPath: indexURL.path,
            enabled: true,
            homeDirectory: "/Users/alice",
            minStatInterval: 0
        )

        let s1 = store.refreshIfNeeded()
        #expect(s1.isConnected)
        #expect(store.snapshot().index.directories.count == 2)
        #expect(store.snapshot().index.files.count == 1)

        // Overwrite with corrupt bytes (simulating transient mid-write tear): cache MUST be preserved!
        try Data("CORRUPT".utf8).write(to: indexURL)
        let sCorrupt1 = store.refreshIfNeeded(force: true)
        #expect(sCorrupt1.isConnected) // transient error #1 keeps status calm and preserves cache
        #expect(store.snapshot().index.directories.count == 2)
        #expect(store.snapshot().index.files.count == 1)

        // Sustained corrupt reads (3rd failure) surface .incompatible while STILL preserving searchable cache
        _ = store.refreshIfNeeded(force: true)
        let sCorrupt3 = store.refreshIfNeeded(force: true)
        if case .incompatible = sCorrupt3 {
            // expected
        } else {
            Issue.record("Expected sustained corrupt index to report .incompatible, got \(sCorrupt3)")
        }
        #expect(store.snapshot().index.directories.count == 2)

        // Start FileIndex directory watcher and atomically replace index.bin with a newer valid index
        final class WatchBox: @unchecked Sendable {
            private let lock = NSLock()
            var latestStatus: TinycastIndexStatus?
            func set(_ status: TinycastIndexStatus) { lock.withLock { latestStatus = status } }
            func get() -> TinycastIndexStatus? { lock.withLock { latestStatus } }
        }
        let watchBox = WatchBox()
        store.startWatching(debounceSeconds: 0.08) { status in
            watchBox.set(status)
        }
        defer { store.stopWatching() }

        try await Task.sleep(for: .milliseconds(80))

        let valid2 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Work", isDir: true, children: [
                SyntheticNode(name: "Docs", isDir: true),
                SyntheticNode(name: "Slides", isDir: true),
                SyntheticNode(name: "paper.pdf", isDir: false),
                SyntheticNode(name: "deck.key", isDir: false)
            ])
        ])
        let stagedURL = tmpDir.appendingPathComponent("index.bin.tmp")
        try valid2.write(to: stagedURL)
        _ = try FileManager.default.replaceItemAt(indexURL, withItemAt: stagedURL)

        // Wait up to 1.5s for DispatchSource directory watcher to trigger reload
        for _ in 0..<30 {
            if let status = watchBox.get(), status.directoryCount == 3, status.fileCount == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let watchedSnap = store.snapshot()
        #expect(watchedSnap.status.isConnected)
        #expect(watchedSnap.index.directories.count == 3)
        #expect(watchedSnap.index.files.count == 2)

        // Genuine deletion transitions cleanly to .notFound
        try FileManager.default.removeItem(at: indexURL)
        let sDeleted = store.refreshIfNeeded(force: true)
        #expect(sDeleted == .notFound(expectedPath: indexURL.path))
        #expect(store.snapshot().index.isEmpty)
    }

    @Test("TinycastIndexStore watcher recovers automatically when FileIndex directory is deleted and recreated (P1-2)")
    func watcherRecoversAfterDirectoryDeleteAndRecreate() async throws {
        let rootTmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-tc-recreate-\(UUID().uuidString)", isDirectory: true)
        let fileIndexDir = rootTmp.appendingPathComponent("FileIndex", isDirectory: true)
        let indexURL = fileIndexDir.appendingPathComponent("index.bin")
        try FileManager.default.createDirectory(at: fileIndexDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootTmp) }

        let v1 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/One", isDir: true, children: [
                SyntheticNode(name: "a.txt", isDir: false)
            ])
        ])
        try v1.write(to: indexURL)

        let store = TinycastIndexStore(
            indexPath: indexURL.path,
            enabled: true,
            homeDirectory: "/Users/alice",
            minStatInterval: 0
        )
        #expect(store.refreshIfNeeded().directoryCount == 1)

        final class StatusBox: @unchecked Sendable {
            private let lock = NSLock()
            var latest: TinycastIndexStatus?
            func set(_ s: TinycastIndexStatus) { lock.withLock { latest = s } }
            func get() -> TinycastIndexStatus? { lock.withLock { latest } }
        }
        let box = StatusBox()
        store.startWatching(debounceSeconds: 0.08) { status in
            box.set(status)
        }
        defer { store.stopWatching() }

        try await Task.sleep(for: .milliseconds(80))

        // Delete the entire FileIndex/ directory and recreate it (brand new inode!) with updated index.bin
        try FileManager.default.removeItem(at: fileIndexDir)
        try FileManager.default.createDirectory(at: fileIndexDir, withIntermediateDirectories: true)
        let v2 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/One", isDir: true, children: [
                SyntheticNode(name: "Two", isDir: true),
                SyntheticNode(name: "a.txt", isDir: false),
                SyntheticNode(name: "b.txt", isDir: false)
            ])
        ])
        try v2.write(to: indexURL)

        // Watcher must detect the vnode delete/recreate, re-attach to the new inode, and reload v2
        for _ in 0..<30 {
            if let s = box.get(), s.directoryCount == 2, s.fileCount == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.snapshot().index.directories.count == 2)
        #expect(store.snapshot().index.files.count == 2)

        // Verify the re-attached watcher continues observing subsequent updates in the recreated directory
        let v3 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/One", isDir: true, children: [
                SyntheticNode(name: "Two", isDir: true),
                SyntheticNode(name: "Three", isDir: true),
                SyntheticNode(name: "a.txt", isDir: false),
                SyntheticNode(name: "b.txt", isDir: false),
                SyntheticNode(name: "c.txt", isDir: false)
            ])
        ])
        let staged = fileIndexDir.appendingPathComponent("index.bin.tmp")
        try v3.write(to: staged)
        _ = try FileManager.default.replaceItemAt(indexURL, withItemAt: staged)

        for _ in 0..<30 {
            if let s = box.get(), s.directoryCount == 3, s.fileCount == 3 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.snapshot().index.directories.count == 3)
        #expect(store.snapshot().index.files.count == 3)
    }

    @Test("Reads local machine Tinycast index.bin with both folders and files when present")
    func readsLocalTinycastIndexIfPresent() throws {
        let defaultPath = JumpBarConfig.defaultTinycastIndexPath
        guard FileManager.default.fileExists(atPath: defaultPath) else { return }

        let data = try Data(contentsOf: URL(fileURLWithPath: defaultPath))
        let parsed = try TinycastIndexReader.parseIndex(from: data)
        #expect(parsed.header.version == 2)
        #expect(parsed.directories.count == parsed.header.directoryCount)
        #expect(parsed.directories.count + parsed.files.count == parsed.header.nodeCount)
        #expect(parsed.directories.count > 0)
        #expect(parsed.files.count > 0)
    }
}
