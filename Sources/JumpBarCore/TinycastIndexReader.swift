import Foundation

/// Errors thrown while validating or decoding Tinycast's binary `FileIndex/index.bin`.
public enum TinycastIndexError: Error, Equatable, Sendable, CustomStringConvertible {
    case fileTooSmall
    case invalidMagic
    case unsupportedVersion(UInt32)
    case corruptHeader(String)
    case truncatedSection(String)
    case outOfBoundsReference(String)

    public var description: String {
        switch self {
        case .fileTooSmall:
            return "file smaller than 96-byte header"
        case .invalidMagic:
            return "invalid magic header (expected TCFIDX01)"
        case .unsupportedVersion(let v):
            return "unsupported format version \(v)"
        case .corruptHeader(let msg):
            return "corrupt header: \(msg)"
        case .truncatedSection(let name):
            return "truncated section: \(name)"
        case .outOfBoundsReference(let msg):
            return "out-of-bounds reference: \(msg)"
        }
    }
}

/// Parsed header fields from Tinycast's `TCFIDX01` v2 binary file index.
public struct TinycastIndexHeader: Equatable, Sendable {
    public let version: UInt32
    public let rootCount: UInt32
    public let nodeCount: Int
    public let directoryCount: Int
    public let nonEmptyDirectoryCount: Int
    public let nameCount: Int
    public let stringBlobSize: Int
    public let lastFSEventID: UInt64
    public let configHash: UInt64
    public let updatedAt: Date?

    public init(
        version: UInt32,
        rootCount: UInt32,
        nodeCount: Int,
        directoryCount: Int,
        nonEmptyDirectoryCount: Int,
        nameCount: Int,
        stringBlobSize: Int,
        lastFSEventID: UInt64,
        configHash: UInt64,
        updatedAt: Date?
    ) {
        self.version = version
        self.rootCount = rootCount
        self.nodeCount = nodeCount
        self.directoryCount = directoryCount
        self.nonEmptyDirectoryCount = nonEmptyDirectoryCount
        self.nameCount = nameCount
        self.stringBlobSize = stringBlobSize
        self.lastFSEventID = lastFSEventID
        self.configHash = configHash
        self.updatedAt = updatedAt
    }
}

/// Decoded snapshot containing only directory entries extracted from Tinycast's `FileIndex/index.bin`.
public struct TinycastParsedIndex: Equatable, Sendable {
    public let header: TinycastIndexHeader
    public let directories: [IndexedDirectory]

    public init(header: TinycastIndexHeader, directories: [IndexedDirectory]) {
        self.header = header
        self.directories = directories
    }
}

/// Clean, bounds-checked, read-only Swift decoder for Tinycast's `FileIndex/index.bin` (`TCFIDX01` v2).
///
/// Binary layout (all multi-byte fields little-endian; every section padded to 8-byte alignment):
/// - Header (96 bytes):
///   - `0..<8`:   ASCII magic `"TCFIDX01"`
///   - `8..<12`:  `version` (`UInt32`, currently `2`)
///   - `12..<16`: `rootCount` (`UInt32`)
///   - `16..<24`: `nodeCount` (`UInt64`, N)
///   - `24..<32`: `directoryCount` (`UInt64`, A)
///   - `32..<40`: `nonEmptyDirectoryCount` (`UInt64`, B)
///   - `40..<48`: `nameCount` (`UInt64`, C)
///   - `48..<56`: `stringBlobSize` (`UInt64`, S)
///   - `56..<64`: `lastFSEventID` (`UInt64`)
///   - `64..<72`: `configHash` (`UInt64`)
///   - `72..<80`: `updatedAtTimestamp` (`Double`, Unix epoch seconds)
///   - `80..<96`: reserved padding
/// - Sections starting at offset 96 (each padded to `align8`):
///   1. `nameIDs[N]` (`UInt32`)
///   2. `mtimes[N]` (`UInt32`)
///   3. `flags[N]` (`UInt8`)
///   4. `isDirBitset[ceil(N/64)]` (`UInt64`)
///   5. `dirRankPrefix[ceil(N/64)]` (`UInt32`)
///   6. `firstChild[A]` (`UInt32`)
///   7. `childCount[A]` (`UInt32`)
///   8. `subtreeEnd[A]` (`UInt32`)
///   9. `nonEmptyChildStarts[B]` (`UInt32`)
///  10. `nonEmptyDirNodeIDs[B]` (`UInt32`)
///  11. `nameEndOffsets[C]` (`UInt32`)
///  12. `nameMetadata[C]` (`UInt64`)
///  13. `stringBlob[S]` (`UInt8`, UTF-8)
public enum TinycastIndexReader {
    public static let magicBytes: [UInt8] = Array("TCFIDX01".utf8)
    public static let headerSize = 96
    public static let supportedVersion: UInt32 = 2
    private static let maxTraversalDepth = 128

    /// Parses directory entries from raw `index.bin` bytes with strict bounds checking.
    public static func parseDirectories(
        from data: Data,
        homeDirectory: String = NSHomeDirectory()
    ) throws -> TinycastParsedIndex {
        let totalSize = data.count
        guard totalSize >= headerSize else {
            throw TinycastIndexError.fileTooSmall
        }

        return try data.withUnsafeBytes { rawBuffer -> TinycastParsedIndex in
            guard let base = rawBuffer.baseAddress else {
                throw TinycastIndexError.fileTooSmall
            }

            // 1. Validate magic
            for i in 0..<8 {
                if rawBuffer[i] != magicBytes[i] {
                    throw TinycastIndexError.invalidMagic
                }
            }

            let version = readUInt32LE(base, at: 8)
            guard version == supportedVersion else {
                throw TinycastIndexError.unsupportedVersion(version)
            }

            let rootCount = readUInt32LE(base, at: 12)
            let nodeCount64 = readUInt64LE(base, at: 16)
            let dirCount64 = readUInt64LE(base, at: 24)
            let nonEmptyDirCount64 = readUInt64LE(base, at: 32)
            let nameCount64 = readUInt64LE(base, at: 40)
            let stringBlobSize64 = readUInt64LE(base, at: 48)
            let lastFSEventID = readUInt64LE(base, at: 56)
            let configHash = readUInt64LE(base, at: 64)
            let updatedAtRaw = Double(bitPattern: readUInt64LE(base, at: 72))

            guard
                let nodeCount = Int(exactly: nodeCount64),
                let dirCount = Int(exactly: dirCount64),
                let nonEmptyDirCount = Int(exactly: nonEmptyDirCount64),
                let nameCount = Int(exactly: nameCount64),
                let stringBlobSize = Int(exactly: stringBlobSize64),
                nodeCount >= 0, dirCount >= 0, nonEmptyDirCount >= 0, nameCount >= 0, stringBlobSize >= 0
            else {
                throw TinycastIndexError.corruptHeader("count overflows Int")
            }

            guard Int(rootCount) <= nodeCount else {
                throw TinycastIndexError.corruptHeader("rootCount exceeds nodeCount")
            }
            guard dirCount <= nodeCount else {
                throw TinycastIndexError.corruptHeader("directoryCount exceeds nodeCount")
            }
            guard nonEmptyDirCount <= dirCount else {
                throw TinycastIndexError.corruptHeader("nonEmptyDirectoryCount exceeds directoryCount")
            }
            guard nodeCount <= totalSize else {
                throw TinycastIndexError.corruptHeader("nodeCount exceeds file size")
            }

            let updatedAt: Date? = (updatedAtRaw.isFinite && updatedAtRaw > 0)
                ? Date(timeIntervalSince1970: updatedAtRaw)
                : nil

            let header = TinycastIndexHeader(
                version: version,
                rootCount: rootCount,
                nodeCount: nodeCount,
                directoryCount: dirCount,
                nonEmptyDirectoryCount: nonEmptyDirCount,
                nameCount: nameCount,
                stringBlobSize: stringBlobSize,
                lastFSEventID: lastFSEventID,
                configHash: configHash,
                updatedAt: updatedAt
            )

            if nodeCount == 0 || dirCount == 0 || rootCount == 0 {
                return TinycastParsedIndex(header: header, directories: [])
            }

            // 2. Compute and validate all section offsets with overflow protection
            let bitsetWords = (nodeCount / 64) + ((nodeCount % 64) == 0 ? 0 : 1)

            var cursor = headerSize
            func advance(count: Int, stride: Int, section: String) throws -> Int {
                let start = cursor
                let (byteLen, mulOverflow) = count.multipliedReportingOverflow(by: stride)
                guard !mulOverflow, byteLen >= 0 else {
                    throw TinycastIndexError.truncatedSection(section)
                }
                let (unalignedEnd, addOverflow) = start.addingReportingOverflow(byteLen)
                guard !addOverflow, unalignedEnd <= totalSize else {
                    throw TinycastIndexError.truncatedSection(section)
                }
                let (alignedEnd, alignOverflow) = align8Checked(unalignedEnd)
                guard !alignOverflow, alignedEnd <= totalSize else {
                    // Allow the final section to omit trailing alignment padding if unalignedEnd <= totalSize,
                    // while interior sections must have full aligned room.
                    if section == "stringBlob" && unalignedEnd <= totalSize {
                        cursor = unalignedEnd
                        return start
                    }
                    throw TinycastIndexError.truncatedSection(section)
                }
                cursor = alignedEnd
                return start
            }

            let nameIDsOff = try advance(count: nodeCount, stride: 4, section: "nameIDs")
            let mtimesOff = try advance(count: nodeCount, stride: 4, section: "mtimes")
            _ = try advance(count: nodeCount, stride: 1, section: "flags")
            let isDirOff = try advance(count: bitsetWords, stride: 8, section: "isDirBitset")
            let dirRankOff = try advance(count: bitsetWords, stride: 4, section: "dirRankPrefix")
            let firstChildOff = try advance(count: dirCount, stride: 4, section: "firstChild")
            let childCountOff = try advance(count: dirCount, stride: 4, section: "childCount")
            _ = try advance(count: dirCount, stride: 4, section: "subtreeEnd")
            _ = try advance(count: nonEmptyDirCount, stride: 4, section: "nonEmptyChildStarts")
            _ = try advance(count: nonEmptyDirCount, stride: 4, section: "nonEmptyDirNodeIDs")
            let nameEndsOff = try advance(count: nameCount, stride: 4, section: "nameEndOffsets")
            _ = try advance(count: nameCount, stride: 8, section: "nameMetadata")
            let stringBlobOff = try advance(count: stringBlobSize, stride: 1, section: "stringBlob")

            // 3. Helper closures with full bounds checks
            func readName(nameID: Int) throws -> String {
                guard nameID >= 0 && nameID < nameCount else {
                    throw TinycastIndexError.outOfBoundsReference("nameID \(nameID) >= \(nameCount)")
                }
                let startByte = (nameID == 0) ? 0 : Int(readUInt32LE(base, at: nameEndsOff + (nameID - 1) * 4))
                let endByte = Int(readUInt32LE(base, at: nameEndsOff + nameID * 4))
                guard startByte >= 0 && startByte <= endByte && endByte <= stringBlobSize else {
                    throw TinycastIndexError.outOfBoundsReference(
                        "string slice \(startByte)..<\(endByte) exceeds blob \(stringBlobSize)"
                    )
                }
                if startByte == endByte {
                    return ""
                }
                let slicePtr = UnsafeBufferPointer(
                    start: base.advanced(by: stringBlobOff + startByte).assumingMemoryBound(to: UInt8.self),
                    count: endByte - startByte
                )
                return String(decoding: slicePtr, as: UTF8.self)
            }

            func isDirectory(nodeID: Int) -> Bool {
                let wordIdx = nodeID >> 6
                let bitIdx = nodeID & 63
                let word = readUInt64LE(base, at: isDirOff + wordIdx * 8)
                return ((word >> bitIdx) & 1) == 1
            }

            func directoryIndex(for nodeID: Int) throws -> Int {
                let wordIdx = nodeID >> 6
                let bitIdx = nodeID & 63
                let prefix = Int(readUInt32LE(base, at: dirRankOff + wordIdx * 4))
                let word = readUInt64LE(base, at: isDirOff + wordIdx * 8)
                let mask: UInt64 = (bitIdx == 0) ? 0 : ((UInt64(1) << bitIdx) &- 1)
                let idx = prefix + (word & mask).nonzeroBitCount
                guard idx >= 0 && idx < dirCount else {
                    throw TinycastIndexError.outOfBoundsReference("dirIndex \(idx) >= \(dirCount)")
                }
                return idx
            }

            // 4. Iterative DFS traversal over directories only (skips all file nodes).
            // Resolve each root's canonical symlink target once so descendants inherit canonical paths
            // with O(rootCount) syscalls and deduplicate cleanly against Finder/Favorites/zoxide.
            var directories: [IndexedDirectory] = []
            directories.reserveCapacity(dirCount)

            let normalizedHome = PathUtilities.normalizePath(homeDirectory, homeDirectory: homeDirectory)
            var visited = [Bool](repeating: false, count: nodeCount)
            var stack: [(nodeID: Int, path: String, canonicalPath: String, name: String, depth: Int)] = []
            stack.reserveCapacity(min(dirCount, 1024))

            for r in stride(from: Int(rootCount) - 1, through: 0, by: -1) {
                guard isDirectory(nodeID: r) else { continue }
                let rootNameID = Int(readUInt32LE(base, at: nameIDsOff + r * 4))
                let rawRootPath = try readName(nameID: rootNameID)
                guard !rawRootPath.isEmpty else { continue }
                let rootPath = PathUtilities.normalizePath(rawRootPath, homeDirectory: normalizedHome)
                let canonicalRoot = PathUtilities.canonicalPath(rootPath, homeDirectory: normalizedHome)
                let rootName = PathUtilities.folderName(for: rootPath)
                visited[r] = true
                stack.append((nodeID: r, path: rootPath, canonicalPath: canonicalRoot, name: rootName, depth: 0))
            }

            while let frame = stack.popLast() {
                let nodeID = frame.nodeID
                let curPath = frame.path
                let curCanon = frame.canonicalPath
                let mtime = TimeInterval(readUInt32LE(base, at: mtimesOff + nodeID * 4))

                directories.append(
                    IndexedDirectory(
                        preNormalizedPath: curPath,
                        canonicalPath: curCanon,
                        name: frame.name,
                        normalizedHome: normalizedHome,
                        modifiedAt: mtime
                    )
                )

                guard frame.depth < maxTraversalDepth else { continue }

                let dirIdx = try directoryIndex(for: nodeID)
                let firstChild = Int(readUInt32LE(base, at: firstChildOff + dirIdx * 4))
                let childCount = Int(readUInt32LE(base, at: childCountOff + dirIdx * 4))
                guard childCount > 0 else { continue }

                let (childEnd, endOverflow) = firstChild.addingReportingOverflow(childCount)
                guard !endOverflow, firstChild >= 0, childEnd <= nodeCount else {
                    throw TinycastIndexError.outOfBoundsReference(
                        "children \(firstChild)..<\(childEnd) exceed nodeCount \(nodeCount)"
                    )
                }

                let basePrefix = (curPath == "/") ? "" : curPath
                let canonPrefix = (curCanon == "/") ? "" : curCanon
                for childID in stride(from: childEnd - 1, through: firstChild, by: -1) {
                    guard isDirectory(nodeID: childID), !visited[childID] else { continue }
                    visited[childID] = true
                    let childNameID = Int(readUInt32LE(base, at: nameIDsOff + childID * 4))
                    let childName = try readName(nameID: childNameID)
                    guard !childName.isEmpty else { continue }
                    let childPath = basePrefix + "/" + childName
                    let childCanon = (canonPrefix == basePrefix) ? childPath : (canonPrefix + "/" + childName)
                    stack.append((nodeID: childID, path: childPath, canonicalPath: childCanon, name: childName, depth: frame.depth + 1))
                }
            }

            return TinycastParsedIndex(header: header, directories: directories)
        }
    }

    @inline(__always)
    private static func readUInt32LE(_ base: UnsafeRawPointer, at offset: Int) -> UInt32 {
        var val: UInt32 = 0
        withUnsafeMutableBytes(of: &val) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 4))
        }
        return UInt32(littleEndian: val)
    }

    @inline(__always)
    private static func readUInt64LE(_ base: UnsafeRawPointer, at offset: Int) -> UInt64 {
        var val: UInt64 = 0
        withUnsafeMutableBytes(of: &val) { dst in
            dst.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: offset), count: 8))
        }
        return UInt64(littleEndian: val)
    }

    @inline(__always)
    private static func align8Checked(_ value: Int) -> (Int, Bool) {
        let (added, overflow) = value.addingReportingOverflow(7)
        if overflow { return (0, true) }
        return (added & ~7, false)
    }
}

/// Thread-safe, lazy-reloading provider over Tinycast's `FileIndex/index.bin`.
///
/// Performs zero background disk crawling. Only inspects file `mtime` and `size` on demand
/// (throttled) and parses `index.bin` read-only off the main thread when the file changes.
public final class TinycastIndexStore: @unchecked Sendable {
    private struct FileFingerprint: Equatable {
        let path: String
        let modificationDate: Date
        let fileSize: UInt64
    }

    /// Fast state lock: held only for in-memory snapshot reads and commits so `snapshot()` never blocks on I/O.
    private let stateLock = NSLock()
    /// Serializes disk reads/parses so concurrent cold-start calls never run duplicate parses.
    private let loadLock = NSLock()

    private let homeDirectory: String
    private let minStatInterval: TimeInterval

    private var cachedDirectories: [IndexedDirectory] = []
    private var cachedFingerprint: FileFingerprint?
    private var cachedStatus: TinycastIndexStatus
    private var lastStatTime: Date = .distantPast
    private var enabled: Bool
    private var indexPath: String
    private var configGeneration: UInt64 = 0

    public init(
        indexPath: String = JumpBarConfig.defaultTinycastIndexPath,
        enabled: Bool = true,
        homeDirectory: String = NSHomeDirectory(),
        minStatInterval: TimeInterval = 1.5
    ) {
        self.indexPath = PathUtilities.normalizePath(indexPath, homeDirectory: homeDirectory)
        self.enabled = enabled
        self.homeDirectory = homeDirectory
        self.minStatInterval = minStatInterval
        self.cachedStatus = enabled
            ? .notFound(expectedPath: self.indexPath)
            : .disabled(indexPath: self.indexPath)
    }

    /// Updates enabled state or custom index file path without triggering disk scanning.
    /// Increments `configGeneration` so any in-flight background load cannot overwrite newer settings.
    public func configure(enabled: Bool, indexPath: String) {
        let normalized = PathUtilities.normalizePath(indexPath, homeDirectory: homeDirectory)
        stateLock.withLock {
            let pathChanged = (normalized != self.indexPath)
            let enabledChanged = (enabled != self.enabled)
            guard pathChanged || enabledChanged else { return }

            self.configGeneration &+= 1
            self.enabled = enabled
            self.indexPath = normalized
            if !enabled {
                self.cachedDirectories = []
                self.cachedFingerprint = nil
                self.cachedStatus = .disabled(indexPath: normalized)
            } else {
                self.cachedDirectories = []
                self.cachedFingerprint = nil
                self.lastStatTime = .distantPast
                self.cachedStatus = .notFound(expectedPath: normalized)
            }
        }
    }

    /// Instant in-memory snapshot of currently loaded Tinycast directories (non-blocking).
    public func snapshot() -> (directories: [IndexedDirectory], status: TinycastIndexStatus) {
        stateLock.withLock {
            (cachedDirectories, cachedStatus)
        }
    }

    /// Checks `mtime`/`size` and lazily reloads `index.bin` only if modified since the last load.
    /// Deduplicates concurrent parses via `loadLock` and validates `configGeneration` before committing.
    @discardableResult
    public func refreshIfNeeded(force: Bool = false) -> TinycastIndexStatus {
        // Fast check without acquiring loadLock when already throttled or disabled.
        let quickResult: TinycastIndexStatus? = stateLock.withLock {
            if !enabled {
                cachedStatus = .disabled(indexPath: indexPath)
                return cachedStatus
            }
            if !force,
               cachedFingerprint != nil,
               Date().timeIntervalSince(lastStatTime) < minStatInterval {
                return cachedStatus
            }
            return nil
        }
        if let quickResult { return quickResult }

        loadLock.lock()
        defer { loadLock.unlock() }

        let now = Date()
        let prep: (startGen: UInt64, path: String, prevFingerprint: FileFingerprint?, earlyStatus: TinycastIndexStatus?) = stateLock.withLock {
            if !enabled {
                cachedStatus = .disabled(indexPath: indexPath)
                return (configGeneration, indexPath, nil, cachedStatus)
            }
            if !force,
               cachedFingerprint != nil,
               now.timeIntervalSince(lastStatTime) < minStatInterval {
                return (configGeneration, indexPath, cachedFingerprint, cachedStatus)
            }
            lastStatTime = now
            return (configGeneration, indexPath, cachedFingerprint, nil)
        }

        if let early = prep.earlyStatus {
            return early
        }

        let startGen = prep.startGen
        let path = prep.path
        let fm = FileManager.default

        func commitIfCurrent(
            directories: [IndexedDirectory],
            fingerprint: FileFingerprint?,
            status: TinycastIndexStatus
        ) -> TinycastIndexStatus {
            stateLock.withLock {
                guard self.configGeneration == startGen, self.enabled, self.indexPath == path else {
                    return self.cachedStatus
                }
                self.cachedDirectories = directories
                self.cachedFingerprint = fingerprint
                self.cachedStatus = status
                return status
            }
        }

        guard fm.fileExists(atPath: path) else {
            return commitIfCurrent(directories: [], fingerprint: nil, status: .notFound(expectedPath: path))
        }

        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fm.attributesOfItem(atPath: path)
        } catch {
            return commitIfCurrent(
                directories: [],
                fingerprint: nil,
                status: .incompatible(reason: error.localizedDescription, indexPath: path)
            )
        }

        let mtime = (attrs[.modificationDate] as? Date) ?? .distantPast
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let currentFingerprint = FileFingerprint(path: path, modificationDate: mtime, fileSize: size)

        if !force && currentFingerprint == prep.prevFingerprint {
            return stateLock.withLock { cachedStatus }
        }

        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe])
            let parsed = try TinycastIndexReader.parseDirectories(from: data, homeDirectory: homeDirectory)
            let status = TinycastIndexStatus.connected(
                directoryCount: parsed.directories.count,
                updatedAt: parsed.header.updatedAt ?? mtime,
                indexPath: path
            )
            return commitIfCurrent(directories: parsed.directories, fingerprint: currentFingerprint, status: status)
        } catch let err as TinycastIndexError {
            return commitIfCurrent(
                directories: [],
                fingerprint: nil,
                status: .incompatible(reason: err.description, indexPath: path)
            )
        } catch {
            return commitIfCurrent(
                directories: [],
                fingerprint: nil,
                status: .incompatible(reason: error.localizedDescription, indexPath: path)
            )
        }
    }
}
