import AppKit
import Foundation
import Testing
@testable import JumpBarApp
@testable import JumpBarCore

@MainActor
private final class SpyToolTipView: NSView {
    var toolTipSetCount = 0
    var removeAllToolTipsCallCount = 0

    override var toolTip: String? {
        get { super.toolTip }
        set {
            toolTipSetCount += 1
            super.toolTip = newValue
        }
    }

    override func removeAllToolTips() {
        removeAllToolTipsCallCount += 1
        super.removeAllToolTips()
    }
}

@MainActor
private func collectAllViews(in root: NSView) -> [NSView] {
    var result: [NSView] = [root]
    for subview in root.subviews {
        result.append(contentsOf: collectAllViews(in: subview))
    }
    return result
}

@MainActor
private func activeToolTips(in root: NSView) -> [String] {
    collectAllViews(in: root).compactMap(\.toolTip)
}

@Suite("StatusBar & Companion Tooltip Hygiene")
@MainActor
struct TooltipAndStatusBarTests {
    @Test("StatusBarController removes NSStatusBarButton toolTip, preserves accessibility metadata, and updates icon idempotently")
    func statusBarTooltipFreeAndIdempotent() throws {
        let button = NSButton()
        // Pre-populate a stale tooltip to verify initialization actively strips it.
        button.toolTip = "Stale Tooltip"

        let controller = StatusBarController(
            statusItem: nil,
            buttonProvider: { button },
            tinycastStatusProvider: { .notFound(expectedPath: "/tmp/index.bin") },
            finderStatusProvider: { .granted },
            refreshFinderStatus: { .granted },
            hotkeyErrorProvider: { nil }
        )

        let initialImage = try #require(button.image)
        #expect(initialImage.isTemplate == true)
        #expect(initialImage.accessibilityDescription == "JumpBar")
        #expect(button.toolTip == nil)
        #expect(button.accessibilityHelp() == nil)
        #expect(button.accessibilityLabel() == "JumpBar")
        #expect(button.cell?.accessibilityLabel() == "JumpBar")

        // Repeated background state updates (Tinycast reloads, Finder status, hotkey updates)
        // with unchanged `isPaused` must NOT redraw or replace `button.image` or attach a tooltip.
        for count in 1...5 {
            controller.updateState(
                isPaused: false,
                tinycastStatus: .connected(
                    directoryCount: count * 100,
                    fileCount: count * 1000,
                    updatedAt: Date(),
                    indexPath: "/tmp/index.bin"
                ),
                finderStatus: count.isMultiple(of: 2) ? .granted : .notDetermined,
                hotkeyErrorMessage: count == 3 ? "Hotkey conflict" : nil
            )
            #expect(button.image === initialImage)
            #expect(button.toolTip == nil)
            #expect(button.accessibilityHelp() == nil)
            #expect(button.accessibilityLabel() == "JumpBar")
        }

        // Transitioning to paused redraws once, updates accessibility labels, and keeps toolTip nil.
        controller.updateState(
            isPaused: true,
            tinycastStatus: .connected(
                directoryCount: 500,
                fileCount: 5000,
                updatedAt: Date(),
                indexPath: "/tmp/index.bin"
            )
        )
        let pausedImage = try #require(button.image)
        #expect(pausedImage !== initialImage)
        #expect(pausedImage.isTemplate == true)
        #expect(pausedImage.accessibilityDescription == "JumpBar (Paused)")
        #expect(button.toolTip == nil)
        #expect(button.accessibilityHelp() == nil)
        #expect(button.accessibilityLabel() == "JumpBar (Paused)")
        #expect(button.cell?.accessibilityLabel() == "JumpBar (Paused)")

        // Repeating paused state updates stays idempotent.
        controller.updateState(
            isPaused: true,
            tinycastStatus: .notFound(expectedPath: "/tmp/index.bin")
        )
        #expect(button.image === pausedImage)
        #expect(button.toolTip == nil)

        // Resuming redraws back to active icon with clean accessibility label and no tooltip.
        controller.updateState(
            isPaused: false,
            tinycastStatus: .notFound(expectedPath: "/tmp/index.bin")
        )
        let resumedImage = try #require(button.image)
        #expect(resumedImage !== pausedImage)
        #expect(resumedImage.accessibilityDescription == "JumpBar")
        #expect(button.toolTip == nil)
        #expect(button.accessibilityHelp() == nil)
        #expect(button.accessibilityLabel() == "JumpBar")
    }

    @Test("NSView.setToolTipIfChanged skips unchanged writes and removes tooltips when cleared")
    func setToolTipIfChangedIsIdempotent() {
        let view = SpyToolTipView()

        view.setToolTipIfChanged("Alpha")
        #expect(view.toolTip == "Alpha")
        #expect(view.toolTipSetCount == 1)

        // Setting the same tooltip text must be a no-op (no NSToolTipManager churn).
        view.setToolTipIfChanged("Alpha")
        #expect(view.toolTipSetCount == 1)

        // Changing text updates once.
        view.setToolTipIfChanged("Beta")
        #expect(view.toolTip == "Beta")
        #expect(view.toolTipSetCount == 2)

        // Clearing sets nil and invokes removeAllToolTips().
        let removalsBeforeClear = view.removeAllToolTipsCallCount
        view.setToolTipIfChanged(nil)
        #expect(view.toolTip == nil)
        #expect(view.toolTipSetCount == 3)
        #expect(view.removeAllToolTipsCallCount > removalsBeforeClear)

        // Clearing again when already nil must be a no-op.
        let removalsAfterClear = view.removeAllToolTipsCallCount
        view.setToolTipIfChanged(nil)
        #expect(view.toolTipSetCount == 3)
        #expect(view.removeAllToolTipsCallCount == removalsAfterClear)
    }

    @Test("CompactBarView keeps hidden controls and transient toasts tooltip-free and tears down all tooltips on hide")
    func compactBarTooltipLifecycle() {
        let bar = CompactBarView(frame: NSRect(x: 0, y: 0, width: 700, height: DockGeometry.defaultBarHeight))
        bar.layoutSubtreeIfNeeded()

        // Initially visible bar icon buttons have tooltips; hidden clearButton does not.
        let initialTips = Set(activeToolTips(in: bar))
        #expect(initialTips.contains("Recent & Frequent folders"))
        #expect(initialTips.contains("Favorite folders"))
        #expect(initialTips.contains("More actions"))
        #expect(!initialTips.contains("Clear search"))

        // Showing Finder chips adds tooltips for visible chips.
        bar.updateFinderWindows(["/tmp", "/Users"], showChips: true)
        bar.layoutSubtreeIfNeeded()
        #expect(activeToolTips(in: bar).contains { $0.hasPrefix("Jump to Finder folder:") })

        // Typing a query reveals clearButton (gets tooltip) and hides Finder chips (drops chip tooltips).
        bar.setQueryText("jump")
        let tipsWithQuery = activeToolTips(in: bar)
        #expect(tipsWithQuery.contains("Clear search"))
        #expect(!tipsWithQuery.contains { $0.hasPrefix("Jump to Finder folder:") })

        // Clearing query hides clearButton (immediately clears tooltip) and restores Finder chip tooltips.
        bar.setQueryText("")
        let tipsAfterClear = activeToolTips(in: bar)
        #expect(!tipsAfterClear.contains("Clear search"))
        #expect(tipsAfterClear.contains { $0.hasPrefix("Jump to Finder folder:") })

        // Transient status toast must NEVER attach a tooltip (and hides Finder chip tooltips while visible).
        bar.showTransientStatus("Switched to Documents", isWarning: false, duration: 5.0)
        let tipsDuringToast = activeToolTips(in: bar)
        #expect(!tipsDuringToast.contains("Switched to Documents"))
        #expect(!tipsDuringToast.contains { $0.hasPrefix("Jump to Finder folder:") })

        // prepareForHide clears every single tooltip across the entire CompactBarView subtree.
        bar.prepareForHide()
        #expect(activeToolTips(in: bar).isEmpty)

        // Toggling symbol while tooltips are disabled preserves accessibility description without re-attaching tooltips.
        bar.setExpanded(true, filterMode: .favorites)
        #expect(activeToolTips(in: bar).isEmpty)
        let allAccessibilityLabels = collectAllViews(in: bar).compactMap { $0.accessibilityLabel() }
        #expect(allAccessibilityLabels.contains("Favorite folders"))

        // prepareForShow restores tooltips on visible controls while keeping hidden clearButton tooltip-free.
        bar.prepareForShow()
        let restoredTips = Set(activeToolTips(in: bar))
        #expect(restoredTips.contains("Recent & Frequent folders"))
        #expect(restoredTips.contains("Favorite folders"))
        #expect(restoredTips.contains("More actions"))
        #expect(!restoredTips.contains("Clear search"))
        #expect(restoredTips.contains { $0.hasPrefix("Jump to Finder folder:") })
    }

    @Test("ResultsPopoverView omits tooltips on invisible action buttons and clears all row tooltips on hide")
    func resultsPopoverTooltipLifecycle() {
        let popover = ResultsPopoverView(frame: NSRect(x: 0, y: 0, width: 640, height: 280))
        let items = [
            DirectoryItem(path: "/tmp", isDirectory: true, source: .finder, isFavorite: false, exists: true),
            DirectoryItem(path: "/var", isDirectory: true, source: .tinycast, isFavorite: false, exists: true),
            DirectoryItem(path: "/usr", isDirectory: true, source: .favorite, isFavorite: true, exists: true),
            DirectoryItem(path: "/tmp/missing-file-jumpbar.txt", isDirectory: false, source: .tinycast, exists: false)
        ]
        popover.update(
            sections: [DirectorySection(kind: .searchResults, items: items)],
            emptyMessage: "",
            pinnableCurrentFolder: nil,
            isSaveDialog: false
        )
        popover.layoutSubtreeIfNeeded()

        let tableView = collectAllViews(in: popover).compactMap { $0 as? NSTableView }.first
        #expect(tableView != nil)
        #expect(tableView?.numberOfRows == 4)

        let tipsWhileShown = activeToolTips(in: popover)
        #expect(tipsWhileShown.contains("/tmp"))
        #expect(tipsWhileShown.contains("/var"))
        #expect(tipsWhileShown.contains("/usr"))
        // Selected row 0 shows Pin button tooltip; favorite row 2 shows Unpin button tooltip.
        #expect(tipsWhileShown.contains("Pin favorite (⌘D)"))
        #expect(tipsWhileShown.contains("Unpin favorite (⌘D)"))

        // Invisible / disabled action buttons (row 1 non-favorite unselected folder, row 3 missing file)
        // must NOT carry live tooltips.
        for view in collectAllViews(in: popover) {
            if let button = view as? NSButton, button.alphaValue == 0 || !button.isEnabled {
                #expect(button.toolTip == nil)
            }
        }

        // Moving selection from row 0 -> row 1 transfers Pin action visibility and tooltip cleanly
        // without leaving stale tooltips on newly hidden buttons.
        popover.moveSelection(delta: 1)
        let tipsAfterMove = activeToolTips(in: popover)
        #expect(tipsAfterMove.contains("Pin favorite (⌘D)"))
        for view in collectAllViews(in: popover) {
            if let button = view as? NSButton, button.alphaValue == 0 || !button.isEnabled {
                #expect(button.toolTip == nil)
            }
        }

        // prepareForHide clears tooltips on all rows and their action buttons.
        popover.prepareForHide()
        #expect(activeToolTips(in: popover).isEmpty)

        // prepareForShow restores row tooltips and visible action button tooltips cleanly.
        popover.prepareForShow()
        let restoredTips = activeToolTips(in: popover)
        #expect(restoredTips.contains("/tmp"))
        #expect(restoredTips.contains("Pin favorite (⌘D)"))
        #expect(restoredTips.contains("Unpin favorite (⌘D)"))
        for view in collectAllViews(in: popover) {
            if let button = view as? NSButton, button.alphaValue == 0 || !button.isEnabled {
                #expect(button.toolTip == nil)
            }
        }
    }

    @Test("JumpBarPanel disables inactive-application tooltips by default")
    func jumpBarPanelDisablesInactiveToolTips() {
        let panel = JumpBarPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: DockGeometry.defaultBarHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        #expect(panel.allowsToolTipsWhenApplicationIsInactive == false)
    }
}
