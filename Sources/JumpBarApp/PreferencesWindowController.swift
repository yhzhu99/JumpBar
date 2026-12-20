import AppKit
import JumpBarCore
import ServiceManagement
import SwiftUI

/// Observable Preferences state synced cleanly to `ConfigStore`, `TinycastIndexStore`, `ZoxideLoader`, and `SMAppService`.
@MainActor
final class PreferencesModel: ObservableObject {
    @Published var launchAtLogin: Bool = false
    @Published var dockPosition: DockPosition
    @Published var primaryHotkey: HotkeySpec
    @Published var searchHotkey: HotkeySpec
    @Published var primaryHotkeyBehavior: PrimaryHotkeyBehavior
    @Published var clickBackgroundFinderToJump: Bool
    @Published var showQuickFinderChips: Bool
    @Published var enableTinycastIndex: Bool
    @Published var tinycastIndexPath: String
    @Published var tinycastStatus: TinycastIndexStatus
    @Published var enableZoxide: Bool
    @Published var zoxideBinaryPath: String?
    @Published var zoxideCount: Int = 0
    @Published var finderStatus: FinderAutomationStatus = .notDetermined
    @Published var hotkeyRegistrationError: String?
    @Published var favorites: [FavoriteFolder]
    @Published var ignoredApps: [IgnoredAppEntry]

    private let configStore: ConfigStore
    private let tinycastStore: TinycastIndexStore
    private let zoxideLoader: ZoxideLoader
    private let finderBridge: FinderBridge
    private let hotkeyErrorProvider: () -> String?
    private let onSettingsChanged: () -> Void

    init(
        configStore: ConfigStore,
        tinycastStore: TinycastIndexStore,
        zoxideLoader: ZoxideLoader,
        finderBridge: FinderBridge,
        hotkeyErrorProvider: @escaping () -> String?,
        onSettingsChanged: @escaping () -> Void
    ) {
        self.configStore = configStore
        self.tinycastStore = tinycastStore
        self.zoxideLoader = zoxideLoader
        self.finderBridge = finderBridge
        self.hotkeyErrorProvider = hotkeyErrorProvider
        self.onSettingsChanged = onSettingsChanged

        let cfg = configStore.config
        self.dockPosition = cfg.dockPosition
        self.primaryHotkey = cfg.primaryHotkey
        self.searchHotkey = cfg.searchHotkey
        self.primaryHotkeyBehavior = cfg.primaryHotkeyBehavior
        self.clickBackgroundFinderToJump = cfg.clickBackgroundFinderToJump
        self.showQuickFinderChips = cfg.showQuickFinderChips
        self.enableTinycastIndex = cfg.enableTinycastIndex
        self.tinycastIndexPath = cfg.resolvedTinycastIndexPath
        self.tinycastStatus = tinycastStore.snapshot().status
        self.enableZoxide = cfg.enableZoxide
        self.zoxideBinaryPath = zoxideLoader.locateBinary()
        self.zoxideCount = zoxideLoader.cachedSnapshot().count
        self.finderStatus = finderBridge.cachedAutomationStatus()
        self.hotkeyRegistrationError = hotkeyErrorProvider()
        self.favorites = cfg.favorites
        self.ignoredApps = cfg.ignoredApps
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func reloadFromStores() {
        let cfg = configStore.config
        dockPosition = cfg.dockPosition
        primaryHotkey = cfg.primaryHotkey
        searchHotkey = cfg.searchHotkey
        primaryHotkeyBehavior = cfg.primaryHotkeyBehavior
        clickBackgroundFinderToJump = cfg.clickBackgroundFinderToJump
        showQuickFinderChips = cfg.showQuickFinderChips
        enableTinycastIndex = cfg.enableTinycastIndex
        tinycastIndexPath = cfg.resolvedTinycastIndexPath
        enableZoxide = cfg.enableZoxide
        favorites = cfg.favorites
        ignoredApps = cfg.ignoredApps
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        tinycastStatus = tinycastStore.snapshot().status
        hotkeyRegistrationError = hotkeyErrorProvider()
        refreshTinycastAsync(force: false)
        // Force re-check zoxide binary so post-launch installations are discovered immediately.
        zoxideBinaryPath = zoxideLoader.locateBinary(forceRefresh: true)
        zoxideCount = zoxideLoader.cachedSnapshot().count
        if enableZoxide {
            Task { [weak self] in
                guard let self else { return }
                let entries = await self.zoxideLoader.loadEntries()
                self.zoxideCount = entries.count
            }
        }
        finderStatus = finderBridge.cachedAutomationStatus()
        Task { [weak self] in
            guard let self else { return }
            let status = await self.finderBridge.refreshAutomationStatus(askUserIfNeeded: false)
            self.finderStatus = status
        }
    }

    func handleFinderAutomationAction() {
        switch finderStatus {
        case .granted:
            return
        case .finderNotRunning:
            FinderBridge.launchFinderIfNeeded()
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self else { return }
                self.finderStatus = await self.finderBridge.refreshAutomationStatus(askUserIfNeeded: false)
                self.onSettingsChanged()
            }
        case .denied:
            FinderBridge.openAutomationSettings()
        case .notDetermined:
            Task { [weak self] in
                guard let self else { return }
                let status = await self.finderBridge.refreshAutomationStatus(askUserIfNeeded: true)
                self.finderStatus = status
                if status == .denied {
                    FinderBridge.openAutomationSettings()
                }
                self.onSettingsChanged()
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    /// Persists General, Shortcuts, and zoxide settings without triggering Tinycast I/O (P1-2).
    func persistGeneralAndShortcuts() {
        configStore.update { cfg in
            cfg.dockPosition = dockPosition
            cfg.primaryHotkey = primaryHotkey
            cfg.searchHotkey = searchHotkey
            cfg.primaryHotkeyBehavior = primaryHotkeyBehavior
            cfg.clickBackgroundFinderToJump = clickBackgroundFinderToJump
            cfg.showQuickFinderChips = showQuickFinderChips
            cfg.enableZoxide = enableZoxide
        }
        onSettingsChanged()
    }

    /// Persists Tinycast settings and reloads `index.bin` asynchronously off `@MainActor` (P1-2).
    func persistTinycastSettings() {
        configStore.update { cfg in
            cfg.enableTinycastIndex = enableTinycastIndex
            cfg.tinycastIndexPath = (tinycastIndexPath == JumpBarConfig.defaultTinycastIndexPath) ? nil : tinycastIndexPath
        }
        tinycastStore.configure(enabled: enableTinycastIndex, indexPath: tinycastIndexPath)
        tinycastStatus = tinycastStore.snapshot().status
        refreshTinycastAsync(force: true)
    }

    func reloadTinycastNow() {
        tinycastStore.configure(enabled: enableTinycastIndex, indexPath: tinycastIndexPath)
        refreshTinycastAsync(force: true)
    }

    private func refreshTinycastAsync(force: Bool) {
        let store = tinycastStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = store.refreshIfNeeded(force: force)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.tinycastStatus = status
                self.onSettingsChanged()
            }
        }
    }

    func chooseTinycastIndexFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose Tinycast index.bin"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: tinycastIndexPath).deletingLastPathComponent()
        if panel.runModal() == .OK, let url = panel.url {
            tinycastIndexPath = url.path
            persistTinycastSettings()
        }
    }

    func resetTinycastIndexPath() {
        tinycastIndexPath = JumpBarConfig.defaultTinycastIndexPath
        persistTinycastSettings()
    }

    func addFavoriteViaPicker() {
        let panel = NSOpenPanel()
        panel.title = "Add Favorite Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls {
                if !configStore.isFavorite(path: url.path) {
                    _ = configStore.toggleFavorite(path: url.path)
                }
            }
            favorites = configStore.config.favorites
            onSettingsChanged()
        }
    }

    func removeFavorite(_ fav: FavoriteFolder) {
        _ = configStore.toggleFavorite(path: fav.path)
        favorites = configStore.config.favorites
        onSettingsChanged()
    }

    func moveFavoriteUp(at index: Int) {
        guard index > 0 else { return }
        configStore.moveFavorites(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
        favorites = configStore.config.favorites
        onSettingsChanged()
    }

    func moveFavoriteDown(at index: Int) {
        guard index + 1 < favorites.count else { return }
        configStore.moveFavorites(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
        favorites = configStore.config.favorites
        onSettingsChanged()
    }

    func addIgnoredAppViaPicker() {
        let panel = NSOpenPanel()
        panel.title = "Choose Application to Ignore"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url),
           let bundleID = bundle.bundleIdentifier {
            let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? url.deletingPathExtension().lastPathComponent
            configStore.addIgnoredApp(bundleIdentifier: bundleID, displayName: name)
            ignoredApps = configStore.config.ignoredApps
            onSettingsChanged()
        }
    }

    func removeIgnoredApp(_ entry: IgnoredAppEntry) {
        configStore.removeIgnoredApp(bundleIdentifier: entry.bundleIdentifier)
        ignoredApps = configStore.config.ignoredApps
        onSettingsChanged()
    }

    func resetShortcuts() {
        primaryHotkey = .defaultPrimary
        searchHotkey = .defaultSearch
        persistGeneralAndShortcuts()
    }
}

// MARK: - Preferences Root View

private struct PreferencesRootView: View {
    @ObservedObject var model: PreferencesModel
    let primaryRecorder: HotkeyRecorderState
    let searchRecorder: HotkeyRecorderState

    var body: some View {
        TabView {
            GeneralTab(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }

            SourcesTab(model: model)
                .tabItem { Label("Sources", systemImage: "folder.badge.gearshape") }

            ShortcutsTab(model: model, primaryRecorder: primaryRecorder, searchRecorder: searchRecorder)
                .tabItem { Label("Shortcuts", systemImage: "command") }

            IgnoredAppsTab(model: model)
                .tabItem { Label("Ignored Apps", systemImage: "app.badge.checkmark") }
        }
        .padding(16)
        .frame(width: 560, height: 430)
    }
}

private struct GeneralTab: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        Form {
            Section("Startup & Docking") {
                Toggle("Launch JumpBar at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))

                Picker("Bar position", selection: $model.dockPosition) {
                    ForEach(DockPosition.allCases, id: \.self) { pos in
                        Text(pos.title).tag(pos)
                    }
                }
                .onChange(of: model.dockPosition) { _, _ in model.persistGeneralAndShortcuts() }

                Toggle("Show open Finder window chips in compact bar", isOn: $model.showQuickFinderChips)
                    .onChange(of: model.showQuickFinderChips) { _, _ in model.persistGeneralAndShortcuts() }
            }

            Section("Quick Switch Behavior") {
                Picker("Primary shortcut (\(model.primaryHotkey.displayString))", selection: $model.primaryHotkeyBehavior) {
                    ForEach(PrimaryHotkeyBehavior.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .onChange(of: model.primaryHotkeyBehavior) { _, _ in model.persistGeneralAndShortcuts() }

                Toggle("Click a background Finder window to jump the active dialog there", isOn: $model.clickBackgroundFinderToJump)
                    .onChange(of: model.clickBackgroundFinderToJump) { _, _ in model.persistGeneralAndShortcuts() }
            }
        }
        .formStyle(.grouped)
    }
}

private struct SourcesTab: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Tinycast Companion Index Card
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Tinycast File & Folder Index", systemImage: "externaldrive.badge.checkmark")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            StatusPill(
                                text: model.tinycastStatus.summaryText,
                                color: model.tinycastStatus.isConnected ? .green : .orange
                            )
                        }

                        Text("JumpBar is built as a Tinycast companion and reads Tinycast's local FileIndex/index.bin directly (read-only, files & folders) with zero duplicate background indexing.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)

                        Toggle("Enable Tinycast file & folder search", isOn: $model.enableTinycastIndex)
                            .onChange(of: model.enableTinycastIndex) { _, _ in model.persistTinycastSettings() }

                        HStack(spacing: 8) {
                            Text(PathUtilities.abbreviateHome(model.tinycastIndexPath))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if model.tinycastIndexPath != JumpBarConfig.defaultTinycastIndexPath {
                                Button("Reset") { model.resetTinycastIndexPath() }
                                    .controlSize(.small)
                            }
                            Button("Choose…") { model.chooseTinycastIndexFile() }
                                .controlSize(.small)
                            Button("Reload") { model.reloadTinycastNow() }
                                .controlSize(.small)
                        }

                        if !model.tinycastStatus.isConnected && model.enableTinycastIndex {
                            HStack(spacing: 6) {
                                Image(systemName: "info.circle")
                                    .foregroundStyle(.secondary)
                                Text("Install Tinycast to enable instant full-disk file and folder search, or use Finder windows, Favorites, History, zoxide, and direct ~/ or / paths.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("tinycast.dev") {
                                    if let url = URL(string: "https://tinycast.dev") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                            }
                        }
                    }
                    .padding(6)
                }

                // Finder Automation Card
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Finder Windows", systemImage: "macwindow")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            StatusPill(
                                text: model.finderStatus.label,
                                color: finderPillColor
                            )
                        }

                        HStack(spacing: 8) {
                            Text("Reads open Finder windows for 1-click quick chips and background Finder clicks.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let actionLabel = finderActionTitle {
                                Button(actionLabel) {
                                    model.handleFinderAutomationAction()
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(6)
                }

                // zoxide Card
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("zoxide Frecency", systemImage: "bolt.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            if let bin = model.zoxideBinaryPath {
                                StatusPill(text: "\(model.zoxideCount) dirs (\(URL(fileURLWithPath: bin).lastPathComponent))", color: .accentColor)
                            } else {
                                StatusPill(text: "Not installed", color: .secondary)
                            }
                        }

                        Toggle("Include zoxide frecency folders", isOn: $model.enableZoxide)
                            .onChange(of: model.enableZoxide) { _, _ in model.persistGeneralAndShortcuts() }
                    }
                    .padding(6)
                }

                // Favorites Card
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Pinned Favorites (\(model.favorites.count))", systemImage: "star.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Button("Add Folder…") { model.addFavoriteViaPicker() }
                                .controlSize(.small)
                        }

                        if model.favorites.isEmpty {
                            Text("No pinned favorites yet. Press ⌘D inside JumpBar or click Add Folder.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            ForEach(Array(model.favorites.enumerated()), id: \.element.id) { index, fav in
                                HStack(spacing: 8) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(fav.name)
                                            .font(.system(size: 12, weight: .medium))
                                        Text(PathUtilities.abbreviateHome(fav.path))
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    Button { model.moveFavoriteUp(at: index) } label: {
                                        Image(systemName: "chevron.up")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(index == 0)

                                    Button { model.moveFavoriteDown(at: index) } label: {
                                        Image(systemName: "chevron.down")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(index == model.favorites.count - 1)

                                    Button { model.removeFavorite(fav) } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var finderPillColor: Color {
        switch model.finderStatus {
        case .granted: return .green
        case .notDetermined, .denied: return .orange
        case .finderNotRunning: return .secondary
        }
    }

    private var finderActionTitle: String? {
        switch model.finderStatus {
        case .granted: return nil
        case .notDetermined: return "Grant Access"
        case .denied: return "Open Settings"
        case .finderNotRunning: return "Launch Finder"
        }
    }
}

private struct ShortcutsTab: View {
    @ObservedObject var model: PreferencesModel
    let primaryRecorder: HotkeyRecorderState
    let searchRecorder: HotkeyRecorderState

    var body: some View {
        Form {
            Section("Dialog Shortcuts") {
                HStack {
                    Text("Primary Quick Switch")
                    Spacer()
                    HotkeyRecorderView(spec: $model.primaryHotkey, onChanged: {
                        model.persistGeneralAndShortcuts()
                    }, recorder: primaryRecorder)
                }

                HStack {
                    Text("Focus JumpBar Search")
                    Spacer()
                    HotkeyRecorderView(spec: $model.searchHotkey, onChanged: {
                        model.persistGeneralAndShortcuts()
                    }, recorder: searchRecorder)
                }

                Text("Shortcuts are active only while a macOS Open or Save dialog is open, so they never conflict with Terminal, editors, or browsers.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                if let hotkeyErr = model.hotkeyRegistrationError, !hotkeyErr.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(hotkeyErr)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Reset to Defaults") {
                        model.resetShortcuts()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct IgnoredAppsTab: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("JumpBar will stay hidden for Open and Save dialogs in these applications.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Add Application…") {
                    model.addIgnoredAppViaPicker()
                }
                .controlSize(.small)
            }

            List {
                if model.ignoredApps.isEmpty {
                    Text("No ignored applications.")
                        .foregroundStyle(.tertiary)
                        .font(.system(size: 12))
                } else {
                    ForEach(model.ignoredApps) { app in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                Text(app.bundleIdentifier)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("Remove") {
                                model.removeIgnoredApp(app)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(.vertical, 6)
    }
}

private struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(color.opacity(0.13), in: Capsule())
    }
}

/// Interactive AppKit-backed key shortcut recorder button (avoids SwiftUI `@State` macro for pure CLT builds).
@MainActor
private final class HotkeyRecorderState: ObservableObject {
    @Published var isRecording = false
    var onWillStartRecording: (() -> Void)?
    private var monitor: Any?

    func toggle(onCapture: @escaping (HotkeySpec) -> Void) {
        if isRecording {
            stop()
        } else {
            onWillStartRecording?()
            start(onCapture: onCapture)
        }
    }

    private func start(onCapture: @escaping (HotkeySpec) -> Void) {
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape cancels recording
                self?.stop()
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var mask: UInt32 = 0
            if flags.contains(.command) { mask |= HotkeySpec.cmdMask }
            if flags.contains(.option) { mask |= HotkeySpec.optionMask }
            if flags.contains(.control) { mask |= HotkeySpec.controlMask }
            if flags.contains(.shift) { mask |= HotkeySpec.shiftMask }

            guard mask != 0 else { return nil }
            let captured = HotkeySpec(keyCode: UInt32(event.keyCode), modifiers: mask)
            self?.stop()
            onCapture(captured)
            return nil
        }
    }

    func stop() {
        isRecording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

private struct HotkeyRecorderView: View {
    @Binding var spec: HotkeySpec
    let onChanged: () -> Void
    @ObservedObject var recorder: HotkeyRecorderState

    var body: some View {
        Button(recorder.isRecording ? "Press shortcut…" : spec.displayString) {
            recorder.toggle { captured in
                spec = captured
                onChanged()
            }
        }
        .font(.system(size: 12, weight: .medium, design: .monospaced))
        .frame(minWidth: 110)
        .onDisappear { recorder.stop() }
    }
}

/// Manages the single tabbed Preferences window.
@MainActor
final class PreferencesWindowController {
    private let model: PreferencesModel
    private let primaryRecorder = HotkeyRecorderState()
    private let searchRecorder = HotkeyRecorderState()
    private var window: NSWindow?

    init(
        configStore: ConfigStore,
        tinycastStore: TinycastIndexStore,
        zoxideLoader: ZoxideLoader,
        finderBridge: FinderBridge,
        hotkeyErrorProvider: @escaping () -> String?,
        onSettingsChanged: @escaping () -> Void
    ) {
        self.model = PreferencesModel(
            configStore: configStore,
            tinycastStore: tinycastStore,
            zoxideLoader: zoxideLoader,
            finderBridge: finderBridge,
            hotkeyErrorProvider: hotkeyErrorProvider,
            onSettingsChanged: onSettingsChanged
        )
        // Ensure dual shortcut recorders are strictly mutually exclusive (P2-2).
        primaryRecorder.onWillStartRecording = { [weak searchRecorder] in
            searchRecorder?.stop()
        }
        searchRecorder.onWillStartRecording = { [weak primaryRecorder] in
            primaryRecorder?.stop()
        }
    }

    func updateHotkeyError(_ message: String?) {
        model.hotkeyRegistrationError = message
    }

    func show() {
        model.reloadFromStores()
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(
            rootView: PreferencesRootView(
                model: model,
                primaryRecorder: primaryRecorder,
                searchRecorder: searchRecorder
            )
        )
        let win = NSWindow(contentViewController: hosting)
        win.title = "JumpBar Preferences"
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false
        win.center()
        self.window = win

        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
