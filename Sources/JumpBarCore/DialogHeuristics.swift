import CoreGraphics
import Foundation

/// Lightweight snapshot of an on-screen `CGWindowList` window used for pure z-order attribution.
public struct OnScreenWindowSnapshot: Equatable, Sendable {
    public let ownerPID: pid_t
    public let layer: Int
    public let bounds: CGRect
    public let windowNumber: Int

    public init(ownerPID: pid_t, layer: Int, bounds: CGRect, windowNumber: Int = 0) {
        self.ownerPID = ownerPID
        self.layer = layer
        self.bounds = bounds
        self.windowNumber = windowNumber
    }
}

/// Pure consecutive-miss hysteresis state machine preventing transient AX hiccups from
/// flash-hiding the companion panel or wiping the user's active search query.
public struct DialogPresenceHysteresis: Equatable, Sendable {
    public let missThreshold: Int
    public let gracePeriod: TimeInterval

    public private(set) var consecutiveMisses: Int = 0
    public private(set) var firstMissTimestamp: Date?

    public init(missThreshold: Int = 2, gracePeriod: TimeInterval = 0.40) {
        self.missThreshold = max(1, missThreshold)
        self.gracePeriod = max(0, gracePeriod)
    }

    public mutating func reset() {
        consecutiveMisses = 0
        firstMissTimestamp = nil
    }

    /// Records a missed dialog detection probe and returns `true` only once the hysteresis
    /// condition (`missThreshold` consecutive misses OR `gracePeriod` elapsed after a miss) is met.
    /// Never triggers while `isJumpInProgress` is `true`.
    public mutating func recordMiss(now: Date = Date(), isJumpInProgress: Bool = false) -> Bool {
        guard !isJumpInProgress else { return false }
        if firstMissTimestamp == nil {
            firstMissTimestamp = now
        }
        consecutiveMisses += 1
        if consecutiveMisses >= missThreshold {
            return true
        }
        if let first = firstMissTimestamp, now.timeIntervalSince(first) >= gracePeriod {
            return true
        }
        return false
    }
}

/// Pure, testable representation of an AX window/sheet node for dialog classification.
public struct AXDialogCandidate: Equatable, Sendable {
    public let role: String
    public let subrole: String
    public let identifier: String
    public let title: String
    public let description: String
    public let okButtonTitle: String
    public let childIdentifiers: Set<String>
    public let childRoles: Set<String>
    public let childTitles: Set<String>
    public let hostBundleIdentifier: String
    public let isXPCFilePanelProcess: Bool

    public init(
        role: String,
        subrole: String = "",
        identifier: String = "",
        title: String = "",
        description: String = "",
        okButtonTitle: String = "",
        childIdentifiers: Set<String> = [],
        childRoles: Set<String> = [],
        childTitles: Set<String> = [],
        hostBundleIdentifier: String = "",
        isXPCFilePanelProcess: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.description = description
        self.okButtonTitle = okButtonTitle
        self.childIdentifiers = childIdentifiers
        self.childRoles = childRoles
        self.childTitles = childTitles
        self.hostBundleIdentifier = hostBundleIdentifier
        self.isXPCFilePanelProcess = isXPCFilePanelProcess
    }
}

/// Resolved navigation target and user-facing feedback for jumping to a file or folder item.
public struct ResolvedJumpTarget: Equatable, Sendable {
    /// Exact path injected via `⇧⌘G` into the active file dialog.
    public let injectionPath: String
    /// Directory path recorded in Jump History (always a folder, even when selecting a file).
    public let historyDirectoryPath: String
    /// True when injecting a file path directly to highlight/select that file in an Open dialog.
    public let isFileSelection: Bool
    /// Concise inline confirmation toast text.
    public let toastMessage: String

    public init(
        injectionPath: String,
        historyDirectoryPath: String,
        isFileSelection: Bool,
        toastMessage: String
    ) {
        self.injectionPath = injectionPath
        self.historyDirectoryPath = historyDirectoryPath
        self.isFileSelection = isFileSelection
        self.toastMessage = toastMessage
    }
}

/// Live AX presence classification for macOS's native Go-to-Folder (`⇧⌘G`) sheet.
public enum GoToSheetPresence: Equatable, Sendable {
    case stillOpen
    case confirmedGone
    case indeterminateAXError
}

/// Pure classification rules grounded in empirical macOS 14–27 AX tree observations.
public enum DialogHeuristics {
    public static let xpcOpenSaveBundleID = "com.apple.appkit.xpc.openAndSavePanelService"

    /// Known AX identifiers empirically observed on macOS `NSOpenPanel` / `NSSavePanel` dialogs.
    private static let openPanelIdentifiers: Set<String> = [
        "open-panel",
        "NSOpenPanel"
    ]

    private static let savePanelIdentifiers: Set<String> = [
        "save-panel",
        "NSSavePanel"
    ]

    private static let panelSignatureChildIdentifiers: Set<String> = [
        "where popup",
        "saveAsNameTextField",
        "NS_OPEN_SAVE_DISCLOSURE_TRIANGLE",
        "whereLabel",
        "nameFieldLabel",
        "ColumnView"
    ]

    /// Classifies an AX candidate window or sheet as an Open dialog, Save dialog, or non-dialog (`nil`).
    public static func classify(_ candidate: AXDialogCandidate) -> ActiveDialogSnapshot.DialogKind? {
        // Never match the Go-To Folder sheet itself as a top-level file dialog.
        if isGoToSheet(identifier: candidate.identifier, title: candidate.title, childIdentifiers: candidate.childIdentifiers) {
            return nil
        }

        // Ignore JumpBar itself and system alert dialogs.
        if candidate.hostBundleIdentifier == "com.yhzhu99.JumpBar" {
            return nil
        }

        guard candidate.role == "AXWindow" || candidate.role == "AXSheet" else {
            return nil
        }

        // 1. Direct AppKit panel AX identifiers (empirically verified on macOS 27.2.1).
        let hasSaveField = candidate.childIdentifiers.contains("saveAsNameTextField")
            || candidate.childIdentifiers.contains("NS_OPEN_SAVE_DISCLOSURE_TRIANGLE")
            || candidate.childIdentifiers.contains("nameFieldLabel")
        let lowerOK = candidate.okButtonTitle.lowercased()
        let okSuggestsSave = lowerOK.hasPrefix("save")
            || lowerOK.hasPrefix("export")
            || lowerOK.hasPrefix("存储")
            || lowerOK.hasPrefix("存儲")
            || lowerOK.hasPrefix("保存")
            || lowerOK.hasPrefix("导出")
            || lowerOK.hasPrefix("匯出")
            || lowerOK.hasPrefix("書き出す")
        let descSuggestsSave = candidate.description.lowercased().contains("save")

        if savePanelIdentifiers.contains(candidate.identifier) || hasSaveField {
            return .savePanel
        }
        if openPanelIdentifiers.contains(candidate.identifier) {
            return okSuggestsSave ? .savePanel : .openPanel
        }

        // 2. Child control signature (works even on localized titles or custom panel subclasses).
        let hasWherePopup = candidate.childIdentifiers.contains("where popup")
        let hasOkAndCancel = candidate.childIdentifiers.contains("OKButton")
            && candidate.childIdentifiers.contains("CancelButton")
        let hasSignatureChild = !candidate.childIdentifiers.isDisjoint(with: panelSignatureChildIdentifiers)

        if hasWherePopup && (hasOkAndCancel || candidate.role == "AXSheet" || candidate.isXPCFilePanelProcess) {
            return (okSuggestsSave || descSuggestsSave) ? .savePanel : .openPanel
        }
        if hasOkAndCancel && hasSignatureChild {
            return (okSuggestsSave || descSuggestsSave) ? .savePanel : .openPanel
        }

        // 3. Out-of-process sandboxed XPC service window fallback (TextEdit, WeChat, Safari, etc.).
        if candidate.isXPCFilePanelProcess && (hasOkAndCancel || hasWherePopup || hasSignatureChild || hasSaveField) {
            if okSuggestsSave || descSuggestsSave { return .savePanel }
            if lowerOK.hasPrefix("open") || lowerOK.hasPrefix("choose") || lowerOK.hasPrefix("select") || lowerOK.hasPrefix("upload") {
                return .openPanel
            }
            return .genericFileDialog
        }

        // 4. Secondary heuristic for Chrome / Edge / VS Code / Electron / WeChat / custom native panels:
        // matches panels exposing a sidebar/browser/outline alongside a location popup or OK/Cancel buttons.
        let hasBrowserOrOutline = candidate.childRoles.contains("AXBrowser")
            || candidate.childRoles.contains("AXOutline")
            || candidate.childIdentifiers.contains("ColumnView")
        let hasPopUp = candidate.childRoles.contains("AXPopUpButton")
        let hasSearchField = candidate.childIdentifiers.contains("Search")
        if hasOkAndCancel && (hasBrowserOrOutline || hasSearchField) && hasPopUp {
            let lowerTitle = candidate.title.lowercased()
            if okSuggestsSave || descSuggestsSave || lowerTitle.contains("save") || lowerTitle.contains("export") {
                return .savePanel
            }
            return .openPanel
        }
        if candidate.role == "AXSheet" && hasBrowserOrOutline && hasPopUp && (hasOkAndCancel || hasSearchField) {
            return (okSuggestsSave || descSuggestsSave) ? .savePanel : .openPanel
        }

        return nil
    }

    /// Resolves the exact jump target and feedback toast for selecting `item` in `dialogKind`.
    /// - Folder items always navigate into the folder.
    /// - File items in Open dialogs navigate to and select the file (unless `forceEnclosingFolder` is set).
    /// - File items in Save dialogs (or when `forceEnclosingFolder == true`) navigate to the enclosing folder
    ///   so the Save As filename field stays untouched.
    public static func resolveJumpTarget(
        for item: DirectoryItem,
        in dialogKind: ActiveDialogSnapshot.DialogKind,
        forceEnclosingFolder: Bool = false
    ) -> ResolvedJumpTarget {
        if item.isDirectory {
            return ResolvedJumpTarget(
                injectionPath: item.path,
                historyDirectoryPath: item.path,
                isFileSelection: false,
                toastMessage: "Jumped to \(item.name)"
            )
        }

        let parentFolder = item.enclosingDirectoryPath
        let parentName = PathUtilities.folderName(for: parentFolder)

        if forceEnclosingFolder {
            return ResolvedJumpTarget(
                injectionPath: parentFolder,
                historyDirectoryPath: parentFolder,
                isFileSelection: false,
                toastMessage: "Opened folder \(parentName)"
            )
        }

        switch dialogKind {
        case .savePanel:
            return ResolvedJumpTarget(
                injectionPath: parentFolder,
                historyDirectoryPath: parentFolder,
                isFileSelection: false,
                toastMessage: "Switched to \(parentName)"
            )
        case .openPanel, .genericFileDialog:
            return ResolvedJumpTarget(
                injectionPath: item.path,
                historyDirectoryPath: parentFolder,
                isFileSelection: true,
                toastMessage: "Selected \(item.name)"
            )
        }
    }

    /// Physical HID modifier flags that can interfere with synthetic `⇧⌘G` / `Return` key events.
    public static let conflictingPhysicalModifiers: CGEventFlags = [
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskShift,
        .maskSecondaryFn
    ]

    /// Returns `true` when none of the conflicting physical modifiers (`⌃`, `⌥`, `⌘`, `⇧`, `Fn`) are held.
    public static func arePhysicalModifiersClear(_ flags: CGEventFlags) -> Bool {
        flags.intersection(conflictingPhysicalModifiers).isEmpty
    }

    /// Verifies that GoToWindow's `PathTextField` `kAXValueAttribute` reflects the injected normalized path.
    public static func didPathFieldAbsorb(fieldValue: String?, expectedPath: String) -> Bool {
        guard let fieldValue, !fieldValue.isEmpty else { return false }
        let normalizedExpected = PathUtilities.normalizePath(expectedPath)
        guard !normalizedExpected.isEmpty else { return false }
        let normalizedField = PathUtilities.normalizePath(fieldValue)
        return normalizedField == normalizedExpected || fieldValue == normalizedExpected
    }

    /// Returns `true` ONLY when it is safe to dismiss GoToWindow via `AXCancel` / `Escape`.
    /// Never fires `Escape` when GoToWindow is already gone, when AX reads are indeterminate,
    /// or when the user switched away from the host app (preventing accidental cancellation of
    /// the underlying Open/Save dialog or an unrelated foreground app).
    public static func shouldSendEscapeToDismissGoToSheet(
        isHostFrontmost: Bool,
        presence: GoToSheetPresence
    ) -> Bool {
        isHostFrontmost && presence == .stillOpen
    }

    /// Prevents a tracked dialog's stable `CGWindowID` identity (`pid:X:win:Y`) from regressing
    /// back to a fallback AX hash (`pid:X:ax:H`) during fast drag/resize when `CGWindowList`
    /// bounds transiently lag >24pt behind `AXPosition`.
    public static func stabilizeTrackedWindowIdentity(
        previousIdentity: String,
        resolvedIdentity: String
    ) -> String {
        if previousIdentity.contains(":win:") && !resolvedIdentity.contains(":win:") {
            return previousIdentity
        }
        return resolvedIdentity
    }

    /// Identifies macOS's native "Go to the Folder" sheet (`⇧⌘G`) across macOS 14–27 and common locales.
    public static func isGoToSheet(
        identifier: String,
        title: String = "",
        childIdentifiers: Set<String> = []
    ) -> Bool {
        if identifier == "GoToWindow" || identifier.contains("GoTo") {
            return true
        }
        if childIdentifiers.contains("PathTextField") {
            return true
        }
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedTitle {
        case "go to folder",
             "go to the folder",
             "前往文件夹",
             "前往檔案夾",
             "フォルダへ移動":
            return true
        default:
            return false
        }
    }

    /// Identifies whether a candidate text input element is the Go-To Folder path field
    /// (excluding Save As filename, Search, and Tags fields).
    public static func isGoToPathField(
        role: String,
        subrole: String = "",
        identifier: String = "",
        insideGoToSheet: Bool
    ) -> Bool {
        let excludedIDs: Set<String> = [
            "saveAsNameTextField",
            "Search",
            "searchField"
        ]
        if excludedIDs.contains(identifier) || subrole == "AXSearchField" {
            return false
        }
        if identifier == "PathTextField" {
            return true
        }
        guard insideGoToSheet else { return false }
        return role == "AXTextField" || role == "AXComboBox"
    }

    /// Quick pre-check determining whether `xpcPID` has any on-screen window that is not occluded
    /// in z-order by another normal (`layer == 0`) application window.
    public static func hasUnoccludedOnScreenXPCWindow(
        xpcPID: pid_t,
        selfPID: pid_t,
        onScreenWindows: [OnScreenWindowSnapshot]
    ) -> Bool {
        for win in onScreenWindows {
            if win.ownerPID == xpcPID {
                return true
            }
            if win.layer == 0 && win.ownerPID != selfPID {
                // Another normal app window sits strictly above every window of this XPC process.
                return false
            }
        }
        return false
    }

    /// Pure z-order attribution determining whether an on-screen XPC `openAndSavePanelService`
    /// window (`xpcPID`, `axRect`) genuinely belongs to the active `hostPID` interaction.
    ///
    /// Rules:
    /// 1. The XPC panel must be present in the active Space's `.optionOnScreenOnly` window list.
    /// 2. Loop 1 (`0..<xpcIndex`): reject ANY normal (`layer == 0`) window strictly above `xpcPID`
    ///    where `ownerPID != selfPID && ownerPID != xpcPID` (never exempt `hostPID`, because an
    ///    active Open/Save dialog always sits above its host app).
    /// 3. Loop 2:
    ///    - If `xpcWin.layer == 0` (topmost normal window on screen, e.g. standalone startup
    ///      TextEdit/Preview OpenPanel with zero host doc windows), OR `isFocusedXPC`, OR
    ///      `isJumpBarPanelKey && observedXPCPID == xpcPID` -> accept.
    ///    - Otherwise (modal/floating `layer > 0` sheet not directly focused), require the first
    ///      normal (`layer == 0`) non-self/non-XPC window immediately below it to belong to `hostPID`
    ///      and intersect its bounds.
    public static func isXPCWindowAttributedToHost(
        xpcPID: pid_t,
        axRect: CGRect,
        hostPID: pid_t,
        selfPID: pid_t,
        onScreenWindows: [OnScreenWindowSnapshot],
        isFocusedXPC: Bool,
        isJumpBarPanelKey: Bool,
        observedXPCPID: pid_t
    ) -> Bool {
        guard let xpcIndex = onScreenWindows.firstIndex(where: { win in
            win.ownerPID == xpcPID &&
            abs(win.bounds.origin.x - axRect.origin.x) <= 24 &&
            abs(win.bounds.origin.y - axRect.origin.y) <= 24 &&
            abs(win.bounds.width - axRect.width) <= 24 &&
            abs(win.bounds.height - axRect.height) <= 24
        }) else {
            return false
        }

        // Loop 1: Reject if ANY normal (layer == 0) window sits strictly above this XPC panel
        // (do NOT exempt hostPID — an unrelated frontmost app above a background XPC panel must be rejected).
        for i in 0..<xpcIndex {
            let above = onScreenWindows[i]
            if above.layer == 0 && above.ownerPID != selfPID && above.ownerPID != xpcPID {
                return false
            }
        }

        let xpcWin = onScreenWindows[xpcIndex]

        // Loop 2: Standalone topmost normal XPC panel, directly focused XPC panel,
        // or previously tracked XPC panel while JumpBarPanel temporarily holds key focus.
        if xpcWin.layer == 0 || isFocusedXPC || (isJumpBarPanelKey && observedXPCPID == xpcPID) {
            return true
        }

        // Floating/modal (layer > 0) XPC sheet: must sit directly above an intersecting hostPID window.
        for i in (xpcIndex + 1)..<onScreenWindows.count {
            let below = onScreenWindows[i]
            if below.layer != 0 { continue }
            if below.ownerPID == selfPID || below.ownerPID == xpcPID { continue }
            return below.ownerPID == hostPID && below.bounds.intersects(xpcWin.bounds)
        }

        return false
    }
}
