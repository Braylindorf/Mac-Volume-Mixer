import AppKit

/// Computes the screen-space frame for the menu bar panel.
///
/// Anchors the panel centered under the status item, pins its top edge beneath the menu bar,
/// and clamps cleanly to the active screen's visible frame across multi-display setups,
/// notched displays, auto-hidden menu bars, and full-screen spaces.
enum PanelPositioner {
    /// Vertical gap between the bottom of the menu bar and the top of the panel.
    static let menuBarGap: CGFloat = 6
    /// Minimum margin from screen edges (left, right, bottom, and auto-hidden top).
    static let screenEdgeMargin: CGFloat = 8
    /// Transparent margin between the window's edges and the glass it hosts, leaving room
    /// for the shadow the UI draws (`MixerUI` `Metrics.shadowReach`). Every frame below is a WINDOW frame; the gaps and margins
    /// above are measured to the GLASS, so the insets are added back here.
    static let contentInsets = NSEdgeInsets(top: 6, left: 40, bottom: 56, right: 40)

    struct AnchorContext: Sendable {
        let statusItemRect: CGRect?
        let screenFrame: CGRect
        let visibleFrame: CGRect
        let safeAreaTopInset: CGFloat
        let backingScaleFactor: CGFloat
    }

    @MainActor
    static func context(for statusItem: NSStatusItem) -> AnchorContext? {
        let button = statusItem.button
        let buttonWindow = button?.window

        var statusItemRect: CGRect?
        if let button, let buttonWindow {
            let rectInWindow = button.convert(button.bounds, to: nil)
            let rectOnScreen = buttonWindow.convertToScreen(rectInWindow)
            if rectOnScreen.width > 0 && rectOnScreen.height > 0 {
                statusItemRect = rectOnScreen
            }
        }

        // Prefer the screen holding the status item button, then the screen under the cursor,
        // then the main/first screen.
        let screen: NSScreen? = {
            if let buttonScreen = buttonWindow?.screen {
                return buttonScreen
            }
            if let rect = statusItemRect,
               let matching = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) {
                return matching
            }
            let mouseLocation = NSEvent.mouseLocation
            if let cursorScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
                return cursorScreen
            }
            return NSScreen.main ?? NSScreen.screens.first
        }()

        guard let screen else { return nil }

        return AnchorContext(
            statusItemRect: statusItemRect,
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTopInset: screen.safeAreaInsets.top,
            backingScaleFactor: max(screen.backingScaleFactor, 1)
        )
    }

    /// Computes a full panel frame for `panelSize` anchored under the status item.
    static func frame(for panelSize: CGSize, in context: AnchorContext) -> CGRect {
        let width = max(panelSize.width, 1)
        let height = max(panelSize.height, 1)

        let screenFrame = context.screenFrame
        let visibleFrame = context.visibleFrame

        // Determine if the status item is currently on-screen (not pushed off-top by an
        // auto-hidden menu bar or hidden behind a full-screen bar).
        let isStatusItemVisibleOnScreen: Bool
        if let rect = context.statusItemRect {
            let horizontallyInScreen = rect.midX >= screenFrame.minX && rect.midX <= screenFrame.maxX
            let nearTopOfScreen = rect.minY <= screenFrame.maxY + 1 && rect.minY >= screenFrame.maxY - 80
            isStatusItemVisibleOnScreen = horizontallyInScreen && nearTopOfScreen
        } else {
            isStatusItemVisibleOnScreen = false
        }

        // Top edge (maxY): directly under the status item when visible, otherwise safely
        // below the top edge / notch safe area.
        let safeTopCeiling = min(visibleFrame.maxY, screenFrame.maxY - context.safeAreaTopInset)
        let topY: CGFloat
        if isStatusItemVisibleOnScreen, let rect = context.statusItemRect {
            // Clamp so a slightly misplaced menu bar window never clips into the notch.
            topY = min(rect.minY, safeTopCeiling) - menuBarGap + contentInsets.top
        } else {
            topY = safeTopCeiling - screenEdgeMargin + contentInsets.top
        }

        // Horizontal position: centered on the status item when horizontally on this screen,
        // otherwise aligned near the top-right where menu bar extras live.
        let idealX: CGFloat
        if let rect = context.statusItemRect,
           rect.midX >= screenFrame.minX && rect.midX <= screenFrame.maxX {
            idealX = rect.midX - width / 2
        } else {
            idealX = visibleFrame.maxX - width - screenEdgeMargin
        }

        let minX = visibleFrame.minX + screenEdgeMargin - contentInsets.left
        let maxX = max(minX, visibleFrame.maxX - width - screenEdgeMargin + contentInsets.right)
        let clampedX = min(max(idealX, minX), maxX)

        // Pin top edge at `topY`, clamping bottom above the Dock / screen bottom.
        let minY = visibleFrame.minY + screenEdgeMargin - contentInsets.bottom
        let clampedY = max(topY - height, minY)

        let scale = context.backingScaleFactor
        let alignedX = (clampedX * scale).rounded() / scale
        let alignedY = (clampedY * scale).rounded() / scale

        return CGRect(x: alignedX, y: alignedY, width: width, height: height)
    }

    /// Computes an updated frame when the panel's intrinsic size changes while already open,
    /// keeping the current top edge (`pinnedTopY`) rock-steady and clamping within `visibleFrame`.
    static func resizedFrame(
        for newSize: CGSize,
        pinnedTopY: CGFloat,
        currentCenterX: CGFloat,
        in context: AnchorContext
    ) -> CGRect {
        let width = max(newSize.width, 1)
        let height = max(newSize.height, 1)
        let visibleFrame = context.visibleFrame

        let minX = visibleFrame.minX + screenEdgeMargin - contentInsets.left
        let maxX = max(minX, visibleFrame.maxX - width - screenEdgeMargin + contentInsets.right)
        let clampedX = min(max(currentCenterX - width / 2, minX), maxX)

        let minY = visibleFrame.minY + screenEdgeMargin - contentInsets.bottom
        let clampedY = max(pinnedTopY - height, minY)

        let scale = context.backingScaleFactor
        let alignedX = (clampedX * scale).rounded() / scale
        let alignedY = (clampedY * scale).rounded() / scale

        return CGRect(x: alignedX, y: alignedY, width: width, height: height)
    }
}
