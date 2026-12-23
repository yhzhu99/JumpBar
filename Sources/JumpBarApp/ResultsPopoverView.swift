import AppKit
import JumpBarCore
import UniformTypeIdentifiers

/// Delegate protocol for user actions inside the expandable results list.
@MainActor
protocol ResultsPopoverViewDelegate: AnyObject {
    func resultsViewDidSelectItem(_ item: DirectoryItem)
    func resultsViewDidRequestEnclosingFolder(for item: DirectoryItem)
    func resultsViewDidTogglePin(path: String)
    func resultsViewDidRequestPinCurrentFolder()
}

/// Fast, zero-disk-stat bounded in-memory cache of native macOS file-type icons keyed by lowercased extension.
@MainActor
private final class FileIconCache {
    static let shared = FileIconCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 256
        return c
    }()

    func icon(forExtension rawExtension: String) -> NSImage {
        let key = rawExtension.lowercased() as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let ext = key as String
        let utType: UTType = ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
        let image = NSWorkspace.shared.icon(for: utType)
        cache.setObject(image, forKey: key)
        return image
    }
}

/// Flattened row representation for `NSTableView`.
private enum ResultRowEntry {
    case header(DirectorySectionKind)
    case item(DirectoryItem, quickSlot: Int?)
}

/// Scroll view that always uses floating overlay scrollers so row pills keep exact symmetric
/// left/right margins even when macOS "Show scroll bars: Always" is enabled (P1-9).
@MainActor
private final class OverlayScrollView: NSScrollView {
    override func tile() {
        if scrollerStyle != .overlay {
            scrollerStyle = .overlay
        }
        super.tile()
    }
}

/// Pure AppKit expandable results popover with 44pt two-line rows, crisp fuzzy-match highlights,
/// middle-truncated `~/…` parent paths, tabular `⌘1`–`⌘9` hints, zero-jitter hover star slot,
/// complete-row height snapping, and adaptive Light/Dark `NSVisualEffectView`.
@MainActor
final class ResultsPopoverView: NSVisualEffectView, NSTableViewDataSource, NSTableViewDelegate {
    weak var delegate: ResultsPopoverViewDelegate?

    private static let headerRowHeight: CGFloat = 22
    private static let itemRowHeight: CGFloat = 44
    private static let footerHeight: CGFloat = 26
    private static let pinBannerHeight: CGFloat = 32
    private static let listVerticalInset: CGFloat = 5

    private let pinBanner = NSView()
    private let pinBannerButton = NSButton(title: "", target: nil, action: nil)
    private let scrollView = OverlayScrollView()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let footerDivider = NSView()
    private let footerLabel = NSTextField(labelWithString: "Click or ↵ Jump   ·   ★ Pin   ·   Esc Close")

    private var pinBannerHeightConstraint: NSLayoutConstraint!
    private var rows: [ResultRowEntry] = []
    private var selectableIndices: [Int] = []
    private var selectedRowIndex: Int = -1
    private var hoveredRowIndex: Int = -1
    private var isSaveDialog: Bool = false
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

        // Optional contextual banner to pin current dialog folder when known & unpinned
        pinBanner.wantsLayer = true
        pinBanner.isHidden = true
        pinBanner.translatesAutoresizingMaskIntoConstraints = false

        pinBannerButton.isBordered = false
        pinBannerButton.font = .systemFont(ofSize: 12, weight: .medium)
        pinBannerButton.imagePosition = .imageLeading
        pinBannerButton.image = NSImage(systemSymbolName: "star.circle", accessibilityDescription: "Pin folder")
        pinBannerButton.target = self
        pinBannerButton.action = #selector(handlePinBannerClicked)
        pinBannerButton.translatesAutoresizingMaskIntoConstraints = false
        pinBanner.addSubview(pinBannerButton)

        // Single-column view-based table with zero focus ring or native row chrome
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ResultColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 1)
        tableView.selectionHighlightStyle = .none
        tableView.focusRingType = .none
        tableView.style = .plain
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(handleTableSingleClick)
        tableView.doubleAction = #selector(handleTableSingleClick)

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        footerLabel.textColor = .tertiaryLabelColor
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(pinBanner)
        addSubview(scrollView)
        addSubview(emptyLabel)
        addSubview(footerDivider)
        addSubview(footerLabel)

        pinBannerHeightConstraint = pinBanner.heightAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            pinBanner.topAnchor.constraint(equalTo: topAnchor),
            pinBanner.leadingAnchor.constraint(equalTo: leadingAnchor),
            pinBanner.trailingAnchor.constraint(equalTo: trailingAnchor),
            pinBannerHeightConstraint,

            pinBannerButton.leadingAnchor.constraint(equalTo: pinBanner.leadingAnchor, constant: 12),
            pinBannerButton.centerYAnchor.constraint(equalTo: pinBanner.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: pinBanner.bottomAnchor, constant: Self.listVerticalInset),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -Self.listVerticalInset),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),

            footerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 0.5),
            footerDivider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.footerHeight),

            footerLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            footerLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -13),
            footerLabel.centerYAnchor.constraint(equalTo: bottomAnchor, constant: -(Self.footerHeight / 2.0))
        ])

        updateVisualAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualAppearance()
    }

    override func layout() {
        super.layout()
        if let col = tableView.tableColumns.first {
            let targetW = scrollView.contentSize.width > 0 ? scrollView.contentSize.width : bounds.width
            if targetW > 0 {
                col.width = targetW
            }
        }
    }

    private func updateVisualAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.12)).cgColor
        footerDivider.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.08)).cgColor
        pinBanner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.16 : 0.06).cgColor

        let bannerAccent: NSColor = isDark
            ? NSColor(calibratedRed: 0.56, green: 0.82, blue: 1.0, alpha: 1.0)
            : .controlAccentColor
        pinBannerButton.contentTintColor = bannerAccent
        let title = pinBannerButton.title
        if !title.isEmpty {
            pinBannerButton.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: bannerAccent
                ]
            )
        }
    }

    // MARK: - Public API

    func update(
        sections: [DirectorySection],
        emptyMessage: String,
        pinnableCurrentFolder: String?,
        isSaveDialog: Bool = false
    ) {
        var nextRows: [ResultRowEntry] = []
        var nextSelectable: [Int] = []
        var quickSlot = 0

        let showSectionHeaders = sections.count > 1 || (sections.first?.kind != .searchResults)

        for section in sections where !section.items.isEmpty {
            if showSectionHeaders {
                nextRows.append(.header(section.kind))
            }
            for item in section.items {
                let slot: Int? = (quickSlot < 9 && item.exists) ? quickSlot : nil
                if slot != nil { quickSlot += 1 }
                nextSelectable.append(nextRows.count)
                nextRows.append(.item(item, quickSlot: slot))
            }
        }

        self.rows = nextRows
        self.selectableIndices = nextSelectable
        self.selectedRowIndex = nextSelectable.first ?? -1
        self.hoveredRowIndex = -1
        self.isSaveDialog = isSaveDialog

        if let folder = pinnableCurrentFolder, !folder.isEmpty {
            let folderName = PathUtilities.folderName(for: folder)
            pinBannerButton.title = "Pin current folder \"\(folderName)\""
            pinBanner.isHidden = false
            pinBannerHeightConstraint.constant = Self.pinBannerHeight
            updateVisualAppearance()
        } else {
            pinBanner.isHidden = true
            pinBannerHeightConstraint.constant = 0
        }

        emptyLabel.stringValue = emptyMessage
        emptyLabel.isHidden = !nextSelectable.isEmpty
        updateFooterLegend()

        tableView.reloadData()
        if selectedRowIndex >= 0 {
            let targetScrollRow = (selectedRowIndex == selectableIndices.first) ? 0 : selectedRowIndex
            tableView.scrollRowToVisible(targetScrollRow)
        }
    }

    /// Snaps tightly to the tallest complete item-row boundary `<= maxHeight` so neither
    /// categorized views (with section headers) nor search results ever slice a row in half (P1-9).
    func preferredHeight(maxHeight: CGFloat) -> CGFloat {
        let bannerH = pinBanner.isHidden ? 0 : Self.pinBannerHeight
        let chromeH = bannerH + Self.listVerticalInset * 2 + Self.footerHeight + 1
        if selectableIndices.isEmpty {
            return min(maxHeight, chromeH + 68)
        }

        let maxRowsHeight = max(Self.itemRowHeight + 1, maxHeight - chromeH)
        var accumulated: CGFloat = 0
        var lastCompleteItemHeight: CGFloat = 0

        for row in rows {
            let rowH: CGFloat
            let isItem: Bool
            switch row {
            case .header:
                rowH = Self.headerRowHeight + 1
                isItem = false
            case .item:
                rowH = Self.itemRowHeight + 1
                isItem = true
            }

            if accumulated + rowH > maxRowsHeight {
                break
            }
            accumulated += rowH
            if isItem {
                // Never snap right after an orphan section header at the bottom edge.
                lastCompleteItemHeight = accumulated
            }
        }

        let snappedRows = lastCompleteItemHeight > 0 ? lastCompleteItemHeight : min(accumulated, maxRowsHeight)
        return min(maxHeight, ceil(chromeH + snappedRows))
    }

    var selectedItem: DirectoryItem? {
        guard selectedRowIndex >= 0, selectedRowIndex < rows.count else { return nil }
        if case .item(let item, _) = rows[selectedRowIndex] {
            return item
        }
        return nil
    }

    func item(forQuickSlot slotIndex: Int) -> DirectoryItem? {
        for row in rows {
            if case .item(let item, let slot) = row, slot == slotIndex {
                return item
            }
        }
        return nil
    }

    /// Re-enables row tooltips on live cells when the results popover expands.
    func prepareForShow() {
        guard !toolTipsEnabled else { return }
        toolTipsEnabled = true
        tableView.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? DirectoryRowCellView {
                cell.setToolTipsEnabled(true)
            }
        }
    }

    /// Clears hover state and active tooltips on all live row cells before the results popover
    /// collapses or orders out, preventing orphaned AppKit `AXHelpTag` windows.
    func prepareForHide() {
        guard toolTipsEnabled || hoveredRowIndex != -1 else { return }
        hoveredRowIndex = -1
        toolTipsEnabled = false
        tableView.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? DirectoryRowCellView {
                cell.setToolTipsEnabled(false)
            }
        }
    }

    func moveSelection(delta: Int) {
        guard !selectableIndices.isEmpty else { return }
        let currentPos = selectableIndices.firstIndex(of: selectedRowIndex) ?? 0
        let count = selectableIndices.count
        let nextPos = (currentPos + delta + count) % count
        let prevRow = selectedRowIndex
        selectedRowIndex = selectableIndices[nextPos]

        var toRefresh = IndexSet()
        if prevRow >= 0 { toRefresh.insert(prevRow) }
        toRefresh.insert(selectedRowIndex)
        refreshRowVisuals(indices: toRefresh)
        updateFooterLegend()
        tableView.scrollRowToVisible(selectedRowIndex)
    }

    private func updateFooterLegend() {
        if let selected = selectedItem, !selected.isDirectory {
            if isSaveDialog {
                footerLabel.stringValue = "Click or ↵ Open enclosing folder   ·   ⌘D Pin folder   ·   Esc Close"
            } else {
                footerLabel.stringValue = "Click or ↵ Select file   ·   ⌥↵ Enclosing folder   ·   Esc Close"
            }
        } else {
            footerLabel.stringValue = "Click or ↵ Jump   ·   ★ Pin   ·   Esc Close"
        }
    }

    private func refreshRowVisuals(indices: IndexSet) {
        for idx in indices {
            if let cell = tableView.view(atColumn: 0, row: idx, makeIfNecessary: false) as? DirectoryRowCellView {
                cell.setHighlighted(isSelected: idx == selectedRowIndex, isHovered: idx == hoveredRowIndex)
            }
        }
    }

    // MARK: - Actions

    @objc private func handlePinBannerClicked() {
        delegate?.resultsViewDidRequestPinCurrentFolder()
    }

    @objc private func handleTableSingleClick() {
        let clicked = tableView.clickedRow
        guard clicked >= 0, clicked < rows.count else { return }
        if case .item(let item, _) = rows[clicked] {
            selectedRowIndex = clicked
            delegate?.resultsViewDidSelectItem(item)
        }
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .header: return Self.headerRowHeight
        case .item: return Self.itemRowHeight
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .item = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let kind):
            let id = NSUserInterfaceItemIdentifier("SectionHeaderCell")
            let view = (tableView.makeView(withIdentifier: id, owner: self) as? SectionHeaderCellView)
                ?? SectionHeaderCellView(identifier: id)
            view.configure(title: kind.title)
            return view

        case .item(let item, let quickSlot):
            let id = NSUserInterfaceItemIdentifier("DirectoryRowCell")
            let view = (tableView.makeView(withIdentifier: id, owner: self) as? DirectoryRowCellView)
                ?? DirectoryRowCellView(identifier: id)
            view.configure(
                item: item,
                quickSlot: quickSlot,
                isSelected: row == selectedRowIndex,
                isHovered: row == hoveredRowIndex,
                isSaveDialog: isSaveDialog,
                toolTipsEnabled: toolTipsEnabled
            )
            view.onPinToggled = { [weak self] path in
                self?.delegate?.resultsViewDidTogglePin(path: path)
            }
            view.onEnclosingFolderRequested = { [weak self] targetItem in
                self?.delegate?.resultsViewDidRequestEnclosingFolder(for: targetItem)
            }
            view.onHoverChanged = { [weak self] hovering in
                guard let self else { return }
                let prevHover = self.hoveredRowIndex
                if hovering {
                    self.hoveredRowIndex = row
                } else if self.hoveredRowIndex == row {
                    self.hoveredRowIndex = -1
                }
                var dirty = IndexSet()
                if prevHover >= 0 { dirty.insert(prevHover) }
                dirty.insert(row)
                self.refreshRowVisuals(indices: dirty)
            }
            return view
        }
    }
}

// MARK: - Cell Views

@MainActor
private final class SectionHeaderCellView: NSView {
    private let label = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -15),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    func configure(title: String) {
        label.stringValue = title.uppercased()
    }
}

/// 44pt two-line file or folder row:
/// - Folders: tinted SF Symbol well + hover/pinned star button
/// - Files: crisp cached native macOS file-type icon + hover enclosing-folder button (`⌥↵`)
/// - Line 1: 13pt medium name with crisp fuzzy-match highlights
/// - Line 2: 11pt muted middle-truncated parent path (`~/…`)
/// - Fixed-width right-aligned metadata (badge, tabular `⌘1`–`⌘9`, zero-jitter 22×22pt action slot)
@MainActor
private final class DirectoryRowCellView: NSView {
    var onPinToggled: ((String) -> Void)?
    var onEnclosingFolderRequested: ((DirectoryItem) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private let pillView = NSView()
    private let iconWell = NSView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)

    private var iconWidthConstraint: NSLayoutConstraint!
    private var iconHeightConstraint: NSLayoutConstraint!

    private var currentItem: DirectoryItem?
    private var currentPath: String = ""
    private var isFavorite: Bool = false
    private var isSelectedState: Bool = false
    private var isHoveredState: Bool = false
    private var isSaveDialogState: Bool = false
    private var toolTipsEnabled: Bool = true
    private var trackingArea: NSTrackingArea?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setupUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    private func setupUI() {
        pillView.wantsLayer = true
        pillView.layer?.cornerRadius = 9
        pillView.layer?.cornerCurve = .continuous
        pillView.translatesAutoresizingMaskIntoConstraints = false

        iconWell.wantsLayer = true
        iconWell.layer?.cornerRadius = 6.5
        iconWell.layer?.cornerCurve = .continuous
        iconWell.translatesAutoresizingMaskIntoConstraints = false

        iconView.symbolConfiguration = .init(pointSize: 13.5, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconWell.addSubview(iconView)

        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pathLabel.font = .systemFont(ofSize: 11, weight: .regular)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [nameLabel, pathLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.translatesAutoresizingMaskIntoConstraints = false

        // Optically centered source badge pill
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 4.5
        badgeContainer.layer?.cornerCurve = .continuous
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false

        badgeLabel.font = .systemFont(ofSize: 10, weight: .medium)
        badgeLabel.alignment = .center
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeLabel)

        // Right-aligned tabular ⌘1..⌘9 hint slot (fixed width so digits align vertically)
        shortcutLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        shortcutLabel.textColor = .tertiaryLabelColor
        shortcutLabel.alignment = .right
        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false
        shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)

        // Reserved 22×22pt action slot (★ Pin for folders, folder button for files):
        // toggling alpha instead of hiding prevents horizontal layout jitter.
        actionButton.isBordered = false
        actionButton.target = self
        actionButton.action = #selector(handleActionClicked)
        actionButton.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [badgeContainer, shortcutLabel, actionButton])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 7
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightStack.setContentHuggingPriority(.required, for: .horizontal)

        pillView.addSubview(iconWell)
        pillView.addSubview(textStack)
        pillView.addSubview(rightStack)
        addSubview(pillView)

        iconWidthConstraint = iconView.widthAnchor.constraint(equalToConstant: 16)
        iconHeightConstraint = iconView.heightAnchor.constraint(equalToConstant: 16)

        NSLayoutConstraint.activate([
            pillView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            pillView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            pillView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            pillView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),

            iconWell.leadingAnchor.constraint(equalTo: pillView.leadingAnchor, constant: 8),
            iconWell.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
            iconWell.widthAnchor.constraint(equalToConstant: 26),
            iconWell.heightAnchor.constraint(equalToConstant: 26),

            iconView.centerXAnchor.constraint(equalTo: iconWell.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconWell.centerYAnchor),
            iconWidthConstraint,
            iconHeightConstraint,

            textStack.leadingAnchor.constraint(equalTo: iconWell.trailingAnchor, constant: 9),
            textStack.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -10),

            rightStack.trailingAnchor.constraint(equalTo: pillView.trailingAnchor, constant: -8),
            rightStack.centerYAnchor.constraint(equalTo: pillView.centerYAnchor),

            badgeContainer.heightAnchor.constraint(equalToConstant: 18),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -6),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),

            shortcutLabel.widthAnchor.constraint(equalToConstant: 24),

            actionButton.widthAnchor.constraint(equalToConstant: 22),
            actionButton.heightAnchor.constraint(equalToConstant: 22)
        ])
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
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHighlightAppearance()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        setToolTipIfChanged(nil)
        actionButton.setToolTipIfChanged(nil)
        currentItem = nil
        currentPath = ""
        isFavorite = false
        isSelectedState = false
        isHoveredState = false
    }

    func configure(
        item: DirectoryItem,
        quickSlot: Int?,
        isSelected: Bool,
        isHovered: Bool,
        isSaveDialog: Bool,
        toolTipsEnabled: Bool
    ) {
        currentItem = item
        currentPath = item.path
        isFavorite = item.isFavorite
        isSelectedState = isSelected
        isHoveredState = isHovered
        isSaveDialogState = isSaveDialog
        self.toolTipsEnabled = toolTipsEnabled
        setToolTipIfChanged(toolTipsEnabled ? item.path : nil)

        // Fixed-column tabular ⌘1..⌘9 hint
        if let slot = quickSlot {
            shortcutLabel.stringValue = "⌘\(slot + 1)"
            shortcutLabel.alphaValue = 1.0
        } else {
            shortcutLabel.stringValue = ""
            shortcutLabel.alphaValue = 0.0
        }

        updateHighlightAppearance()
    }

    func setToolTipsEnabled(_ enabled: Bool) {
        toolTipsEnabled = enabled
        if !enabled {
            isHoveredState = false
            setToolTipIfChanged(nil)
            actionButton.setToolTipIfChanged(nil)
        } else {
            setToolTipIfChanged(currentItem?.path)
        }
        updateHighlightAppearance()
    }

    func setHighlighted(isSelected: Bool, isHovered: Bool) {
        isSelectedState = isSelected
        isHoveredState = isHovered
        updateHighlightAppearance()
    }

    /// Returns high-contrast accent foreground colors calibrated for both Light and Dark surfaces (P1-9).
    private func highContrastAccentColor(isDark: Bool, onSelectedRow: Bool) -> NSColor {
        if isDark {
            return onSelectedRow
                ? NSColor(calibratedRed: 0.72, green: 0.90, blue: 1.0, alpha: 1.0)
                : NSColor(calibratedRed: 0.48, green: 0.78, blue: 1.0, alpha: 1.0)
        }
        return .controlAccentColor
    }

    private func updateHighlightAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isSelectedState {
            pillView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.30 : 0.14).cgColor
        } else if isHoveredState {
            pillView.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.045)).cgColor
        } else {
            pillView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        if let item = currentItem {
            let accent = highContrastAccentColor(isDark: isDark, onSelectedRow: isSelectedState)

            if !item.exists {
                iconWidthConstraint.constant = 16
                iconHeightConstraint.constant = 16
                iconView.imageScaling = .scaleProportionallyDown
                iconView.symbolConfiguration = .init(pointSize: 13.5, weight: .medium)
                iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Missing")
                iconView.contentTintColor = .systemOrange
                iconWell.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isDark ? 0.16 : 0.10).cgColor
            } else if !item.isDirectory {
                // Native macOS file-type icon rendered crisp and unboxed.
                iconWidthConstraint.constant = 23
                iconHeightConstraint.constant = 23
                iconView.imageScaling = .scaleProportionallyUpOrDown
                iconView.symbolConfiguration = nil
                iconView.contentTintColor = nil
                iconView.image = FileIconCache.shared.icon(forExtension: item.fileExtension)
                iconWell.layer?.backgroundColor = NSColor.clear.cgColor
            } else {
                iconWidthConstraint.constant = 16
                iconHeightConstraint.constant = 16
                iconView.imageScaling = .scaleProportionallyDown
                iconView.symbolConfiguration = .init(pointSize: 13.5, weight: .medium)
                iconView.image = NSImage(systemSymbolName: item.source.symbolName, accessibilityDescription: item.source.displayBadge)
                let iconTint: NSColor
                switch item.source {
                case .finder, .directPath: iconTint = accent
                case .favorite: iconTint = .systemOrange
                default: iconTint = isDark && isSelectedState ? NSColor.white.withAlphaComponent(0.85) : .secondaryLabelColor
                }
                iconView.contentTintColor = iconTint
                iconWell.layer?.backgroundColor = iconTint.withAlphaComponent(isDark ? 0.16 : 0.10).cgColor
            }

            // Two-line content with adaptive high-contrast fuzzy-match highlights
            nameLabel.attributedStringValue = buildHighlightedText(
                item.name,
                matchedIndices: item.matchedNameIndices,
                baseFont: .systemFont(ofSize: 13, weight: .medium),
                matchFont: .systemFont(ofSize: 13, weight: .semibold),
                baseColor: isDark && isSelectedState ? .white : .labelColor,
                matchColor: accent
            )
            let parentMatches = item.matchedPathIndices.filter { $0 < item.displayParentPath.count }
            pathLabel.attributedStringValue = buildHighlightedText(
                item.displayParentPath,
                matchedIndices: parentMatches,
                baseFont: .systemFont(ofSize: 11, weight: .regular),
                matchFont: .systemFont(ofSize: 11, weight: .semibold),
                baseColor: isDark && isSelectedState ? NSColor.white.withAlphaComponent(0.74) : .secondaryLabelColor,
                matchColor: accent
            )

            // Restrained semantic badge with verified Light & Dark contrast
            if !item.exists {
                badgeLabel.stringValue = "Not found"
                badgeLabel.textColor = .systemOrange
                badgeContainer.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor
                badgeContainer.isHidden = false
            } else if !item.isDirectory && isSaveDialogState {
                badgeLabel.stringValue = "Folder"
                badgeLabel.textColor = isDark && isSelectedState ? NSColor.white.withAlphaComponent(0.90) : .secondaryLabelColor
                badgeContainer.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(isSelectedState ? 0.16 : 0.10) : NSColor.black.withAlphaComponent(0.06)).cgColor
                badgeContainer.isHidden = false
            } else if !item.isDirectory && item.source == .directPath {
                badgeLabel.stringValue = "File"
                badgeLabel.textColor = accent
                badgeContainer.layer?.backgroundColor = accent.withAlphaComponent(isDark ? 0.20 : 0.11).cgColor
                badgeContainer.isHidden = false
            } else if item.isDirectory && (item.source == .finder || item.source == .zoxide || item.source == .recentApp || item.source == .directPath) {
                badgeLabel.stringValue = item.source.displayBadge
                if item.source == .finder || item.source == .directPath {
                    badgeLabel.textColor = accent
                    badgeContainer.layer?.backgroundColor = accent.withAlphaComponent(isDark ? 0.20 : 0.11).cgColor
                } else {
                    badgeLabel.textColor = isDark && isSelectedState ? NSColor.white.withAlphaComponent(0.88) : .secondaryLabelColor
                    badgeContainer.layer?.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.06)).cgColor
                }
                badgeContainer.isHidden = false
            } else {
                badgeContainer.isHidden = true
            }

            // Fixed 22×22pt action button slot: ★ Pin on folders, Enclosing Folder button on files
            if item.isDirectory {
                let showPin = isFavorite || isSelectedState || isHoveredState
                actionButton.alphaValue = showPin ? 1.0 : 0.0
                actionButton.isEnabled = showPin
                let pinToolTip = (toolTipsEnabled && showPin)
                    ? (isFavorite ? "Unpin favorite (⌘D)" : "Pin favorite (⌘D)")
                    : nil
                actionButton.setToolTipIfChanged(pinToolTip)
                actionButton.image = NSImage(
                    systemSymbolName: isFavorite ? "star.fill" : "star",
                    accessibilityDescription: isFavorite ? "Unpin favorite" : "Pin favorite"
                )
                actionButton.symbolConfiguration = .init(pointSize: 12, weight: .medium)
                actionButton.contentTintColor = isFavorite
                    ? .systemOrange
                    : ((isDark && isSelectedState) ? NSColor.white.withAlphaComponent(0.75) : .tertiaryLabelColor)
            } else {
                let showFolderAction = item.exists && (isSelectedState || isHoveredState)
                actionButton.alphaValue = showFolderAction ? 1.0 : 0.0
                actionButton.isEnabled = showFolderAction
                let folderToolTip = (toolTipsEnabled && showFolderAction)
                    ? "Jump to enclosing folder (⌥↵)"
                    : nil
                actionButton.setToolTipIfChanged(folderToolTip)
                actionButton.image = NSImage(
                    systemSymbolName: "folder",
                    accessibilityDescription: "Jump to enclosing folder"
                )
                actionButton.symbolConfiguration = .init(pointSize: 12, weight: .medium)
                actionButton.contentTintColor = isHoveredState
                    ? accent
                    : ((isDark && isSelectedState) ? NSColor.white.withAlphaComponent(0.82) : .secondaryLabelColor)
            }
        }

        shortcutLabel.textColor = (isDark && isSelectedState) ? NSColor.white.withAlphaComponent(0.72) : .tertiaryLabelColor
    }

    private func buildHighlightedText(
        _ text: String,
        matchedIndices: [Int],
        baseFont: NSFont,
        matchFont: NSFont,
        baseColor: NSColor,
        matchColor: NSColor
    ) -> NSAttributedString {
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: baseColor
            ]
        )
        guard !matchedIndices.isEmpty else { return attr }
        let hitSet = Set(matchedIndices)
        var utf16Offset = 0
        for (charIdx, ch) in text.enumerated() {
            let len = ch.utf16.count
            if hitSet.contains(charIdx) {
                attr.addAttributes(
                    [
                        .font: matchFont,
                        .foregroundColor: matchColor
                    ],
                    range: NSRange(location: utf16Offset, length: len)
                )
            }
            utf16Offset += len
        }
        return attr
    }

    @objc private func handleActionClicked() {
        guard let item = currentItem else { return }
        if item.isDirectory {
            onPinToggled?(currentPath)
        } else {
            onEnclosingFolderRequested?(item)
        }
    }
}
