import Foundation
import Combine

@MainActor
final class DashboardModel: ObservableObject {
    static let products = [
        (code: "IH", name: "上证50"), (code: "IF", name: "沪深300"),
        (code: "IC", name: "中证500"), (code: "IM", name: "中证1000"),
        (code: "I", name: "铁矿石"), (code: "M", name: "豆粕")
    ]
    static let defaultSelection = ["IC", "IM", "I"]

    @Published private(set) var snapshot: MarketSnapshot?
    @Published private(set) var selected: [String]
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var pinned: Bool
    @Published private(set) var alwaysOnTop: Bool
    @Published private(set) var opacity: Double

    var onPinChanged: ((Bool) -> Void)?
    var onTopChanged: ((Bool) -> Void)?
    var onOpacityChanged: ((Double) -> Void)?
    var onHide: (() -> Void)?

    private let provider: MarketProviding?
    private let defaults: UserDefaults
    private var timer: Timer?
    private var requestActive = false
    private var requestForced = false
    private var refreshQueued = false
    private var stopped = false
    private var revision = 0
    private var lastRefresh: Date?

    init(provider: MarketProviding?, defaults: UserDefaults = .standard, errorMessage: String? = nil) {
        self.provider = provider
        self.defaults = defaults
        self.errorMessage = errorMessage
        selected = Self.normalized(defaults.stringArray(forKey: "macos.selected"))
        pinned = defaults.bool(forKey: "macos.pinned")
        alwaysOnTop = defaults.object(forKey: "macos.top") as? Bool ?? true
        opacity = min(1, max(0.72, defaults.object(forKey: "macos.opacity") as? Double ?? 1))
    }

    func start() {
        loadCache()
        refresh()
    }

    func stop() {
        stopped = true
        timer?.invalidate()
        timer = nil
    }

    func refreshOnReveal() {
        guard let lastRefresh, Date().timeIntervalSince(lastRefresh) >= 5 else { return }
        refresh()
    }

    func refresh(force: Bool = false) {
        guard let provider, !stopped else { return }
        if force { isRefreshing = true }
        if requestActive {
            if force && !requestForced { refreshQueued = true }
            return
        }

        timer?.invalidate()
        timer = nil
        requestActive = true
        requestForced = force
        lastRefresh = Date()
        let requestedRevision = revision
        provider.refresh(selected: selected, now: Date(), force: force) { [weak self] result in
            guard let self, !self.stopped else { return }
            self.requestActive = false
            self.requestForced = false
            var nextRefresh: TimeInterval = 15
            if requestedRevision == self.revision {
                switch result {
                case .success(let value):
                    self.snapshot = value
                    self.errorMessage = nil
                    nextRefresh = max(0.5, value.nextRefreshMs / 1000)
                case .failure:
                    self.errorMessage = "行情暂未取得"
                }
            }

            if self.refreshQueued {
                self.refreshQueued = false
                self.refresh(force: true)
            } else {
                self.isRefreshing = false
                self.schedule(after: nextRefresh)
            }
        }
    }

    func setSelection(_ selection: [String]) {
        let next = Self.normalized(selection)
        guard !selection.isEmpty, next != selected else { return }
        selected = next
        revision += 1
        defaults.set(next, forKey: "macos.selected")
        loadCache()
        if requestActive { refreshQueued = true }
        refresh(force: true)
    }

    func togglePinned() {
        pinned.toggle()
        defaults.set(pinned, forKey: "macos.pinned")
        onPinChanged?(pinned)
    }

    func toggleAlwaysOnTop() {
        alwaysOnTop.toggle()
        defaults.set(alwaysOnTop, forKey: "macos.top")
        onTopChanged?(alwaysOnTop)
    }

    func setOpacity(_ value: Double) {
        opacity = min(1, max(0.72, value))
        defaults.set(opacity, forKey: "macos.opacity")
        onOpacityChanged?(opacity)
    }

    func hide() { onHide?() }

    private func loadCache() {
        guard let provider else { return }
        do { snapshot = try provider.snapshot(selected: selected, now: Date()) }
        catch { errorMessage = "无法读取行情缓存" }
    }

    private func schedule(after wait: TimeInterval) {
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func normalized(_ codes: [String]?) -> [String] {
        let selected = products.map(\.code).filter { codes?.contains($0) == true }
        return selected.isEmpty ? defaultSelection : selected
    }
}
