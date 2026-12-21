import AppKit

@MainActor
final class DockController: NSObject {
    private enum Presentation {
        case hidden, shown, peek
    }

    private enum PreferenceKey {
        static let edge = "macos.dock.edge"
        static let pinned = "macos.dock.pinned"
        static let screen = "macos.dock.screen"
        static let x = "macos.dock.originX"
        static let y = "macos.dock.originY"
        static let relativeX = "macos.dock.relativeX"
        static let relativeY = "macos.dock.relativeY"
    }

    private let window: NSWindow
    private let defaults: UserDefaults
    private let peek: DockPeekPanel
    private var presentation = Presentation.hidden
    private var edge = DockEdge.none
    private var screenID: String?
    private var shownFrame: NSRect
    private var pinned: Bool
    private var opacity: CGFloat
    private var timer: Timer?
    private var hoverSince: TimeInterval?
    private var leaveSince: TimeInterval?
    private var graceUntil: TimeInterval = 0
    private var moving = false
    private var adjustingFrame = false
    private var deferredSize: NSSize?
    private var trackingMenus = 0
    private var visiblePopovers = 0
    private var stopped = false

    var onVisibilityChanged: ((Bool) -> Void)?

    init(window: NSWindow, defaults: UserDefaults = .standard) {
        self.window = window
        self.defaults = defaults
        peek = DockPeekPanel(collectionBehavior: window.collectionBehavior)
        shownFrame = window.frame
        pinned = defaults.bool(forKey: PreferenceKey.pinned)
        opacity = window.alphaValue
        super.init()

        peek.level = window.level
        peek.handle.onPress = { [weak self] in self?.revealPeek() }
        restorePosition()

        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(windowWillMove(_:)), name: NSWindow.willMoveNotification, object: window)
        notifications.addObserver(self, selector: #selector(windowDidMove(_:)), name: NSWindow.didMoveNotification, object: window)
        notifications.addObserver(self, selector: #selector(screenParametersChanged(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        notifications.addObserver(self, selector: #selector(menuBegan(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        notifications.addObserver(self, selector: #selector(menuEnded(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    func show(activate: Bool = true) {
        guard !stopped else { return }
        let wasExplicitlyHidden = presentation == .hidden
        clearHoverState()
        graceUntil = ProcessInfo.processInfo.systemUptime + 2
        presentWindow(activate: activate, animated: false)
        if wasExplicitlyHidden { onVisibilityChanged?(true) }
    }

    func hide() {
        guard !stopped, presentation != .hidden else { return }
        if moving { finishMove() }
        presentation = .hidden
        clearHoverState()
        timer?.invalidate()
        timer = nil
        window.orderOut(nil)
        peek.orderOut(nil)
        onVisibilityChanged?(false)
    }

    func toggle() {
        if presentation == .shown { hide() }
        else { show() }
    }

    func resetPosition() {
        guard !stopped else { return }
        let screens = displays()
        if let primary = screens.first {
            let target = defaultPlacement(on: primary, among: screens)
            edge = target.edge
            place(target.frame, on: primary)
        }
        show()
    }

    func setPinned(_ value: Bool) {
        guard !stopped else { return }
        pinned = value
        defaults.set(value, forKey: PreferenceKey.pinned)
        clearHoverState()
        if value { revealPeek() }
        updateTimer()
    }

    func setAlwaysOnTop(_ value: Bool) {
        guard !stopped else { return }
        let level: NSWindow.Level = value ? .floating : .normal
        window.level = level
        peek.level = level
    }

    func setOpacity(_ value: Double) {
        guard !stopped else { return }
        opacity = CGFloat(value.isFinite ? min(max(0.55, value), 1) : 1)
        window.alphaValue = opacity
        peek.alphaValue = opacity
    }

    func setPopoverVisible(_ visible: Bool) {
        guard !stopped else { return }
        visiblePopovers = max(0, visiblePopovers + (visible ? 1 : -1))
        clearHoverState()
        if visible {
            revealPeek()
        } else if visiblePopovers == 0 {
            graceUntil = max(graceUntil, ProcessInfo.processInfo.systemUptime + 0.3)
        }
    }

    func resize(to size: NSSize) {
        guard !stopped, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        if moving {
            deferredSize = size
            return
        }
        let screens = displays()
        let x = edge == .right ? shownFrame.maxX - size.width : shownFrame.minX
        let frame = NSRect(x: x, y: shownFrame.maxY - size.height, width: size.width, height: size.height)
        if let display = screens.first(where: { $0.id == screenID }) ?? DockGeometry.display(for: frame, among: screens) {
            place(frame, on: display)
        } else {
            applyFrame(frame)
        }
        refreshContentDisplay()
    }

    func teardown() {
        guard !stopped else { return }
        if moving { finishMove() }
        stopped = true
        clearHoverState()
        timer?.invalidate()
        timer = nil
        NotificationCenter.default.removeObserver(self)
        peek.handle.onPress = nil
        peek.orderOut(nil)
    }

    private func restorePosition() {
        let screens = displays()
        guard let primary = screens.first else { return }
        let savedEdge = defaults.string(forKey: PreferenceKey.edge).flatMap(DockEdge.init(rawValue:))
        let x = savedNumber(PreferenceKey.x)
        let y = savedNumber(PreferenceKey.y)
        guard let savedEdge, let x, let y else {
            let target = defaultPlacement(on: primary, among: screens)
            edge = target.edge
            place(target.frame, on: primary)
            return
        }
        var restored = NSRect(x: x, y: y, width: shownFrame.width, height: shownFrame.height)
        let savedDisplay = screens.first { $0.id == defaults.string(forKey: PreferenceKey.screen) }
        let display = savedDisplay ?? DockGeometry.display(for: restored, among: screens) ?? primary
        if savedDisplay != nil, let x = savedNumber(PreferenceKey.relativeX), let y = savedNumber(PreferenceKey.relativeY) {
            restored = DockGeometry.frame(of: restored.size, at: CGPoint(x: x, y: y), in: display.visibleFrame)
        }
        edge = DockGeometry.isExternal(savedEdge, of: display, among: screens) ? savedEdge : .none
        place(restored, on: display)
    }

    private func defaultPlacement(on screen: DockDisplay, among screens: [DockDisplay]) -> (edge: DockEdge, frame: NSRect) {
        let targetEdge = [DockEdge.right, .left, .top].first { DockGeometry.isExternal($0, of: screen, among: screens) } ?? .none
        let bounds = screen.visibleFrame
        let frame = NSRect(x: bounds.maxX - shownFrame.width, y: bounds.midY - shownFrame.height / 2,
                           width: shownFrame.width, height: shownFrame.height)
        return (targetEdge, frame)
    }

    private func place(_ frame: NSRect, on display: DockDisplay) {
        let target = DockGeometry.positioned(frame, in: display.visibleFrame, on: edge)
        applyFrame(target)
        screenID = display.id
        let relative = DockGeometry.relativeOrigin(of: target, in: display.visibleFrame)
        savePosition(target, relative: relative, on: display)
        if presentation == .peek { updatePeekFrame() }
    }

    private func applyFrame(_ frame: NSRect) {
        shownFrame = frame
        guard window.frame != frame else { return }
        adjustingFrame = true
        window.setFrame(frame, display: window.isVisible)
        adjustingFrame = false
    }

    private func savePosition(_ frame: NSRect, relative: CGPoint, on display: DockDisplay) {
        guard defaults.string(forKey: PreferenceKey.edge) != edge.rawValue
                || defaults.string(forKey: PreferenceKey.screen) != display.id
                || savedNumber(PreferenceKey.x) != frame.minX || savedNumber(PreferenceKey.y) != frame.minY
                || savedNumber(PreferenceKey.relativeX) != relative.x || savedNumber(PreferenceKey.relativeY) != relative.y else { return }

        defaults.set(edge.rawValue, forKey: PreferenceKey.edge)
        defaults.set(display.id, forKey: PreferenceKey.screen)
        defaults.set(Double(frame.minX), forKey: PreferenceKey.x)
        defaults.set(Double(frame.minY), forKey: PreferenceKey.y)
        defaults.set(Double(relative.x), forKey: PreferenceKey.relativeX)
        defaults.set(Double(relative.y), forKey: PreferenceKey.relativeY)
    }

    private func savedNumber(_ key: String) -> CGFloat? {
        guard let number = defaults.object(forKey: key) as? NSNumber, number.doubleValue.isFinite else { return nil }
        return CGFloat(number.doubleValue)
    }

    private func displays() -> [DockDisplay] {
        NSScreen.screens.enumerated().map { index, screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return DockDisplay(id: number?.stringValue ?? "screen-\(index)", frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }

    private func updatePeekFrame() {
        let frame = DockGeometry.band(for: shownFrame, edge: edge, thickness: 6)
        if frame.isEmpty {
            peek.orderOut(nil)
        } else {
            peek.setFrame(frame, display: true)
        }
    }

    private func collapse() {
        guard presentation == .shown, edge != .none else { return }
        presentation = .peek
        clearHoverState()
        updatePeekFrame()
        peek.orderFrontRegardless()
        window.orderOut(nil)
    }

    private func revealPeek() {
        guard presentation == .peek else { return }
        clearHoverState()
        presentWindow(activate: false, animated: true)
    }

    private func presentWindow(activate: Bool, animated: Bool) {
        presentation = .shown
        peek.orderOut(nil)
        applyFrame(shownFrame)
        window.alphaValue = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? opacity * 0.66 : opacity
        if activate {
            if #available(macOS 14, *) { NSApp.activate() }
            else { NSApp.activate(ignoringOtherApps: true) }
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }
        if window.alphaValue < opacity {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                window.animator().alphaValue = opacity
            }
        }
        refreshContentDisplay()
        updateTimer()
    }

    private func refreshContentDisplay() {
        guard let content = window.contentView else { return }
        content.needsLayout = true
        content.needsDisplay = true
        window.displayIfNeeded()
    }

    private func updateTimer() {
        let shouldPoll = !stopped && presentation != .hidden && (moving || (edge != .none && !pinned))
        if !shouldPoll {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        let poll = Timer(timeInterval: 0.04, target: self, selector: #selector(tick(_:)), userInfo: nil, repeats: true)
        poll.tolerance = 0.01
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }

    private func clearHoverState() {
        hoverSince = nil
        leaveSince = nil
    }

    @objc private func tick(_ timer: Timer) {
        if moving {
            if NSEvent.pressedMouseButtons & 1 == 0 { finishMove() }
            return
        }
        guard !stopped, edge != .none, !pinned, trackingMenus == 0, visiblePopovers == 0, NSEvent.pressedMouseButtons == 0 else {
            clearHoverState()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let cursor = NSEvent.mouseLocation
        if presentation == .peek {
            let trigger = DockGeometry.band(for: shownFrame, edge: edge, thickness: 10).insetBy(dx: -2, dy: -2)
            if trigger.contains(cursor) {
                if hoverSince == nil { hoverSince = now }
                if now - (hoverSince ?? now) >= 0.12 { revealPeek() }
            } else {
                hoverSince = nil
            }
        } else if presentation == .shown && window.isVisible {
            if now < graceUntil || shownFrame.insetBy(dx: -8, dy: -8).contains(cursor) {
                leaveSince = nil
            } else {
                if leaveSince == nil { leaveSince = now }
                if now - (leaveSince ?? now) >= 0.45 { collapse() }
            }
        }
    }

    @objc private func windowWillMove(_ notification: Notification) {
        guard !stopped, !adjustingFrame, presentation == .shown, NSEvent.pressedMouseButtons & 1 != 0 else { return }
        moving = true
        clearHoverState()
        updateTimer()
    }

    @objc private func windowDidMove(_ notification: Notification) {
        guard !stopped, !adjustingFrame, presentation == .shown, window.frame != shownFrame else { return }
        if NSEvent.pressedMouseButtons & 1 != 0 {
            moving = true
            clearHoverState()
            updateTimer()
        } else {
            finishMove()
        }
    }

    private func finishMove() {
        moving = false
        clearHoverState()
        graceUntil = ProcessInfo.processInfo.systemUptime + 0.35
        let frame = window.frame
        let screens = displays()
        if let display = DockGeometry.display(for: frame, among: screens) {
            edge = DockGeometry.edge(for: frame, on: display, among: screens)
            place(frame, on: display)
        } else {
            shownFrame = frame
        }
        if let deferredSize {
            self.deferredSize = nil
            resize(to: deferredSize)
        }
        updateTimer()
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        guard !stopped else { return }
        if moving {
            finishMove()
            return
        }
        let screens = displays()
        let previous = screens.first { $0.id == screenID }
        guard let display = previous ?? DockGeometry.display(for: shownFrame, among: screens) else { return }
        var target = shownFrame
        if previous != nil, let x = savedNumber(PreferenceKey.relativeX), let y = savedNumber(PreferenceKey.relativeY) {
            target = DockGeometry.frame(of: target.size, at: CGPoint(x: x, y: y), in: display.visibleFrame)
        }
        if !DockGeometry.isExternal(edge, of: display, among: screens) { edge = .none }
        place(target, on: display)
        if edge == .none { revealPeek() }
        clearHoverState()
        updateTimer()
    }

    @objc private func menuBegan(_ notification: Notification) {
        trackingMenus += 1
        clearHoverState()
    }

    @objc private func menuEnded(_ notification: Notification) {
        trackingMenus = max(0, trackingMenus - 1)
        clearHoverState()
    }
}

@MainActor
private final class DockPeekPanel: NSPanel {
    let handle = DockPeekHandle(frame: NSRect(x: 0, y: 0, width: 6, height: 6))

    init(collectionBehavior: NSWindow.CollectionBehavior) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 6, height: 6),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        self.collectionBehavior = collectionBehavior.union(.ignoresCycle)
        contentMinSize = NSSize(width: 1, height: 1)
        handle.autoresizingMask = [.width, .height]
        contentView = handle
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class DockPeekHandle: NSView {
    var onPress: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("展开个人关注行情")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.86).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
    }

    override func mouseDown(with event: NSEvent) {
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}
