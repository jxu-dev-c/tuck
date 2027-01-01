import AppKit

/// Owns Tuck's two status items and the hide/show behavior.
///
/// Layout, left to right: `[hidden items…] [│ divider] [‹ arrow] [shown items…]`.
/// Collapsing widens the divider to `collapsedLength`, which pushes everything to its left off-screen.
@MainActor
final class MenuBarController {
    private static let arrowName = "TuckArrow"
    private static let dividerName = "TuckDivider"
    private static var collapsedLength: CGFloat {
        guard let widest = NSScreen.screens.map(\.frame.width).max() else { return 10_000 }
        return max(500, min(widest * 2, 10_000))
    }

    private let arrow: NSStatusItem
    private let divider: NSStatusItem
    private let dividerHeight: NSLayoutConstraint?
    private var rehideTimer: Timer?
    /// While > 0 (e.g. Settings is open) the section stays expanded and auto-rehide is suspended.
    private var holdCount = 0
    private var wasCollapsedBeforeHold = false
    private var outsideClickMonitor: Any?
    private var hasShownGuardAlert = false

    private(set) var isCollapsed = false
    var onOpenSettings: (() -> Void)?
    var isMonitoringOutsideClicks: Bool { outsideClickMonitor != nil }

    /// Places the arrow at the far right (just left of the system items) with the divider beside it,
    /// so everything else starts out hidden.
    static func seedInitialPositions() {
        let defaults = UserDefaults.standard
        defaults.set(0, forKey: "NSStatusItem Preferred Position \(arrowName)")
        defaults.set(1, forKey: "NSStatusItem Preferred Position \(dividerName)")
        defaults.set(true, forKey: "NSStatusItem Visible \(arrowName)")
        defaults.set(true, forKey: "NSStatusItem Visible \(dividerName)")
    }

    init() {
        let bar = NSStatusBar.system
        divider = bar.statusItem(withLength: NSStatusItem.variableLength)
        divider.autosaveName = Self.dividerName
        arrow = bar.statusItem(withLength: NSStatusItem.variableLength)
        arrow.autosaveName = Self.arrowName

        // Only the status item's width is needed to displace icons. Hiding its parent
        // still lets AppKit allocate full-width button surfaces on redraw.
        dividerHeight = divider.button?.heightAnchor.constraint(equalToConstant: bar.thickness)
        dividerHeight?.priority = .init(999)
        dividerHeight?.isActive = true
        if let button = divider.button {
            button.image = Self.dividerImage
            button.appearsDisabled = true
            button.setAccessibilityLabel("Tuck divider")
            button.toolTip = "⌘-drag items left of this divider to hide them"
        }
        if let button = arrow.button {
            button.target = self
            button.action = #selector(arrowClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateArrowImage()
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(outsideClickSettingChanged),
            name: Settings.rehideOnOutsideClickDidChangeNotification, object: nil)
        updateOutsideClickMonitor()
    }

    @objc private func screenParametersChanged() {
        guard isCollapsed else { return }
        let length = Self.collapsedLength
        if divider.length != length { divider.length = length }
    }

    func restoreSavedState() {
        guard Settings.isCollapsed else { return }
        // Status item windows get their final frames shortly after launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.collapse()
        }
    }

    // MARK: Frames (CoreGraphics global coordinates, top-left origin; same space as AX)

    var dividerFrame: CGRect? { Self.cgFrame(of: divider) }
    var arrowFrame: CGRect? { Self.cgFrame(of: arrow) }

    private static func cgFrame(of item: NSStatusItem) -> CGRect? {
        guard let frame = item.button?.window?.frame,
              let primaryHeight = NSScreen.screens.first?.frame.height else { return nil }
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    // MARK: Expand / collapse

    func toggle() {
        if isCollapsed { expand(autoRehide: true) } else { collapse() }
    }

    func expand(autoRehide: Bool) {
        if isCollapsed {
            divider.length = NSStatusItem.variableLength
            dividerHeight?.constant = NSStatusBar.system.thickness
            divider.button?.isHidden = false
            isCollapsed = false
            updateArrowImage()
        }
        if holdCount == 0 {
            Settings.isCollapsed = false
        }
        updateOutsideClickMonitor()
        if autoRehide { scheduleRehide() }
    }

    func collapse() {
        cancelRehide()
        guard holdCount == 0, !isCollapsed else { return }
        guard dividerIsLeftOfArrow() else {
            showGuardAlert()
            return
        }
        removeOutsideClickMonitor()
        divider.button?.isHidden = true
        dividerHeight?.constant = 0
        divider.length = Self.collapsedLength
        isCollapsed = true
        Settings.isCollapsed = true
        updateArrowImage()
    }

    /// Keeps items revealed until a matching `endHold()`.
    func beginHold() {
        if holdCount == 0 {
            wasCollapsedBeforeHold = isCollapsed
        }
        holdCount += 1
        cancelRehide()
        removeOutsideClickMonitor()
        expand(autoRehide: false)
    }

    func endHold() {
        guard holdCount > 0 else { return }
        holdCount -= 1
        guard holdCount == 0 else { return }
        if wasCollapsedBeforeHold {
            collapse()
        } else {
            Settings.isCollapsed = false
            updateOutsideClickMonitor()
            scheduleRehide()
        }
    }

    @objc private func outsideClickSettingChanged() {
        updateOutsideClickMonitor()
    }

    private func updateOutsideClickMonitor() {
        guard !isCollapsed, holdCount == 0, Settings.rehideOnOutsideClick else {
            removeOutsideClickMonitor()
            return
        }
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleOutsideClick()
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    func handleOutsideClick() {
        guard !isCollapsed, holdCount == 0, Settings.rehideOnOutsideClick else { return }
        guard !shouldDeferRehide() else { return }
        collapse()
    }

    private func dividerIsLeftOfArrow() -> Bool {
        guard let d = divider.button?.window?.frame, let a = arrow.button?.window?.frame else { return false }
        return d.maxX <= a.minX + 1
    }

    private func showGuardAlert() {
        guard !hasShownGuardAlert else { return }
        hasShownGuardAlert = true
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Move the divider left of the arrow"
        alert.informativeText = "Hold ⌘ and drag the thin │ divider so it sits to the left of Tuck's arrow. Items to the left of the divider are the ones that get hidden."
        alert.runModal()
    }

    // MARK: Auto-rehide (one-shot timer; nothing runs while idle)

    private func scheduleRehide(after delay: TimeInterval = Settings.autoRehideDelay) {
        cancelRehide()
        guard delay > 0, holdCount == 0 else { return }
        rehideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.rehideTimerFired() }
        }
        rehideTimer?.tolerance = 0.5
    }

    private func cancelRehide() {
        rehideTimer?.invalidate()
        rehideTimer = nil
    }

    private func rehideTimerFired() {
        rehideTimer = nil
        if shouldDeferRehide() {
            scheduleRehide(after: 2)
        } else {
            collapse()
        }
    }

    /// Don't yank items away while the user is in the menu bar or a menu is open.
    private func shouldDeferRehide() -> Bool {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            let barHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
            if mouse.y >= screen.frame.maxY - barHeight { return true }
        }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return Self.hasOpenMenuOrPopover(in: windows)
    }

    static func hasOpenMenuOrPopover(in windows: [[String: Any]]) -> Bool {
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        return windows.contains { window in
            guard let layer = window[kCGWindowLayer as String] as? Int else { return false }
            if layer == menuLevel { return true }
            // Status-item popovers (NSPopover) are presented at kCGStatusWindowLevel (25) and extend
            // below the menu bar strip, whereas regular status item tiles are <= menu bar height.
            if layer == statusLevel,
               let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
               let bounds = CGRect(dictionaryRepresentation: boundsDict) {
                return bounds.height > 50
            }
            return false
        }
    }

    // MARK: Arrow

    @objc private func arrowClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showArrowMenu()
        } else if event.modifierFlags.contains(.option) {
            onOpenSettings?()
        } else {
            toggle()
        }
    }

    private func showArrowMenu() {
        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: isCollapsed ? "Show Hidden Items" : "Hide Items", action: #selector(menuToggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(menuSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Tuck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        arrow.menu = menu
        arrow.button?.performClick(nil)
        arrow.menu = nil
    }

    @objc private func menuToggle() { toggle() }
    @objc private func menuSettings() { onOpenSettings?() }

    private func updateArrowImage() {
        let name = isCollapsed ? "chevron.left" : "chevron.right"
        let label = isCollapsed ? "Show hidden menu bar items" : "Hide menu bar items"
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        arrow.button?.image = image
        arrow.button?.toolTip = "\(label) (⌥-click for Settings)"
    }

    private static let dividerImage: NSImage = {
        let image = NSImage(size: NSSize(width: 7, height: 16), flipped: false) { _ in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: NSRect(x: 2.75, y: 1, width: 1.5, height: 14), xRadius: 0.75, yRadius: 0.75).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
