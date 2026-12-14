import AppKit

// MARK: - Menu Bar Plugin

/// Keep Homecast reachable when the last window closes and the Dock icon hides.
/// The status item shows relay health. Accessory controls live in the main window.
/// AppKit also manages Dock visibility and the camera engine window's level.
@objc(MenuBarPlugin)
public class MenuBarPlugin: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var menu: NSMenu?
    private var isMenuOpen = false
    private weak var statusProvider: AnyObject?

    // Relay connection status for menu bar icon badge
    private enum RelayIconStatus: Equatable {
        case unknown       // No data yet - no dot
        case active        // No dot
        case standby       // Amber dot
        case connecting    // Amber dot
        case disconnected  // Red dot
    }

    private var currentRelayStatus: RelayIconStatus = .unknown
    private var statusDotView: NSView?

    public override init() {
        super.init()
    }

    @objc public func setup(withStatusProvider provider: AnyObject, showWindowOnLaunch: Bool) {
        self.statusProvider = provider

        DispatchQueue.main.async {
            self.createStatusItem()
            self.observeWindowClose()

            if showWindowOnLaunch {
                NSApp.setActivationPolicy(.regular)
            }
        }
    }

    // MARK: - Window & Status Item

    private func observeWindowClose() {
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                let visibleWindows = NSApp.windows.filter {
                    $0.isVisible && $0.className != "NSStatusBarWindow" && !(self?.isEngineWindow($0) ?? false)
                }
                if visibleWindows.isEmpty {
                    self?.hideFromDock()
                }
            }
        }
    }

    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            if let originalImage = NSImage(named: "MenuBarIcon") {
                // Scale to 90% (10% smaller than original)
                let originalSize = originalImage.size
                let scaledWidth = originalSize.width * 0.9
                let scaledHeight = originalSize.height * 0.9

                // The status item centres whatever image it is given, so padding on
                // one side moves the visible glyph towards the other. lockFocus draws
                // with the origin at the bottom-left, so drawing at y = 0 leaves the
                // padding above the glyph and the glyph sits verticalOffset/2 below
                // the centre line — 2px lower than padding the bottom instead.
                let verticalOffset: CGFloat = 2.0
                let finalSize = NSSize(width: scaledWidth, height: scaledHeight + verticalOffset)

                let finalImage = NSImage(size: finalSize)
                finalImage.lockFocus()
                originalImage.draw(
                    in: NSRect(x: 0, y: 0, width: scaledWidth, height: scaledHeight),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
                finalImage.unlockFocus()
                finalImage.isTemplate = true

                button.image = finalImage
            } else {
                button.image = NSImage(systemSymbolName: "house.fill", accessibilityDescription: "Homecast")
                button.image?.isTemplate = true
            }

            // Use action-based menu display instead of permanently assigning menu.
            // Permanent assignment causes the status item to absorb all clicks
            // in its area even when the menu is not visible (Mac Catalyst issue).
            button.setAccessibilityLabel("Homecast")
            button.action = #selector(statusItemClicked)
            button.target = self
        }

        menu = makeMenu()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()

        let openItem = NSMenuItem(title: "Open Homecast", action: #selector(openWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        return menu
    }

    /// Update the colored status dot overlay on the menu bar icon.
    /// The house icon stays as a native template image (proper dark/light mode).
    /// A small colored NSView dot is overlaid on the button for non-normal states.
    private func updateStatusDot() {
        guard let button = statusItem?.button else { return }

        // Remove existing dot
        statusDotView?.removeFromSuperview()
        statusDotView = nil

        // Only show dot for problem states (not active/unknown)
        guard currentRelayStatus != .unknown && currentRelayStatus != .active else { return }

        let dotColor: NSColor = {
            switch currentRelayStatus {
            case .standby, .connecting: return .systemOrange
            case .disconnected: return .systemRed
            default: return .clear
            }
        }()

        let dotDiameter: CGFloat = 6.0
        let dot = NSView(frame: NSRect(
            x: button.bounds.width - dotDiameter - 1,
            y: 2,
            width: dotDiameter,
            height: dotDiameter
        ))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = dotColor.cgColor
        dot.layer?.cornerRadius = dotDiameter / 2

        button.addSubview(dot)
        statusDotView = dot
    }

    /// Called by AppDelegate when WebView reports relay connection status changes.
    @objc public func relayStatusDidChange(connectionState: String, relayStatus: NSNumber?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            let newStatus: RelayIconStatus
            switch connectionState {
            case "connected":
                if let relay = relayStatus?.boolValue {
                    newStatus = relay ? .active : .standby
                } else {
                    newStatus = .active
                }
            case "connecting", "reconnecting":
                newStatus = .connecting
            default:
                newStatus = .disconnected
            }

            guard newStatus != self.currentRelayStatus else { return }
            self.currentRelayStatus = newStatus
            self.updateStatusDot()
        }
    }

    @objc private func statusItemClicked() {
        guard let menu = menu, let button = statusItem?.button else { return }
        // Assign menu only while showing — menuDidClose clears it to prevent
        // the Mac Catalyst bug where the status item absorbs clicks permanently.
        statusItem?.menu = menu
        button.performClick(nil)
    }

    // MARK: - NSMenuDelegate

    public func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    public func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        // Clear menu from status item to prevent click absorption (Mac Catalyst)
        DispatchQueue.main.async { [weak self] in
            if !(self?.isMenuOpen ?? false) {
                self?.statusItem?.menu = nil
            }
        }
    }

    // MARK: - Actions

    @objc private func openWindow() {
        showInDock()
        NSApplication.shared.activate(ignoringOtherApps: true)

        if let provider = statusProvider {
            let selector = NSSelectorFromString("showWindow")
            if provider.responds(to: selector) {
                _ = provider.perform(selector)
            }
        }

        DispatchQueue.main.async {
            for window in NSApplication.shared.windows {
                if window.canBecomeKey, !self.isEngineWindow(window) {
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                }
            }
        }
    }

    @objc private func quitApp() {
        // Suspend the UIKit side first, then terminate
        if let provider = statusProvider {
            let selector = NSSelectorFromString("quitApp")
            if provider.responds(to: selector) {
                _ = provider.perform(selector)
            }
        }
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Camera engine window

    /// The title the relay gives its engine window. Mirrors
    /// `CameraEngine.windowTitle` in the app; the plugin cannot import it.
    private static let engineWindowTitle = "Homecast Camera Engine"

    private func isEngineWindow(_ window: NSWindow) -> Bool {
        window.title == MenuBarPlugin.engineWindowTitle
    }

    /// Make the engine window invisible to the user and impossible to close,
    /// while keeping it ordered in so the window server keeps compositing it.
    /// Below the desktop is the one level that is both invisible and
    /// capturable — `alphaValue = 0` captures black, and parking off-screen
    /// leaves a 40px sliver macOS insists on.
    @objc public func configureEngineWindow() {
        guard let window = NSApp.windows.first(where: isEngineWindow) else {
            print("[MenuBarPlugin] engine window not found yet")
            return
        }
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary, .fullScreenNone]
        window.styleMask.remove([.closable, .miniaturizable, .resizable])
        window.isExcludedFromWindowsMenu = true
        window.hidesOnDeactivate = false
        window.orderBack(nil)
        print("[MenuBarPlugin] engine window configured: level=\(window.level.rawValue) visible=\(window.isVisible)")
    }

    /// Take the engine window off screen: this Mac is not a cloud-managed
    /// relay. Ordered out rather than closed — closing a Catalyst scene's
    /// window from AppKit is what "close" on the UI window does, and that only
    /// hides it too, with less certainty about what UIKit thinks happened.
    /// `configureEngineWindow` orders it back if the verdict changes.
    @objc public func closeEngineWindow() {
        guard let window = NSApp.windows.first(where: isEngineWindow) else {
            print("[MenuBarPlugin] closeEngineWindow: no engine window")
            return
        }
        window.orderOut(nil)
        print("[MenuBarPlugin] engine window ordered out: visible=\(window.isVisible)")
    }

    @objc public func showInDock() {
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.regular)
        }
    }

    @objc public func hideFromDock() {
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    deinit {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
    }
}
