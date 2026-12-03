import AppKit
import ApplicationServices

struct TextSelectionEvent: Equatable {
    let text: String
    let anchorPoint: NSPoint // AppKit screen coordinates (bottom-left origin)
    let selectionRect: NSRect? // AppKit screen coordinates if available
    let frontmostBundleID: String?
    let isInsertionMode: Bool
    let isEditable: Bool

    init(
        text: String,
        anchorPoint: NSPoint,
        selectionRect: NSRect?,
        frontmostBundleID: String?,
        isInsertionMode: Bool = false,
        isEditable: Bool = false
    ) {
        self.text = text
        self.anchorPoint = anchorPoint
        self.selectionRect = selectionRect
        self.frontmostBundleID = frontmostBundleID
        self.isInsertionMode = isInsertionMode
        self.isEditable = isEditable
    }
}

@MainActor
final class SelectionMonitor: ObservableObject {
    @Published var isAccessibilityGranted: Bool = AXIsProcessTrusted()

    var onSelectionDetected: ((TextSelectionEvent) -> Void)?
    var onSelectionMoved: ((NSPoint, NSRect?) -> Void)?
    var onScrollVisibilityChanged: ((Bool) -> Void)?
    var onDismissRequested: (() -> Void)?
    var isPanelVisible: (() -> Bool)?

    private var mouseDownMonitor: Any?
    private var mouseUpMonitor: Any?
    private var keyDownMonitor: Any?
    private var scrollMonitor: Any?
    private var permissionTimer: Timer?

    private var mouseDownLocation: NSPoint?
    private var mouseDownDragChangeCount: Int = 0
    private var mouseDownWindowFrame: NSRect?
    private var mouseDownWasNonTextChrome: Bool = false
    private var isEnabled: Bool = true
    private var pendingWorkItem: DispatchWorkItem?
    private var scrollSettleWorkItem: DispatchWorkItem?
    private var isReadingSelection = false
    private var lastTrackedElement: AXUIElement?
    private var lastTrackedUsesMarkerRange: Bool = false
    private var lastTrackedAnchor: NSPoint?
    private var lastTrackedPID: pid_t?
    private var lastTrackedWindowFrame: NSRect?
    private var axTypingObserver: AXObserver?
    private var lastTrackedClipRect: NSRect?
    private var lastScrollAXQueryTime: TimeInterval = 0
    private let axScrollQueue = DispatchQueue(label: "com.selection.ax-scroll", qos: .userInteractive)
    private var isScrollQueryInFlight = false

    func start() {
        refreshAccessibilityStatus()

        if !isAccessibilityGranted {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.refreshAccessibilityStatus()
                    if self.isAccessibilityGranted {
                        self.permissionTimer?.invalidate()
                        self.permissionTimer = nil
                    }
                }
            }
        }

        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            let dragCount = NSPasteboard(name: .drag).changeCount
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.mouseDownLocation = loc
                self.mouseDownDragChangeCount = dragCount
                self.mouseDownWindowFrame = nil
                self.mouseDownWasNonTextChrome = false
                if !self.isClickInsideOurWindows(loc) {
                    self.clearTracking()
                    self.onDismissRequested?()
                    if self.isAccessibilityGranted,
                       let frontApp = NSWorkspace.shared.frontmostApplication,
                       frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
                        let winFrame = self.readFrontmostWindowFrame(for: frontApp)
                        self.mouseDownWindowFrame = winFrame
                        self.mouseDownWasNonTextChrome = self.isNonTextDragTarget(at: loc, frontApp: frontApp, windowFrame: winFrame)
                    }
                }
            }
        }

        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            let clickCount = event.clickCount
            let upLocation = NSEvent.mouseLocation
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let dragCount = NSPasteboard(name: .drag).changeCount
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                if self.isClickInsideOurWindows(upLocation) { return }
                // Ignore drag-and-drop operations (files, images, links, etc.)
                if dragCount != self.mouseDownDragChangeCount { return }
                // Ignore if user is holding Cmd/Ctrl/Opt while clicking (e.g. Cmd+click link)
                if !modifiers.isDisjoint(with: [.command, .control, .option]) { return }

                let dragDistance: CGFloat
                if let down = self.mouseDownLocation {
                    dragDistance = hypot(upLocation.x - down.x, upLocation.y - down.y)
                } else {
                    dragDistance = 0
                }

                // Trigger on drag-select, double/triple-click, or single-click in an empty text box
                if dragDistance > 6 || clickCount >= 2 {
                    if dragDistance > 6 {
                        if self.mouseDownWasNonTextChrome { return }
                        if let downWin = self.mouseDownWindowFrame,
                           let frontApp = NSWorkspace.shared.frontmostApplication,
                           let upWin = self.readFrontmostWindowFrame(for: frontApp),
                           downWin != upWin {
                            return
                        }
                    }
                    let anchorFallback: NSPoint
                    if dragDistance > 6, let down = self.mouseDownLocation {
                        anchorFallback = NSPoint(
                            x: (down.x + upLocation.x) / 2,
                            y: min(down.y, upLocation.y) - 4
                        )
                    } else {
                        anchorFallback = NSPoint(x: upLocation.x, y: upLocation.y - 8)
                    }
                    self.scheduleSelectionRead(mouseLocation: anchorFallback)
                } else if clickCount == 1 {
                    self.scheduleEmptyTextBoxCheck(mouseLocation: upLocation)
                }
            }
        }

        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            guard let self else { return }
            guard self.isPanelVisible?() == true || self.lastTrackedElement != nil else { return }

            if let trackedPID = self.lastTrackedPID,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != trackedPID {
                return
            }
            let mouseLoc = NSEvent.mouseLocation
            if let winFrame = self.lastTrackedWindowFrame, !winFrame.contains(mouseLoc) {
                return
            }

            guard self.lastTrackedElement != nil else {
                self.clearTracking()
                self.onDismissRequested?()
                return
            }

            // iOS-style scroll behavior: fade out immediately on scroll, then reappear once scrolling settles
            self.onScrollVisibilityChanged?(false)

            self.scrollSettleWorkItem?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                guard let self, let el = self.lastTrackedElement else { return }
                self.syncTrackedBoundsAsync(from: el, checkOcclusion: true)
            }
            self.scrollSettleWorkItem = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: settle)
        }

        keyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Global shortcut: Option + Space (49) or Cmd + Shift + E (14)
            if (modifiers == .option && keyCode == 49) || (modifiers == [.command, .shift] && keyCode == 14) {
                self.triggerManualSelectionAtCursor()
                return
            }
            self.pendingWorkItem?.cancel()
            self.pendingWorkItem = nil
            guard self.isPanelVisible?() == true else { return }
            self.clearTracking()
            self.onDismissRequested?()
        }
    }

    private func clearTracking() {
        stopTypingObserver()
        scrollSettleWorkItem?.cancel()
        scrollSettleWorkItem = nil
        lastTrackedElement = nil
        lastTrackedUsesMarkerRange = false
        lastTrackedAnchor = nil
        lastTrackedPID = nil
        lastTrackedWindowFrame = nil
        lastTrackedClipRect = nil
    }

    private func startTypingObserver(pid: pid_t, element: AXUIElement) {
        stopTypingObserver()
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<SelectionMonitor>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                guard monitor.isPanelVisible?() == true else { return }
                monitor.clearTracking()
                monitor.onDismissRequested?()
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(observer, element, kAXValueChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axTypingObserver = observer
    }

    private func stopTypingObserver() {
        if let observer = axTypingObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            axTypingObserver = nil
        }
    }

    private func syncTrackedBoundsAsync(from element: AXUIElement, checkOcclusion: Bool) {
        if !checkOcclusion && isScrollQueryInFlight { return }
        guard let pid = lastTrackedPID else { return }
        let usesMarker = lastTrackedUsesMarkerRange
        let clipRect = lastTrackedClipRect ?? lastTrackedWindowFrame
        let ownPID = ProcessInfo.processInfo.processIdentifier
        isScrollQueryInFlight = true

        axScrollQueue.async { [weak self] in
            guard let self else { return }
            let rect = Self.readBoundsFastStatic(from: element, useMarkerRange: usesMarker)
            var visible = false
            if let rect {
                let inClip = clipRect.map { $0.intersects(rect) } ?? true
                if inClip && checkOcclusion {
                    let center = NSPoint(x: rect.midX, y: rect.midY)
                    let windowOccluded = Self.isPointOccludedByAnotherWindow(center, ownerPID: pid, ownPID: ownPID)
                    let siblingOccluded = !usesMarker && Self.isPointOccludedBySiblingElement(center, ownerPID: pid, trackedElement: element)
                    visible = !windowOccluded && !siblingOccluded
                } else {
                    visible = inClip
                }
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScrollQueryInFlight = false
                guard self.lastTrackedElement != nil else { return }
                guard visible, let rect else {
                    self.onScrollVisibilityChanged?(false)
                    return
                }
                let anchor = NSPoint(x: rect.midX, y: rect.minY)
                self.lastTrackedAnchor = anchor
                self.onSelectionMoved?(anchor, rect)
                self.onScrollVisibilityChanged?(true)
            }
        }
    }

    func stop() {
        if let m = mouseDownMonitor { NSEvent.removeMonitor(m); mouseDownMonitor = nil }
        if let m = mouseUpMonitor { NSEvent.removeMonitor(m); mouseUpMonitor = nil }
        if let m = keyDownMonitor { NSEvent.removeMonitor(m); keyDownMonitor = nil }
        if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
        permissionTimer?.invalidate()
        permissionTimer = nil
        pendingWorkItem?.cancel()
        clearTracking()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            onDismissRequested?()
        }
    }

    static var permissionDisplayName: String {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            return "System & App Protection Override"
        }
        return "Accessibility"
    }

    func refreshAccessibilityStatus() {
        isAccessibilityGranted = AXIsProcessTrusted()
    }

    func requestAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        let urls = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                break
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshAccessibilityStatus()
        }
    }

    func triggerManualSelectionAtCursor() {
        let mouseLocation = NSEvent.mouseLocation
        readSelectionWithFallback(mouseLocation: mouseLocation, allowClipboardFallback: true)
    }

    func performAXShowMenu() -> Bool {
        if let el = lastTrackedElement,
           AXUIElementPerformAction(el, kAXShowMenuAction as CFString) == .success {
            return true
        }
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let appEl = AXUIElementCreateApplication(frontApp.processIdentifier)
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let focused = focusedRef {
                if AXUIElementPerformAction(focused as! AXUIElement, kAXShowMenuAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    private func scheduleSelectionRead(mouseLocation: NSPoint) {
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshAccessibilityStatus()
            guard self.isAccessibilityGranted else { return }
            self.readSelectionWithFallback(mouseLocation: mouseLocation, allowClipboardFallback: false)
        }
        pendingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: item)
    }

    private func scheduleEmptyTextBoxCheck(mouseLocation: NSPoint) {
        pendingWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshAccessibilityStatus()
            guard self.isAccessibilityGranted else { return }
            if let insertionEvent = self.readEmptyEditableTextBox(fallbackPoint: mouseLocation) {
                self.onSelectionDetected?(insertionEvent)
            }
        }
        pendingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: item)
    }

    private func readSelectionWithFallback(mouseLocation: NSPoint, allowClipboardFallback: Bool) {
        guard !isReadingSelection else { return }
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return
        }

        clearTracking()
        let windowFrame = readFrontmostWindowFrame(for: frontApp)

        // 1. Try Accessibility API first (instant, no pasteboard touch)
        if isAccessibilityGranted, let axEvent = readFrontmostAXSelection(frontApp: frontApp, fallbackPoint: mouseLocation) {
            lastTrackedPID = frontApp.processIdentifier
            lastTrackedWindowFrame = windowFrame
            if let el = lastTrackedElement {
                lastTrackedClipRect = Self.computeAncestorClipRect(from: el) ?? windowFrame
            } else {
                lastTrackedClipRect = windowFrame
            }
            onSelectionDetected?(axEvent)
            return
        }

        // 1b. If triggered manually (e.g. shortcut) inside an empty/editable text box, show insertion pill
        if allowClipboardFallback, isAccessibilityGranted,
           let insertionEvent = readEmptyEditableTextBox(fallbackPoint: mouseLocation, requireEmptyValue: false) {
            onSelectionDetected?(insertionEvent)
            return
        }

        // 2. Fallback: simulate Cmd+C and restore pasteboard (only if Copy is actually enabled
        // and the focused element doesn't already expose an empty AXSelectedText!)
        if isAccessibilityGranted && isCopyEnabled(for: frontApp) &&
           (allowClipboardFallback || !focusedElementHasEmptyAXSelection(for: frontApp)) {
            isReadingSelection = true
            readSelectionViaCopyFallback(frontApp: frontApp, mouseLocation: mouseLocation) { [weak self] copiedEvent in
                guard let self else { return }
                self.isReadingSelection = false
                if let copiedEvent {
                    if let resolved = self.findLiveBoundsElement(for: frontApp, near: copiedEvent.anchorPoint) {
                        self.lastTrackedElement = resolved.element
                        self.lastTrackedUsesMarkerRange = resolved.usesMarkerRange
                        self.lastTrackedAnchor = NSPoint(x: resolved.rect.midX, y: resolved.rect.minY)
                        self.lastTrackedPID = frontApp.processIdentifier
                        self.lastTrackedWindowFrame = windowFrame
                        self.lastTrackedClipRect = Self.computeAncestorClipRect(from: resolved.element) ?? windowFrame
                        self.onSelectionDetected?(TextSelectionEvent(
                            text: copiedEvent.text,
                            anchorPoint: NSPoint(x: resolved.rect.midX, y: resolved.rect.minY),
                            selectionRect: resolved.rect,
                            frontmostBundleID: copiedEvent.frontmostBundleID
                        ))
                    } else {
                        self.lastTrackedElement = nil
                        self.lastTrackedAnchor = copiedEvent.anchorPoint
                        self.lastTrackedPID = frontApp.processIdentifier
                        self.lastTrackedWindowFrame = windowFrame
                        self.onSelectionDetected?(copiedEvent)
                    }
                } else if allowClipboardFallback,
                          let existing = NSPasteboard.general.string(forType: .string),
                          !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.lastTrackedElement = nil
                    self.lastTrackedAnchor = mouseLocation
                    self.lastTrackedPID = frontApp.processIdentifier
                    self.lastTrackedWindowFrame = windowFrame
                    self.onSelectionDetected?(TextSelectionEvent(
                        text: existing,
                        anchorPoint: mouseLocation,
                        selectionRect: nil,
                        frontmostBundleID: frontApp.bundleIdentifier
                    ))
                }
            }
        } else if allowClipboardFallback,
                  let existing = NSPasteboard.general.string(forType: .string),
                  !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastTrackedElement = nil
            lastTrackedAnchor = mouseLocation
            lastTrackedPID = frontApp.processIdentifier
            lastTrackedWindowFrame = windowFrame
            onSelectionDetected?(TextSelectionEvent(
                text: existing,
                anchorPoint: mouseLocation,
                selectionRect: nil,
                frontmostBundleID: frontApp.bundleIdentifier
            ))
        }
    }

    private func isClickInsideOurWindows(_ point: NSPoint) -> Bool {
        for window in NSApp.windows where window.isVisible {
            if window.frame.contains(point) {
                return true
            }
        }
        return false
    }

    private func readFrontmostAXSelection(frontApp: NSRunningApplication, fallbackPoint: NSPoint) -> TextSelectionEvent? {
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)

        // Enable accessibility tree in Chromium / Electron / Safari web views
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        // Try focused element first
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedElement = focusedRef {
            let axElement = focusedElement as! AXUIElement
            if let event = extractSelectedText(from: axElement, bundleID: frontApp.bundleIdentifier, fallbackPoint: fallbackPoint) {
                return event
            }
        }

        // Try element at mouse position
        if let primaryHeight = NSScreen.screens.first?.frame.height {
            let axX = Float(fallbackPoint.x)
            let axY = Float(primaryHeight - fallbackPoint.y)
            var hitRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(appElement, axX, axY, &hitRef) == .success,
               let hitElement = hitRef {
                if let event = extractSelectedText(from: hitElement, bundleID: frontApp.bundleIdentifier, fallbackPoint: fallbackPoint) {
                    return event
                }
            }
        }

        return nil
    }

    private func readEmptyEditableTextBox(fallbackPoint: NSPoint, requireEmptyValue: Bool = true) -> TextSelectionEvent? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }
        let el = focused as! AXUIElement

        var roleRef: CFTypeRef?
        let role = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success)
            ? (roleRef as? String)
            : nil
        let isTextRole = role.map { ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains($0) } ?? false
        guard isTextRole else { return nil }

        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let enabled = enabledRef as? Bool, !enabled {
            return nil
        }

        var valueSettableRef = DarwinBoolean(false)
        let valueSettable = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &valueSettableRef) == .success && valueSettableRef.boolValue
        var selSettableRef = DarwinBoolean(false)
        let selSettable = AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &selSettableRef) == .success && selSettableRef.boolValue
        var editableRef: CFTypeRef?
        let isAXEditable = (AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &editableRef) == .success) && ((editableRef as? Bool) == true)
        guard valueSettable || selSettable || isAXEditable else { return nil }

        // Ensure there is no active text selection
        var selectedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
           let sel = selectedRef as? String,
           !sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }

        let elFrame = Self.readElementFrameStatic(el)
        if requireEmptyValue {
            // Only trigger when the click actually landed inside this text field's bounds
            guard let elFrame,
                  elFrame.insetBy(dx: -2, dy: -2).contains(fallbackPoint) else {
                return nil
            }

            // Reject if the click hit an overlaid non-text control (e.g. Clear/Send button, sidebar row)
            if let primaryHeight = Self.primaryScreenHeightStatic() {
                let axX = Float(fallbackPoint.x)
                let axY = Float(primaryHeight - fallbackPoint.y)
                var hitRef: AXUIElement?
                if AXUIElementCopyElementAtPosition(appElement, axX, axY, &hitRef) == .success,
                   let hitEl = hitRef {
                    var hitRoleRef: CFTypeRef?
                    let hitRole = (AXUIElementCopyAttributeValue(hitEl, kAXRoleAttribute as CFString, &hitRoleRef) == .success)
                        ? (hitRoleRef as? String)
                        : nil
                    let nonTextInteractiveRoles: Set<String> = [
                        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox",
                        "AXRadioButton", "AXLink", "AXMenuItem", "AXDisclosureTriangle",
                        "AXTab", "AXSlider", "AXToolbar", "AXRow", "AXCell", "AXOutline"
                    ]
                    if let hitRole, nonTextInteractiveRoles.contains(hitRole) {
                        return nil
                    }
                }
            }

            var valRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &valRef) == .success,
               let str = valRef as? String,
               !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
        }

        let resolved = resolveSelectionBounds(from: el)
        let validRect: NSRect?
        if let r = resolved?.rect,
           hypot(r.midX - fallbackPoint.x, r.midY - fallbackPoint.y) < 420 {
            validRect = r
        } else {
            validRect = nil
        }

        // For single-line/compact text fields (e.g. address bars, search fields), anchor below
        // the text field frame so the pill never overlaps the input box or focus ring.
        let anchor: NSPoint
        if let elFrame, elFrame.height <= 56 {
            let anchorX = validRect?.midX ?? fallbackPoint.x
            anchor = NSPoint(x: anchorX, y: elFrame.minY - 4)
        } else {
            anchor = validRect.map { NSPoint(x: $0.midX, y: $0.minY - 6) }
                ?? NSPoint(x: fallbackPoint.x, y: fallbackPoint.y - 16)
        }

        lastTrackedPID = frontApp.processIdentifier
        lastTrackedWindowFrame = readFrontmostWindowFrame(for: frontApp)
        lastTrackedElement = resolved?.element
        lastTrackedUsesMarkerRange = resolved?.usesMarkerRange ?? false
        lastTrackedAnchor = anchor
        lastTrackedClipRect = resolved.flatMap { Self.computeAncestorClipRect(from: $0.element) } ?? lastTrackedWindowFrame
        startTypingObserver(pid: frontApp.processIdentifier, element: el)

        return TextSelectionEvent(
            text: "",
            anchorPoint: anchor,
            selectionRect: validRect,
            frontmostBundleID: frontApp.bundleIdentifier,
            isInsertionMode: true
        )
    }

    private func findLiveBoundsElement(for frontApp: NSRunningApplication, near fallbackPoint: NSPoint) -> (element: AXUIElement, rect: NSRect, usesMarkerRange: Bool)? {
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let el = focused as! AXUIElement
            if let resolved = resolveSelectionBounds(from: el),
               hypot(resolved.rect.midX - fallbackPoint.x, resolved.rect.midY - fallbackPoint.y) < 420 {
                return resolved
            }
        }
        return nil
    }

    private func extractSelectedText(from element: AXUIElement, bundleID: String?, fallbackPoint: NSPoint) -> TextSelectionEvent? {
        var selectedTextRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selectedTextRef) == .success,
              let selectedText = selectedTextRef as? String else {
            return nil
        }

        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let resolved = resolveSelectionBounds(from: element)
        // Reject bogus AX bounds (e.g. (0,0) or far away from where the user selected)
        let validResolved: (element: AXUIElement, rect: NSRect, usesMarkerRange: Bool)?
        if let r = resolved,
           hypot(r.rect.midX - fallbackPoint.x, r.rect.midY - fallbackPoint.y) < 420 {
            validResolved = r
        } else {
            validResolved = nil
        }
        let anchor = validResolved.map { NSPoint(x: $0.rect.midX, y: $0.rect.minY) } ?? fallbackPoint
        lastTrackedElement = validResolved?.element
        lastTrackedUsesMarkerRange = validResolved?.usesMarkerRange ?? false
        lastTrackedAnchor = anchor
        let editable = isEditableElement(element)
        if editable, let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            startTypingObserver(pid: pid, element: element)
        }

        return TextSelectionEvent(
            text: selectedText,
            anchorPoint: anchor,
            selectionRect: validResolved?.rect,
            frontmostBundleID: bundleID,
            isInsertionMode: false,
            isEditable: editable
        )
    }

    private func isEditableElement(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue {
            return true
        }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role) {
            return true
        }
        return false
    }

    private func resolveSelectionBounds(from element: AXUIElement) -> (element: AXUIElement, rect: NSRect, usesMarkerRange: Bool)? {
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let el = current else { break }

            if let rect = readBoundsFast(from: el, useMarkerRange: false) {
                return (el, rect, false)
            }
            if let rect = readBoundsFast(from: el, useMarkerRange: true) {
                return (el, rect, true)
            }

            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let parent = parentRef {
                current = (parent as! AXUIElement)
            } else {
                break
            }
        }
        return nil
    }

    private func readBoundsFast(from el: AXUIElement, useMarkerRange: Bool) -> NSRect? {
        Self.readBoundsFastStatic(from: el, useMarkerRange: useMarkerRange)
    }

    nonisolated private static func readBoundsFastStatic(from el: AXUIElement, useMarkerRange: Bool) -> NSRect? {
        if !useMarkerRange {
            var rangeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
               let rangeValue = rangeRef {
                var boundsRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    el,
                    kAXBoundsForRangeParameterizedAttribute as CFString,
                    rangeValue,
                    &boundsRef
                ) == .success, let boundsValue = boundsRef {
                    return convertAXRectValueStatic(boundsValue)
                }
            }
            return nil
        } else {
            var markerRangeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, "AXSelectedTextMarkerRange" as CFString, &markerRangeRef) == .success,
               let markerRange = markerRangeRef {
                var boundsRef: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    el,
                    "AXBoundsForTextMarkerRange" as CFString,
                    markerRange,
                    &boundsRef
                ) == .success, let boundsValue = boundsRef {
                    return convertAXRectValueStatic(boundsValue)
                }
            }
            return nil
        }
    }

    nonisolated private static func computeAncestorClipRect(from element: AXUIElement) -> NSRect? {
        var clipRect: NSRect?
        var current: AXUIElement? = element
        for _ in 0..<10 {
            guard let el = current else { break }
            var roleRef: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success)
                ? (roleRef as? String)
                : nil

            if let role, ["AXScrollArea", "AXWebArea", "AXSplitGroup", "AXWindow", "AXSheet", "AXPopover"].contains(role),
               let frame = readElementFrameStatic(el) {
                clipRect = clipRect.map { $0.intersection(frame) } ?? frame
            }

            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let parent = parentRef {
                current = (parent as! AXUIElement)
            } else {
                break
            }
        }
        return clipRect
    }

    nonisolated private static func readElementFrameStatic(_ element: AXUIElement) -> NSRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var axPos = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &axPos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &axSize),
              axSize.width > 0, axSize.height > 0,
              let primaryHeight = primaryScreenHeightStatic() else {
            return nil
        }
        let appKitY = primaryHeight - axPos.y - axSize.height
        return NSRect(x: axPos.x, y: appKitY, width: axSize.width, height: axSize.height)
    }

    nonisolated private static func isPointOccludedByAnotherWindow(_ appKitPoint: NSPoint, ownerPID: pid_t, ownPID: pid_t) -> Bool {
        guard let primaryHeight = primaryScreenHeightStatic(),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let cgPoint = CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if pid == ownPID { continue }
            if pid == ownerPID {
                // Reached the owner app's frontmost window at this point — not occluded by a higher window
                if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                   rect.contains(cgPoint) {
                    return false
                }
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.05 { continue }
            if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               rect.contains(cgPoint) {
                return true
            }
        }
        return false
    }

    nonisolated private static func isPointOccludedBySiblingElement(_ appKitPoint: NSPoint, ownerPID: pid_t, trackedElement: AXUIElement) -> Bool {
        guard let primaryHeight = primaryScreenHeightStatic() else { return false }
        let appElement = AXUIElementCreateApplication(ownerPID)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appElement, Float(appKitPoint.x), Float(primaryHeight - appKitPoint.y), &hitRef) == .success,
              let hit = hitRef else {
            return false
        }
        if CFEqual(hit, trackedElement) { return false }
        // Check if hit is a descendant of trackedElement
        var current: AXUIElement? = hit
        for _ in 0..<20 {
            guard let el = current else { break }
            if CFEqual(el, trackedElement) { return false }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let parent = parentRef {
                current = (parent as! AXUIElement)
            } else {
                break
            }
        }
        // Check if hit is an ancestor of trackedElement (e.g. AXScrollArea / AXWebArea)
        current = trackedElement
        for _ in 0..<20 {
            guard let el = current else { break }
            if CFEqual(el, hit) { return false }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
               let parent = parentRef {
                current = (parent as! AXUIElement)
            } else {
                break
            }
        }
        return true
    }

    nonisolated private static func primaryScreenHeightStatic() -> CGFloat? {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    private func convertAXRectValue(_ value: CFTypeRef) -> NSRect? {
        Self.convertAXRectValueStatic(value)
    }

    nonisolated private static func convertAXRectValueStatic(_ value: CFTypeRef) -> NSRect? {
        var axRect = CGRect.zero
        guard AXValueGetValue(value as! AXValue, .cgRect, &axRect),
              axRect.origin.x.isFinite, axRect.origin.y.isFinite,
              axRect.width.isFinite, axRect.height.isFinite,
              axRect.width > 0 || axRect.height > 0,
              !(axRect.origin.x == 0 && axRect.origin.y == 0) else {
            return nil
        }
        guard let primaryHeight = primaryScreenHeightStatic() else { return nil }
        let appKitY = primaryHeight - axRect.origin.y - axRect.size.height
        return NSRect(x: axRect.origin.x, y: appKitY, width: axRect.size.width, height: axRect.size.height)
    }

    private func readFrontmostWindowFrame(for frontApp: NSRunningApplication) -> NSRect? {
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winElement = winRef else {
            return nil
        }
        let window = winElement as! AXUIElement
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var axPos = CGPoint.zero
        var axSize = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &axPos),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &axSize),
              axSize.width > 0, axSize.height > 0,
              let primaryHeight = NSScreen.screens.first?.frame.height else {
            return nil
        }
        let appKitY = primaryHeight - axPos.y - axSize.height
        return NSRect(x: axPos.x, y: appKitY, width: axSize.width, height: axSize.height)
    }

    private func isNonTextDragTarget(at appKitPoint: NSPoint, frontApp: NSRunningApplication, windowFrame: NSRect?) -> Bool {
        if let windowFrame {
            // Clicking on the window resize border (within 8pt of edge) or outside the window
            if !windowFrame.insetBy(dx: 8, dy: 8).contains(appKitPoint) {
                return true
            }
        }
        guard let primaryHeight = Self.primaryScreenHeightStatic() else { return false }
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appElement, Float(appKitPoint.x), Float(primaryHeight - appKitPoint.y), &hitRef) == .success,
              let hitEl = hitRef else {
            return false
        }
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(hitEl, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String else {
            return false
        }
        let nonTextChromeRoles: Set<String> = [
            "AXScrollBar", "AXValueIndicator", "AXSplitter", "AXGrowArea",
            "AXButton", "AXSlider", "AXTab", "AXToolbar", "AXTitleBar",
            "AXImage", "AXRow", "AXCell", "AXOutline", "AXTable", "AXList",
            "AXMenuBar", "AXMenu", "AXCheckBox", "AXRadioButton",
            "AXPopUpButton", "AXDisclosureTriangle"
        ]
        return nonTextChromeRoles.contains(role)
    }

    private func focusedElementHasEmptyAXSelection(for frontApp: NSRunningApplication) -> Bool {
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return false
        }
        let el = focused as! AXUIElement
        var selectedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
              let sel = selectedRef as? String else {
            return false
        }
        return sel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isCopyEnabled(for frontApp: NSRunningApplication) -> Bool {
        // Never send Cmd+C fallback in Finder (avoids copying files or beeping on file drag-and-drop)
        if frontApp.bundleIdentifier == "com.apple.finder" {
            return false
        }

        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            return false
        }

        var topItemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar as! AXUIElement, kAXChildrenAttribute as CFString, &topItemsRef) == .success,
              let topItems = topItemsRef as? [AXUIElement] else {
            return false
        }

        for topItem in topItems {
            var subMenusRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(topItem, kAXChildrenAttribute as CFString, &subMenusRef) == .success,
                  let subMenus = subMenusRef as? [AXUIElement] else {
                continue
            }
            for subMenu in subMenus {
                var itemsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(subMenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                      let items = itemsRef as? [AXUIElement] else {
                    continue
                }
                for item in items {
                    var cmdCharRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &cmdCharRef) == .success,
                       let cmdChar = cmdCharRef as? String,
                       cmdChar.uppercased() == "C" {
                        var modifiersRef: CFTypeRef?
                        let hasOnlyCmd: Bool
                        if AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &modifiersRef) == .success,
                           let mod = modifiersRef as? Int {
                            hasOnlyCmd = (mod == 0) // 0 = Command only in AXMenuItemCmdModifiers
                        } else {
                            hasOnlyCmd = true
                        }
                        if hasOnlyCmd {
                            var enabledRef: CFTypeRef?
                            if AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                               let enabled = enabledRef as? Bool {
                                return enabled
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    private func readSelectionViaCopyFallback(
        frontApp: NSRunningApplication,
        mouseLocation: NSPoint,
        completion: @escaping (TextSelectionEvent?) -> Void
    ) {
        let pb = NSPasteboard.general
        let previousChangeCount = pb.changeCount
        let savedItems: [[NSPasteboard.PasteboardType: Data]] = (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }

        // Send Cmd+C (virtualKey 8 = 'c')
        guard let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false) else {
            completion(nil)
            return
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            let newChangeCount = pb.changeCount
            guard newChangeCount != previousChangeCount,
                  let copiedText = pb.string(forType: .string),
                  !copiedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                completion(nil)
                return
            }

            // Restore previous pasteboard contents
            pb.clearContents()
            if !savedItems.isEmpty {
                let restored: [NSPasteboardItem] = savedItems.map { dict in
                    let item = NSPasteboardItem()
                    for (type, data) in dict {
                        item.setData(data, forType: type)
                    }
                    return item
                }
                pb.writeObjects(restored)
            }

            completion(TextSelectionEvent(
                text: copiedText,
                anchorPoint: mouseLocation,
                selectionRect: nil,
                frontmostBundleID: frontApp.bundleIdentifier
            ))
        }
    }
}
