import AppKit
import Combine
import SwiftUI

private final class DashboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
private final class WidgetDelegate: NSObject, NSApplicationDelegate {
    private var store: QuoteStore!
    private var dock: DockController!
    private var panel: DashboardPanel?
    private var statusItem: NSStatusItem?
    private var sizeObservation: AnyCancellable?
    private var isShown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let provider: MarketProviding?
        do {
            guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
            provider = try MarketClient(moduleDirectory: resources.appendingPathComponent("market", isDirectory: true))
        } catch {
            NSLog("无法加载行情组件: %@", error.localizedDescription)
            provider = nil
        }

        store = QuoteStore(sources: [FuturesSource(provider: provider), OptionsSource(), IndexOptionSource()])

        let panel = DashboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: DashboardView.width, height: 190),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        self.panel = panel
        panel.title = "个人关注行情"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.backgroundColor = NSColor(srgbRed: 0.98, green: 0.98, blue: 0.976, alpha: 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        dock = DockController(window: panel)
        panel.contentView = NSHostingView(rootView: DashboardView(store: store, onPopoverChange: { [weak dock] in
            dock?.setPopoverVisible($0)
        }))
        store.onPinChanged = { [weak dock] in dock?.setPinned($0) }
        store.onTopChanged = { [weak dock] in dock?.setAlwaysOnTop($0) }
        store.onOpacityChanged = { [weak dock] in dock?.setOpacity($0) }
        store.onHide = { [weak dock] in dock?.hide() }
        dock.onVisibilityChanged = { [weak self] shown in
            self?.isShown = shown
            if shown { self?.store.refreshOnReveal() }
        }
        dock.setPinned(store.pinned)
        dock.setAlwaysOnTop(store.alwaysOnTop)
        dock.setOpacity(store.opacity)

        // 容器任何一份 section 变化都会改高度：界面只订阅容器，不订阅数据源。
        sizeObservation = store.$board.combineLatest(store.$activeSectionID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] board, sectionID in
                guard let self else { return }
                let section = board.section(id: sectionID)
                    ?? QuoteSection(id: sectionID, title: sectionID, columns: [])
                let natural = DashboardView.preferredHeight(for: section)
                // 屏幕装不下时封顶，表格内部用滚动条看剩余内容。
                let height = min(natural, self.maxPanelHeight)
                self.dock?.resize(to: NSSize(width: DashboardView.width, height: height))
                self.forcePanelRedraw()
            }

        installStatusItem()
        dock.show(activate: false)
        store.start()
    }

    private var maxPanelHeight: CGFloat {
        let visible = panel?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 900
        return max(320, visible - 48)
    }

    /// SwiftUI 在窗口处于收起（orderOut）状态时收到数据更新，会把这次界面刷新丢掉；
    /// 窗口重新展开后需要主动触发一次布局与重绘，否则会一直停在上一次的旧内容。
    private func forcePanelRedraw() {
        guard let panel, panel.isVisible, let content = panel.contentView else { return }
        content.needsLayout = true
        content.needsDisplay = true
        content.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        dock?.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.stop()
        dock?.teardown()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        guard let button = item.button else { return }
        let icon = NSImage(systemSymbolName: "chart.line.uptrend.xyaxis", accessibilityDescription: "个人关注行情")
        icon?.isTemplate = true
        button.image = icon
        if icon == nil { button.title = "行情" }
        button.toolTip = "个人关注行情 · 左键显示或隐藏，右键打开菜单"
        button.target = self
        button.action = #selector(statusItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func statusItemClicked(_ button: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = makeMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
        } else {
            dock.toggle()
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "个人关注行情")
        menu.addItem(item(isShown ? "隐藏看板" : "显示看板", action: #selector(toggleWindow)))
        menu.addItem(item("刷新行情", action: #selector(refreshMarket), key: "r"))
        menu.addItem(.separator())

        let symbols = NSMenu(title: "显示标的")
        for product in QuoteCatalog.futures {
            let row = item("\(product.name)（\(product.id)）", action: #selector(toggleProduct(_:)))
            row.representedObject = product.id
            row.state = store.settings.futures.contains(product.id) ? .on : .off
            symbols.addItem(row)
        }
        symbols.addItem(.separator())
        symbols.addItem(item("恢复默认", action: #selector(restoreProducts)))
        let symbolsItem = NSMenuItem(title: "显示标的", action: nil, keyEquivalent: "")
        symbolsItem.submenu = symbols
        menu.addItem(symbolsItem)

        let pin = item("钉住（暂停贴边隐藏）", action: #selector(togglePinned))
        pin.state = store.pinned ? .on : .off
        menu.addItem(pin)
        let top = item("总在最前", action: #selector(toggleTop))
        top.state = store.alwaysOnTop ? .on : .off
        menu.addItem(top)

        let opacity = NSMenu(title: "透明度")
        for percent in [100, 96, 90, 82, 72] {
            let row = item("\(percent)%", action: #selector(changeOpacity(_:)))
            row.tag = percent
            row.state = Int((store.opacity * 100).rounded()) == percent ? .on : .off
            opacity.addItem(row)
        }
        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        opacityItem.submenu = opacity
        menu.addItem(opacityItem)

        menu.addItem(item("重置到屏幕右侧", action: #selector(resetPosition)))
        menu.addItem(.separator())
        menu.addItem(item("退出", action: #selector(quit), key: "q"))
        return menu
    }

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func toggleProduct(_ item: NSMenuItem) {
        guard let code = item.representedObject as? String else { return }
        var selection = store.settings.futures
        if let index = selection.firstIndex(of: code) {
            guard selection.count > 1 else { NSSound.beep(); return }
            selection.remove(at: index)
        } else {
            selection.append(code)
        }
        store.setFuturesSelection(selection)
    }

    @objc private func toggleWindow() {
        if isShown { dock.hide() }
        else { dock.show() }
    }
    @objc private func refreshMarket() { store.refresh(force: true) }
    @objc private func restoreProducts() { store.setFuturesSelection(QuoteCatalog.defaultFutures) }
    @objc private func togglePinned() { store.togglePinned() }
    @objc private func toggleTop() { store.toggleAlwaysOnTop() }
    @objc private func resetPosition() { dock.resetPosition() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func changeOpacity(_ item: NSMenuItem) { store.setOpacity(Double(item.tag) / 100) }
}

@main
@MainActor
enum FuturesBasisWidgetApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = WidgetDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
