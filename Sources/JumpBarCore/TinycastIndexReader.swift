import Darwin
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

/// Decoded snapshot containing BOTH directories and files extracted from Tinycast's `FileIndex/index.bin`.
public struct TinycastParsedIndex: Equatable, Sendable {
    public let header: TinycastIndexHeader
    public let index: TinycastIndexSnapshot

    public var directories: [IndexedDirectory] { index.directories }
    public var files: [IndexedFile] { index.files }

    public init(header: TinycastIndexHeader, index: TinycastIndexSnapshot) {
        self.header = header
        self.index = index
    }
}

/// Clean, bounds-checked, read-only Swift decoder for Tinycast's `FileIndex/index.bin` (`TCFIDX01` v2).
///
/// Extracts ALL directories AND files in one single cache-friendly pass:
/// - Directories (~7.8k) store pre-normalized paths and lowercase UTF-8 display paths.
/// - Files (~57.9k) store compact `(parentDirIndex, name, lowerNameOffset, lowerNameLength, mtime)`
///   plus a single contiguous UTF-8 lowercase filename arena so full paths are materialized lazily
///   only for matched top candidates (zero eager full-path string allocations for 57k+ files!).
public enum TinycastIndexReader {
    public static let magicBytes: [UInt8] = Array("TCFIDX01".utf8)
    public static let headerSize = 96
    public static let supportedVersion: UInt32 = 2
    private static let maxTraversalDepth = 128
    /// Hard safety cap on the lowercase file-name arena (well below `Int32.max`) to prevent
    /// malformed deduplicated `nameID` amplification from exhausting memory or overflowing `Int32`.
    private static let maxArenaBytes = 256 * 1024 * 1024

    /// Parses both directories and files from raw `index.bin` bytes with strict bounds checking.
    public static func parseIndex(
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
            guard dirCount <= Int(Int32.max) else {
                throw TinycastIndexError.corruptHeader("directoryCount overflows Int32")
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
                return TinycastParsedIndex(header: header, index: .empty)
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

            let blobBase = base.advanced(by: stringBlobOff).assumingMemoryBound(to: UInt8.self)

            // 3. Helper closures with full bounds checks
            func readNameSlice(nameID: Int) throws -> (start: Int, count: Int) {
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
                return (startByte, endByte - startByte)
            }

            func readName(nameID: Int) throws -> String {
                let slice = try readNameSlice(nameID: nameID)
                guard slice.count > 0 else { return "" }
                let ptr = UnsafeBufferPointer(start: blobBase.advanced(by: slice.start), count: slice.count)
                return String(decoding: ptr, as: UTF8.self)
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

            // 4. Single-pass iterative DFS extracting BOTH directories (~7.8k) AND files (~57.9k).
            //    Files reference their parent directory by Int32 index and share one contiguous
            //    UTF-8 lowercase filename arena so full paths are built lazily only for top matches.
            let estimatedFiles = max(0, nodeCount - dirCount)
            var directories: [IndexedDirectory] = []
            directories.reserveCapacity(dirCount)

            var files: [IndexedFile] = []
            files.reserveCapacity(estimatedFiles)

            var fileLowerNameArena: [UInt8] = []
            fileLowerNameArena.reserveCapacity(min(stringBlobSize + (stringBlobSize >> 2), maxArenaBytes))

            // Deduplicate UTF-8 String decoding and lowercase arena storage per unique `nameID`.
            var decodedNameCache = [String?](repeating: nil, count: nameCount)
            var arenaOffsetCache = [Int32](repeating: -1, count: nameCount)
            var arenaLengthCache = [Int32](repeating: 0, count: nameCount)
            var lowerScratch: [UInt8] = []
            lowerScratch.reserveCapacity(256)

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

                guard directories.count < Int(Int32.max) else {
                    throw TinycastIndexError.outOfBoundsReference("directory table overflows Int32")
                }
                let currentDirArrayIndex = Int32(directories.count)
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
                    guard !visited[childID] else { continue }
                    visited[childID] = true

                    let childNameID = Int(readUInt32LE(base, at: nameIDsOff + childID * 4))
                    let slice = try readNameSlice(nameID: childNameID)
                    guard slice.count > 0 else { continue }

                    let childName: String
                    if let cached = decodedNameCache[childNameID] {
                        childName = cached
                    } else {
                        let ptr = UnsafeBufferPointer(start: blobBase.advanced(by: slice.start), count: slice.count)
                        let decoded = String(decoding: ptr, as: UTF8.self)
                        decodedNameCache[childNameID] = decoded
                        childName = decoded
                    }

                    if isDirectory(nodeID: childID) {
                        let childPath = basePrefix + "/" + childName
                        let childCanon = (canonPrefix == basePrefix) ? childPath : (canonPrefix + "/" + childName)
                        stack.append((
                            nodeID: childID,
                            path: childPath,
                            canonicalPath: childCanon,
                            name: childName,
                            depth: frame.depth + 1
                        ))
                    } else {
                        let lowerOff: Int32
                        let lowerLen: Int32
                        let cachedOff = arenaOffsetCache[childNameID]
                        if cachedOff >= 0 {
                            lowerOff = cachedOff
                            lowerLen = arenaLengthCache[childNameID]
                        } else {
                            let ptr = UnsafeBufferPointer(start: blobBase.advanced(by: slice.start), count: slice.count)
                            var needsUnicodeLower = false
                            lowerScratch.removeAll(keepingCapacity: true)
                            var bi = 0
                            let bCount = slice.count
                            while bi < bCount {
                                let b = ptr[bi]
                                if b < 0x80 {
                                    lowerScratch.append((b >= 65 && b <= 90) ? (b &+ 32) : b)
                                    bi &+= 1
                                } else if b >= 0xE3 && b <= 0xE9 && bi + 2 < bCount
                                    && (ptr[bi &+ 1] & 0xC0) == 0x80
                                    && (ptr[bi &+ 2] & 0xC0) == 0x80 {
                                    // U+3000..U+9FFF (CJK Ideographs/Kana/Punctuation) is 100% caseless in Unicode.
                                    lowerScratch.append(b)
                                    lowerScratch.append(ptr[bi &+ 1])
                                    lowerScratch.append(ptr[bi &+ 2])
                                    bi &+= 3
                                } else {
                                    needsUnicodeLower = true
                                    break
                                }
                            }
                            let newOff = Int32(fileLowerNameArena.count)
                            if !needsUnicodeLower {
                                guard lowerScratch.count <= maxArenaBytes - fileLowerNameArena.count else {
                                    throw TinycastIndexError.outOfBoundsReference("fileLowerNameArena exceeds limit")
                                }
                                fileLowerNameArena.append(contentsOf: lowerScratch)
                            } else {
                                let lowerUTF8 = childName.lowercased().utf8
                                guard lowerUTF8.count <= maxArenaBytes - fileLowerNameArena.count else {
                                    throw TinycastIndexError.outOfBoundsReference("fileLowerNameArena exceeds limit")
                                }
                                fileLowerNameArena.append(contentsOf: lowerUTF8)
                            }
                            let newLen = Int32(fileLowerNameArena.count) - newOff
                            arenaOffsetCache[childNameID] = newOff
                            arenaLengthCache[childNameID] = newLen
                            lowerOff = newOff
                            lowerLen = newLen
                        }
                        let fileMtime = TimeInterval(readUInt32LE(base, at: mtimesOff + childID * 4))
                        files.append(
                            IndexedFile(
                                parentDirIndex: currentDirArrayIndex,
                                name: childName,
                                lowerNameOffset: lowerOff,
                                lowerNameLength: lowerLen,
                                modifiedAt: fileMtime
                            )
                        )
                    }
                }
            }

            let snapshot = TinycastIndexSnapshot(
                directories: directories,
                files: files,
                fileLowerNameArena: fileLowerNameArena
            )
            return TinycastParsedIndex(header: header, index: snapshot)
        }
    }

    /// Convenience alias for callers expecting `parseDirectories(from:homeDirectory:)`.
    public static func parseDirectories(
        from data: Data,
        homeDirectory: String = NSHomeDirectory()
    ) throws -> TinycastParsedIndex {
        try parseIndex(from: data, homeDirectory: homeDirectory)
    }

    @inline(__always)
    private static func readUInt32LE(_ base: UnsafeRawPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private static func readUInt64LE(_ base: UnsafeRawPointer, at offset: Int) -> UInt64 {
        UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    @inline(__always)
    private static func align8Checked(_ value: Int) -> (Int, Bool) {
        let (added, overflow) = value.addingReportingOverflow(7)
        if overflow { return (0, true) }
        return (added & ~7, false)
    }
}

/// Thread-safe, lazy-reloading provider over Tinycast's `FileIndex/index.bin` (both folders and files).
///
/// Performs zero background disk crawling. Watches `FileIndex/` for atomic index updates via a
/// lightweight `DispatchSource` (when started), reads `index.bin` safely into heap memory (avoiding
/// cross-process `mmap` `SIGBUS`), and preserves the last known-good snapshot across transient errors.
public final class TinycastIndexStore: @unchecked Sendable {
    private struct FileFingerprint: Equatable {
        let path: String
        let modificationDate: Date
        let fileSize: UInt64
    }

    private let stateLock = NSLock()
    private let loadLock = NSLock()
    private let watchQueue = DispatchQueue(label: "com.yhzhu99.JumpBar.TinycastWatch", qos: .utility)

    private let homeDirectory: String
    private let minStatInterval: TimeInterval
    private let transientRetryBackoff: TimeInterval = 0.5
    private let sustainedErrorThreshold = 3

    private var cachedIndex: TinycastIndexSnapshot = .empty
    private var cachedFingerprint: FileFingerprint?
    private var cachedStatus: TinycastIndexStatus
    private var lastStatTime: Date = .distantPast
    private var consecutiveErrors: Int = 0
    private var enabled: Bool
    private var indexPath: String
    private var configGeneration: UInt64 = 0

    // Directory watcher state (accessed exclusively on `watchQueue`)
    private var isWatching = false
    private var watchDebounceSeconds: TimeInterval = 0.25
    private var watchOnReload: (@Sendable (TinycastIndexStatus) -> Void)?
    private var dirWatcher: DispatchSourceFileSystemObject?
    private var watchedDirectoryPath: String?
    private var watchedDirectoryFD: Int32 = -1
    private var watchDebounceWork: DispatchWorkItem?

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

    deinit {
        watchDebounceWork?.cancel()
        dirWatcher?.cancel()
    }

    /// Starts watching the parent `FileIndex/` directory for atomic index replacements.
    public func startWatching(
        debounceSeconds: TimeInterval = 0.25,
        onReload: @escaping @Sendable (TinycastIndexStatus) -> Void
    ) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isWatching = true
            self.watchDebounceSeconds = max(0.05, debounceSeconds)
            self.watchOnReload = onReload
            self.reconcileDirectoryWatcherOnWatchQueue()
        }
    }

    /// Stops watching the parent `FileIndex/` directory and releases its file descriptor.
    public func stopWatching() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isWatching = false
            self.watchOnReload = nil
            self.teardownDirectoryWatcherOnWatchQueue()
        }
    }

    /// Updates enabled state or custom index file path without triggering disk scanning.
    /// Increments `configGeneration` so any in-flight background load cannot overwrite newer settings.
    public func configure(enabled: Bool, indexPath: String) {
        let normalized = PathUtilities.normalizePath(indexPath, homeDirectory: homeDirectory)
        let didChange: Bool = stateLock.withLock {
            let pathChanged = (normalized != self.indexPath)
            let enabledChanged = (enabled != self.enabled)
            guard pathChanged || enabledChanged else { return false }

            self.configGeneration &+= 1
            self.enabled = enabled
            self.indexPath = normalized
            self.consecutiveErrors = 0
            if !enabled {
                self.cachedIndex = .empty
                self.cachedFingerprint = nil
                self.cachedStatus = .disabled(indexPath: normalized)
            } else {
                self.cachedIndex = .empty
                self.cachedFingerprint = nil
                self.lastStatTime = .distantPast
                self.cachedStatus = .notFound(expectedPath: normalized)
            }
            return true
        }

        if didChange {
            watchQueue.async { [weak self] in
                self?.reconcileDirectoryWatcherOnWatchQueue()
            }
        }
    }

    /// Instant in-memory snapshot of currently loaded Tinycast folders & files (non-blocking).
    public func snapshot() -> (index: TinycastIndexSnapshot, status: TinycastIndexStatus) {
        stateLock.withLock {
            (cachedIndex, cachedStatus)
        }
    }

    /// Checks `mtime`/`size` and lazily reloads `index.bin` only if modified since the last load.
    /// Deduplicates concurrent parses via `loadLock` and validates `configGeneration` before committing.
    @discardableResult
    public func refreshIfNeeded(force: Bool = false) -> TinycastIndexStatus {
        refreshInternal(forceParse: force, bypassStatThrottle: force).status
    }

    private func refreshInternal(
        forceParse: Bool,
        bypassStatThrottle: Bool
    ) -> (status: TinycastIndexStatus, changed: Bool) {
        let quickResult: TinycastIndexStatus? = stateLock.withLock {
            if !enabled {
                cachedStatus = .disabled(indexPath: indexPath)
                return cachedStatus
            }
            if !bypassStatThrottle,
               cachedFingerprint != nil,
               Date().timeIntervalSince(lastStatTime) < minStatInterval {
                return cachedStatus
            }
            return nil
        }
        if let quickResult { return (quickResult, false) }

        loadLock.lock()
        defer { loadLock.unlock() }

        let now = Date()
        let prep: (
            startGen: UInt64,
            path: String,
            prevFingerprint: FileFingerprint?,
            hasPriorCache: Bool,
            earlyStatus: TinycastIndexStatus?
        ) = stateLock.withLock {
            if !enabled {
                cachedStatus = .disabled(indexPath: indexPath)
                return (configGeneration, indexPath, nil, false, cachedStatus)
            }
            if !bypassStatThrottle,
               cachedFingerprint != nil,
               now.timeIntervalSince(lastStatTime) < minStatInterval {
                return (configGeneration, indexPath, cachedFingerprint, !cachedIndex.isEmpty, cachedStatus)
            }
            lastStatTime = now
            return (configGeneration, indexPath, cachedFingerprint, !cachedIndex.isEmpty, nil)
        }

        if let early = prep.earlyStatus {
            return (early, false)
        }

        let startGen = prep.startGen
        let path = prep.path
        let fm = FileManager.default

        func commitSuccess(
            index: TinycastIndexSnapshot,
            fingerprint: FileFingerprint,
            status: TinycastIndexStatus
        ) -> (TinycastIndexStatus, Bool) {
            stateLock.withLock {
                guard self.configGeneration == startGen, self.enabled, self.indexPath == path else {
                    return (self.cachedStatus, false)
                }
                let changed = (self.cachedFingerprint != fingerprint || self.cachedStatus != status)
                self.cachedIndex = index
                self.cachedFingerprint = fingerprint
                self.cachedStatus = status
                self.consecutiveErrors = 0
                return (status, changed)
            }
        }

        func commitNotFound() -> (TinycastIndexStatus, Bool) {
            stateLock.withLock {
                guard self.configGeneration == startGen, self.enabled, self.indexPath == path else {
                    return (self.cachedStatus, false)
                }
                let nextStatus: TinycastIndexStatus = .notFound(expectedPath: path)
                let changed = (self.cachedStatus != nextStatus || !self.cachedIndex.isEmpty)
                self.cachedIndex = .empty
                self.cachedFingerprint = nil
                self.cachedStatus = nextStatus
                self.consecutiveErrors = 0
                return (nextStatus, changed)
            }
        }

        func commitTransientOrSustainedError(reason: String) -> (TinycastIndexStatus, Bool) {
            stateLock.withLock {
                guard self.configGeneration == startGen, self.enabled, self.indexPath == path else {
                    return (self.cachedStatus, false)
                }
                self.consecutiveErrors += 1
                // Allow a quicker retry after short backoff instead of waiting full `minStatInterval`.
                let backoffLead = max(0, self.minStatInterval - self.transientRetryBackoff)
                self.lastStatTime = Date().addingTimeInterval(-backoffLead)

                if !self.cachedIndex.isEmpty {
                    // Never destructively wipe a known-good index snapshot on transient rewrite/read errors.
                    JumpBarLog.tinycast.warning(
                        "Transient Tinycast index error #\(self.consecutiveErrors, privacy: .public) (\(reason, privacy: .public)); preserving \(self.cachedIndex.directories.count, privacy: .public) dirs / \(self.cachedIndex.files.count, privacy: .public) files"
                    )
                    if self.consecutiveErrors >= self.sustainedErrorThreshold {
                        let nextStatus: TinycastIndexStatus = .incompatible(reason: reason, indexPath: path)
                        let changed = (self.cachedStatus != nextStatus)
                        self.cachedStatus = nextStatus
                        return (nextStatus, changed)
                    }
                    return (self.cachedStatus, false)
                }

                JumpBarLog.tinycast.error("Tinycast index unreadable: \(reason, privacy: .public)")
                let nextStatus: TinycastIndexStatus = .incompatible(reason: reason, indexPath: path)
                let changed = (self.cachedStatus != nextStatus)
                self.cachedFingerprint = nil
                self.cachedStatus = nextStatus
                return (nextStatus, changed)
            }
        }

        // Handle brief non-atomic unlink+rename gracefully before declaring notFound.
        if !fm.fileExists(atPath: path) {
            if prep.hasPriorCache {
                Thread.sleep(forTimeInterval: 0.015)
            }
            if !fm.fileExists(atPath: path) {
                JumpBarLog.tinycast.info("Tinycast index not found on disk")
                return commitNotFound()
            }
        }

        // Attempt stat + heap read + parse, retrying once after 25ms if a prior cache exists
        // and we hit a mid-write race.
        let maxAttempts = prep.hasPriorCache ? 2 : 1
        var lastErrorReason = "unknown read error"

        for attempt in 1...maxAttempts {
            do {
                let attrs = try fm.attributesOfItem(atPath: path)
                let mtime = (attrs[.modificationDate] as? Date) ?? .distantPast
                let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                let currentFingerprint = FileFingerprint(path: path, modificationDate: mtime, fileSize: size)

                if !forceParse && currentFingerprint == prep.prevFingerprint {
                    let current = stateLock.withLock { () -> TinycastIndexStatus in
                        self.consecutiveErrors = 0
                        return self.cachedStatus
                    }
                    return (current, false)
                }

                // Read directly into heap memory (no `.mappedIfSafe`) to eliminate cross-process SIGBUS risk.
                let start = CFAbsoluteTimeGetCurrent()
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let parsed = try TinycastIndexReader.parseIndex(from: data, homeDirectory: homeDirectory)
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                let status = TinycastIndexStatus.connected(
                    directoryCount: parsed.index.directories.count,
                    fileCount: parsed.index.files.count,
                    updatedAt: parsed.header.updatedAt ?? mtime,
                    indexPath: path
                )
                JumpBarLog.tinycast.info(
                    "Loaded Tinycast index: \(parsed.index.directories.count, privacy: .public) dirs, \(parsed.index.files.count, privacy: .public) files in \(elapsedMs, format: .fixed(precision: 1)) ms"
                )
                let committed = commitSuccess(index: parsed.index, fingerprint: currentFingerprint, status: status)
                watchQueue.async { [weak self] in
                    guard let self, self.isWatching else { return }
                    self.reconcileDirectoryWatcherOnWatchQueue()
                }
                return committed
            } catch let err as TinycastIndexError {
                lastErrorReason = err.description
            } catch {
                lastErrorReason = error.localizedDescription
            }

            if attempt < maxAttempts {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }

        return commitTransientOrSustainedError(reason: lastErrorReason)
    }

    // MARK: - FileIndex Directory Watcher (watchQueue only)

    private func reconcileDirectoryWatcherOnWatchQueue() {
        guard isWatching else {
            teardownDirectoryWatcherOnWatchQueue()
            return
        }

        let (isEnabled, currentIndexPath) = stateLock.withLock { (enabled, indexPath) }
        guard isEnabled, !currentIndexPath.isEmpty else {
            teardownDirectoryWatcherOnWatchQueue()
            return
        }

        let dirPath = URL(fileURLWithPath: currentIndexPath).deletingLastPathComponent().path
        if dirWatcher != nil && watchedDirectoryPath == dirPath && watchedDirectoryFD >= 0 {
            var fdStat = stat()
            var pathStat = stat()
            if fstat(watchedDirectoryFD, &fdStat) == 0,
               stat(dirPath, &pathStat) == 0,
               fdStat.st_dev == pathStat.st_dev,
               fdStat.st_ino == pathStat.st_ino {
                return
            }
            JumpBarLog.tinycast.info("FileIndex directory inode changed; re-attaching watcher")
        }

        teardownDirectoryWatcherOnWatchQueue()

        let fd = open(dirPath, O_EVTONLY)
        guard fd >= 0 else {
            JumpBarLog.tinycast.debug("Tinycast FileIndex directory unavailable for watching (errno=\(errno, privacy: .public))")
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .attrib, .delete, .revoke],
            queue: watchQueue
        )
        source.setEventHandler { [weak self] in
            guard let self, let flags = self.dirWatcher?.data else { return }
            if !flags.isDisjoint(with: [.delete, .rename, .revoke]) {
                JumpBarLog.tinycast.info("FileIndex directory vnode replaced/deleted; scheduling watcher re-attach")
                self.teardownDirectoryWatcherOnWatchQueue()
                self.scheduleWatchReloadOnWatchQueue(reattachWatcher: true)
            } else {
                self.scheduleWatchReloadOnWatchQueue(reattachWatcher: false)
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()

        self.dirWatcher = source
        self.watchedDirectoryPath = dirPath
        self.watchedDirectoryFD = fd
        JumpBarLog.tinycast.debug("Started FileIndex directory watcher")
    }

    private func teardownDirectoryWatcherOnWatchQueue() {
        watchDebounceWork?.cancel()
        watchDebounceWork = nil
        if let watcher = dirWatcher {
            watcher.cancel()
            dirWatcher = nil
        }
        watchedDirectoryPath = nil
        watchedDirectoryFD = -1
    }

    private func scheduleWatchReloadOnWatchQueue(reattachWatcher: Bool) {
        watchDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isWatching else { return }
            if reattachWatcher || self.dirWatcher == nil {
                self.reconcileDirectoryWatcherOnWatchQueue()
            }
            let callback = self.watchOnReload
            let result = self.refreshInternal(forceParse: false, bypassStatThrottle: true)
            if result.changed, let callback {
                callback(result.status)
            }
        }
        watchDebounceWork = work
        watchQueue.asyncAfter(deadline: .now() + watchDebounceSeconds, execute: work)
    }
}
