import CoreGraphics
import Testing
@testable import JumpBarCore

@Suite("Multi-Screen Dock Geometry")
struct DockGeometryTests {
    private let primary = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 874)
    )

    private let externalRight = DisplayBounds(
        frame: CGRect(x: 1512, y: -100, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1512, y: -100, width: 2560, height: 1415)
    )

    @Test("Converts AX top-left coordinates to Cocoa bottom-left coordinates accurately")
    func axToCocoaConversion() {
        let cocoa = DockGeometry.axRectToCocoaRect(
            CGRect(x: 100, y: 200, width: 600, height: 400),
            primaryScreenHeight: 1000
        )
        #expect(cocoa == CGRect(x: 100, y: 400, width: 600, height: 400))
    }

    @Test("Docks directly beneath wide ~850pt dialog edge-to-edge and clamps ultra-wide dialogs at 920pt")
    func docksBelowDialogWithClampedWidth() {
        let wechatLikeDialog = CGRect(x: 200, y: 350, width: 850, height: 480)
        let exactLayout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: wechatLikeDialog,
            preferredPosition: .bottom,
            displays: [primary]
        )
        #expect(exactLayout.resolvedSide == .belowDialog)
        #expect(exactLayout.barFrame.width == 850.0)
        #expect(exactLayout.barFrame.minX == wechatLikeDialog.minX)

        let ultraWideDialog = CGRect(x: 100, y: 350, width: 1120, height: 480)
        let layout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: ultraWideDialog,
            preferredPosition: .bottom,
            displays: [primary]
        )

        #expect(layout.resolvedSide == .belowDialog)
        #expect(layout.barFrame.width == DockGeometry.defaultMaxWidth) // clamped to 920
        #expect(layout.barFrame.width == 920.0)
        #expect(layout.barFrame.height == DockGeometry.defaultBarHeight) // locked 42pt
        #expect(layout.barFrame.maxY == ultraWideDialog.minY - DockGeometry.defaultGap)
        #expect(abs(layout.barFrame.midX - ultraWideDialog.midX) <= 1.0)
        #expect(layout.popoverOpensBelowBar == true)
    }

    @Test("Clamps narrow dialogs up to 460pt minimum width")
    func clampsNarrowWidth() {
        let narrowDialog = CGRect(x: 500, y: 400, width: 320, height: 220)
        let layout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: narrowDialog,
            preferredPosition: .bottom,
            displays: [primary]
        )
        #expect(layout.barFrame.width == DockGeometry.defaultMinWidth)
        #expect(layout.barFrame.width == 460.0)
    }

    @Test("Flips automatically above dialog when dialog sits near bottom Dock edge")
    func flipsAboveWhenBottomClamped() {
        let lowDialog = CGRect(x: 400, y: 78, width: 600, height: 420)
        let layout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: lowDialog,
            preferredPosition: .bottom,
            displays: [primary]
        )
        #expect(layout.resolvedSide == .aboveDialog)
        #expect(layout.barFrame.minY == lowDialog.maxY + DockGeometry.defaultGap)
        #expect(layout.popoverOpensBelowBar == false)
    }

    @Test("Handles secondary external displays with negative Y coordinates")
    func multiDisplayPlacement() {
        let dialogOnExternal = CGRect(x: 2200, y: 300, width: 640, height: 500)
        let layout = DockGeometry.calculateDockLayout(
            dialogCocoaFrame: dialogOnExternal,
            preferredPosition: .bottom,
            displays: [primary, externalRight]
        )
        #expect(layout.resolvedSide == .belowDialog)
        #expect(layout.barFrame.width == 640)
        #expect(layout.barFrame.minX >= externalRight.visibleFrame.minX)
        #expect(layout.barFrame.maxX <= externalRight.visibleFrame.maxX)
        #expect(layout.barFrame.maxY == dialogOnExternal.minY - DockGeometry.defaultGap)
    }
}
