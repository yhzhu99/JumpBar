import AppKit
import JumpBarCore

extension NSView {
    /// Updates `toolTip` only when the string actually changes, preventing redundant
    /// `NSToolTipManager` tracking-rect churn while ensuring `nil` clears active tooltips.
    func setToolTipIfChanged(_ newValue: String?) {
        guard toolTip != newValue else { return }
        toolTip = newValue
        if newValue == nil {
            removeAllToolTips()
        }
    }
}

/// Delegate protocol connecting `CompactBarView` interactions to `CompanionPanelController`.
@MainActor
protocol CompactBarViewDelegate: AnyObject {
    func compactBarDidChangeQuery(_ query: String)
    func compactBarDidFocusSearch()
    func compactBarDidRequestMoveSelection(delta: Int)
    func compactBarDidRequestConfirm()
    func compactBarDidRequestJumpToEnclosingFolder()
    func compactBarDidRequestTabComplete()
    func compactBarDidRequestEscape()
    func compactBarDidRequestQuickJump(slotIndex: Int)
    func compactBarDidRequestTogglePinSelected()
    func compactBarDidClickFinderChip(path: String)
    func compactBarDidToggleHistoryFilter()
    func compactBarDidToggleFavoritesFilter()
    func compactBarDidRequestActionsMenu(from anchorView: NSView)
}

/// Custom frameless search text field that captures navigation shortcuts directly
/// without stealing focus when the panel first docks beneath a dialog.
@MainActor
final class JumpSearchField: NSTextField {
    var onCommandKey: ((NSEvent) -> Bool)?
    var onFocusGained: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if let win = window, !win.isKeyWindow {
            win.makeKey()
        }
        super.mouseDown(with: event)
        if window?.isKeyWindow == true {
            onFocusGained?()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok && window?.isKeyWindow == true {
            onFocusGained?()
        }
        return ok
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let handler = onCommandKey, handler(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Clean 1-click pill button representing an active Finder window right inside the compact bar.
@MainActor
private final class FinderChipButton: NSControl {
    let path: String
    private let toolTipText: String
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(path: String, title: String, maxWidth: CGFloat) {
        self.path = path
        self.toolTipText = "Jump to Finder folder: \(PathUtilities.abbreviateHome(path))"
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        setAccessibilityLabel(toolTipText)
        setToolTipIfChanged(toolTipText)

        iconView.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Finder folder")
        iconView.symbolConfiguration = .init(pointSize: 10.5, weight: .medium)
        iconView.contentTintColor = .controlAccentColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = title
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7.5),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4.5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    func setToolTipEnabled(_ enabled: Bool) {
        setToolTipIfChanged(enabled ? toolTipText : nil)
    }

    func resetHoverState() {
        guard isHovered else { return }
        isHovered = false
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            sendAction(action, to: target)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fill: NSColor
        let border: NSColor
        if isHovered {
            fill = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.24 : 0.14)
            border = NSColor.controlAccentColor.withAlphaComponent(0.40)
        } else {
            fill = isDark ? NSColor.white.withAlphaComponent(0.075) : NSColor.black.withAlphaComponent(0.042)
            border = isDark ? NSColor.white.withAlphaComponent(0.13) : NSColor.black.withAlphaComponent(0.10)
        }
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = border.cgColor
    }
}

/// Self-explanatory icon button with locked 26×26pt square geometry and calm hover highlight.
@MainActor
private final class BarIconButton: NSControl {
    private let tooltipText: String
    private var currentSymbolName: String
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    var isActiveState: Bool = false {
        didSet { updateAppearance() }
    }

    var activeTint: NSColor = .controlAccentColor {
        didSet { updateAppearance() }
    }

    init(symbolName: String, tooltip: String) {
        self.tooltipText = tooltip
        self.currentSymbolName = symbolName
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        setAccessibilityLabel(tooltip)
        setToolTipIfChanged(tooltip)

        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        iconView.symbolConfiguration = .init(pointSize: 12.5, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    func setSymbol(_ name: String) {
        guard currentSymbolName != name else { return }
        currentSymbolName = name
        iconView.image = NSImage(systemSymbolName: name, accessibilityDescription: tooltipText)
    }

    func setToolTipEnabled(_ enabled: Bool) {
        setToolTipIfChanged(enabled ? tooltipText : nil)
    }

    func resetHoverState() {
        guard isHovered else { return }
        isHovered = false
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            sendAction(action, to: target)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        if isActiveState {
            layer?.backgroundColor = activeTint.withAlphaComponent(0.16).cgColor
            iconView.contentTintColor = activeTint
        } else if isHovered {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            iconView.contentTintColor = .labelColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = .secondaryLabelColor
        }
    }
}

/// Docked 42pt single-row Listary-style companion bar with zero shortcut clutter:
/// clean "Search files & folders…" input on the left, 1-click Finder pills + History + Favorites + Actions on the right.
@MainActor
final class CompactBarView: NSVisualEffectView, NSTextFieldDelegate {
    weak var delegate: CompactBarViewDelegate?

    let searchField = JumpSearchField()

    private let brandBadge = NSView()
    private let brandIcon = NSImageView()
    private let clearButton = BarIconButton(symbolName: "xmark.circle.fill", tooltip: "Clear search")
    private let finderChipsStack = NSStackView()
    private let statusPill = NSView()
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let divider = NSView()
    private let historyButton = BarIconButton(symbolName: "clock.arrow.circlepath", tooltip: "Recent & Frequent folders")
    private let favoritesButton = BarIconButton(symbolName: "star", tooltip: "Favorite folders")
    private let actionsButton = BarIconButton(symbolName: "ellipsis", tooltip: "More actions")

    private var finderPaths: [String] = []
    private var showFinderChips: Bool = true
    private var isSearchFocused: Bool = false
    private var isExpanded: Bool = false
    private var filterMode: BarFilterMode = .all
    private var lastChipLayoutWidth: CGFloat = 0
    private var statusDismissWork: DispatchWorkItem?
    private var toolTipsEnabled: Bool = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    private func setupUI() {
        material = .popover
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5

        // Left subtle search/folder icon badge
        brandBadge.wantsLayer = true
        brandBadge.layer?.cornerRadius = 7
        brandBadge.layer?.cornerCurve = .continuous
        brandBadge.translatesAutoresizingMaskIntoConstraints = false

        brandIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search files and folders")
        brandIcon.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        brandBadge.addSubview(brandIcon)

        // Clean, inviting frameless search field (guaranteed >=180pt width)
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 13.5, weight: .regular)
        searchField.textColor = .labelColor
        searchField.placeholderAttributedString = NSAttributedString(
            string: "Search files & folders…",
            attributes: [
                .foregroundColor: NSColor.tertiaryLabelColor,
                .font: NSFont.systemFont(ofSize: 13.5, weight: .regular)
            ]
        )
        searchField.lineBreakMode = .byTruncatingHead
        searchField.usesSingleLineMode = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        searchField.onFocusGained = { [weak self] in
            self?.setSearchFocused(true)
            self?.delegate?.compactBarDidFocusSearch()
        }
        searchField.onCommandKey = { [weak self] event in
            self?.handleCommandEvent(event) ?? false
        }

        clearButton.target = self
        clearButton.action = #selector(handleClearClicked)
        clearButton.isHidden = true
        clearButton.setToolTipEnabled(false)
        clearButton.translatesAutoresizingMaskIntoConstraints = false

        finderChipsStack.orientation = .horizontal
        finderChipsStack.alignment = .centerY
        finderChipsStack.spacing = 5
        finderChipsStack.translatesAutoresizingMaskIntoConstraints = false
        finderChipsStack.setContentHuggingPriority(.required, for: .horizontal)

        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 7
        statusPill.layer?.cornerCurve = .continuous
        statusPill.isHidden = true
        statusPill.translatesAutoresizingMaskIntoConstraints = false

        statusIcon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        // Strictly higher than `preferredSearchMinWidth` (750) so warning pills stay readable on narrow 460–570pt dialogs.
        statusLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(800), for: .horizontal)
        statusPill.addSubview(statusIcon)
        statusPill.addSubview(statusLabel)

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false

        // Self-explanatory 1-click Listary controls: Recent History, Favorites, Quick Actions
        historyButton.activeTint = .controlAccentColor
        historyButton.target = self
        historyButton.action = #selector(handleHistoryClicked)
        historyButton.translatesAutoresizingMaskIntoConstraints = false

        favoritesButton.activeTint = .systemOrange
        favoritesButton.target = self
        favoritesButton.action = #selector(handleFavoritesClicked)
        favoritesButton.translatesAutoresizingMaskIntoConstraints = false

        actionsButton.target = self
        actionsButton.action = #selector(handleActionsClicked)
        actionsButton.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [
            clearButton,
            statusPill,
            finderChipsStack,
            divider,
            historyButton,
            favoritesButton,
            actionsButton
        ])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 5
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(brandBadge)
        addSubview(searchField)
        addSubview(rightStack)

        let preferredSearchMinWidth = searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180)
        preferredSearchMinWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: DockGeometry.defaultBarHeight),

            brandBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            brandBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            brandBadge.widthAnchor.constraint(equalToConstant: 24),
            brandBadge.heightAnchor.constraint(equalToConstant: 24),

            brandIcon.centerXAnchor.constraint(equalTo: brandBadge.centerXAnchor),
            brandIcon.centerYAnchor.constraint(equalTo: brandBadge.centerYAnchor),

            searchField.leadingAnchor.constraint(equalTo: brandBadge.trailingAnchor, constant: 8),
            searchField.centerYAnchor.constraint(equalTo: centerYAnchor),
            searchField.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -8),
            preferredSearchMinWidth,
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),

            rightStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            rightStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            divider.widthAnchor.constraint(equalToConstant: 0.5),
            divider.heightAnchor.constraint(equalToConstant: 16),

            statusPill.heightAnchor.constraint(equalToConstant: 24),
            statusIcon.leadingAnchor.constraint(equalTo: statusPill.leadingAnchor, constant: 7.5),
            statusIcon.centerYAnchor.constraint(equalTo: statusPill.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: statusIcon.trailingAnchor, constant: 4.5),
            statusLabel.trailingAnchor.constraint(equalTo: statusPill.trailingAnchor, constant: -8.5),
            statusLabel.centerYAnchor.constraint(equalTo: statusPill.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 280)
        ])

        updateVisualAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualAppearance()
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastChipLayoutWidth) > 12 {
            lastChipLayoutWidth = bounds.width
            rebuildFinderChips()
        }
    }

    // MARK: - Public State Updates

    func setQueryText(_ text: String, notifyDelegate: Bool = false) {
        if searchField.stringValue != text {
            searchField.stringValue = text
        }
        updateRightControlsVisibility()
        if notifyDelegate {
            delegate?.compactBarDidChangeQuery(text)
        }
    }

    func setSearchFocused(_ focused: Bool) {
        isSearchFocused = focused
        updateVisualAppearance()
        updateRightControlsVisibility()
    }

    func setExpanded(_ expanded: Bool, filterMode: BarFilterMode) {
        self.isExpanded = expanded
        self.filterMode = filterMode
        historyButton.isActiveState = expanded && filterMode == .history
        favoritesButton.isActiveState = expanded && filterMode == .favorites
        favoritesButton.setSymbol((expanded && filterMode == .favorites) ? "star.fill" : "star")
    }

    func updateFinderWindows(_ paths: [String], showChips: Bool) {
        let changed = (self.finderPaths != paths || self.showFinderChips != showChips)
        self.finderPaths = paths
        self.showFinderChips = showChips
        if changed {
            rebuildFinderChips()
        }
        updateRightControlsVisibility()
    }

    /// Displays a calm inline confirmation (0.9s) or warning pill (2.4s) without shifting bar height.
    func showTransientStatus(_ text: String, isWarning: Bool = false, duration: TimeInterval? = nil) {
        statusDismissWork?.cancel()
        let effectiveDuration = duration ?? (isWarning ? 2.4 : 0.9)
        statusLabel.stringValue = text
        statusIcon.image = NSImage(
            systemSymbolName: isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
            accessibilityDescription: isWarning ? "Warning" : "Done"
        )
        let tint: NSColor = isWarning ? .systemOrange : .controlAccentColor
        statusIcon.contentTintColor = tint
        statusLabel.textColor = tint
        statusPill.layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
        statusPill.isHidden = false
        updateRightControlsVisibility()

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.statusPill.isHidden = true
                self?.updateRightControlsVisibility()
            }
        }
        statusDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDuration, execute: work)
    }

    /// Re-enables tooltips on currently visible controls when the companion bar becomes visible.
    func prepareForShow() {
        guard !toolTipsEnabled else { return }
        toolTipsEnabled = true
        syncControlToolTips()
    }

    /// Clears hover highlights, pending status timers, and active tooltips before ordering out the panel.
    func prepareForHide() {
        statusDismissWork?.cancel()
        statusDismissWork = nil
        if !statusPill.isHidden {
            statusPill.isHidden = true
        }
        clearButton.resetHoverState()
        historyButton.resetHoverState()
        favoritesButton.resetHoverState()
        actionsButton.resetHoverState()
        for case let chip as FinderChipButton in finderChipsStack.arrangedSubviews {
            chip.resetHoverState()
        }
        toolTipsEnabled = false
        updateRightControlsVisibility()
    }

    // MARK: - Layout & Appearance

    private func rebuildFinderChips() {
        for arranged in finderChipsStack.arrangedSubviews {
            arranged.setToolTipIfChanged(nil)
            finderChipsStack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }
        guard showFinderChips, !finderPaths.isEmpty else { return }

        // Reserve guaranteed >=180pt for search input + ~148pt for left icon and right control cluster.
        let totalWidth = max(bounds.width, DockGeometry.defaultMinWidth)
        let chipBudget = totalWidth - 340.0
        guard chipBudget >= 85 else { return }

        let maxChips = chipBudget >= 460 ? 4 : (chipBudget >= 320 ? 3 : (chipBudget >= 200 ? 2 : 1))
        let perChipMax = min(126.0, max(80.0, floor((chipBudget - CGFloat(maxChips - 1) * 5.0) / CGFloat(maxChips))))

        for path in finderPaths.prefix(maxChips) {
            let chip = FinderChipButton(
                path: path,
                title: PathUtilities.folderName(for: path),
                maxWidth: perChipMax
            )
            chip.target = self
            chip.action = #selector(handleFinderChipClicked(_:))
            finderChipsStack.addArrangedSubview(chip)
        }
        syncControlToolTips()
    }

    private func updateRightControlsVisibility() {
        let hasText = !searchField.stringValue.isEmpty
        let showingStatus = !statusPill.isHidden
        clearButton.isHidden = !hasText
        finderChipsStack.isHidden = hasText || showingStatus || !showFinderChips || finderPaths.isEmpty
        divider.isHidden = finderChipsStack.isHidden && statusPill.isHidden && clearButton.isHidden
        syncControlToolTips()
    }

    private func syncControlToolTips() {
        clearButton.setToolTipEnabled(toolTipsEnabled && !clearButton.isHidden)
        historyButton.setToolTipEnabled(toolTipsEnabled && !historyButton.isHidden)
        favoritesButton.setToolTipEnabled(toolTipsEnabled && !favoritesButton.isHidden)
        actionsButton.setToolTipEnabled(toolTipsEnabled && !actionsButton.isHidden)
        let chipsToolTipsEnabled = toolTipsEnabled && !finderChipsStack.isHidden
        for case let chip as FinderChipButton in finderChipsStack.arrangedSubviews {
            chip.setToolTipEnabled(chipsToolTipsEnabled)
        }
    }

    private func updateVisualAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let idleBorder = isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.12)
        let borderColor: NSColor = isSearchFocused
            ? NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.60 : 0.48)
            : idleBorder
        layer?.borderColor = borderColor.cgColor

        brandBadge.layer?.backgroundColor = isSearchFocused
            ? NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.24 : 0.14).cgColor
            : (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)).cgColor
        brandIcon.contentTintColor = isSearchFocused ? .controlAccentColor : .secondaryLabelColor

        divider.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.10)).cgColor
    }

    // MARK: - Actions & Keyboard Handling

    @objc private func handleClearClicked() {
        setQueryText("", notifyDelegate: true)
    }

    @objc private func handleFinderChipClicked(_ sender: FinderChipButton) {
        delegate?.compactBarDidClickFinderChip(path: sender.path)
    }

    @objc private func handleHistoryClicked() {
        delegate?.compactBarDidToggleHistoryFilter()
    }

    @objc private func handleFavoritesClicked() {
        delegate?.compactBarDidToggleFavoritesFilter()
    }

    @objc private func handleActionsClicked() {
        delegate?.compactBarDidRequestActionsMenu(from: actionsButton)
    }

    private func handleCommandEvent(_ event: NSEvent) -> Bool {
        // Respect active CJK/Rime IME composition: never intercept keys while marked text exists.
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
            return false
        }

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .option && (event.keyCode == 36 || event.keyCode == 76) {
            delegate?.compactBarDidRequestJumpToEnclosingFolder()
            return true
        }
        if flags == .command, let digit = Int(chars), (1...9).contains(digit) {
            delegate?.compactBarDidRequestQuickJump(slotIndex: digit - 1)
            return true
        }
        if flags == .command && chars == "d" {
            delegate?.compactBarDidRequestTogglePinSelected()
            return true
        }
        if flags == .control && chars == "n" {
            delegate?.compactBarDidRequestMoveSelection(delta: 1)
            return true
        }
        if flags == .control && chars == "p" {
            delegate?.compactBarDidRequestMoveSelection(delta: -1)
            return true
        }
        return false
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        if let textView = obj.userInfo?["NSFieldEditor"] as? NSTextView {
            textView.allowsUndo = true
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        updateRightControlsVisibility()
        delegate?.compactBarDidChangeQuery(searchField.stringValue)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        setSearchFocused(false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            delegate?.compactBarDidRequestMoveSelection(delta: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            delegate?.compactBarDidRequestMoveSelection(delta: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if let flags = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask),
               flags.contains(.option) {
                delegate?.compactBarDidRequestJumpToEnclosingFolder()
            } else {
                delegate?.compactBarDidRequestConfirm()
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            delegate?.compactBarDidRequestEscape()
            return true
        case #selector(NSResponder.insertTab(_:)):
            delegate?.compactBarDidRequestTabComplete()
            return true
        default:
            return false
        }
    }
}
