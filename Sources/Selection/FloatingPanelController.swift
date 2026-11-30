import AppKit
import SwiftUI

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FloatingPanelController: NSObject {
    private var panel: NonActivatingPanel?
    private var hostingView: NSHostingView<ActionMenuView>?
    private let state = PopoverState()
    var onRequestShowAXMenu: (() -> Bool)?
    private var lastAnchor: NSPoint = .zero
    private var lastSelectionRect: NSRect?
    private var lastSelectionCenter: NSPoint = .zero
    private var isScrollHidden: Bool = false
    private var visibilityGeneration: Int = 0

    var isVisible: Bool { panel?.isVisible == true }

    override init() {
        super.init()
        state.onRequestResize = { [weak self] in
            DispatchQueue.main.async {
                self?.resizePanelKeepingAnchor()
            }
        }
        state.onDismiss = { [weak self] in
            self?.dismiss(immediate: true)
        }
        state.onShowNativeMenu = { [weak self] in
            self?.showNativeContextMenu()
        }
    }

    func show(for event: TextSelectionEvent) {
        isScrollHidden = false
        state.reset(
            text: event.text,
            bundleID: event.frontmostBundleID,
            isInsertionMode: event.isInsertionMode,
            isEditable: event.isEditable
        )
        lastAnchor = event.anchorPoint
        lastSelectionRect = event.selectionRect
        if let rect = event.selectionRect {
            lastSelectionCenter = NSPoint(x: rect.midX, y: rect.midY)
        } else {
            lastSelectionCenter = NSPoint(x: event.anchorPoint.x, y: event.anchorPoint.y + 10)
        }

        if panel == nil {
            createPanel()
        }

        resizePanelKeepingAnchor(initialShow: true)
        visibilityGeneration += 1
        let gen = visibilityGeneration
        panel?.alphaValue = 1
        panel?.orderFrontRegardless()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.visibilityGeneration == gen, !self.isScrollHidden else { return }
            self.state.isPresented = true
        }
    }

    func updatePosition(anchor: NSPoint, selectionRect: NSRect?) {
        guard let panel else { return }
        lastAnchor = anchor
        lastSelectionRect = selectionRect
        if let rect = selectionRect {
            lastSelectionCenter = NSPoint(x: rect.midX, y: rect.midY)
        } else {
            lastSelectionCenter = NSPoint(x: anchor.x, y: anchor.y + 10)
        }
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main
        if let visibleFrame = screen?.visibleFrame,
           anchor.y < visibleFrame.minY - 8 || anchor.y > visibleFrame.maxY + 8 {
            panel.orderOut(nil)
            return
        }
        if !isScrollHidden, !panel.isVisible {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
        movePanelKeepingSize()
    }

    func setScrollVisible(_ visible: Bool) {
        guard let panel else { return }
        if visible {
            isScrollHidden = false
            visibilityGeneration += 1
            let gen = visibilityGeneration
            if !panel.isVisible {
                state.isPresented = false
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.visibilityGeneration == gen, !self.isScrollHidden else { return }
                self.state.isPresented = true
            }
        } else {
            guard !isScrollHidden else { return }
            isScrollHidden = true
            guard panel.isVisible else { return }
            visibilityGeneration += 1
            let gen = visibilityGeneration
            state.isPresented = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self, weak panel] in
                guard let self, self.visibilityGeneration == gen, self.isScrollHidden else { return }
                panel?.orderOut(nil)
            }
        }
    }

    func dismiss(immediate: Bool = false) {
        isScrollHidden = false
        visibilityGeneration += 1
        let gen = visibilityGeneration
        state.isPresented = false
        guard let panel, panel.isVisible else { return }
        if immediate {
            panel.orderOut(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self, weak panel] in
            guard let self, self.visibilityGeneration == gen else { return }
            panel?.orderOut(nil)
        }
    }

    private func createPanel() {
        let contentView = ActionMenuView(state: state)
        let hosting = NSHostingView(rootView: contentView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor

        let panel = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 60),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.contentView = hosting

        self.hostingView = hosting
        self.panel = panel
    }

    private func resizePanelKeepingAnchor(initialShow: Bool = false) {
        guard let panel, let hosting = hostingView else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        let screen = NSScreen.screens.first(where: { $0.frame.contains(lastAnchor) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX = lastAnchor.x - size.width / 2
        // Account for 32pt transparent shadow padding around the glass surface
        var originY = lastAnchor.y - size.height + 24
        if originY < visibleFrame.minY - 24 {
            let selectionTop = lastSelectionRect?.maxY ?? (lastAnchor.y + 18)
            originY = selectionTop - 24
        }

        originX = max(visibleFrame.minX - 24, min(originX, visibleFrame.maxX - size.width + 24))
        originY = max(visibleFrame.minY - 24, min(originY, visibleFrame.maxY - size.height + 24))

        panel.setFrame(NSRect(x: originX, y: originY, width: size.width, height: size.height), display: true)
    }

    private func movePanelKeepingSize() {
        guard let panel else { return }
        let size = panel.frame.size
        let screen = NSScreen.screens.first(where: { $0.frame.contains(lastAnchor) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX = lastAnchor.x - size.width / 2
        var originY = lastAnchor.y - size.height + 24
        if originY < visibleFrame.minY - 24 {
            let selectionTop = lastSelectionRect?.maxY ?? (lastAnchor.y + 18)
            originY = selectionTop - 24
        }

        originX = max(visibleFrame.minX - 24, min(originX, visibleFrame.maxX - size.width + 24))
        originY = max(visibleFrame.minY - 24, min(originY, visibleFrame.maxY - size.height + 24))

        let newOrigin = NSPoint(x: round(originX), y: round(originY))
        if panel.frame.origin != newOrigin {
            panel.setFrameOrigin(newOrigin)
        }
    }

    // MARK: - Native App Context Menu (Right-Click)

    private func showNativeContextMenu() {
        panel?.orderOut(nil)

        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let originalPoint = CGEvent(source: nil)?.location
        let selectionCGPoint = CGPoint(x: lastSelectionCenter.x, y: primaryHeight - lastSelectionCenter.y)
        let cgPoint: CGPoint
        if lastSelectionRect != nil,
           let originalPoint,
           hypot(selectionCGPoint.x - originalPoint.x, selectionCGPoint.y - originalPoint.y) < 300 {
            cgPoint = selectionCGPoint
        } else {
            cgPoint = originalPoint ?? selectionCGPoint
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            guard let source = CGEventSource(stateID: .hidSystemState),
                  let rightDown = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: cgPoint, mouseButton: .right),
                  let rightUp = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: cgPoint, mouseButton: .right) else {
                return
            }
            rightDown.post(tap: .cghidEventTap)
            rightUp.post(tap: .cghidEventTap)
            if let originalPoint {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) {
                    CGWarpMouseCursorPosition(originalPoint)
                }
            }
        }
    }
}
