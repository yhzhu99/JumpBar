import Foundation

/// Pure path normalization, tilde abbreviation, canonicalization, and validation helpers.
public enum PathUtilities {
    /// Expands leading `~` and removes redundant trailing slashes (preserving root `/`).
    public static func normalizePath(_ raw: String, homeDirectory: String = NSHomeDirectory()) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/")
    }

    /// Resolves a direct path query into its normalized path and whether it exists as a directory.
    public static func resolveDirectPath(
        _ query: String,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> (path: String, existsAsDirectory: Bool, existsAsFile: Bool)? {
        guard isDirectPathQuery(query) else { return nil }
        let normalized = normalizePath(query, homeDirectory: homeDirectory)
        guard !normalized.isEmpty else { return nil }
        var isDir: ObjCBool = false
        let exists = fileManager.fileExists(atPath: normalized, isDirectory: &isDir)
        if exists && isDir.boolValue {
            return (normalized, true, false)
        }
        if exists && !isDir.boolValue {
            return (normalized, false, true)
        }
        return (normalized, false, false)
    }

    /// Checks whether a path exists (either directory or regular file), rejecting unmounted
    /// `/Volumes/<name>` targets immediately before probing deeper into potentially disconnected shares.
    public static func itemExists(
        _ path: String,
        requireDirectory: Bool = false,
        fileManager: FileManager = .default
    ) -> Bool {
        let normalized = normalizePath(path)
        guard !normalized.isEmpty else { return false }

        if normalized.hasPrefix("/Volumes/") {
            let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
            if components.count >= 2 {
                let mountRoot = "/Volumes/" + components[1]
                let mounted = fileManager.mountedVolumeURLs(
                    includingResourceValuesForKeys: nil,
                    options: [.skipHiddenVolumes]
                ) ?? []
                let isMounted = mounted.contains { normalizePath($0.path) == mountRoot }
                    || fileManager.fileExists(atPath: mountRoot)
                guard isMounted else { return false }
            }
        }

        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: normalized, isDirectory: &isDir) else {
            return false
        }
        return requireDirectory ? isDir.boolValue : true
    }

    /// Checks whether a directory exists, rejecting unmounted `/Volumes/<name>` targets immediately.
    public static func directoryExists(_ path: String, fileManager: FileManager = .default) -> Bool {
        itemExists(path, requireDirectory: true, fileManager: fileManager)
    }
}
