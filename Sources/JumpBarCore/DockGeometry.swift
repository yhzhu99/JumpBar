import CoreGraphics
import Foundation

/// Screen bounds representation in global Cocoa coordinates (origin bottom-left of primary display).
public struct DisplayBounds: Equatable, Sendable {
    public let frame: CGRect
    public let visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Computed placement for the docked compact bar and its optional expandable results popover.
public struct DockLayout: Equatable, Sendable {
    public enum ResolvedSide: Equatable, Sendable {
        case belowDialog
        case aboveDialog
    }

    public let barFrame: CGRect
    public let resolvedSide: ResolvedSide
    public let popoverOpensBelowBar: Bool

    public init(barFrame: CGRect, resolvedSide: ResolvedSide, popoverOpensBelowBar: Bool) {
        self.barFrame = barFrame
        self.resolvedSide = resolvedSide
        self.popoverOpensBelowBar = popoverOpensBelowBar
    }

    /// Computes the full panel frame when expanded to show `popoverHeight` points of results.
    public func expandedPanelFrame(popoverHeight: CGFloat, gap: CGFloat = 4.0) -> CGRect {
        guard popoverHeight > 0 else { return barFrame }
        let totalHeight = barFrame.height + gap + popoverHeight
        if popoverOpensBelowBar {
            return CGRect(
                x: barFrame.origin.x,
                y: barFrame.origin.y - gap - popoverHeight,
                width: barFrame.width,
                height: totalHeight
            )
        } else {
            return CGRect(
                x: barFrame.origin.x,
                y: barFrame.origin.y,
                width: barFrame.width,
                height: totalHeight
            )
        }
    }
}

/// Multi-display-aware coordinate conversion and companion bar docking geometry calculator.
public enum DockGeometry {
    public static let defaultBarHeight: CGFloat = 42.0
    public static let defaultMinWidth: CGFloat = 460.0
    public static let defaultMaxWidth: CGFloat = 920.0
    public static let defaultGap: CGFloat = 6.0
    public static let defaultEdgeMargin: CGFloat = 8.0
    /// Fits exactly 7 × 44pt two-line rows + insets + footer with zero bottom-row clipping.
    public static let defaultPopoverHeight: CGFloat = 352.0

    /// Converts an Accessibility frame (Quartz top-left origin on primary screen, +Y down)
    /// into a Cocoa frame (bottom-left origin on primary screen, +Y up).
    public static func axRectToCocoaRect(_ axRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: axRect.origin.x,
            y: primaryScreenHeight - axRect.origin.y - axRect.size.height,
            width: axRect.size.width,
            height: axRect.size.height
        )
    }

    /// Calculates the docked compact bar frame and popover direction for a dialog frame on multi-screen setups.
    public static func calculateDockLayout(
        dialogCocoaFrame: CGRect,
        preferredPosition: DockPosition,
        displays: [DisplayBounds],
        barHeight: CGFloat = defaultBarHeight,
        minWidth: CGFloat = defaultMinWidth,
        maxWidth: CGFloat = defaultMaxWidth,
        gap: CGFloat = defaultGap,
        edgeMargin: CGFloat = defaultEdgeMargin,
        expectedPopoverHeight: CGFloat = defaultPopoverHeight
    ) -> DockLayout {
        let activeDisplay = findBestDisplay(for: dialogCocoaFrame, displays: displays)

        // Clamp bar width cleanly to [minWidth, maxWidth] and never wider than visible screen.
        let screenMaxWidth: CGFloat
        if let activeDisplay {
            screenMaxWidth = max(240.0, activeDisplay.visibleFrame.width - edgeMargin * 2)
        } else {
            screenMaxWidth = maxWidth
        }
        let clampedWidth = min(max(dialogCocoaFrame.width, minWidth), min(maxWidth, screenMaxWidth))

        // Horizontally center under/over dialog, then clamp inside display visibleFrame.
        var originX = dialogCocoaFrame.midX - clampedWidth / 2.0
        if let activeDisplay {
            let minX = activeDisplay.visibleFrame.minX + edgeMargin
            let maxX = activeDisplay.visibleFrame.maxX - clampedWidth - edgeMargin
            if maxX >= minX {
                originX = min(max(originX, minX), maxX)
            } else {
                originX = activeDisplay.visibleFrame.minX
            }
        }

        let belowY = dialogCocoaFrame.minY - gap - barHeight
        let aboveY = dialogCocoaFrame.maxY + gap

        let resolvedSide: DockLayout.ResolvedSide
        var originY: CGFloat

        if let activeDisplay {
            let vis = activeDisplay.visibleFrame
            let fitsBelow = belowY >= (vis.minY + edgeMargin)
            let fitsAbove = (aboveY + barHeight) <= (vis.maxY - edgeMargin)

            switch preferredPosition {
            case .bottom:
                if fitsBelow {
                    resolvedSide = .belowDialog
                    originY = belowY
                } else if fitsAbove {
                    resolvedSide = .aboveDialog
                    originY = aboveY
                } else {
                    resolvedSide = .belowDialog
                    originY = max(vis.minY + edgeMargin, belowY)
                }
            case .top:
                if fitsAbove {
                    resolvedSide = .aboveDialog
                    originY = aboveY
                } else if fitsBelow {
                    resolvedSide = .belowDialog
                    originY = belowY
                } else {
                    resolvedSide = .aboveDialog
                    originY = min(vis.maxY - edgeMargin - barHeight, aboveY)
                }
            }
        } else {
            switch preferredPosition {
            case .bottom:
                resolvedSide = .belowDialog
                originY = belowY
            case .top:
                resolvedSide = .aboveDialog
                originY = aboveY
            }
        }

        // Determine whether the expandable results popover has room below the compact bar
        // or should open upward above the bar.
        let popoverOpensBelow: Bool
        if let activeDisplay {
            let vis = activeDisplay.visibleFrame
            let spaceBelowBar = originY - vis.minY - edgeMargin
            let spaceAboveBar = vis.maxY - (originY + barHeight) - edgeMargin
            let minimumComfort = min(expectedPopoverHeight, 180.0)

            if resolvedSide == .belowDialog {
                if spaceBelowBar >= minimumComfort {
                    popoverOpensBelow = true
                } else if spaceAboveBar > spaceBelowBar {
                    popoverOpensBelow = false
                } else {
                    popoverOpensBelow = true
                }
            } else {
                // Docked above dialog: open upward if room exists so it never covers the dialog,
                // otherwise fall back to below the bar.
                if spaceAboveBar >= minimumComfort {
                    popoverOpensBelow = false
                } else {
                    popoverOpensBelow = true
                }
            }
        } else {
            popoverOpensBelow = (resolvedSide == .belowDialog)
        }

        let barFrame = CGRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: clampedWidth.rounded(),
            height: barHeight
        )
        return DockLayout(
            barFrame: barFrame,
            resolvedSide: resolvedSide,
            popoverOpensBelowBar: popoverOpensBelow
        )
    }

    /// Computes maximum safe popover height given the current bar layout and screen bounds.
    public static func maxPopoverHeight(
        for layout: DockLayout,
        displays: [DisplayBounds],
        preferredMaxHeight: CGFloat = defaultPopoverHeight,
        gap: CGFloat = 4.0,
        edgeMargin: CGFloat = defaultEdgeMargin
    ) -> CGFloat {
        guard let display = findBestDisplay(for: layout.barFrame, displays: displays) else {
            return preferredMaxHeight
        }
        let vis = display.visibleFrame
        let available: CGFloat
        if layout.popoverOpensBelowBar {
            available = layout.barFrame.minY - vis.minY - gap - edgeMargin
        } else {
            available = vis.maxY - layout.barFrame.maxY - gap - edgeMargin
        }
        return max(120.0, min(preferredMaxHeight, floor(available)))
    }

    /// Selects the display with the largest intersection area with `rect`, falling back to nearest center.
    public static func findBestDisplay(for rect: CGRect, displays: [DisplayBounds]) -> DisplayBounds? {
        guard !displays.isEmpty else { return nil }
        var bestByArea: (display: DisplayBounds, area: CGFloat)?
        for display in displays {
            let intersection = display.frame.intersection(rect)
            if !intersection.isNull && !intersection.isEmpty {
                let area = intersection.width * intersection.height
                if bestByArea == nil || area > bestByArea!.area {
                    bestByArea = (display, area)
                }
            }
        }
        if let bestByArea {
            return bestByArea.display
        }

        let rectCenter = CGPoint(x: rect.midX, y: rect.midY)
        return displays.min { lhs, rhs in
            let dl = hypot(lhs.frame.midX - rectCenter.x, lhs.frame.midY - rectCenter.y)
            let dr = hypot(rhs.frame.midX - rectCenter.x, rhs.frame.midY - rectCenter.y)
            return dl < dr
        }
    }
}
