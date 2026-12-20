import AppKit
import ApplicationServices
import Darwin
import JumpBarCore

/// Primary macOS application coordinator wiring dialog monitoring, Tinycast index loading,
/// Finder quick switch, Carbon hotkeys, background Finder click-to-jump, Menu Bar, and Preferences.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let configStore = ConfigStore()
    private lazy var tinycastStore = TinycastIndexStore(
        indexPath: configStore.config.resolvedTinycastIndexPath,
        enabled: configStore.config.enableTinycastIndex
    )
    private let zoxideLoader = ZoxideLoader()
    private let finderBridge = FinderBridge()
    private let pathInjector = PathInjector()

    private lazy var statusBarController = StatusBarController(
        tinycastStatusProvider: { [weak self] in
            self?.tinycastStore.snapshot().status ?? .notFound(expectedPath: JumpBarConfig.defaultTinycastIndexPath)
        },
        finderStatusProvider: { [weak self] in
            self?.finderBridge.cachedAutomationStatus() ?? .notDetermined
        },
        refreshFinderStatus: { [finderBridge] in
            await finderBridge.refreshAutomationStatus(askUserIfNeeded: false)
        },
        hotkeyErrorProvider: { [weak self] in
            self?.hotkeyManager.lastRegistrationFailureMessage
        }
    )
    private lazy var hotkeyManager = HotkeyManager(
        primarySpec: configStore.config.primaryHotkey,
        searchSpec: configStore.config.searchHotkey
    )
    private lazy var accessibilityMonitor = AccessibilityMonitor { [weak self] bundleID in
        self?.configStore.isAppIgnored(bundleIdentifier: bundleID) ?? false
    }
    private lazy var panelController = CompanionPanelController(
        configStore: configStore,
        tinycastStore: tinycastStore,
        zoxideLoader: zoxideLoader,
        finderBridge: finderBridge
    )
    private lazy var onboardingController = OnboardingWindowController(
        configStore: configStore,
        tinycastStore: tinycastStore
    )
    private lazy var preferencesController = PreferencesWindowController(
        configStore: configStore,
        tinycastStore: tinycastStore,
        zoxideLoader: zoxideLoader,
        finderBridge: finderBridge,
        hotkeyErrorProvider: { [weak self] in
            self?.hotkeyManager.lastRegistrationFailureMessage
        }
    ) { [weak self] in
        self?.handleSettingsChanged()
    }

    private var isDuplicateInstance = false
    private var singleInstanceLockFD: Int32 = -1
    private var isPaused = false
    private var isJumpInProgress = false
    private var dialogGeneration: UInt64 = 0
    private var activeDialog: ActiveDialogSnapshot?
    private var lastQuickSwitchDate: Date = .distantPast
    private var lastQuickSwitchPath: String?

    /// Tracks a mouse click that landed inside a background Finder window while a file dialog was open.
    private var globalMouseMonitor: Any?
    private var pendingBackgroundFinderClick: (dialog: ActiveDialogSnapshot, clickedAt: Date)?
    private var workspaceObserverToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Atomic kernel-enforced single-instance guard (prevents simultaneous-launch mutual termination).
        guard acquireSingleInstanceLock() else {
            isDuplicateInstance = true
            let myPID = ProcessInfo.processInfo.processIdentifier
            JumpBarLog.app.warning(
                "Another JumpBar instance already holds the single-instance lock; terminating duplicate pid=\(myPID, privacy: .public)"
            )
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        wireCallbacks()
        preloadSourcesInBackground()

        tinycastStore.startWatching { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.statusBarController.updateState(isPaused: self.isPaused, tinycastStatus: status)
                self.panelController.notifySourcesUpdated()
            }
        }

        accessibilityMonitor.start()

        // Track frontmost external app for "Ignore <App>" menu item.
        workspaceObserverToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier ?? ""
            let name = app?.localizedName ?? bundleID
            Task { @MainActor [weak self] in
                self?.statusBarController.noteActiveExternalApp(bundleID: bundleID, name: name)
            }
        }

        // Open clean Onboarding setup only if Accessibility isn't granted yet or first run.
        if !AXIsProcessTrusted() || !configStore.config.hasCompletedOnboarding {
            onboardingController.show()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !isDuplicateInstance else { return }
        removeGlobalMouseMonitor()
        if let token = workspaceObserverToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        tinycastStore.stopWatching()
        hotkeyManager.shutdown()
        accessibilityMonitor.stop()
        panelController.shutdown()
        configStore.flushPendingWrites()
        releaseSingleInstanceLock()
    }

    private func acquireSingleInstanceLock() -> Bool {
        let lockDir = ConfigStore.defaultConfigURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let lockPath = lockDir.appendingPathComponent("jumpbar.lock").path

        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            // Ensure subprocesses (osascript/zoxide) never inherit the single-instance lock FD.
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                singleInstanceLockFD = fd
                return true
            }
            let err = errno
            close(fd)
            if err == EWOULDBLOCK {
                return false
            }
        }

        // Deterministic fallback if lockfile cannot be opened: yield only to an older (or lower-PID) instance.
        if let bundleID = Bundle.main.bundleIdentifier {
            let me = NSRunningApplication.current
            let myPID = me.processIdentifier
            let myLaunch = me.launchDate ?? Date.distantFuture
            let seniorExists = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { other in
                guard other.processIdentifier != myPID, !other.isTerminated else { return false }
                let otherLaunch = other.launchDate ?? Date.distantFuture
                if otherLaunch != myLaunch {
                    return otherLaunch < myLaunch
                }
                return other.processIdentifier < myPID
            }
            if seniorExists {
                return false
            }
        }
        return true
    }

    private func releaseSingleInstanceLock() {
        if singleInstanceLockFD >= 0 {
            _ = flock(singleInstanceLockFD, LOCK_UN)
            close(singleInstanceLockFD)
            singleInstanceLockFD = -1
        }
    }

    // MARK: - Main Menu (Standard Edit & Window Shortcuts for LSUIElement App)

    private func installMainMenu() {
        let mainMenu = NSMenu()

        // Application menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit JumpBar",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Edit menu (enables ⌘Z / ⇧⌘Z / ⌘X / ⌘C / ⌘V / ⌘A in Preferences and standard text fields)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Window menu (⌘W closes Preferences / Onboarding windows)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        statusBarController.onTogglePaused = { [weak self] in
            self?.togglePaused()
        }
        statusBarController.onReloadTinycast = { [weak self] in
            self?.reloadTinycastInBackground()
        }
        statusBarController.onFinderAutomationAction = { [weak self] in
            self?.handleMenuFinderAutomationAction()
        }
        statusBarController.onIgnoreApp = { [weak self] bundleID, name in
            guard let self else { return }
            self.configStore.addIgnoredApp(bundleIdentifier: bundleID, displayName: name)
            self.accessibilityMonitor.refreshNow()
        }
        statusBarController.onOpenOnboarding = { [weak self] in
            self?.onboardingController.show()
        }
        statusBarController.onOpenPreferences = { [weak self] in
            self?.preferencesController.show()
        }
        statusBarController.onQuit = {
            NSApp.terminate(nil)
        }

        accessibilityMonitor.onDialogChanged = { [weak self] snapshot in
            self?.handleDialogChanged(snapshot)
        }

        accessibilityMonitor.onFinderActivated = { [weak self] _ in
            self?.handleFinderActivatedWhileDialogWasOpen()
        }

        hotkeyManager.onAction = { [weak self] action in
            self?.handleHotkey(action)
        }
        hotkeyManager.onRegistrationErrorChanged = { [weak self] errorMessage in
            guard let self else { return }
            self.preferencesController.updateHotkeyError(errorMessage)
            self.statusBarController.updateState(
                isPaused: self.isPaused,
                tinycastStatus: self.tinycastStore.snapshot().status,
                finderStatus: self.finderBridge.cachedAutomationStatus(),
                hotkeyErrorMessage: errorMessage
            )
        }

        panelController.onJumpRequested = { [weak self] item, dialog, forceEnclosingFolder in
            self?.performJump(to: item, in: dialog, forceEnclosingFolder: forceEnclosingFolder)
        }

        panelController.onFavoriteToggled = { [weak self] path in
            self?.configStore.toggleFavorite(path: path) ?? false
        }

        panelController.onIgnoreHostApp = { [weak self] bundleID, name in
            guard let self else { return }
            self.configStore.addIgnoredApp(bundleIdentifier: bundleID, displayName: name)
            self.accessibilityMonitor.refreshNow()
        }

        panelController.onOpenPreferences = { [weak self] in
            self?.preferencesController.show()
        }
    }

    private func preloadSourcesInBackground() {
        reloadTinycastInBackground()

        if configStore.config.enableZoxide {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.zoxideLoader.loadEntries()
            }
        }

        Task { [weak self] in
            guard let self else { return }
            let finderStatus = await self.finderBridge.refreshAutomationStatus(askUserIfNeeded: false)
            self.statusBarController.updateState(
                isPaused: self.isPaused,
                tinycastStatus: self.tinycastStore.snapshot().status,
                finderStatus: finderStatus
            )
            if finderStatus == .granted {
                let paths = await self.finderBridge.fetchOpenWindows()
                if !paths.isEmpty {
                    self.configStore.recordObservedFinderFolders(paths)
                }
            }
        }
    }

    private func handleMenuFinderAutomationAction() {
        let current = finderBridge.cachedAutomationStatus()
        switch current {
        case .granted:
            return
        case .finderNotRunning:
            FinderBridge.launchFinderIfNeeded()
        case .denied:
            FinderBridge.openAutomationSettings()
        case .notDetermined:
            Task { [weak self] in
                guard let self else { return }
                let updated = await self.finderBridge.refreshAutomationStatus(askUserIfNeeded: true)
                self.statusBarController.updateState(
                    isPaused: self.isPaused,
                    tinycastStatus: self.tinycastStore.snapshot().status,
                    finderStatus: updated
                )
                if updated == .denied {
                    FinderBridge.openAutomationSettings()
                }
            }
        }
    }

    private func reloadTinycastInBackground() {
        let store = tinycastStore
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = store.refreshIfNeeded(force: true)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.statusBarController.updateState(isPaused: self.isPaused, tinycastStatus: status)
                self.panelController.notifySourcesUpdated()
            }
        }
    }

    private func handleSettingsChanged() {
        let cfg = configStore.config
        hotkeyManager.updateSpecs(primary: cfg.primaryHotkey, search: cfg.searchHotkey)
        statusBarController.updateState(
            isPaused: isPaused,
            tinycastStatus: tinycastStore.snapshot().status,
            finderStatus: finderBridge.cachedAutomationStatus(),
            hotkeyErrorMessage: hotkeyManager.lastRegistrationFailureMessage
        )
        if let activeDialog {
            panelController.showOrUpdate(for: activeDialog)
        }
    }

    private func togglePaused() {
        isPaused.toggle()
        accessibilityMonitor.setPaused(isPaused)
        if isPaused {
            hotkeyManager.setDialogActive(false)
            panelController.hide()
            removeGlobalMouseMonitor()
        }
        statusBarController.updateState(isPaused: isPaused, tinycastStatus: tinycastStore.snapshot().status)
    }

    // MARK: - Dialog Lifecycle

    private func handleDialogChanged(_ snapshot: ActiveDialogSnapshot?) {
        let didChangeDialog: Bool
        switch (activeDialog, snapshot) {
        case (nil, nil):
            didChangeDialog = false
        case (let prev?, let next?):
            didChangeDialog = !prev.representsSameDialog(as: next)
        default:
            didChangeDialog = true
        }
        if didChangeDialog {
            dialogGeneration &+= 1
        }
        activeDialog = snapshot

        if let snapshot {
            hotkeyManager.setDialogActive(true)
            panelController.showOrUpdate(for: snapshot)
            if configStore.config.clickBackgroundFinderToJump {
                installGlobalMouseMonitor()
            } else {
                removeGlobalMouseMonitor()
            }
        } else {
            hotkeyManager.setDialogActive(false)
            panelController.hide()
            removeGlobalMouseMonitor()
            lastQuickSwitchPath = nil
        }
    }

    // MARK: - Smart ⌃G & ⌃⇧G Hotkey Handling

    private func handleHotkey(_ action: HotkeyManager.Action) {
        guard let dialog = activeDialog else { return }

        switch action {
        case .focusSearch:
            panelController.focusSearch(mode: .all)

        case .primaryQuickSwitch:
            let cfg = configStore.config
            if cfg.primaryHotkeyBehavior == .alwaysFocusSearch || panelController.isSearchInputActive {
                panelController.focusSearch(mode: .all)
                return
            }

            // Smart Switch mode (optional power-user shortcut):
            // First press jumps straight to the frontmost open Finder folder;
            // pressing again (or when no Finder window is open) focuses fuzzy search.
            Task { [weak self] in
                guard let self else { return }
                let finderWindows = await self.finderBridge.fetchOpenWindows(forceRefresh: true)
                if !finderWindows.isEmpty {
                    self.configStore.recordObservedFinderFolders(finderWindows)
                }
                guard let frontFinder = finderWindows.first else {
                    self.panelController.focusSearch(mode: .all)
                    return
                }

                let recentRepeat = Date().timeIntervalSince(self.lastQuickSwitchDate) < 3.0
                    && PathUtilities.canonicalPath(frontFinder) == self.lastQuickSwitchPath

                if recentRepeat {
                    self.panelController.focusSearch(mode: .all)
                } else {
                    self.lastQuickSwitchDate = Date()
                    self.lastQuickSwitchPath = PathUtilities.canonicalPath(frontFinder)
                    self.performJump(to: frontFinder, in: dialog)
                }
            }
        }
    }

    // MARK: - Click Background Finder Window to Jump

    private func installGlobalMouseMonitor() {
        guard globalMouseMonitor == nil else { return }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            // AppKit invokes global event monitors on the main thread; hit-test synchronously
            // before any async hop so we never lose the race with `didActivateApplicationNotification` (P2-3).
            let clickPoint = NSEvent.mouseLocation
            let hitFinder = FinderBridge.isPointInsideFinderWindow(clickPoint)
            MainActor.assumeIsolated {
                guard let self,
                      self.configStore.config.clickBackgroundFinderToJump,
                      let dialog = self.activeDialog,
                      dialog.hostBundleIdentifier != "com.apple.finder" else { return }

                if hitFinder {
                    self.pendingBackgroundFinderClick = (dialog: dialog, clickedAt: Date())
                } else {
                    self.pendingBackgroundFinderClick = nil
                }
            }
        }
    }

    private func removeGlobalMouseMonitor() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
    }

    private func handleFinderActivatedWhileDialogWasOpen() {
        guard configStore.config.clickBackgroundFinderToJump,
              let pending = pendingBackgroundFinderClick,
              Date().timeIntervalSince(pending.clickedAt) < 0.6 else {
            return
        }
        pendingBackgroundFinderClick = nil
        let targetDialog = pending.dialog

        Task { [weak self] in
            guard let self else { return }
            // Give Finder ~80ms to raise the clicked window to index 1.
            try? await Task.sleep(for: .milliseconds(80))
            let finderPaths = await self.finderBridge.fetchOpenWindows(forceRefresh: true)
            guard let chosenFolder = finderPaths.first else { return }

            // `PathInjector` activates `targetDialog.hostPID` cleanly once and waits for focus handoff.
            self.performJump(to: chosenFolder, in: targetDialog)
        }
    }

    // MARK: - Zero-Clipboard Path Jump Execution

    private func performJump(to folderPath: String, in dialog: ActiveDialogSnapshot) {
        let item = DirectoryItem(path: folderPath, isDirectory: true, source: .finder)
        performJump(to: item, in: dialog, forceEnclosingFolder: false)
    }

    private func performJump(
        to item: DirectoryItem,
        in dialog: ActiveDialogSnapshot,
        forceEnclosingFolder: Bool
    ) {
        guard !isJumpInProgress else {
            JumpBarLog.app.debug("Ignoring overlapping jump request while another jump is in flight")
            return
        }

        let target = DialogHeuristics.resolveJumpTarget(
            for: item,
            in: dialog.dialogKind,
            forceEnclosingFolder: forceEnclosingFolder
        )
        let startGeneration = dialogGeneration
        isJumpInProgress = true
        accessibilityMonitor.setJumpInProgress(true)

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isJumpInProgress = false
                self.accessibilityMonitor.setJumpInProgress(false)
            }

            let result = await self.pathInjector.inject(
                path: target.injectionPath,
                hostPID: dialog.hostPID,
                dialogElementPID: dialog.dialogElementPID,
                requireDirectory: !target.isFileSelection
            )

            let sameDialogActive = (self.dialogGeneration == startGeneration && self.activeDialog != nil)

            switch result {
            case .success:
                // Always record the enclosing folder in Jump History so Recent stays clean and folder-oriented.
                self.configStore.recordJump(
                    path: target.historyDirectoryPath,
                    appBundleIdentifier: dialog.hostBundleIdentifier
                )
                self.accessibilityMonitor.recordKnownDialogPath(
                    target.historyDirectoryPath,
                    for: dialog.hostPID
                )
                if sameDialogActive {
                    self.panelController.showStatusToast(target.toastMessage)
                }

            case .pathNotFound(let missingPath):
                // Self-healing cleanup: prune confirmed-dead paths from history (never Favorites)
                // and trigger an immediate background Tinycast reload.
                let pruned = self.configStore.prunePathFromHistory(missingPath)
                if pruned > 0 {
                    self.panelController.notifySourcesUpdated()
                }
                self.reloadTinycastInBackground()
                if sameDialogActive {
                    self.panelController.showStatusToast(
                        target.isFileSelection ? "File no longer exists" : "Folder no longer exists",
                        isWarning: true
                    )
                }

            case .accessibilityNotTrusted:
                if sameDialogActive {
                    self.panelController.showStatusToast("Enable Accessibility", isWarning: true)
                }
                self.onboardingController.show()

            case .goToSheetDidNotAppear:
                if sameDialogActive {
                    self.panelController.showStatusToast("Dialog did not respond to ⇧⌘G", isWarning: true)
                }

            case .failedToSetPath:
                if sameDialogActive {
                    self.panelController.showStatusToast("Could not type path into dialog", isWarning: true)
                }

            case .confirmTimedOut:
                if sameDialogActive {
                    self.panelController.showStatusToast("Dialog rejected path or timed out", isWarning: true)
                }

            case .cancelled:
                JumpBarLog.app.debug("Jump cancelled after host dialog lost focus")
            }
        }
    }
}
