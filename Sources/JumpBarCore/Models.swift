import Foundation
import CoreGraphics

/// Origin category for a candidate folder displayed in JumpBar.
public enum DirectorySource: String, Codable, Sendable, CaseIterable, Hashable {
    case directPath
    case finder
    case favorite
    case recentApp
    case recentGlobal
    case zoxide
    case tinycast

    public var displayBadge: String {
        switch self {
        case .directPath: return "Path"
        case .finder: return "Finder"
        case .favorite: return "Favorite"
        case .recentApp: return "App Recent"
        case .recentGlobal: return "Recent"
        case .zoxide: return "zoxide"
        case .tinycast: return "Tinycast"
        }
    }

    public var symbolName: String {
        switch self {
        case .directPath: return "arrow.right.circle"
        case .finder: return "macwindow"
        case .favorite: return "star.fill"
        case .recentApp: return "clock.arrow.circlepath"
        case .recentGlobal: return "clock"
        case .zoxide: return "bolt.fill"
        case .tinycast: return "folder"
        }
    }

    /// Priority used when merging duplicate canonical paths from multiple sources.
    public var mergePriority: Int {
        switch self {
        case .directPath: return 100
        case .finder: return 90
        case .favorite: return 80
        case .recentApp: return 70
        case .recentGlobal: return 60
        case .zoxide: return 50
        case .tinycast: return 10
        }
    }
}

/// Section grouping displayed when the search query is empty or filtered.
public enum DirectorySectionKind: String, Sendable, CaseIterable, Hashable {
    case directPath
    case finder
    case favorites
    case recentAndFrequent
    case searchResults

    public var title: String {
        switch self {
        case .directPath: return "Direct Path"
        case .finder: return "Open in Finder"
        case .favorites: return "Favorites"
        case .recentAndFrequent: return "Recent & Frequent"
        case .searchResults: return "Files & Folders"
        }
    }
}

/// A file or folder candidate ready for presentation and navigation.
public struct DirectoryItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let canonicalPath: String
    public let name: String
    public let displayParentPath: String
    public let isDirectory: Bool
    public let source: DirectorySource
    public let isFavorite: Bool
    public let isOpenInFinder: Bool
    public let finderWindowIndex: Int?
    public let exists: Bool
    public let score: Double
    public let matchedNameIndices: [Int]
    public let matchedPathIndices: [Int]

    /// Enclosing directory path (returns `path` itself for folders, or parent directory for files).
    public var enclosingDirectoryPath: String {
        isDirectory ? path : PathUtilities.parentDirectory(of: path)
    }

    /// Lowercased filename extension (empty string for folders or extensionless files).
    public var fileExtension: String {
        guard !isDirectory else { return "" }
        return (name as NSString).pathExtension.lowercased()
    }

    public init(
        path: String,
        canonicalPath: String? = nil,
        name: String? = nil,
        displayParentPath: String? = nil,
        isDirectory: Bool = true,
        source: DirectorySource,
        isFavorite: Bool = false,
        isOpenInFinder: Bool = false,
        finderWindowIndex: Int? = nil,
        exists: Bool = true,
        score: Double = 0,
        matchedNameIndices: [Int] = [],
        matchedPathIndices: [Int] = []
    ) {
        let normalized = PathUtilities.normalizePath(path)
        let canon = canonicalPath ?? normalized
        self.id = canon
        self.path = normalized
        self.canonicalPath = canon
        self.name = name ?? PathUtilities.folderName(for: normalized)
        self.displayParentPath = displayParentPath ?? PathUtilities.abbreviatedParentPath(for: normalized)
        self.isDirectory = isDirectory
        self.source = source
        self.isFavorite = isFavorite
        self.isOpenInFinder = isOpenInFinder
        self.finderWindowIndex = finderWindowIndex
        self.exists = exists
        self.score = score
        self.matchedNameIndices = matchedNameIndices
        self.matchedPathIndices = matchedPathIndices
    }
}

/// A display section containing ranked directory items.
public struct DirectorySection: Identifiable, Hashable, Sendable {
    public let kind: DirectorySectionKind
    public let items: [DirectoryItem]

    public var id: String { kind.rawValue }

    public init(kind: DirectorySectionKind, items: [DirectoryItem]) {
        self.kind = kind
        self.items = items
    }
}

/// Pre-normalized folder entry loaded from Tinycast's `FileIndex/index.bin` for fast in-memory search.
public struct IndexedDirectory: Hashable, Sendable {
    public let path: String
    public let canonicalPath: String
    public let name: String
    public let displayPath: String
    public let displayParentPath: String
    public let lowercaseDisplayPathUTF8: [UInt8]
    public let modifiedAt: TimeInterval

    public var lowercaseName: String { name.lowercased() }
    public var lowercaseDisplayPath: String { displayPath.lowercased() }

    /// Fast pure-Swift initializer for already-normalized paths from Tinycast `index.bin`
    /// (avoids 30,000+ Objective-C `NSString.standardizingPath` calls during parsing).
    public init(
        preNormalizedPath: String,
        canonicalPath: String,
        name: String,
        normalizedHome: String,
        modifiedAt: TimeInterval = 0
    ) {
        self.path = preNormalizedPath
        self.canonicalPath = canonicalPath
        self.name = name

        let abbreviated: String
        if preNormalizedPath == normalizedHome {
            abbreviated = "~"
        } else if !normalizedHome.isEmpty && preNormalizedPath.hasPrefix(normalizedHome) {
            let homeUTF8Count = normalizedHome.utf8.count
            let utf8 = preNormalizedPath.utf8
            let idx = utf8.index(utf8.startIndex, offsetBy: homeUTF8Count)
            if idx < utf8.endIndex && utf8[idx] == 0x2F { // '/'
                abbreviated = "~" + String(preNormalizedPath[idx...])
            } else {
                abbreviated = preNormalizedPath
            }
        } else {
            abbreviated = preNormalizedPath
        }

        self.displayPath = abbreviated
        if abbreviated == "/" || abbreviated == "~" {
            self.displayParentPath = abbreviated
        } else if let lastSlash = abbreviated.utf8.lastIndex(of: 0x2F) {
            self.displayParentPath = (lastSlash == abbreviated.utf8.startIndex)
                ? "/"
                : String(abbreviated[..<lastSlash])
        } else {
            self.displayParentPath = "/"
        }

        var pathBytes = Array(abbreviated.utf8)
        var needsUnicodeLower = false
        var bi = 0
        let bCount = pathBytes.count
        while bi < bCount {
            let b = pathBytes[bi]
            if b < 0x80 {
                if b >= 65 && b <= 90 {
                    pathBytes[bi] = b &+ 32
                }
                bi &+= 1
            } else if b >= 0xE3 && b <= 0xE9 && bi + 2 < bCount
                && (pathBytes[bi &+ 1] & 0xC0) == 0x80
                && (pathBytes[bi &+ 2] & 0xC0) == 0x80 {
                // U+3000..U+9FFF (CJK Ideographs/Kana/Punctuation) is 100% caseless in Unicode.
                bi &+= 3
            } else {
                needsUnicodeLower = true
                break
            }
        }

        self.lowercaseDisplayPathUTF8 = needsUnicodeLower ? Array(abbreviated.lowercased().utf8) : pathBytes
        self.modifiedAt = modifiedAt
    }

    public init(
        path: String,
        canonicalPath: String? = nil,
        homeDirectory: String = NSHomeDirectory(),
        modifiedAt: TimeInterval = 0
    ) {
        let normalized = PathUtilities.normalizePath(path, homeDirectory: homeDirectory)
        self.path = normalized
        self.canonicalPath = canonicalPath ?? normalized
        let folderName = PathUtilities.folderName(for: normalized)
        self.name = folderName
        let abbreviated = PathUtilities.abbreviateHome(normalized, homeDirectory: homeDirectory)
        self.displayPath = abbreviated
        self.displayParentPath = PathUtilities.abbreviatedParentPath(for: normalized, homeDirectory: homeDirectory)
        self.lowercaseDisplayPathUTF8 = Array(abbreviated.lowercased().utf8)
        self.modifiedAt = modifiedAt
    }
}

/// Compact file entry stored in `TinycastIndexSnapshot`, referencing its parent directory by index
/// so 57,000+ files avoid eager full-path string concatenation and stay cache-friendly.
public struct IndexedFile: Hashable, Sendable {
    public let parentDirIndex: Int32
    public let name: String
    public let lowerNameOffset: Int32
    public let lowerNameLength: Int32
    public let modifiedAt: TimeInterval

    public init(
        parentDirIndex: Int32,
        name: String,
        lowerNameOffset: Int32,
        lowerNameLength: Int32,
        modifiedAt: TimeInterval = 0
    ) {
        self.parentDirIndex = parentDirIndex
        self.name = name
        self.lowerNameOffset = lowerNameOffset
        self.lowerNameLength = lowerNameLength
        self.modifiedAt = modifiedAt
    }
}

/// Complete compact in-memory snapshot of Tinycast's indexed directories and files.
public struct TinycastIndexSnapshot: Equatable, Sendable {
    public let directories: [IndexedDirectory]
    public let files: [IndexedFile]
    /// Single contiguous UTF-8 lowercase filename arena shared across all `files` for fast L2 scanning.
    public let fileLowerNameArena: [UInt8]

    public static let empty = TinycastIndexSnapshot(directories: [], files: [], fileLowerNameArena: [])

    public var isEmpty: Bool {
        directories.isEmpty && files.isEmpty
    }

    public init(directories: [IndexedDirectory], files: [IndexedFile], fileLowerNameArena: [UInt8]) {
        self.directories = directories
        self.files = files
        self.fileLowerNameArena = fileLowerNameArena
    }

    /// Reconstructs the full POSIX path for `file` lazily from its parent directory.
    public func fullPath(for file: IndexedFile) -> String {
        let parent = directories[Int(file.parentDirIndex)].path
        return parent == "/" ? ("/" + file.name) : (parent + "/" + file.name)
    }

    /// Reconstructs the canonical (symlink-resolved) path for `file` lazily from its parent directory.
    public func canonicalPath(for file: IndexedFile) -> String {
        let parent = directories[Int(file.parentDirIndex)].canonicalPath
        return parent == "/" ? ("/" + file.name) : (parent + "/" + file.name)
    }

    /// Reconstructs the home-abbreviated display path (`~/…/file.ext`) lazily for `file`.
    public func displayPath(for file: IndexedFile) -> String {
        let parent = directories[Int(file.parentDirIndex)].displayPath
        return parent == "/" ? ("/" + file.name) : (parent + "/" + file.name)
    }
}

/// Connection state for the companion Tinycast binary file & folder index.
public enum TinycastIndexStatus: Equatable, Sendable {
    case connected(directoryCount: Int, fileCount: Int, updatedAt: Date?, indexPath: String)
    case disabled(indexPath: String)
    case notFound(expectedPath: String)
    case incompatible(reason: String, indexPath: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var directoryCount: Int {
        if case .connected(let dirs, _, _, _) = self { return dirs }
        return 0
    }

    public var fileCount: Int {
        if case .connected(_, let files, _, _) = self { return files }
        return 0
    }

    public var totalCount: Int {
        directoryCount + fileCount
    }

    public var summaryText: String {
        switch self {
        case .connected(let dirs, let files, _, _):
            if files > 0 {
                return "Connected · \(dirs.formatted()) folders, \(files.formatted()) files"
            }
            return "Connected · \(dirs.formatted()) folders"
        case .disabled:
            return "Disabled"
        case .notFound:
            return "Tinycast index not found"
        case .incompatible(let reason, _):
            return "Index unreadable (\(reason))"
        }
    }
}

/// A favorite folder persisted in JumpBar configuration.
public struct FavoriteFolder: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var path: String
    public var name: String
    public var bookmarkBase64: String?
    public var addedAt: Date

    public init(
        id: UUID = UUID(),
        path: String,
        name: String? = nil,
        bookmarkBase64: String? = nil,
        addedAt: Date = Date()
    ) {
        let normalized = PathUtilities.normalizePath(path)
        self.id = id
        self.path = normalized
        self.name = name ?? PathUtilities.folderName(for: normalized)
        self.bookmarkBase64 = bookmarkBase64
        self.addedAt = addedAt
    }
}

/// Recorded jump history entry used for frecency ranking.
public struct JumpHistoryEntry: Codable, Hashable, Sendable {
    public var path: String
    public var visitCount: Int
    public var lastVisited: Date

    public init(path: String, visitCount: Int = 1, lastVisited: Date = Date()) {
        self.path = PathUtilities.normalizePath(path)
        self.visitCount = visitCount
        self.lastVisited = lastVisited
    }

    /// Computes time-decayed frecency score similar to zoxide/Firefox frecency.
    public func frecency(referenceDate: Date = Date()) -> Double {
        let ageHours = max(0, referenceDate.timeIntervalSince(lastVisited) / 3600.0)
        let multiplier: Double
        if ageHours < 1 {
            multiplier = 4.0
        } else if ageHours < 24 {
            multiplier = 2.5
        } else if ageHours < 24 * 7 {
            multiplier = 1.5
        } else if ageHours < 24 * 30 {
            multiplier = 0.8
        } else {
            multiplier = 0.35
        }
        return Double(max(1, visitCount)) * multiplier
    }
}

/// Ignored host application record.
public struct IgnoredAppEntry: Codable, Hashable, Identifiable, Sendable {
    public var id: String { bundleIdentifier }
    public var bundleIdentifier: String
    public var displayName: String

    public init(bundleIdentifier: String, displayName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
    }
}

/// Docked companion bar placement relative to the file dialog.
public enum DockPosition: String, Codable, CaseIterable, Sendable {
    case bottom
    case top

    public var title: String {
        switch self {
        case .bottom: return "Below Dialog (Default)"
        case .top: return "Above Dialog"
        }
    }
}

/// Action taken when pressing the primary Quick Switch shortcut (`⌃G`).
public enum PrimaryHotkeyBehavior: String, Codable, CaseIterable, Sendable {
    case smartFinderThenSearch
    case alwaysFocusSearch

    public var title: String {
        switch self {
        case .smartFinderThenSearch:
            return "Smart Switch (Finder first, then search)"
        case .alwaysFocusSearch:
            return "Always focus JumpBar search"
        }
    }
}

/// Portable Carbon-compatible hotkey specification.
public struct HotkeySpec: Codable, Hashable, Sendable {
    public var keyCode: UInt32
    /// Modifier bitmask: bit 0 = Cmd, bit 1 = Option, bit 2 = Control, bit 3 = Shift.
    public var modifiers: UInt32

    public static let cmdMask: UInt32 = 1 << 0
    public static let optionMask: UInt32 = 1 << 1
    public static let controlMask: UInt32 = 1 << 2
    public static let shiftMask: UInt32 = 1 << 3

    /// Default primary hotkey: Control + G (keyCode 5).
    public static let defaultPrimary = HotkeySpec(keyCode: 5, modifiers: controlMask)
    /// Default direct search hotkey: Control + Shift + G (keyCode 5).
    public static let defaultSearch = HotkeySpec(keyCode: 5, modifiers: controlMask | shiftMask)

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var displayString: String {
        var result = ""
        if (modifiers & Self.controlMask) != 0 { result += "⌃" }
        if (modifiers & Self.optionMask) != 0 { result += "⌥" }
        if (modifiers & Self.shiftMask) != 0 { result += "⇧" }
        if (modifiers & Self.cmdMask) != 0 { result += "⌘" }
        result += Self.keyLabel(for: keyCode)
        return result
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        let map: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
            11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
            18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
            26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
            34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
            43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 49: "Space", 50: "`"
        ]
        return map[keyCode] ?? "Key\(keyCode)"
    }
}

/// Active browse filter mode for the expandable results dropdown.
public enum BarFilterMode: String, Sendable, Equatable {
    case all
    case history
    case favorites
}

/// Complete persisted user configuration and data store model.
public struct JumpBarConfig: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var dockPosition: DockPosition
    public var primaryHotkey: HotkeySpec
    public var searchHotkey: HotkeySpec
    public var primaryHotkeyBehavior: PrimaryHotkeyBehavior
    public var clickBackgroundFinderToJump: Bool
    public var showQuickFinderChips: Bool
    public var enableTinycastIndex: Bool
    public var tinycastIndexPath: String?
    public var enableZoxide: Bool
    public var hasCompletedOnboarding: Bool
    public var favorites: [FavoriteFolder]
    public var globalHistory: [JumpHistoryEntry]
    public var perAppHistory: [String: [JumpHistoryEntry]]
    public var recentFinderHistory: [JumpHistoryEntry]
    public var ignoredApps: [IgnoredAppEntry]

    public static var defaultTinycastIndexPath: String {
        (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/com.abueammar.tinycast/FileIndex/index.bin")
    }

    public var resolvedTinycastIndexPath: String {
        if let custom = tinycastIndexPath, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return PathUtilities.normalizePath(custom)
        }
        return Self.defaultTinycastIndexPath
    }

    public init(
        schemaVersion: Int = 1,
        dockPosition: DockPosition = .bottom,
        primaryHotkey: HotkeySpec = .defaultPrimary,
        searchHotkey: HotkeySpec = .defaultSearch,
        primaryHotkeyBehavior: PrimaryHotkeyBehavior = .smartFinderThenSearch,
        clickBackgroundFinderToJump: Bool = true,
        showQuickFinderChips: Bool = true,
        enableTinycastIndex: Bool = true,
        tinycastIndexPath: String? = nil,
        enableZoxide: Bool = true,
        hasCompletedOnboarding: Bool = false,
        favorites: [FavoriteFolder] = [],
        globalHistory: [JumpHistoryEntry] = [],
        perAppHistory: [String: [JumpHistoryEntry]] = [:],
        recentFinderHistory: [JumpHistoryEntry] = [],
        ignoredApps: [IgnoredAppEntry] = []
    ) {
        self.schemaVersion = schemaVersion
        self.dockPosition = dockPosition
        self.primaryHotkey = primaryHotkey
        self.searchHotkey = searchHotkey
        self.primaryHotkeyBehavior = primaryHotkeyBehavior
        self.clickBackgroundFinderToJump = clickBackgroundFinderToJump
        self.showQuickFinderChips = showQuickFinderChips
        self.enableTinycastIndex = enableTinycastIndex
        self.tinycastIndexPath = tinycastIndexPath
        self.enableZoxide = enableZoxide
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.favorites = favorites
        self.globalHistory = globalHistory
        self.perAppHistory = perAppHistory
        self.recentFinderHistory = recentFinderHistory
        self.ignoredApps = ignoredApps
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, dockPosition, primaryHotkey, searchHotkey, primaryHotkeyBehavior
        case clickBackgroundFinderToJump, showQuickFinderChips, enableTinycastIndex
        case tinycastIndexPath, enableZoxide, hasCompletedOnboarding
        case favorites, globalHistory, perAppHistory, recentFinderHistory, ignoredApps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        dockPosition = try c.decodeIfPresent(DockPosition.self, forKey: .dockPosition) ?? .bottom
        primaryHotkey = try c.decodeIfPresent(HotkeySpec.self, forKey: .primaryHotkey) ?? .defaultPrimary
        searchHotkey = try c.decodeIfPresent(HotkeySpec.self, forKey: .searchHotkey) ?? .defaultSearch
        primaryHotkeyBehavior = try c.decodeIfPresent(PrimaryHotkeyBehavior.self, forKey: .primaryHotkeyBehavior) ?? .smartFinderThenSearch
        clickBackgroundFinderToJump = try c.decodeIfPresent(Bool.self, forKey: .clickBackgroundFinderToJump) ?? true
        showQuickFinderChips = try c.decodeIfPresent(Bool.self, forKey: .showQuickFinderChips) ?? true
        enableTinycastIndex = try c.decodeIfPresent(Bool.self, forKey: .enableTinycastIndex) ?? true
        tinycastIndexPath = try c.decodeIfPresent(String.self, forKey: .tinycastIndexPath)
        enableZoxide = try c.decodeIfPresent(Bool.self, forKey: .enableZoxide) ?? true
        hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
        favorites = try c.decodeIfPresent([FavoriteFolder].self, forKey: .favorites) ?? []
        globalHistory = try c.decodeIfPresent([JumpHistoryEntry].self, forKey: .globalHistory) ?? []
        perAppHistory = try c.decodeIfPresent([String: [JumpHistoryEntry]].self, forKey: .perAppHistory) ?? [:]
        recentFinderHistory = try c.decodeIfPresent([JumpHistoryEntry].self, forKey: .recentFinderHistory) ?? []
        ignoredApps = try c.decodeIfPresent([IgnoredAppEntry].self, forKey: .ignoredApps) ?? []
    }
}

/// Metadata describing an active macOS Open or Save dialog.
public struct ActiveDialogSnapshot: Equatable, Sendable {
    public enum DialogKind: String, Sendable, Equatable {
        case openPanel
        case savePanel
        case genericFileDialog
    }

    public let hostPID: pid_t
    /// Actual AX owner PID for the dialog element (`xpcPID` for Powerbox `openAndSavePanelService`,
    /// or `hostPID` for in-process dialogs).
    public let dialogElementPID: pid_t
    /// Stable dialog window identity (`CGWindowID` or AX hash) used to distinguish separate dialogs
    /// within the same host application.
    public let windowIdentity: String
    public let hostBundleIdentifier: String
    public let hostAppName: String
    public let dialogKind: DialogKind
    public let isSheet: Bool
    /// Frame in global Cocoa screen coordinates (origin bottom-left of primary screen).
    public let cocoaFrame: CGRect
    /// Displayed folder title from the panel's `Where:` popup when available.
    public let wherePopupTitle: String?
    /// Best-effort resolved current directory path when known.
    public let currentDirectoryPath: String?

    public init(
        hostPID: pid_t,
        dialogElementPID: pid_t? = nil,
        windowIdentity: String = "",
        hostBundleIdentifier: String,
        hostAppName: String,
        dialogKind: DialogKind,
        isSheet: Bool,
        cocoaFrame: CGRect,
        wherePopupTitle: String? = nil,
        currentDirectoryPath: String? = nil
    ) {
        self.hostPID = hostPID
        self.dialogElementPID = dialogElementPID ?? hostPID
        self.windowIdentity = windowIdentity
        self.hostBundleIdentifier = hostBundleIdentifier
        self.hostAppName = hostAppName
        self.dialogKind = dialogKind
        self.isSheet = isSheet
        self.cocoaFrame = cocoaFrame
        self.wherePopupTitle = wherePopupTitle
        self.currentDirectoryPath = currentDirectoryPath
    }

    /// Returns `true` when both snapshots refer to the same live dialog instance
    /// (distinguishing two separate dialogs within the same host application).
    public func representsSameDialog(as other: ActiveDialogSnapshot) -> Bool {
        guard hostPID == other.hostPID,
              dialogElementPID == other.dialogElementPID,
              dialogKind == other.dialogKind else {
            return false
        }
        if !windowIdentity.isEmpty || !other.windowIdentity.isEmpty {
            return windowIdentity == other.windowIdentity
        }
        return true
    }
}
