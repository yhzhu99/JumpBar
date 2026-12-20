import AppKit
import JumpBarCore

/// Non-activating floating panel that accepts key focus for search typing WITHOUT deactivating
/// the underlying Open/Save dialog's host application.
@MainActor
final class JumpBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Coordinates the docked companion bar, expandable results popover, ranking updates,
/// keyboard/mouse navigation, Quick Actions menu, and multi-display tracking of the active dialog.
@MainActor
final class CompanionPanelController: NSObject, NSWindowDelegate, CompactBarViewDelegate, ResultsPopoverViewDelegate {
    var onJumpRequested: ((String, ActiveDialogSnapshot) -> Void)?
    var onFavoriteToggled: ((String) -> Bool)?
    var onIgnoreHostApp: ((String, String) -> Void)?
    var onOpenPreferences: (() -> Void)?

    private let configStore: ConfigStore
    private let tinycastStore: TinycastIndexStore
    private let zoxideLoader: ZoxideLoader
    private let finderBridge: FinderBridge
    private let searchQueue = DispatchQueue(label: "com.yhzhu99.JumpBar.SearchRanker", qos: .userInteractive)

    private let panel: JumpBarPanel
    private let rootContainer = NSView()
    private let compactBar = CompactBarView()
    private let resultsView = ResultsPopoverView()
    private var activeLayoutConstraints: [NSLayoutConstraint] = []

    private var activeDialog: ActiveDialogSnapshot?
    private var currentLayout: DockLayout?
    private var isExpanded = false
    private var isShowingActionsMenu = false
    private var filterMode: BarFilterMode = .all
    private var currentQuery = ""
    private var currentSections: [DirectorySection] = []
    private var searchGeneration: UInt64 = 0
    private var localKeyMonitor: Any?

    private let popoverGap: CGFloat = 5.0

    init(
        configStore: ConfigStore,
        tinycastStore: TinycastIndexStore,
        zoxideLoader: ZoxideLoader,
        finderBridge: FinderBridge
    ) {
        self.configStore = configStore
        self.tinycastStore = tinycastStore
        self.zoxideLoader = zoxideLoader
        self.finderBridge = finderBridge

        self.panel = JumpBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: DockGeometry.defaultBarHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        panel.level = .modalPanel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.initialFirstResponder = nil
        panel.delegate = self

        rootContainer.wantsLayer = true
        rootContainer.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = rootContainer

        compactBar.translatesAutoresizingMaskIntoConstraints = false
        resultsView.translatesAutoresizingMaskIntoConstraints = false
        compactBar.delegate = self
        resultsView.delegate = self
        resultsView.isHidden = true

        rootContainer.addSubview(compactBar)
        rootContainer.addSubview(resultsView)

        installLocalKeyMonitor()
    }

    var isVisible: Bool { panel.isVisible }
    var isSearchInputActive: Bool {
        panel.isKeyWindow && (panel.firstResponder is NSTextView || panel.firstResponder === compactBar.searchField)
    }

    /// Docks or updates the panel cleanly against the active file dialog without stealing focus.
    func showOrUpdate(for dialog: ActiveDialogSnapshot) {
        let isNewDialog = (activeDialog?.hostPID != dialog.hostPID || activeDialog?.dialogKind != dialog.dialogKind)
        activeDialog = dialog

        let cfg = configStore.config

        if isNewDialog {
            currentQuery = ""
            filterMode = .all
            isExpanded = false
            compactBar.setQueryText("", notifyDelegate: false)
            compactBar.setExpanded(false, filterMode: .all)
            resultsView.isHidden = true
            refreshAsyncSources()
        }

        let displays = Self.currentDisplayBounds()
        let layout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: dialog.cocoaFrame,
            preferredPosition: cfg.dockPosition,
            displays: displays
        )
        currentLayout = layout

        compactBar.updateFinderWindows(finderBridge.cachedOpenWindows(), showChips: cfg.showQuickFinderChips)
        applyLayoutFrames(layout: layout, displays: displays)

        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        activeDialog = nil
        currentLayout = nil
        isExpanded = false
        filterMode = .all
        currentQuery = ""
        compactBar.setQueryText("", notifyDelegate: false)
        compactBar.setExpanded(false, filterMode: .all)
        resultsView.isHidden = true
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    /// Focuses the search field and opens the expandable results popover in the chosen filter mode.
    func focusSearch(mode: BarFilterMode = .all) {
        guard let dialog = activeDialog else { return }
        filterMode = mode
        isExpanded = true
        compactBar.setExpanded(true, filterMode: mode)

        refreshAsyncSources()
        recomputeResults()
        relayoutForCurrentDialog(dialog)

        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(compactBar.searchField)
        compactBar.setSearchFocused(true)
    }

    func showStatusToast(_ message: String, isWarning: Bool = false) {
        compactBar.showTransientStatus(message, isWarning: isWarning)
    }

    func collapseAndReturnFocusToDialog() {
        isExpanded = false
        filterMode = .all
        currentQuery = ""
        compactBar.setQueryText("", notifyDelegate: false)
        compactBar.setExpanded(false, filterMode: .all)
        compactBar.setSearchFocused(false)
        resultsView.isHidden = true

        if let dialog = activeDialog {
            relayoutForCurrentDialog(dialog)
            panel.resignKey()
            NSRunningApplication(processIdentifier: dialog.hostPID)?.activate(options: [.activateAllWindows])
        }
    }

    /// Updates Finder quick chips and results immediately after background data arrives.
    func notifySourcesUpdated() {
        guard let dialog = activeDialog else { return }
        let openFinder = finderBridge.cachedOpenWindows()
        compactBar.updateFinderWindows(
            openFinder,
            showChips: configStore.config.showQuickFinderChips
        )
        if isExpanded {
            recomputeResults()
            relayoutForCurrentDialog(dialog)
        }
    }

    func shutdown() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        hide()
    }

    func windowDidResignKey(_ notification: Notification) {
        // Collapse expanded results when user clicks back into the Open/Save dialog (P1-6),
        // unless the Quick Actions NSMenu is temporarily open.
        guard isExpanded, !isShowingActionsMenu else { return }
        isExpanded = false
        filterMode = .all
        currentQuery = ""
        searchGeneration &+= 1
        compactBar.setQueryText("", notifyDelegate: false)
        compactBar.setExpanded(false, filterMode: .all)
        compactBar.setSearchFocused(false)
        resultsView.isHidden = true
        if let dialog = activeDialog {
            relayoutForCurrentDialog(dialog)
        }
    }

    // MARK: - Source Refresh & Async Off-MainActor Ranking (P1-1)

    private func refreshAsyncSources() {
        let cfg = configStore.config

        // 1. Lazy mtime/size check on Tinycast FileIndex/index.bin (off main thread, zero crawling)
        let store = tinycastStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            store.refreshIfNeeded()
            Task { @MainActor [weak self] in
                self?.notifySourcesUpdated()
            }
        }

        // 2. Async Finder open windows query (also passively records observed Finder folders into History)
        Task { [weak self] in
            guard let self else { return }
            let paths = await self.finderBridge.fetchOpenWindows()
            if !paths.isEmpty {
                self.configStore.recordObservedFinderFolders(paths)
            }
            self.notifySourcesUpdated()
        }

        // 3. Optional zoxide frecency query
        if cfg.enableZoxide {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.zoxideLoader.loadEntries()
                self.notifySourcesUpdated()
            }
        }
    }

    private func recomputeResults() {
        searchGeneration &+= 1
        let gen = searchGeneration

        let cfg = configStore.config
        let appBundle = activeDialog?.hostBundleIdentifier
        let appHistory = appBundle.flatMap { cfg.perAppHistory[$0] } ?? []
        let tinycastSnapshot = cfg.enableTinycastIndex ? tinycastStore.snapshot() : ([], .disabled(indexPath: cfg.resolvedTinycastIndexPath))
        let zoxideItems = cfg.enableZoxide ? zoxideLoader.cachedSnapshot() : []
        let query = currentQuery
        let mode = filterMode
        let currentDir = activeDialog?.currentDirectoryPath
        let isCurrentDirPinned = currentDir.map { configStore.isFavorite(path: $0) } ?? false

        let context = RankingContext(
            query: query,
            filterMode: mode,
            activeAppBundleIdentifier: appBundle,
            finderWindows: finderBridge.cachedOpenWindows(),
            favorites: cfg.favorites,
            globalHistory: cfg.globalHistory,
            perAppHistory: appHistory,
            recentFinderHistory: cfg.recentFinderHistory,
            zoxideEntries: zoxideItems,
            tinycastDirectories: tinycastSnapshot.directories
        )

        let tinycastStatus = tinycastSnapshot.status

        searchQueue.async { [weak self] in
            let sections = DirectoryRanker.rank(context: context)
            Task { @MainActor [weak self] in
                guard let self, self.searchGeneration == gen else { return }
                self.applyRankedSections(
                    sections,
                    query: query,
                    mode: mode,
                    tinycastStatus: tinycastStatus,
                    pinnableCurrentFolder: (mode == .favorites && !isCurrentDirPinned) ? currentDir : nil
                )
            }
        }
    }

    private func applyRankedSections(
        _ sections: [DirectorySection],
        query: String,
        mode: BarFilterMode,
        tinycastStatus: TinycastIndexStatus,
        pinnableCurrentFolder: String?
    ) {
        currentSections = sections

        let emptyMessage: String
        switch mode {
        case .favorites:
            emptyMessage = "No favorite folders yet. Click ★ on any folder to pin it for one-click access."
        case .history:
            emptyMessage = "No recent folders yet. Folders you visit or open in Finder will appear here automatically."
        case .all:
            if query.isEmpty {
                if !tinycastStatus.isConnected {
                    emptyMessage = "No open Finder windows or recent folders yet.\nType a path starting with ~/ or /, or connect Tinycast in Preferences → Sources."
                } else {
                    emptyMessage = "Type to search \(tinycastStatus.directoryCount.formatted()) folders from Tinycast, or open a Finder window."
                }
            } else if !tinycastStatus.isConnected {
                emptyMessage = "No matching folders.\nPair with Tinycast (tinycast.dev) in Preferences → Sources for instant full-disk folder search."
            } else {
                emptyMessage = "No matching folders for \"\(query)\""
            }
        }

        resultsView.update(
            sections: sections,
            emptyMessage: emptyMessage,
            pinnableCurrentFolder: pinnableCurrentFolder
        )
        if isExpanded, let dialog = activeDialog {
            relayoutForCurrentDialog(dialog)
        }
    }

    // MARK: - Pure Auto Layout Geometry (Zero-Shift Bar Pinning)

    private func relayoutForCurrentDialog(_ dialog: ActiveDialogSnapshot) {
        let displays = Self.currentDisplayBounds()
        let layout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: dialog.cocoaFrame,
            preferredPosition: configStore.config.dockPosition,
            displays: displays
        )
        currentLayout = layout
        applyLayoutFrames(layout: layout, displays: displays)
    }

    private func applyLayoutFrames(layout: DockLayout, displays: [DisplayBounds]) {
        NSLayoutConstraint.deactivate(activeLayoutConstraints)
        activeLayoutConstraints.removeAll()

        if !isExpanded {
            resultsView.isHidden = true
            activeLayoutConstraints = [
                compactBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                compactBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
                compactBar.topAnchor.constraint(equalTo: rootContainer.topAnchor),
                compactBar.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor)
            ]
            NSLayoutConstraint.activate(activeLayoutConstraints)
            panel.setFrame(layout.barFrame, display: true)
            rootContainer.layoutSubtreeIfNeeded()
            panel.invalidateShadow()
            return
        }

        let maxPopover = DockGeometry.maxPopoverHeight(for: layout, displays: displays, gap: popoverGap)
        let popoverH = resultsView.preferredHeight(maxHeight: maxPopover)
        let expandedFrame = layout.expandedPanelFrame(popoverHeight: popoverH, gap: popoverGap)

        resultsView.isHidden = false

        if layout.popoverOpensBelowBar {
            activeLayoutConstraints = [
                compactBar.topAnchor.constraint(equalTo: rootContainer.topAnchor),
                compactBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                compactBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),

                resultsView.topAnchor.constraint(equalTo: compactBar.bottomAnchor, constant: popoverGap),
                resultsView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                resultsView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
                resultsView.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor)
            ]
        } else {
            activeLayoutConstraints = [
                compactBar.bottomAnchor.constraint(equalTo: rootContainer.bottomAnchor),
                compactBar.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                compactBar.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),

                resultsView.bottomAnchor.constraint(equalTo: compactBar.topAnchor, constant: -popoverGap),
                resultsView.leadingAnchor.constraint(equalTo: rootContainer.leadingAnchor),
                resultsView.trailingAnchor.constraint(equalTo: rootContainer.trailingAnchor),
                resultsView.topAnchor.constraint(equalTo: rootContainer.topAnchor)
            ]
        }
        NSLayoutConstraint.activate(activeLayoutConstraints)

        panel.setFrame(expandedFrame, display: true)
        rootContainer.layoutSubtreeIfNeeded()
        panel.invalidateShadow()
    }

    private static func currentDisplayBounds() -> [DisplayBounds] {
        NSScreen.screens.map { DisplayBounds(frame: $0.frame, visibleFrame: $0.visibleFrame) }
    }

    // MARK: - Local Key Monitor

    private func installLocalKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow else { return event }

            // Respect active CJK/Rime IME composition: never swallow Esc or editing keys while marked text exists (P1-6).
            if let fieldEditor = self.panel.firstResponder as? NSTextView, fieldEditor.hasMarkedText() {
                return event
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

            if flags == .command, let digit = Int(chars), (1...9).contains(digit) {
                self.compactBarDidRequestQuickJump(slotIndex: digit - 1)
                return nil
            }
            if flags == .command && chars == "d" {
                self.compactBarDidRequestTogglePinSelected()
                return nil
            }
            if flags == .control && chars == "n" {
                self.compactBarDidRequestMoveSelection(delta: 1)
                return nil
            }
            if flags == .control && chars == "p" {
                self.compactBarDidRequestMoveSelection(delta: -1)
                return nil
            }
            if event.keyCode == 53 { // Esc
                self.compactBarDidRequestEscape()
                return nil
            }
            return event
        }
    }

    // MARK: - Quick Actions Menu (`...`)

    private func showQuickActionsMenu(from anchorView: NSView) {
        let menu = NSMenu()

        if let curPath = activeDialog?.currentDirectoryPath, !curPath.isEmpty {
            let folderName = PathUtilities.folderName(for: curPath)
            let pinned = configStore.isFavorite(path: curPath)

            let pinItem = NSMenuItem(
                title: pinned ? "Unpin \"\(folderName)\"" : "Pin Current Folder (\"\(folderName)\")",
                action: #selector(handleMenuPinCurrentFolder),
                keyEquivalent: ""
            )
            pinItem.target = self
            pinItem.image = NSImage(systemSymbolName: pinned ? "star.slash" : "star", accessibilityDescription: nil)
            menu.addItem(pinItem)

            let copyItem = NSMenuItem(
                title: "Copy Current Path",
                action: #selector(handleMenuCopyCurrentPath),
                keyEquivalent: ""
            )
            copyItem.target = self
            copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(copyItem)

            let revealItem = NSMenuItem(
                title: "Reveal in Finder",
                action: #selector(handleMenuRevealInFinder),
                keyEquivalent: ""
            )
            revealItem.target = self
            revealItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            menu.addItem(revealItem)

            menu.addItem(.separator())
        }

        if let dialog = activeDialog, !dialog.hostBundleIdentifier.isEmpty {
            let ignoreItem = NSMenuItem(
                title: "Ignore \(dialog.hostAppName)",
                action: #selector(handleMenuIgnoreHostApp),
                keyEquivalent: ""
            )
            ignoreItem.target = self
            ignoreItem.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
            menu.addItem(ignoreItem)
        }

        let prefsItem = NSMenuItem(
            title: "Preferences…",
            action: #selector(handleMenuOpenPreferences),
            keyEquivalent: ""
        )
        prefsItem.target = self
        prefsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(prefsItem)

        let point = NSPoint(x: 0, y: anchorView.bounds.minY - 4)
        isShowingActionsMenu = true
        defer { isShowingActionsMenu = false }
        menu.popUp(positioning: nil, at: point, in: anchorView)
    }

    @objc private func handleMenuPinCurrentFolder() {
        guard let curPath = activeDialog?.currentDirectoryPath else { return }
        resultsViewDidTogglePin(path: curPath)
    }

    @objc private func handleMenuCopyCurrentPath() {
        guard let curPath = activeDialog?.currentDirectoryPath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(curPath, forType: .string)
        compactBar.showTransientStatus("Copied path")
    }

    @objc private func handleMenuRevealInFinder() {
        guard let curPath = activeDialog?.currentDirectoryPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: curPath)])
    }

    @objc private func handleMenuIgnoreHostApp() {
        guard let dialog = activeDialog else { return }
        onIgnoreHostApp?(dialog.hostBundleIdentifier, dialog.hostAppName)
    }

    @objc private func handleMenuOpenPreferences() {
        onOpenPreferences?()
    }

    // MARK: - CompactBarViewDelegate

    func compactBarDidChangeQuery(_ query: String) {
        currentQuery = query
        if !query.isEmpty && filterMode != .all {
            filterMode = .all
        }
        if !isExpanded {
            isExpanded = true
        }
        compactBar.setExpanded(isExpanded, filterMode: filterMode)
        recomputeResults()
        if let dialog = activeDialog {
            relayoutForCurrentDialog(dialog)
        }
    }

    func compactBarDidFocusSearch() {
        if !isExpanded {
            isExpanded = true
            filterMode = .all
            compactBar.setExpanded(true, filterMode: .all)
            refreshAsyncSources()
            recomputeResults()
            if let dialog = activeDialog {
                relayoutForCurrentDialog(dialog)
            }
        }
    }

    func compactBarDidRequestMoveSelection(delta: Int) {
        if !isExpanded {
            focusSearch(mode: .all)
            return
        }
        resultsView.moveSelection(delta: delta)
    }

    func compactBarDidRequestConfirm() {
        guard let dialog = activeDialog else { return }
        if let selected = resultsView.selectedItem {
            guard selected.exists else {
                compactBar.showTransientStatus("Folder does not exist", isWarning: true)
                return
            }
            collapseAndReturnFocusToDialog()
            onJumpRequested?(selected.path, dialog)
            return
        }
        if let direct = PathUtilities.resolveDirectPath(currentQuery), direct.existsAsDirectory {
            collapseAndReturnFocusToDialog()
            onJumpRequested?(direct.path, dialog)
        } else if !currentQuery.isEmpty {
            compactBar.showTransientStatus("No matching folder", isWarning: true)
        }
    }

    func compactBarDidRequestTabComplete() {
        guard let selected = resultsView.selectedItem else { return }
        let abbreviated = PathUtilities.abbreviateHome(selected.path) + "/"
        compactBar.setQueryText(abbreviated, notifyDelegate: true)
        if let editor = compactBar.searchField.currentEditor() {
            editor.selectedRange = NSRange(location: abbreviated.utf16.count, length: 0)
        }
    }

    func compactBarDidRequestEscape() {
        // Never dismiss the user's Save/Open dialog: progressively clear -> collapse -> unfocus.
        if !currentQuery.isEmpty {
            compactBar.setQueryText("", notifyDelegate: true)
        } else if isExpanded {
            collapseAndReturnFocusToDialog()
        } else if let dialog = activeDialog {
            panel.resignKey()
            NSRunningApplication(processIdentifier: dialog.hostPID)?.activate(options: [.activateAllWindows])
        }
    }

    func compactBarDidRequestQuickJump(slotIndex: Int) {
        guard let dialog = activeDialog else { return }
        if !isExpanded {
            recomputeResults()
        }
        guard let item = resultsView.item(forQuickSlot: slotIndex), item.exists else { return }
        collapseAndReturnFocusToDialog()
        onJumpRequested?(item.path, dialog)
    }

    func compactBarDidRequestTogglePinSelected() {
        if let selected = resultsView.selectedItem {
            resultsViewDidTogglePin(path: selected.path)
        } else if let cur = activeDialog?.currentDirectoryPath {
            resultsViewDidTogglePin(path: cur)
        }
    }

    func compactBarDidClickFinderChip(path: String) {
        guard let dialog = activeDialog else { return }
        collapseAndReturnFocusToDialog()
        onJumpRequested?(path, dialog)
    }

    func compactBarDidToggleHistoryFilter() {
        if isExpanded && filterMode == .history {
            collapseAndReturnFocusToDialog()
        } else {
            focusSearch(mode: .history)
        }
    }

    func compactBarDidToggleFavoritesFilter() {
        if isExpanded && filterMode == .favorites {
            collapseAndReturnFocusToDialog()
        } else {
            focusSearch(mode: .favorites)
        }
    }

    func compactBarDidRequestActionsMenu(from anchorView: NSView) {
        showQuickActionsMenu(from: anchorView)
    }

    // MARK: - ResultsPopoverViewDelegate

    func resultsViewDidSelectItem(_ item: DirectoryItem) {
        guard let dialog = activeDialog else { return }
        guard item.exists else {
            compactBar.showTransientStatus("Folder does not exist", isWarning: true)
            return
        }
        collapseAndReturnFocusToDialog()
        onJumpRequested?(item.path, dialog)
    }

    func resultsViewDidTogglePin(path: String) {
        let nowPinned = onFavoriteToggled?(path) ?? configStore.toggleFavorite(path: path)
        let folderName = PathUtilities.folderName(for: path)
        compactBar.showTransientStatus(nowPinned ? "Pinned \(folderName)" : "Unpinned \(folderName)")
        recomputeResults()
        if let dialog = activeDialog {
            relayoutForCurrentDialog(dialog)
        }
    }

    func resultsViewDidRequestPinCurrentFolder() {
        guard let cur = activeDialog?.currentDirectoryPath else { return }
        resultsViewDidTogglePin(path: cur)
    }
}
