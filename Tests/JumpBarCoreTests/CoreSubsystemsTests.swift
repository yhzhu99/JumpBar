import CoreGraphics
import Darwin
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

    @Test("PathUtilities 3-state probe distinguishes exists, symlink-to-dir, type mismatch, notFound, EACCES, and trailing spaces")
    func pathProbeThreeStateAndTrailingSpaces() throws {
        let home = "/Users/alice"
        // Trailing and leading spaces in real filenames/folders are preserved while newlines are trimmed.
        #expect(PathUtilities.normalizePath("/tmp/folder with space \n", homeDirectory: home) == "/tmp/folder with space ")
        #expect(PathUtilities.normalizePath("~/ spaced /\r\n", homeDirectory: home) == "/Users/alice/ spaced ")

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-probe-\(UUID().uuidString)", isDirectory: true)
        let realDir = tmpDir.appendingPathComponent("RealDir", isDirectory: true)
        let trailingSpaceDir = tmpDir.appendingPathComponent("Trailing ", isDirectory: true)
        let regularFile = tmpDir.appendingPathComponent("note.txt", isDirectory: false)
        let dirSymlink = tmpDir.appendingPathComponent("LinkToRealDir", isDirectory: false)
        let brokenSymlink = tmpDir.appendingPathComponent("BrokenLink", isDirectory: false)
        let lockedDir = tmpDir.appendingPathComponent("LockedDir", isDirectory: true)
        let lockedChild = lockedDir.appendingPathComponent("secret.txt", isDirectory: false)

        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trailingSpaceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: regularFile)
        try Data("secret".utf8).write(to: lockedChild)
        try FileManager.default.createSymbolicLink(at: dirSymlink, withDestinationURL: realDir)
        try FileManager.default.createSymbolicLink(
            at: brokenSymlink,
            withDestinationURL: tmpDir.appendingPathComponent("DoesNotExistTarget")
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        // Confirmed existing directory, trailing-space directory, symlink-to-directory, and file
        #expect(PathUtilities.probePath(realDir.path, requireDirectory: true) == .exists(isDirectory: true))
        #expect(PathUtilities.probePath(trailingSpaceDir.path, requireDirectory: true) == .exists(isDirectory: true))
        #expect(PathUtilities.probePath(dirSymlink.path, requireDirectory: true) == .exists(isDirectory: true))
        #expect(PathUtilities.probePath(dirSymlink.path, requireDirectory: false) == .exists(isDirectory: true))
        #expect(PathUtilities.isSymlinkToDirectory(dirSymlink.path) == true)
        #expect(PathUtilities.isSymlinkToDirectory(regularFile.path) == false)
        #expect(PathUtilities.probePath(regularFile.path, requireDirectory: false) == .exists(isDirectory: false))

        // Confirmed missing: nonexistent path, unmounted volume, broken symlink, regular file when requireDirectory == true
        #expect(PathUtilities.probePath(regularFile.path, requireDirectory: true) == .notFound)
        #expect(PathUtilities.probePath(brokenSymlink.path, requireDirectory: false) == .notFound)
        #expect(PathUtilities.probePath(tmpDir.appendingPathComponent("missing.pdf").path) == .notFound)
        #expect(PathUtilities.probePath("/Volumes/JumpBarNonExistentVolume_XYZ/nested") == .notFound)

        // Permission-denied child returns .indeterminate(.permissionDenied) when running non-root
        if geteuid() != 0 {
            #expect(PathUtilities.probePath(lockedChild.path, requireDirectory: false) == .indeterminate(.permissionDenied))
        }

        // TCC protected user directory helper
        #expect(PathUtilities.isTCCProtectedUserPath("/Users/alice/Desktop/a.pdf", homeDirectory: home))
        #expect(PathUtilities.isTCCProtectedUserPath("/Users/alice/Documents", homeDirectory: home))
        #expect(PathUtilities.isTCCProtectedUserPath("/Users/alice/Downloads/x", homeDirectory: home))
        #expect(PathUtilities.isTCCProtectedUserPath("/Users/alice/Library/CloudStorage/Dropbox/f", homeDirectory: home))
        #expect(!PathUtilities.isTCCProtectedUserPath("/Volumes/SSD/projects/yhzhu99/workstation", homeDirectory: home))
    }

    @Test("PathInjector & AccessibilityMonitor helpers cover localized GoToSheet, Shift/Fn modifiers, absorption, dialog identity, and hysteresis")
    func injectorAndMonitorHelpers() {
        // 1. Localized GoToWindow detection
        for title in ["Go to Folder", "Go to the Folder", "前往文件夹", "前往檔案夾", "フォルダへ移動"] {
            #expect(DialogHeuristics.isGoToSheet(identifier: "", title: title) == true)
        }
        #expect(DialogHeuristics.isGoToSheet(identifier: "", title: "Open") == false)

        // 2. Physical modifier mask includes Shift and Fn alongside Control/Option/Command
        #expect(DialogHeuristics.arePhysicalModifiersClear([]) == true)
        #expect(DialogHeuristics.arePhysicalModifiersClear([.maskShift]) == false)
        #expect(DialogHeuristics.arePhysicalModifiersClear([.maskSecondaryFn]) == false)
        #expect(DialogHeuristics.arePhysicalModifiersClear([.maskCommand]) == false)
        #expect(DialogHeuristics.arePhysicalModifiersClear([.maskControl]) == false)
        #expect(DialogHeuristics.arePhysicalModifiersClear([.maskAlternate]) == false)

        // 3. PathTextField absorption checks exact/normalized path rather than arbitrary "/"
        #expect(DialogHeuristics.didPathFieldAbsorb(fieldValue: "/Volumes/SSD/projects/JumpBar", expectedPath: "/Volumes/SSD/projects/JumpBar/") == true)
        #expect(DialogHeuristics.didPathFieldAbsorb(fieldValue: "/tmp/folder ", expectedPath: "/tmp/folder ") == true)
        #expect(DialogHeuristics.didPathFieldAbsorb(fieldValue: "/Users/alice/old", expectedPath: "/Volumes/SSD/projects/JumpBar") == false)
        #expect(DialogHeuristics.didPathFieldAbsorb(fieldValue: "/", expectedPath: "/tmp") == false)
        #expect(DialogHeuristics.didPathFieldAbsorb(fieldValue: nil, expectedPath: "/tmp") == false)

        // 4. ActiveDialogSnapshot carries dialogElementPID & distinguishes separate dialogs in same host app
        let dialogA1 = ActiveDialogSnapshot(
            hostPID: 1557,
            dialogElementPID: 16152,
            windowIdentity: "pid:16152:win:40210",
            hostBundleIdentifier: "com.tencent.xinWeChat",
            hostAppName: "WeChat",
            dialogKind: .openPanel,
            isSheet: false,
            cocoaFrame: CGRect(x: 100, y: 100, width: 800, height: 480)
        )
        let dialogA1Moved = ActiveDialogSnapshot(
            hostPID: 1557,
            dialogElementPID: 16152,
            windowIdentity: "pid:16152:win:40210",
            hostBundleIdentifier: "com.tencent.xinWeChat",
            hostAppName: "WeChat",
            dialogKind: .openPanel,
            isSheet: false,
            cocoaFrame: CGRect(x: 140, y: 120, width: 800, height: 480)
        )
        let dialogA2 = ActiveDialogSnapshot(
            hostPID: 1557,
            dialogElementPID: 16152,
            windowIdentity: "pid:16152:win:40999",
            hostBundleIdentifier: "com.tencent.xinWeChat",
            hostAppName: "WeChat",
            dialogKind: .openPanel,
            isSheet: false,
            cocoaFrame: CGRect(x: 100, y: 100, width: 800, height: 480)
        )
        #expect(dialogA1.dialogElementPID == 16152)
        #expect(dialogA1.representsSameDialog(as: dialogA1Moved) == true)
        #expect(dialogA1.representsSameDialog(as: dialogA2) == false)

        // 5. Consecutive-miss hysteresis holds through a single transient miss and pauses during jumps
        var hysteresis = DialogPresenceHysteresis(missThreshold: 2, gracePeriod: 0.40)
        let t0 = Date(timeIntervalSince1970: 1_000.0)
        #expect(hysteresis.recordMiss(now: t0, isJumpInProgress: true) == false)
        #expect(hysteresis.consecutiveMisses == 0)
        #expect(hysteresis.recordMiss(now: t0, isJumpInProgress: false) == false)
        #expect(hysteresis.consecutiveMisses == 1)
        #expect(hysteresis.recordMiss(now: t0.addingTimeInterval(0.20), isJumpInProgress: false) == true)
        hysteresis.reset()
        #expect(hysteresis.consecutiveMisses == 0)

        // 6. P0-1 regression: Escape cleanup ONLY fires when host app is frontmost AND GoToWindow is confirmed .stillOpen
        #expect(DialogHeuristics.shouldSendEscapeToDismissGoToSheet(isHostFrontmost: true, presence: .stillOpen) == true)
        #expect(DialogHeuristics.shouldSendEscapeToDismissGoToSheet(isHostFrontmost: true, presence: .confirmedGone) == false)
        #expect(DialogHeuristics.shouldSendEscapeToDismissGoToSheet(isHostFrontmost: true, presence: .indeterminateAXError) == false)
        #expect(DialogHeuristics.shouldSendEscapeToDismissGoToSheet(isHostFrontmost: false, presence: .stillOpen) == false)
        #expect(DialogHeuristics.shouldSendEscapeToDismissGoToSheet(isHostFrontmost: false, presence: .confirmedGone) == false)
        #expect(DialogHeuristics.shouldSendEscapeToDismissGoToSheet(isHostFrontmost: false, presence: .indeterminateAXError) == false)

        // 7. P2-2 regression: tracked CGWindowID (:win:) identity never regresses to :ax: during fast drag/resize
        #expect(
            DialogHeuristics.stabilizeTrackedWindowIdentity(
                previousIdentity: "pid:16152:win:40210",
                resolvedIdentity: "pid:16152:ax:987654"
            ) == "pid:16152:win:40210"
        )
        #expect(
            DialogHeuristics.stabilizeTrackedWindowIdentity(
                previousIdentity: "pid:16152:win:40210",
                resolvedIdentity: "pid:16152:win:40999"
            ) == "pid:16152:win:40999"
        )
        #expect(
            DialogHeuristics.stabilizeTrackedWindowIdentity(
                previousIdentity: "pid:16152:ax:987654",
                resolvedIdentity: "pid:16152:win:40210"
            ) == "pid:16152:win:40210"
        )
    }

    @Test("ConfigStore backs up corrupt config.json before resetting and prunes dead history without touching Favorites")
    func configStoreCorruptBackupAndHistoryPruning() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let url = tmpDir.appendingPathComponent("config.json")
        let corruptPayload = Data("{ this is not valid json !!!".utf8)
        try corruptPayload.write(to: url)

        let store = ConfigStore(configURL: url, resolveBookmarks: false)
        #expect(store.config.favorites.isEmpty)

        // Verify .corrupt.<timestamp>.bak backup was created with the exact raw bytes
        let contents = try FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil)
        let backup = try #require(contents.first { $0.lastPathComponent.hasPrefix("config.json.corrupt.") && $0.lastPathComponent.hasSuffix(".bak") })
        let backedUpBytes = try Data(contentsOf: backup)
        #expect(backedUpBytes == corruptPayload)

        // Verify prunePathFromHistory removes from global/perApp/recentFinder but preserves Favorites
        let deadPath = "/tmp/jumpbar-deleted-\(UUID().uuidString)"
        let livePath = "/tmp"
        _ = store.toggleFavorite(path: deadPath, createBookmark: false)
        store.recordJump(path: deadPath, appBundleIdentifier: "com.apple.TextEdit")
        store.recordJump(path: livePath, appBundleIdentifier: "com.apple.TextEdit")
        store.recordObservedFinderFolders([deadPath, livePath])

        let removed = store.prunePathFromHistory(deadPath)
        #expect(removed == 3)
        #expect(store.config.globalHistory.map(\.path) == [livePath])
        #expect(store.config.perAppHistory["com.apple.TextEdit"]?.map(\.path) == [livePath])
        #expect(store.config.recentFinderHistory.map(\.path) == [livePath])
        // Favorites must never be auto-deleted
        #expect(store.config.favorites.map(\.path) == [deadPath])
        store.flushPendingWrites()
    }

    @Test("ZoxideLoader recovers from negative binary cache, preserves cache on failure, preserves trailing spaces, and resolves DB fallback")
    func zoxideResilienceAndRecovery() async throws {
        // 1. Trailing space preservation in parseOutput
        let parsed = ZoxideLoader.parseOutput("  14.2 /tmp/dir with trailing \n")
        #expect(parsed == [ZoxideEntry(path: "/tmp/dir with trailing ", score: 14.2)])

        // 2. Fallback DB directory discovery under minimal Login Item environment
        let fakeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("jumpbar-zo-home-\(UUID().uuidString)", isDirectory: true)
        let xdgZoDir = fakeHome.appendingPathComponent(".local/share/zoxide", isDirectory: true)
        try FileManager.default.createDirectory(at: xdgZoDir, withIntermediateDirectories: true)
        try Data("12.0 /tmp\n".utf8).write(to: xdgZoDir.appendingPathComponent("db.txt"))
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        #expect(
            ZoxideLoader.resolveFallbackDataDirectory(environment: [:], homeDirectory: fakeHome.path) == xdgZoDir.path
        )
        #expect(
            ZoxideLoader.resolveFallbackDataDirectory(environment: ["_ZO_DATA_DIR": "/custom"], homeDirectory: fakeHome.path) == nil
        )

        // 3. Negative-cache recovery + cache preservation on non-zero exit
        let binDir = fakeHome.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let fakeBin = binDir.appendingPathComponent("zoxide")

        let loader = ZoxideLoader(
            cacheTTL: 0,
            binaryRecheckInterval: 60.0,
            candidateBinaryPaths: [fakeBin.path],
            homeDirectory: fakeHome.path
        )

        // Initially absent -> nil
        #expect(loader.locateBinary() == nil)

        // Install executable script -> forceRefresh immediately discovers it (no permanent negative cache!)
        let goodScript = "#!/bin/sh\necho '  25.0 /tmp'\n"
        try Data(goodScript.utf8).write(to: fakeBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

        #expect(loader.locateBinary(forceRefresh: true) == fakeBin.path)
        let loaded = await loader.loadEntries(forceRefresh: true)
        #expect(loaded == [ZoxideEntry(path: "/tmp", score: 25.0)])

        // Transient non-zero exit must preserve cached entries instead of wiping to []
        let failingScript = "#!/bin/sh\nexit 1\n"
        try Data(failingScript.utf8).write(to: fakeBin)
        let afterFail = await loader.loadEntries(forceRefresh: true)
        #expect(afterFail == [ZoxideEntry(path: "/tmp", score: 25.0)])
        #expect(loader.cachedSnapshot() == [ZoxideEntry(path: "/tmp", score: 25.0)])

        // P1-1 regression: hung subprocess timeout unwinds cleanly without cross-thread FileHandle.close and preserves cache
        let hangingScript = "#!/bin/sh\nsleep 5\n"
        try Data(hangingScript.utf8).write(to: fakeBin)
        let start = CFAbsoluteTimeGetCurrent()
        let afterTimeout = await loader.loadEntries(forceRefresh: true, timeoutSeconds: 0.15)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(elapsed < 1.5)
        #expect(afterTimeout == [ZoxideEntry(path: "/tmp", score: 25.0)])
        #expect(loader.cachedSnapshot() == [ZoxideEntry(path: "/tmp", score: 25.0)])
    }
}
