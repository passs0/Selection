import AppKit
import SwiftUI

@main
struct SelectionApp: App {
    @NSApplicationDelegateAdaptor(SelectionAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            StatusBarMenuView(
                monitor: appDelegate.monitor,
                onTriggerManual: { appDelegate.triggerManualFromMenu() },
                onPermissionAction: { appDelegate.handlePermissionClick() },
                onOpenSettings: { appDelegate.openSettings() },
                onCheckUpdates: {
                    appDelegate.dismissMenuBarExtraWindow()
                    UpdateChecker.check(repo: "passs0/Selection", appName: "Selection")
                },
                onQuit: { appDelegate.quitApp() }
            )
            .onAppear {
                appDelegate.monitor.refreshAccessibilityStatus()
            }
        } label: {
            Image(systemName: "character.cursor.ibeam")
                .accessibilityLabel("Selection")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class SelectionAppDelegate: NSObject, NSApplicationDelegate {
    let monitor = SelectionMonitor()
    private let panelController = FloatingPanelController()
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()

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

    func dismissMenuBarExtraWindow() {
        if let win = NSApp.keyWindow, win !== settingsWindow {
            win.orderOut(nil)
        }
    }

    func triggerManualFromMenu() {
        dismissMenuBarExtraWindow()
        DispatchQueue.main.async { [weak self] in
            self?.triggerManual()
        }
    }

    @objc private func triggerManual() {
        monitor.triggerManualSelectionAtCursor()
    }

    @objc func handlePermissionClick() {
        dismissMenuBarExtraWindow()
        monitor.refreshAccessibilityStatus()
        if !monitor.isAccessibilityGranted {
            monitor.requestAccessibilityPermission()
        } else {
            openSettings()
        }
    }

    @objc func openSettings() {
        dismissMenuBarExtraWindow()
        let wasVisible = settingsWindow?.isVisible == true
        if settingsWindow == nil {
            let view = SettingsView(monitor: monitor)
            let hosting = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hosting)
            window.title = "Selection Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 480, height: 390))
            window.isReleasedWhenClosed = false
            self.settingsWindow = window
        }
        if !wasVisible, let window = settingsWindow {
            let mouseLoc = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) }) ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                let x = round(vf.midX - window.frame.width / 2)
                let y = round(vf.midY - window.frame.height / 2)
                window.setFrameOrigin(NSPoint(x: x, y: y))
            } else {
                window.center()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func checkForUpdates() {
        UpdateChecker.check(repo: "passs0/Selection", appName: "Selection")
    }

    @objc func quitApp() {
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

private struct StatusBarMenuView: View {
    @Environment(\.dismiss) private var dismiss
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
                dismiss()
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
                dismiss()
                onPermissionAction()
            }

            StatusMenuRow(
                icon: "gearshape",
                title: "Settings…",
                shortcut: "⌘,"
            ) {
                dismiss()
                onOpenSettings()
            }

            StatusMenuRow(
                icon: "arrow.triangle.2.circlepath",
                title: "Check for Updates…"
            ) {
                dismiss()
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
