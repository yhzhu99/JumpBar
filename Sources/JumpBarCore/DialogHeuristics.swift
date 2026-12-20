import Foundation

/// Pure, testable representation of an AX window/sheet node for dialog classification.
public struct AXDialogCandidate: Equatable, Sendable {
    public let role: String
    public let subrole: String
    public let identifier: String
    public let title: String
    public let description: String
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
        self.childIdentifiers = childIdentifiers
        self.childRoles = childRoles
        self.childTitles = childTitles
        self.hostBundleIdentifier = hostBundleIdentifier
        self.isXPCFilePanelProcess = isXPCFilePanelProcess
    }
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
        if openPanelIdentifiers.contains(candidate.identifier) {
            return .openPanel
        }
        if savePanelIdentifiers.contains(candidate.identifier) {
            return .savePanel
        }

        // 2. Child control signature (works even on localized titles or custom panel subclasses).
        let hasSaveField = candidate.childIdentifiers.contains("saveAsNameTextField")
            || candidate.childIdentifiers.contains("NS_OPEN_SAVE_DISCLOSURE_TRIANGLE")
        let hasWherePopup = candidate.childIdentifiers.contains("where popup")
        let hasOkAndCancel = candidate.childIdentifiers.contains("OKButton")
            && candidate.childIdentifiers.contains("CancelButton")
        let hasSignatureChild = !candidate.childIdentifiers.isDisjoint(with: panelSignatureChildIdentifiers)

        if hasSaveField {
            return .savePanel
        }
        if hasWherePopup && (hasOkAndCancel || candidate.role == "AXSheet" || candidate.isXPCFilePanelProcess) {
            return candidate.description.lowercased().contains("save") ? .savePanel : .openPanel
        }
        if hasOkAndCancel && hasSignatureChild {
            return candidate.description.lowercased().contains("save") ? .savePanel : .openPanel
        }

        // 3. Out-of-process sandboxed XPC service window fallback (TextEdit, WeChat, Safari, etc.).
        if candidate.isXPCFilePanelProcess && (hasOkAndCancel || hasWherePopup || hasSignatureChild || hasSaveField) {
            return hasSaveField ? .savePanel : .genericFileDialog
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
            if lowerTitle.contains("save") || lowerTitle.contains("export") {
                return .savePanel
            }
            return .openPanel
        }
        if candidate.role == "AXSheet" && hasBrowserOrOutline && hasPopUp && (hasOkAndCancel || hasSearchField) {
            return .openPanel
        }

        return nil
    }

    /// Identifies macOS's native "Go to the Folder" sheet (`⇧⌘G`) across macOS 14–27.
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
        let lowerTitle = title.lowercased()
        if lowerTitle == "go to folder" || lowerTitle == "go to the folder" {
            return true
        }
        return false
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
}
