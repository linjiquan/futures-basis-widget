import AppKit
import Combine
import SwiftUI

private final class DashboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
private final class WidgetDelegate: NSObject, NSApplicationDelegate {
    private var model: DashboardModel!
    private var dock: DockController!
    private var statusItem: NSStatusItem?
    private var sizeObservation: AnyCancellable?
    private var isShown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
            let provider = try MarketClient(moduleDirectory: resources.appendingPathComponent("market", isDirectory: true))
            model = DashboardModel(provider: provider)
        } catch {
            NSLog("无法加载行情组件: %@", error.localizedDescription)
            model = DashboardModel(provider: nil, errorMessage: "无法加载行情组件")
        }

        let panel = DashboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: DashboardView.width, height: 160),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = "期货贴水看板"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.backgroundColor = NSColor(srgbRed: 0.98, green: 0.98, blue: 0.976, alpha: 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        dock = DockController(window: panel)
        panel.contentView = NSHostingView(rootView: DashboardView(
            model: model, onPopoverChange: { [weak dock] in dock?.setPopoverVisible($0) }
        ))
        model.onPinChanged = { [weak dock] in dock?.setPinned($0) }
        model.onTopChanged = { [weak dock] in dock?.setAlwaysOnTop($0) }
        model.onOpacityChanged = { [weak dock] in dock?.setOpacity($0) }
        model.onHide = { [weak dock] in dock?.hide() }
        dock.onVisibilityChanged = { [weak self] shown in
            self?.isShown = shown
            if shown { self?.model.refreshOnReveal() }
        }
        dock.setPinned(model.pinned)
        dock.setAlwaysOnTop(model.alwaysOnTop)
        dock.setOpacity(model.opacity)
        sizeObservation = model.$snapshot.sink { [weak dock] snapshot in
            dock?.resize(to: NSSize(width: DashboardView.width, height: DashboardView.preferredHeight(for: snapshot)))
        }

        installStatusItem()
        dock.show(activate: false)
        model.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        dock?.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.stop()
        dock?.teardown()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        guard let button = item.button else { return }
        let icon = NSImage(systemSymbolName: "chart.line.uptrend.xyaxis", accessibilityDescription: "期货贴水看板")
        icon?.isTemplate = true
        button.image = icon
        if icon == nil { button.title = "贴水" }
        button.toolTip = "期货贴水看板 · 左键显示或隐藏，右键打开菜单"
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
        let menu = NSMenu(title: "期货贴水看板")
        menu.addItem(item(isShown ? "隐藏看板" : "显示看板", action: #selector(toggleWindow)))
        menu.addItem(item("刷新行情", action: #selector(refreshMarket), key: "r"))
        menu.addItem(.separator())

        let symbols = NSMenu(title: "显示标的")
        for product in DashboardModel.products {
            let row = item("\(product.name)（\(product.code)）", action: #selector(toggleProduct(_:)))
            row.representedObject = product.code
            row.state = model.selected.contains(product.code) ? .on : .off
            symbols.addItem(row)
        }
        symbols.addItem(.separator())
        symbols.addItem(item("恢复默认", action: #selector(restoreProducts)))
        let symbolsItem = NSMenuItem(title: "显示标的", action: nil, keyEquivalent: "")
        symbolsItem.submenu = symbols
        menu.addItem(symbolsItem)

        let pin = item("钉住（暂停贴边隐藏）", action: #selector(togglePinned))
        pin.state = model.pinned ? .on : .off
        menu.addItem(pin)
        let top = item("总在最前", action: #selector(toggleTop))
        top.state = model.alwaysOnTop ? .on : .off
        menu.addItem(top)

        let opacity = NSMenu(title: "透明度")
        for percent in [100, 96, 90, 82, 72] {
            let row = item("\(percent)%", action: #selector(changeOpacity(_:)))
            row.tag = percent
            row.state = Int((model.opacity * 100).rounded()) == percent ? .on : .off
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
        var selection = model.selected
        if let index = selection.firstIndex(of: code) {
            guard selection.count > 1 else { NSSound.beep(); return }
            selection.remove(at: index)
        } else {
            selection.append(code)
        }
        model.setSelection(selection)
    }

    @objc private func toggleWindow() {
        if isShown { dock.hide() }
        else { dock.show() }
    }
    @objc private func refreshMarket() { model.refresh(force: true) }
    @objc private func restoreProducts() { model.setSelection(DashboardModel.defaultSelection) }
    @objc private func togglePinned() { model.togglePinned() }
    @objc private func toggleTop() { model.toggleAlwaysOnTop() }
    @objc private func resetPosition() { dock.resetPosition() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func changeOpacity(_ item: NSMenuItem) { model.setOpacity(Double(item.tag) / 100) }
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
