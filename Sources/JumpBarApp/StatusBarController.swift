import AppKit
import ApplicationServices
import JumpBarCore

/// Menu bar `NSStatusItem` with crisp monochrome template artwork and quick status controls.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    var onTogglePaused: (() -> Void)?
    var onReloadTinycast: (() -> Void)?
    var onFinderAutomationAction: (() -> Void)?
    var onIgnoreApp: ((String, String) -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var onOpenPreferences: (() -> Void)?
    var onQuit: (() -> Void)?

    private let statusItem: NSStatusItem?
    private let statusButtonProvider: () -> NSButton?
    private let menu = NSMenu()
    private let tinycastStatusProvider: () -> TinycastIndexStatus
    private let finderStatusProvider: () -> FinderAutomationStatus
    private let refreshFinderStatus: @Sendable () async -> FinderAutomationStatus
    private let hotkeyErrorProvider: () -> String?

    private var isPaused: Bool = false
    private var renderedIconPausedState: Bool?
    private var tinycastStatus: TinycastIndexStatus
    private var finderStatus: FinderAutomationStatus
    private var hotkeyErrorMessage: String?
    private var lastNonSelfApp: (bundleID: String, name: String)?

    private let statusHeaderItem = NSMenuItem(title: "JumpBar — Active", action: nil, keyEquivalent: "")
    private let tinycastInfoItem = NSMenuItem(title: "Tinycast Index: Checking…", action: nil, keyEquivalent: "")
    private let finderAutomationItem = NSMenuItem(title: "Finder Automation: Checking…", action: #selector(handleFinderAutomationAction), keyEquivalent: "")
    private let hotkeyWarningItem = NSMenuItem(title: "", action: #selector(handleOpenPreferences), keyEquivalent: "")
    private let pauseResumeItem = NSMenuItem(title: "Pause JumpBar", action: #selector(handlePauseResume), keyEquivalent: "")
    private let reloadTinycastItem = NSMenuItem(title: "Reload Tinycast Index", action: #selector(handleReloadTinycast), keyEquivalent: "")
    private let ignoreAppItem = NSMenuItem(title: "Ignore Current App", action: #selector(handleIgnoreCurrentApp), keyEquivalent: "")
    private let permissionsItem = NSMenuItem(title: "Permissions & Setup…", action: #selector(handleOpenOnboarding), keyEquivalent: "")
    private let preferencesItem = NSMenuItem(title: "Preferences…", action: #selector(handleOpenPreferences), keyEquivalent: ",")
    private let quitItem = NSMenuItem(title: "Quit JumpBar", action: #selector(handleQuit), keyEquivalent: "q")

    convenience init(
        tinycastStatusProvider: @escaping () -> TinycastIndexStatus,
        finderStatusProvider: @escaping () -> FinderAutomationStatus,
        refreshFinderStatus: @escaping @Sendable () async -> FinderAutomationStatus,
        hotkeyErrorProvider: @escaping () -> String?
    ) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.init(
            statusItem: item,
            buttonProvider: { [weak item] in item?.button },
            tinycastStatusProvider: tinycastStatusProvider,
            finderStatusProvider: finderStatusProvider,
            refreshFinderStatus: refreshFinderStatus,
            hotkeyErrorProvider: hotkeyErrorProvider
        )
    }

    init(
        statusItem: NSStatusItem?,
        buttonProvider: @escaping () -> NSButton?,
        tinycastStatusProvider: @escaping () -> TinycastIndexStatus,
        finderStatusProvider: @escaping () -> FinderAutomationStatus,
        refreshFinderStatus: @escaping @Sendable () async -> FinderAutomationStatus,
        hotkeyErrorProvider: @escaping () -> String?
    ) {
        self.statusItem = statusItem
        self.statusButtonProvider = buttonProvider
        self.tinycastStatusProvider = tinycastStatusProvider
        self.finderStatusProvider = finderStatusProvider
        self.refreshFinderStatus = refreshFinderStatus
        self.hotkeyErrorProvider = hotkeyErrorProvider
        self.tinycastStatus = tinycastStatusProvider()
        self.finderStatus = finderStatusProvider()
        self.hotkeyErrorMessage = hotkeyErrorProvider()
        super.init()

        configureButtonIcon(paused: false)
        setupMenu()
        statusItem?.menu = menu
    }

    func updateState(
        isPaused: Bool,
        tinycastStatus: TinycastIndexStatus,
        finderStatus: FinderAutomationStatus? = nil,
        hotkeyErrorMessage: String? = nil
    ) {
        self.isPaused = isPaused
        self.tinycastStatus = tinycastStatus
        if let finderStatus {
            self.finderStatus = finderStatus
        }
        self.hotkeyErrorMessage = hotkeyErrorMessage ?? hotkeyErrorProvider()
        configureButtonIcon(paused: isPaused)
        refreshMenuItems()
    }

    func noteActiveExternalApp(bundleID: String, name: String) {
        guard !bundleID.isEmpty, bundleID != Bundle.main.bundleIdentifier else { return }
        lastNonSelfApp = (bundleID, name)
    }

    private func setupMenu() {
        menu.delegate = self

        statusHeaderItem.isEnabled = false
        tinycastInfoItem.isEnabled = false
        hotkeyWarningItem.isHidden = true

        for item in [
            finderAutomationItem,
            hotkeyWarningItem,
            pauseResumeItem,
            reloadTinycastItem,
            ignoreAppItem,
            permissionsItem,
            preferencesItem,
            quitItem
        ] {
            item.target = self
        }

        menu.addItem(statusHeaderItem)
        menu.addItem(tinycastInfoItem)
        menu.addItem(finderAutomationItem)
        menu.addItem(hotkeyWarningItem)
        menu.addItem(.separator())
        menu.addItem(pauseResumeItem)
        menu.addItem(reloadTinycastItem)
        menu.addItem(.separator())
        menu.addItem(ignoreAppItem)
        menu.addItem(permissionsItem)
        menu.addItem(preferencesItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Pull live cached statuses synchronously (non-blocking) and refresh Finder permission off MainActor.
        tinycastStatus = tinycastStatusProvider()
        finderStatus = finderStatusProvider()
        hotkeyErrorMessage = hotkeyErrorProvider()
        refreshMenuItems()

        let refresh = refreshFinderStatus
        Task { [weak self] in
            let freshFinder = await refresh()
            guard let self else { return }
            if self.finderStatus != freshFinder {
                self.finderStatus = freshFinder
                self.refreshMenuItems()
            }
        }
    }

    private func refreshMenuItems() {
        let trusted = AXIsProcessTrusted()
        if !trusted {
            statusHeaderItem.title = "JumpBar — Accessibility Required"
        } else if isPaused {
            statusHeaderItem.title = "JumpBar — Paused"
        } else {
            statusHeaderItem.title = "JumpBar — Active"
        }

        tinycastInfoItem.title = "Tinycast Index: \(tinycastStatus.summaryText)"

        switch finderStatus {
        case .granted:
            finderAutomationItem.title = "Finder Automation: \(finderStatus.label)"
            finderAutomationItem.isEnabled = false
        case .notDetermined:
            finderAutomationItem.title = "Finder Automation: \(finderStatus.label) — Grant…"
            finderAutomationItem.isEnabled = true
        case .denied:
            finderAutomationItem.title = "Finder Automation: \(finderStatus.label) — Open Settings…"
            finderAutomationItem.isEnabled = true
        case .finderNotRunning:
            finderAutomationItem.title = "Finder Automation: \(finderStatus.label) — Launch Finder"
            finderAutomationItem.isEnabled = true
        }

        if let hotkeyErr = hotkeyErrorMessage, !hotkeyErr.isEmpty {
            hotkeyWarningItem.title = hotkeyErr
            hotkeyWarningItem.isHidden = false
            hotkeyWarningItem.isEnabled = true
        } else {
            hotkeyWarningItem.isHidden = true
        }

        pauseResumeItem.title = isPaused ? "Resume JumpBar" : "Pause JumpBar"

        if let app = lastNonSelfApp {
            ignoreAppItem.title = "Ignore \(app.name)"
            ignoreAppItem.isHidden = false
            ignoreAppItem.isEnabled = true
        } else {
            ignoreAppItem.isHidden = true
        }
    }

    static func accessibilityLabel(paused: Bool) -> String {
        paused ? "JumpBar (Paused)" : "JumpBar"
    }

    private func configureButtonIcon(paused: Bool) {
        guard renderedIconPausedState != paused else { return }
        guard let button = statusButtonProvider() else { return }
        let label = Self.accessibilityLabel(paused: paused)
        let icon = Self.makeTemplateIcon(paused: paused)
        icon.accessibilityDescription = label
        button.image = icon
        // Never attach a tooltip to the menu bar NSStatusBarButton: on dual-display setups,
        // AppKit's NSToolTipManager can orphan AXHelpTag windows at Layer 103 for .accessory apps.
        button.toolTip = nil
        button.removeAllToolTips()
        button.setAccessibilityLabel(label)
        button.cell?.setAccessibilityLabel(label)
        renderedIconPausedState = paused
    }

    /// Draws a crisp monochrome Apple-style menu bar template icon: rounded folder + jump arrow.
    private static func makeTemplateIcon(paused: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let strokeColor: NSColor = paused ? NSColor.black.withAlphaComponent(0.45) : NSColor.black
            strokeColor.setStroke()
            strokeColor.setFill()

            // Minimal crisp folder outline
            let folderPath = NSBezierPath()
            folderPath.lineWidth = 1.45
            folderPath.lineJoinStyle = .round
            folderPath.lineCapStyle = .round

            folderPath.move(to: NSPoint(x: 2.2, y: 12.2))
            folderPath.line(to: NSPoint(x: 2.2, y: 13.4))
            folderPath.curve(to: NSPoint(x: 3.4, y: 14.5), controlPoint1: NSPoint(x: 2.2, y: 14.1), controlPoint2: NSPoint(x: 2.7, y: 14.5))
            folderPath.line(to: NSPoint(x: 6.7, y: 14.5))
            folderPath.line(to: NSPoint(x: 8.2, y: 12.9))
            folderPath.line(to: NSPoint(x: 14.6, y: 12.9))
            folderPath.curve(to: NSPoint(x: 15.8, y: 11.7), controlPoint1: NSPoint(x: 15.3, y: 12.9), controlPoint2: NSPoint(x: 15.8, y: 12.4))
            folderPath.line(to: NSPoint(x: 15.8, y: 4.5))
            folderPath.curve(to: NSPoint(x: 14.6, y: 3.3), controlPoint1: NSPoint(x: 15.8, y: 3.8), controlPoint2: NSPoint(x: 15.3, y: 3.3))
            folderPath.line(to: NSPoint(x: 3.4, y: 3.3))
            folderPath.curve(to: NSPoint(x: 2.2, y: 4.5), controlPoint1: NSPoint(x: 2.7, y: 3.3), controlPoint2: NSPoint(x: 2.2, y: 3.8))
            folderPath.close()
            folderPath.stroke()

            // Clean directional jump arrow inside folder
            let arrow = NSBezierPath()
            arrow.lineWidth = 1.5
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.move(to: NSPoint(x: 6.0, y: 6.3))
            arrow.curve(to: NSPoint(x: 9.0, y: 8.8), controlPoint1: NSPoint(x: 6.0, y: 8.1), controlPoint2: NSPoint(x: 7.2, y: 8.8))
            arrow.line(to: NSPoint(x: 12.2, y: 8.8))
            arrow.stroke()

            let head = NSBezierPath()
            head.lineWidth = 1.5
            head.lineCapStyle = .round
            head.lineJoinStyle = .round
            head.move(to: NSPoint(x: 10.2, y: 10.6))
            head.line(to: NSPoint(x: 12.4, y: 8.8))
            head.line(to: NSPoint(x: 10.2, y: 7.0))
            head.stroke()

            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Menu Actions

    @objc private func handlePauseResume() { onTogglePaused?() }
    @objc private func handleReloadTinycast() { onReloadTinycast?() }
    @objc private func handleFinderAutomationAction() { onFinderAutomationAction?() }
    @objc private func handleIgnoreCurrentApp() {
        guard let app = lastNonSelfApp else { return }
        onIgnoreApp?(app.bundleID, app.name)
    }
    @objc private func handleOpenOnboarding() { onOpenOnboarding?() }
    @objc private func handleOpenPreferences() { onOpenPreferences?() }
    @objc private func handleQuit() { onQuit?() }
}
