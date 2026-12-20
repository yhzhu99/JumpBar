import Darwin
import Foundation

/// Reason a filesystem probe could not definitively confirm existence or absence.
public enum PathProbeIndeterminateReason: String, Equatable, Sendable {
    case permissionDenied
    case timeout
    case systemError
}

/// 3-state filesystem probe result distinguishing confirmed absence from permission/mount uncertainty.
public enum PathProbeResult: Equatable, Sendable {
    case exists(isDirectory: Bool)
    case notFound
    case indeterminate(PathProbeIndeterminateReason)

    public var isConfirmedMissing: Bool {
        self == .notFound
    }
}

/// Pure path normalization, tilde abbreviation, canonicalization, and validation helpers.
public enum PathUtilities {
    /// Expands leading `~` and removes redundant trailing slashes (preserving root `/` and
    /// legitimate leading or trailing spaces in real filenames/folders).
    public static func normalizePath(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let trimmed = raw.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return "" }

        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            expanded = homeDirectory + String(trimmed.dropFirst(1))
        } else {
            expanded = trimmed
        }

        let standardized = (expanded as NSString).standardizingPath
        if standardized.count > 1 && standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    /// Resolves symlinks to a canonical realpath when possible; falls back to normalized path.
    public static func canonicalPath(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let normalized = normalizePath(raw, homeDirectory: homeDirectory)
        guard !normalized.isEmpty else { return "" }
        let url = URL(fileURLWithPath: normalized).resolvingSymlinksInPath()
        let path = url.path
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    /// Returns the human-readable folder name for a path (`/` stays `/`, `~` uses basename).
    public static func folderName(for path: String) -> String {
        let normalized = normalizePath(path)
        if normalized == "/" { return "/" }
        let last = (normalized as NSString).lastPathComponent
        return last.isEmpty ? normalized : last
    }

    /// Abbreviates the user's home directory prefix to `~`.
    public static func abbreviateHome(_ path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let normalized = normalizePath(path, homeDirectory: homeDirectory)
        let normHome = normalizePath(homeDirectory, homeDirectory: homeDirectory)
        if normalized == normHome {
            return "~"
        }
        if !normHome.isEmpty && normalized.hasPrefix(normHome + "/") {
            return "~" + normalized.dropFirst(normHome.count)
        }
        return normalized
    }

    /// Returns the normalized parent directory of `path` (`/` returns `/`).
    public static func parentDirectory(of path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let normalized = normalizePath(path, homeDirectory: homeDirectory)
        if normalized.isEmpty || normalized == "/" { return "/" }
        let parent = (normalized as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// Returns a compact abbreviated parent path for display beneath/beside a folder name.
    public static func abbreviatedParentPath(for path: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let normalized = normalizePath(path, homeDirectory: homeDirectory)
        if normalized == "/" { return "/" }
        let parent = (normalized as NSString).deletingLastPathComponent
        if parent.isEmpty { return "/" }
        return abbreviateHome(parent, homeDirectory: homeDirectory)
    }

    /// Checks whether a query string looks like an explicit filesystem path (`/…` or `~…`).
    public static func isDirectPathQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .newlines)
        return trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/")
    }

    /// Returns `true` when `path` lies inside a TCC-protected macOS user directory
    /// (`~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library/CloudStorage`) where passive
    /// background stat calls from an ungranted app could trigger permission prompts or `EPERM`.
    public static func isTCCProtectedUserPath(_ path: String, homeDirectory: String = NSHomeDirectory()) -> Bool {
        let normalized = normalizePath(path, homeDirectory: homeDirectory)
        let normHome = normalizePath(homeDirectory, homeDirectory: homeDirectory)
        guard !normHome.isEmpty, normalized.hasPrefix(normHome + "/") else { return false }
        let protectedRoots = [
            normHome + "/Desktop",
            normHome + "/Documents",
            normHome + "/Downloads",
            normHome + "/Library/CloudStorage"
        ]
        for root in protectedRoots {
            if normalized == root || normalized.hasPrefix(root + "/") {
                return true
            }
        }
        return false
    }

    /// Resolves a direct path query into its normalized path and probe status.
    public static func resolveDirectPath(
        _ query: String,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> (path: String, existsAsDirectory: Bool, existsAsFile: Bool, isIndeterminate: Bool)? {
        guard isDirectPathQuery(query) else { return nil }
        let normalized = normalizePath(query, homeDirectory: homeDirectory)
        guard !normalized.isEmpty else { return nil }

        switch probePath(normalized, requireDirectory: false) {
        case .exists(let isDir):
            return (normalized, isDir, !isDir, false)
        case .notFound:
            return (normalized, false, false, false)
        case .indeterminate:
            return (normalized, false, false, true)
        }
    }

    /// Fast POSIX `lstat`/`stat` probe (follows symlinks so symlink-to-directory counts as a directory)
    /// without invoking DiskArbitration's `mountedVolumeURLs` on every `/Volumes/<vol>` access.
    public static func probePath(
        _ path: String,
        requireDirectory: Bool = false
    ) -> PathProbeResult {
        let normalized = normalizePath(path)
        guard !normalized.isEmpty else { return .notFound }

        if normalized.hasPrefix("/Volumes/") {
            let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
            if components.count >= 2 {
                let mountRoot = "/Volumes/" + components[1]
                var mountStat = stat()
                if lstat(mountRoot, &mountStat) != 0 {
                    let err = errno
                    switch err {
                    case ENOENT, ENOTDIR:
                        return .notFound
                    case EACCES, EPERM:
                        return .indeterminate(.permissionDenied)
                    default:
                        return .indeterminate(.systemError)
                    }
                }
            }
        }

        var st = stat()
        if stat(normalized, &st) == 0 {
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            if requireDirectory && !isDir {
                return .notFound
            }
            return .exists(isDirectory: isDir)
        }

        let err = errno
        switch err {
        case ENOENT, ENOTDIR:
            return .notFound
        case EACCES, EPERM:
            return .indeterminate(.permissionDenied)
        default:
            return .indeterminate(.systemError)
        }
    }

    /// Fast non-blocking check whether `path` is a symlink whose target resolves to a directory.
    public static func isSymlinkToDirectory(_ path: String) -> Bool {
        var lst = stat()
        guard lstat(path, &lst) == 0 else { return false }
        guard (lst.st_mode & S_IFMT) == S_IFLNK else { return false }
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// Checks whether a path is confirmed to exist (either directory or regular file).
    public static func itemExists(
        _ path: String,
        requireDirectory: Bool = false,
        fileManager: FileManager = .default
    ) -> Bool {
        if case .exists = probePath(path, requireDirectory: requireDirectory) {
            return true
        }
        return false
    }

    /// Checks whether a directory is confirmed to exist.
    public static func directoryExists(_ path: String, fileManager: FileManager = .default) -> Bool {
        itemExists(path, requireDirectory: true, fileManager: fileManager)
    }
}
