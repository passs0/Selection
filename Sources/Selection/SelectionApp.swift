import AppKit
import SwiftUI

@main
@MainActor
final class SelectionApp: NSObject, NSApplicationDelegate {
    private let monitor = SelectionMonitor()
    private let panelController = FloatingPanelController()
    private var statusItem: NSStatusItem?
    private var statusMenuController: StatusMenuPanelController?
    private var settingsWindow: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = SelectionApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        setupStatusItem()

        let autoShow = UserDefaults.standard.object(forKey: "autoShowEnabled") as? Bool ?? true
        monitor.setEnabled(autoShow)

        monitor.onSelectionDetected = { [weak self] event in
            self?.panelController.show(for: event)
        }
        monitor.onSelectionMoved = { [weak self] anchor, rect in
            self?.panelController.updatePosition(anchor: anchor, selectionRect: rect)
        }
        monitor.onScrollVisibilityChanged = { [weak self] visible in
            self?.panelController.setScrollVisible(visible)
        }
        panelController.onRequestShowAXMenu = { [weak self] in
            self?.monitor.performAXShowMenu() ?? false
        }
        monitor.onDismissRequested = { [weak self] in
            self?.panelController.dismiss()
        }
        monitor.isPanelVisible = { [weak self] in
            self?.panelController.isVisible == true
        }
        monitor.start()

        if !monitor.isAccessibilityGranted {
            openSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "character.cursor.ibeam", accessibilityDescription: "Selection")
            button.target = self
            button.action = #selector(toggleStatusMenu)
        }

        statusMenuController = StatusMenuPanelController(
            monitor: monitor,
            onTriggerManual: { [weak self] in
                self?.statusMenuController?.dismiss()
                DispatchQueue.main.async {
                    self?.triggerManual()
                }
            },
            onPermissionAction: { [weak self] in
                self?.statusMenuController?.dismiss()
                self?.handlePermissionClick()
            },
            onOpenSettings: { [weak self] in
                self?.statusMenuController?.dismiss()
                self?.openSettings()
            },
            onCheckUpdates: { [weak self] in
                self?.statusMenuController?.dismiss()
                UpdateChecker.check(repo: "passs0/Selection", appName: "Selection")
            },
            onQuit: { [weak self] in
                self?.statusMenuController?.dismiss()
                self?.quitApp()
            }
        )
        self.statusItem = item
    }

    @objc private func toggleStatusMenu() {
        guard let button = statusItem?.button, let controller = statusMenuController else { return }
        if controller.isVisible {
            controller.dismiss()
        } else {
            monitor.refreshAccessibilityStatus()
            controller.show(relativeTo: button)
        }
    }

    @objc private func triggerManual() {
        monitor.triggerManualSelectionAtCursor()
    }

    @objc private func handlePermissionClick() {
        monitor.refreshAccessibilityStatus()
        if !monitor.isAccessibilityGranted {
            monitor.requestAccessibilityPermission()
        } else {
            openSettings()
        }
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let view = SettingsView(monitor: monitor)
            let hosting = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hosting)
            window.title = "Selection Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.center()
            window.isReleasedWhenClosed = false
            self.settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func checkForUpdates() {
        UpdateChecker.check(repo: "passs0/Selection", appName: "Selection")
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        appMenu.addItem(updateItem)
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Selection", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Selection", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}

@MainActor
private final class StatusMenuPanelController {
    private let panel: NSPanel
    private let hostingView: NSHostingView<StatusBarMenuView>
    private weak var anchorButton: NSStatusBarButton?
    private var clickOutsideMonitor: Any?
    private var keyMonitor: Any?
    private var appActivateObserver: NSObjectProtocol?

    var isVisible: Bool { panel.isVisible }

    init(
        monitor: SelectionMonitor,
        onTriggerManual: @escaping () -> Void,
        onPermissionAction: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onCheckUpdates: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        let rootView = StatusBarMenuView(
            monitor: monitor,
            onTriggerManual: onTriggerManual,
            onPermissionAction: onPermissionAction,
            onOpenSettings: onOpenSettings,
            onCheckUpdates: onCheckUpdates,
            onQuit: onQuit
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingView = hosting

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .popUpMenu
        p.acceptsMouseMovedEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.contentView = hosting
        self.panel = p
    }

    func show(relativeTo button: NSStatusBarButton) {
        anchorButton = button
        button.highlight(true)
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        let buttonFrame = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
        let screen = NSScreen.screens.first(where: { $0.frame.contains(buttonFrame.origin) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // Align panel's visible left edge with the status item button, keeping 20pt glass padding
        var originX = buttonFrame.minX - 20
        originX = max(visibleFrame.minX - 12, min(originX, visibleFrame.maxX - size.width + 12))
        let originY = buttonFrame.minY - size.height + 16

        panel.setFrame(NSRect(x: round(originX), y: round(originY), width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        installMonitors()
    }

    func dismiss() {
        removeMonitors()
        anchorButton?.highlight(false)
        anchorButton = nil
        panel.orderOut(nil)
    }

    private func installMonitors() {
        removeMonitors()
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let loc = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                if let btn = self.anchorButton,
                   let btnFrame = btn.window?.convertToScreen(btn.convert(btn.bounds, to: nil)),
                   btnFrame.contains(loc) {
                    return
                }
                let visiblePanelFrame = self.panel.frame.insetBy(dx: 20, dy: 20)
                if !visiblePanelFrame.contains(loc) {
                    self.dismiss()
                }
            }
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                Task { @MainActor [weak self] in
                    self?.dismiss()
                }
            }
        }
        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.panel.isVisible == true {
                    self?.dismiss()
                }
            }
        }
    }

    private func removeMonitors() {
        if let m = clickOutsideMonitor { NSEvent.removeMonitor(m); clickOutsideMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let o = appActivateObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); appActivateObserver = nil }
    }
}

private struct StatusBarMenuView: View {
    @ObservedObject var monitor: SelectionMonitor
    @AppStorage("autoShowEnabled") private var autoShowEnabled: Bool = true
    var onTriggerManual: () -> Void
    var onPermissionAction: () -> Void
    var onOpenSettings: () -> Void
    var onCheckUpdates: () -> Void
    var onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Selection")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 4)

            Divider()
                .padding(.vertical, 3)
                .padding(.horizontal, 6)

            StatusMenuRow(
                icon: "cursorarrow.click",
                title: "Auto-Show on Text Selection",
                isChecked: autoShowEnabled
            ) {
                autoShowEnabled.toggle()
                monitor.setEnabled(autoShowEnabled)
            }

            StatusMenuRow(
                icon: "text.viewfinder",
                title: "Show Bar for Selection / Clipboard"
            ) {
                onTriggerManual()
            }

            Divider()
                .padding(.vertical, 4)
                .padding(.horizontal, 6)

            StatusMenuRow(
                icon: monitor.isAccessibilityGranted ? "checkmark.shield" : "hand.raised",
                iconColor: monitor.isAccessibilityGranted ? .green : .orange,
                title: monitor.isAccessibilityGranted
                    ? "\(SelectionMonitor.permissionDisplayName): Granted"
                    : "Grant \(SelectionMonitor.permissionDisplayName)..."
            ) {
                onPermissionAction()
            }

            StatusMenuRow(
                icon: "gearshape",
                title: "Settings…",
                shortcut: "⌘,"
            ) {
                onOpenSettings()
            }

            StatusMenuRow(
                icon: "arrow.triangle.2.circlepath",
                title: "Check for Updates…"
            ) {
                onCheckUpdates()
            }

            Divider()
                .padding(.vertical, 4)
                .padding(.horizontal, 6)

            StatusMenuRow(
                icon: "power",
                title: "Quit Selection",
                shortcut: "⌘Q"
            ) {
                onQuit()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(minWidth: 276)
        .fixedSize()
        .background {
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                VibrancyNSView(cornerRadius: 18, isCapsule: false)
            }
        }
        .padding(20)
        .fixedSize()
        .environment(\.controlActiveState, .active)
    }
}

private struct StatusMenuRow: View {
    let icon: String
    var iconColor: Color? = nil
    let title: String
    var isChecked: Bool = false
    var shortcut: String? = nil
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(iconColor ?? .secondary)
                    .frame(width: 18)

                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: 16)

                if isChecked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.09 : 0))
            }
        }
        .buttonStyle(.plain)
        .overlay {
            AlwaysActiveTrackingView { hovering in
                isHovered = hovering
            }
        }
    }
}
