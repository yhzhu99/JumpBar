import AppKit
import ApplicationServices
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

    private lazy var statusBarController = StatusBarController { [weak self] in
        self?.tinycastStore.snapshot().status ?? .notFound(expectedPath: JumpBarConfig.defaultTinycastIndexPath)
    }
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
        zoxideLoader: zoxideLoader
    ) { [weak self] in
        self?.handleSettingsChanged()
    }

    private var isPaused = false
    private var activeDialog: ActiveDialogSnapshot?
    private var lastQuickSwitchDate: Date = .distantPast
    private var lastQuickSwitchPath: String?

    /// Tracks a mouse click that landed inside a background Finder window while a file dialog was open.
    private var globalMouseMonitor: Any?
    private var pendingBackgroundFinderClick: (dialog: ActiveDialogSnapshot, clickedAt: Date)?
    private var workspaceObserverToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        wireCallbacks()
        preloadSourcesInBackground()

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
        removeGlobalMouseMonitor()
        if let token = workspaceObserverToken {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        hotkeyManager.shutdown()
        accessibilityMonitor.stop()
        panelController.shutdown()
        configStore.flushPendingWrites()
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        statusBarController.onTogglePaused = { [weak self] in
            self?.togglePaused()
        }
        statusBarController.onReloadTinycast = { [weak self] in
            self?.reloadTinycastInBackground()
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

        panelController.onJumpRequested = { [weak self] path, dialog in
            self?.performJump(to: path, in: dialog)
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

        if FinderBridge.checkAutomationPermission(askUserIfNeeded: false) == .granted {
            Task { [weak self] in
                guard let self else { return }
                let paths = await self.finderBridge.fetchOpenWindows()
                if !paths.isEmpty {
                    self.configStore.recordObservedFinderFolders(paths)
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
        statusBarController.updateState(isPaused: isPaused, tinycastStatus: tinycastStore.snapshot().status)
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

            // Bring back the dialog's host app and jump straight into the clicked Finder folder!
            NSRunningApplication(processIdentifier: targetDialog.hostPID)?.activate(options: [.activateAllWindows])
            try? await Task.sleep(for: .milliseconds(70))
            self.performJump(to: chosenFolder, in: targetDialog)
        }
    }

    // MARK: - Zero-Clipboard Path Jump Execution

    private func performJump(to path: String, in dialog: ActiveDialogSnapshot) {
        let folderName = PathUtilities.folderName(for: path)

        Task { [weak self] in
            guard let self else { return }
            let result = await self.pathInjector.inject(path: path, hostPID: dialog.hostPID)
            switch result {
            case .success(let resolvedPath):
                self.configStore.recordJump(path: resolvedPath, appBundleIdentifier: dialog.hostBundleIdentifier)
                self.accessibilityMonitor.recordKnownDialogPath(resolvedPath, for: dialog.hostPID)
                self.panelController.showStatusToast("Jumped to \(folderName)")

            case .directoryUnavailable:
                self.panelController.showStatusToast("Folder unavailable", isWarning: true)

            case .accessibilityNotTrusted:
                self.panelController.showStatusToast("Enable Accessibility", isWarning: true)
                self.onboardingController.show()

            case .goToSheetDidNotAppear:
                self.panelController.showStatusToast("Dialog did not respond to ⇧⌘G", isWarning: true)

            case .failedToSetPath, .confirmTimedOut:
                self.panelController.showStatusToast("Could not switch folder", isWarning: true)
            }
        }
    }
}
