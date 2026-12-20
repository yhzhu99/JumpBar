import CoreGraphics
import Foundation
import Testing
@testable import JumpBarCore

@Suite("Dialog Heuristics, Zoxide, PathUtilities & ConfigStore")
struct CoreSubsystemsTests {
    @Test("Classifies standalone open panel, attached save sheet, XPC panel, and excludes GoToWindow")
    func dialogClassification() {
        let openPanel = AXDialogCandidate(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            identifier: "open-panel",
            title: "Open",
            childIdentifiers: ["where popup", "CancelButton", "OKButton"],
            hostBundleIdentifier: "com.apple.TextEdit"
        )
        #expect(DialogHeuristics.classify(openPanel) == .openPanel)

        let saveSheet = AXDialogCandidate(
            role: "AXSheet",
            identifier: "save-panel",
            description: "save",
            childIdentifiers: ["saveAsNameTextField", "where popup", "CancelButton", "OKButton"],
            hostBundleIdentifier: "com.apple.TextEdit"
        )
        #expect(DialogHeuristics.classify(saveSheet) == .savePanel)

        let goToSheet = AXDialogCandidate(
            role: "AXSheet",
            identifier: "GoToWindow",
            childIdentifiers: ["PathTextField", "CloseButton"],
            hostBundleIdentifier: "com.apple.TextEdit"
        )
        #expect(DialogHeuristics.classify(goToSheet) == nil)
        #expect(DialogHeuristics.isGoToSheet(identifier: "GoToWindow") == true)

        let regularWindow = AXDialogCandidate(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            title: "Untitled.txt",
            hostBundleIdentifier: "com.apple.TextEdit"
        )
        #expect(DialogHeuristics.classify(regularWindow) == nil)

        #expect(DialogHeuristics.isGoToPathField(role: "AXTextField", identifier: "PathTextField", insideGoToSheet: true))
        #expect(!DialogHeuristics.isGoToPathField(role: "AXTextField", identifier: "saveAsNameTextField", insideGoToSheet: true))
        #expect(!DialogHeuristics.isGoToPathField(role: "AXTextField", subrole: "AXSearchField", identifier: "Search", insideGoToSheet: true))

        // OKButton title disambiguates Save/Export vs Open/Choose dialogs
        let exportPanel = AXDialogCandidate(
            role: "AXSheet",
            identifier: "open-panel",
            okButtonTitle: "Export",
            childIdentifiers: ["where popup", "OKButton", "CancelButton"],
            hostBundleIdentifier: "com.apple.Preview"
        )
        #expect(DialogHeuristics.classify(exportPanel) == .savePanel)

        let xpcOpen = AXDialogCandidate(
            role: "AXWindow",
            okButtonTitle: "Open",
            childIdentifiers: ["where popup", "OKButton", "CancelButton"],
            hostBundleIdentifier: "com.tencent.xinWeChat",
            isXPCFilePanelProcess: true
        )
        #expect(DialogHeuristics.classify(xpcOpen) == .openPanel)

        // P2-4: Localized CJK Save/Export OK button titles classify cleanly as savePanel
        for cjkSaveTitle in ["存储", "保存", "导出", "書き出す"] {
            let localizedSave = AXDialogCandidate(
                role: "AXSheet",
                identifier: "open-panel",
                okButtonTitle: cjkSaveTitle,
                childIdentifiers: ["where popup", "OKButton", "CancelButton"],
                hostBundleIdentifier: "com.apple.Preview"
            )
            #expect(DialogHeuristics.classify(localizedSave) == .savePanel)
        }
    }

    @Test("Resolves jump targets for folders, Open-dialog file selection, Save-dialog enclosing folder, and Option+Return")
    func jumpTargetResolution() {
        let folder = DirectoryItem(
            path: "/Users/alice/Documents/Papers",
            isDirectory: true,
            source: .tinycast
        )
        let file = DirectoryItem(
            path: "/Users/alice/Documents/Papers/draft.pdf",
            isDirectory: false,
            source: .tinycast
        )

        // 1. Folder in Open or Save always jumps into the folder itself
        let openFolder = DialogHeuristics.resolveJumpTarget(for: folder, in: .openPanel)
        #expect(openFolder.injectionPath == "/Users/alice/Documents/Papers")
        #expect(openFolder.historyDirectoryPath == "/Users/alice/Documents/Papers")
        #expect(openFolder.isFileSelection == false)

        // 2. File in Open dialog injects full file path (selecting the file) and records parent folder in history
        let openFile = DialogHeuristics.resolveJumpTarget(for: file, in: .openPanel)
        #expect(openFile.injectionPath == "/Users/alice/Documents/Papers/draft.pdf")
        #expect(openFile.historyDirectoryPath == "/Users/alice/Documents/Papers")
        #expect(openFile.isFileSelection == true)
        #expect(openFile.toastMessage == "Selected draft.pdf")

        // 3. File in Save dialog injects enclosing folder so Save As filename stays untouched
        let saveFile = DialogHeuristics.resolveJumpTarget(for: file, in: .savePanel)
        #expect(saveFile.injectionPath == "/Users/alice/Documents/Papers")
        #expect(saveFile.historyDirectoryPath == "/Users/alice/Documents/Papers")
        #expect(saveFile.isFileSelection == false)
        #expect(saveFile.toastMessage == "Switched to Papers")

        // 4. Option+Return / Enclosing-folder button on a file in Open dialog jumps to enclosing folder
        let optOpenFile = DialogHeuristics.resolveJumpTarget(for: file, in: .openPanel, forceEnclosingFolder: true)
        #expect(optOpenFile.injectionPath == "/Users/alice/Documents/Papers")
        #expect(optOpenFile.historyDirectoryPath == "/Users/alice/Documents/Papers")
        #expect(optOpenFile.isFileSelection == false)
        #expect(optOpenFile.toastMessage == "Opened folder Papers")
    }

    @Test("XPC z-order attribution handles standalone OpenPanel, attached sheets, background panels, and JumpBar key state")
    func xpcWindowZOrderAttribution() {
        let selfPID: pid_t = 100
        let textEditPID: pid_t = 200
        let terminalPID: pid_t = 300
        let xpcPID: pid_t = 400
        let panelRect = CGRect(x: 300, y: 200, width: 850, height: 460)
        let hostDocRect = CGRect(x: 260, y: 160, width: 920, height: 600)
        let terminalRect = CGRect(x: 50, y: 50, width: 1200, height: 800)

        // 1. Standalone XPC OpenPanel (TextEdit startup with zero doc windows) sitting above Terminal -> MUST match
        let standaloneAboveTerminal = [
            OnScreenWindowSnapshot(ownerPID: xpcPID, layer: 0, bounds: panelRect),
            OnScreenWindowSnapshot(ownerPID: terminalPID, layer: 0, bounds: terminalRect)
        ]
        #expect(DialogHeuristics.hasUnoccludedOnScreenXPCWindow(
            xpcPID: xpcPID, selfPID: selfPID, onScreenWindows: standaloneAboveTerminal
        ))
        #expect(DialogHeuristics.isXPCWindowAttributedToHost(
            xpcPID: xpcPID,
            axRect: panelRect,
            hostPID: textEditPID,
            selfPID: selfPID,
            onScreenWindows: standaloneAboveTerminal,
            isFocusedXPC: true,
            isJumpBarPanelKey: false,
            observedXPCPID: 0
        ))
        #expect(DialogHeuristics.isXPCWindowAttributedToHost(
            xpcPID: xpcPID,
            axRect: panelRect,
            hostPID: textEditPID,
            selfPID: selfPID,
            onScreenWindows: standaloneAboveTerminal,
            isFocusedXPC: false,
            isJumpBarPanelKey: false,
            observedXPCPID: 0
        ))

        // 2. TextEdit modal sheet (layer > 0) directly above TextEdit doc window -> MUST match
        let sheetAboveHost = [
            OnScreenWindowSnapshot(ownerPID: xpcPID, layer: 8, bounds: panelRect),
            OnScreenWindowSnapshot(ownerPID: textEditPID, layer: 0, bounds: hostDocRect),
            OnScreenWindowSnapshot(ownerPID: terminalPID, layer: 0, bounds: terminalRect)
        ]
        #expect(DialogHeuristics.isXPCWindowAttributedToHost(
            xpcPID: xpcPID,
            axRect: panelRect,
            hostPID: textEditPID,
            selfPID: selfPID,
            onScreenWindows: sheetAboveHost,
            isFocusedXPC: false,
            isJumpBarPanelKey: false,
            observedXPCPID: 0
        ))

        // 3. Unrelated frontmost app (Terminal, hostPID == terminalPID) sitting strictly ABOVE background XPC panel -> MUST reject
        let terminalAboveBackgroundXPC = [
            OnScreenWindowSnapshot(ownerPID: terminalPID, layer: 0, bounds: terminalRect),
            OnScreenWindowSnapshot(ownerPID: xpcPID, layer: 0, bounds: panelRect)
        ]
        #expect(!DialogHeuristics.hasUnoccludedOnScreenXPCWindow(
            xpcPID: xpcPID, selfPID: selfPID, onScreenWindows: terminalAboveBackgroundXPC
        ))
        #expect(!DialogHeuristics.isXPCWindowAttributedToHost(
            xpcPID: xpcPID,
            axRect: panelRect,
            hostPID: terminalPID,
            selfPID: selfPID,
            onScreenWindows: terminalAboveBackgroundXPC,
            isFocusedXPC: false,
            isJumpBarPanelKey: false,
            observedXPCPID: 0
        ))

        // 4. JumpBarPanel temporarily key while user types search for observedXPCPID (even with layer > 0 sheet above Terminal) -> MUST match
        let jumpBarKeyOverXPC = [
            OnScreenWindowSnapshot(ownerPID: selfPID, layer: 8, bounds: CGRect(x: 300, y: 666, width: 850, height: 42)),
            OnScreenWindowSnapshot(ownerPID: xpcPID, layer: 8, bounds: panelRect),
            OnScreenWindowSnapshot(ownerPID: terminalPID, layer: 0, bounds: terminalRect)
        ]
        #expect(DialogHeuristics.isXPCWindowAttributedToHost(
            xpcPID: xpcPID,
            axRect: panelRect,
            hostPID: textEditPID,
            selfPID: selfPID,
            onScreenWindows: jumpBarKeyOverXPC,
            isFocusedXPC: false,
            isJumpBarPanelKey: true,
            observedXPCPID: xpcPID
        ))

        // 5. Unrelated floating XPC panel not focused and not observedXPCPID above Terminal -> MUST reject
        #expect(!DialogHeuristics.isXPCWindowAttributedToHost(
            xpcPID: xpcPID,
            axRect: panelRect,
            hostPID: textEditPID,
            selfPID: selfPID,
            onScreenWindows: jumpBarKeyOverXPC,
            isFocusedXPC: false,
            isJumpBarPanelKey: true,
            observedXPCPID: 999
        ))
    }

    @Test("Parses zoxide query -ls output including paths with spaces and Unicode")
    func parsesZoxideOutput() {
        let raw = """
           12.0 /Users/alice/workstation
            4.5 /Volumes/SSD/My Projects/测试目录
            0.2 /tmp
        malformed_line
        """
        let entries = ZoxideLoader.parseOutput(raw)
        #expect(entries.count == 3)
        #expect(entries[0] == ZoxideEntry(path: "/Users/alice/workstation", score: 12.0))
        #expect(entries[1] == ZoxideEntry(path: "/Volumes/SSD/My Projects/测试目录", score: 4.5))
        #expect(entries[2] == ZoxideEntry(path: "/tmp", score: 0.2))
    }

    @Test("Normalizes, expands tilde, and abbreviates home paths cleanly")
    func pathUtilities() {
        let home = "/Users/alice"
        #expect(PathUtilities.normalizePath("~/Projects/", homeDirectory: home) == "/Users/alice/Projects")
        #expect(PathUtilities.normalizePath("/", homeDirectory: home) == "/")
        #expect(PathUtilities.abbreviateHome("/Users/alice/Projects/JumpBar", homeDirectory: home) == "~/Projects/JumpBar")
        #expect(PathUtilities.abbreviatedParentPath(for: "/Users/alice/Projects/JumpBar", homeDirectory: home) == "~/Projects")
        #expect(PathUtilities.isDirectPathQuery("~/Desktop"))
        #expect(PathUtilities.isDirectPathQuery("/Volumes/SSD"))
        #expect(!PathUtilities.isDirectPathQuery("desktop"))
        #expect(!PathUtilities.directoryExists("/Volumes/JumpBarNonExistentVolume_XYZ/nested"))
    }

    @Test("ConfigStore persists favorites, jump history, and ignored apps across reloads")
    func configStorePersistence() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-cfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let url = tmpDir.appendingPathComponent("config.json")
        let store1 = ConfigStore(configURL: url, resolveBookmarks: false)

        let pinned = store1.toggleFavorite(path: "/tmp", createBookmark: false)
        #expect(pinned == true)
        #expect(store1.isFavorite(path: "/tmp"))

        store1.recordJump(path: "/tmp", appBundleIdentifier: "com.apple.TextEdit")
        store1.recordJump(path: "/tmp", appBundleIdentifier: "com.apple.TextEdit")
        store1.addIgnoredApp(bundleIdentifier: "com.example.App", displayName: "Example")
        store1.flushPendingWrites()

        let store2 = ConfigStore(configURL: url, resolveBookmarks: false)
        #expect(store2.isFavorite(path: "/tmp"))
        #expect(store2.config.globalHistory.first?.visitCount == 2)
        #expect(store2.config.perAppHistory["com.apple.TextEdit"]?.first?.visitCount == 2)
        #expect(store2.isAppIgnored(bundleIdentifier: "com.example.App"))

        let unpinned = store2.toggleFavorite(path: "/tmp", createBookmark: false)
        #expect(unpinned == false)
        #expect(!store2.isFavorite(path: "/tmp"))
        store2.flushPendingWrites()
    }
}
