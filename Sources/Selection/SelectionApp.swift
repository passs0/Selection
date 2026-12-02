import AppKit
import SwiftUI

@main
@MainActor
final class SelectionApp: NSObject, NSApplicationDelegate {
    private let monitor = SelectionMonitor()
    private let panelController = FloatingPanelController()
    private var statusItem: NSStatusItem?
    private var statusPopover: NSPopover?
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
            button.action = #selector(toggleStatusPopover)
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: StatusBarMenuView(
                monitor: monitor,
                onTriggerManual: { [weak self] in
                    self?.closeStatusPopover()
                    DispatchQueue.main.async {
                        self?.triggerManual()
                    }
                },
                onPermissionAction: { [weak self] in
                    self?.closeStatusPopover()
                    self?.handlePermissionClick()
                },
                onOpenSettings: { [weak self] in
                    self?.closeStatusPopover()
                    self?.openSettings()
                },
                onQuit: { [weak self] in
                    self?.closeStatusPopover()
                    self?.quitApp()
                }
            )
        )
        self.statusPopover = popover
        self.statusItem = item
    }

    @objc private func toggleStatusPopover() {
        guard let popover = statusPopover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            monitor.refreshAccessibilityStatus()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func closeStatusPopover() {
        statusPopover?.performClose(nil)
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

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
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

private struct StatusBarMenuView: View {
    @ObservedObject var monitor: SelectionMonitor
    @AppStorage("autoShowEnabled") private var autoShowEnabled: Bool = true
    var onTriggerManual: () -> Void
    var onPermissionAction: () -> Void
    var onOpenSettings: () -> Void
    var onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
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
        .padding(8)
        .frame(minWidth: 270)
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

                Spacer(minLength: 12)

                if isChecked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.09 : 0))
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
