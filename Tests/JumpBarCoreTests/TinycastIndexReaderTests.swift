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

    @Test("Parses valid multi-root tree, skips files, handles spaces and Unicode")
    func parsesValidSyntheticIndex() throws {
        let data = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/Desktop", isDir: true, children: [
                SyntheticNode(name: "notes.txt", isDir: false),
                SyntheticNode(name: "Project Alpha", isDir: true, children: [
                    SyntheticNode(name: "README.md", isDir: false),
                    SyntheticNode(name: "测试目录", isDir: true)
                ])
            ]),
            SyntheticNode(name: "/Volumes/SSD/projects", isDir: true, children: [
                SyntheticNode(name: "JumpBar", isDir: true, children: [
                    SyntheticNode(name: "Sources", isDir: true),
                    SyntheticNode(name: "Package.swift", isDir: false)
                ])
            ])
        ])

        let parsed = try TinycastIndexReader.parseDirectories(from: data, homeDirectory: "/Users/alice")
        #expect(parsed.header.version == 2)
        #expect(parsed.header.rootCount == 2)
        #expect(parsed.header.directoryCount == 6)

        let paths = Set(parsed.directories.map(\.path))
        #expect(paths == Set([
            "/Users/alice/Desktop",
            "/Users/alice/Desktop/Project Alpha",
            "/Users/alice/Desktop/Project Alpha/测试目录",
            "/Volumes/SSD/projects",
            "/Volumes/SSD/projects/JumpBar",
            "/Volumes/SSD/projects/JumpBar/Sources"
        ]))
        #expect(!paths.contains(where: { $0.hasSuffix(".txt") || $0.hasSuffix(".md") || $0.hasSuffix(".swift") }))

        let alpha = parsed.directories.first { $0.name == "Project Alpha" }
        #expect(alpha?.displayPath == "~/Desktop/Project Alpha")
        #expect(alpha?.displayParentPath == "~/Desktop")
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

        let parsed = try TinycastIndexReader.parseDirectories(from: data, homeDirectory: "/Users/alice")
        #expect(parsed.directories.count == 101)
        #expect(parsed.directories.contains(where: { $0.path == "/Users/alice/Work/dir-147/nested-147" }))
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
        #expect(finalSnap.directories.isEmpty)
    }

    @Test("TinycastIndexStore lazily reloads on mtime/size change and reports missing file cleanly")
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
        #expect(store.snapshot().directories.isEmpty)

        let d1 = buildIndexData(roots: [SyntheticNode(name: "/Users/alice/First", isDir: true)])
        try d1.write(to: indexURL)
        let s1 = store.refreshIfNeeded()
        #expect(s1.isConnected)
        #expect(s1.directoryCount == 1)
        #expect(store.snapshot().directories.map(\.name) == ["First"])

        let d2 = buildIndexData(roots: [
            SyntheticNode(name: "/Users/alice/First", isDir: true, children: [
                SyntheticNode(name: "Second", isDir: true)
            ])
        ])
        try d2.write(to: indexURL)
        let s2 = store.refreshIfNeeded()
        #expect(s2.isConnected)
        #expect(s2.directoryCount == 2)
        #expect(Set(store.snapshot().directories.map(\.name)) == Set(["First", "Second"]))

        store.configure(enabled: false, indexPath: indexURL.path)
        let s3 = store.refreshIfNeeded()
        #expect(s3 == .disabled(indexPath: indexURL.path))
        #expect(store.snapshot().directories.isEmpty)
    }

    @Test("Reads local machine Tinycast index.bin cleanly when present")
    func readsLocalTinycastIndexIfPresent() throws {
        let defaultPath = JumpBarConfig.defaultTinycastIndexPath
        guard FileManager.default.fileExists(atPath: defaultPath) else { return }

        let data = try Data(contentsOf: URL(fileURLWithPath: defaultPath), options: [.mappedIfSafe])
        let parsed = try TinycastIndexReader.parseDirectories(from: data)
        #expect(parsed.header.version == 2)
        #expect(parsed.directories.count == parsed.header.directoryCount)
        #expect(parsed.directories.count > 0)
    }
}
