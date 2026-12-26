import Combine
import Foundation

/// 数据源适配器：只负责「取数 + 规范化成 QuoteSection」，
/// 不持有任何界面状态，也不直接改容器。
@MainActor
protocol QuoteSource: AnyObject {
    var id: String { get }
    var title: String { get }
    var columns: [QuoteColumn] { get }
    var interval: TimeInterval { get }

    func placeholder(settings: QuoteSettings, message: String?) -> QuoteSection
    func cached(settings: QuoteSettings, now: Date) -> QuoteSection?
    func load(
        settings: QuoteSettings, now: Date, force: Bool,
        completion: @escaping (Result<QuoteSection, Error>) -> Void
    )
}

/// 公共容器：整个应用只有这一份可观察状态。
/// 期货与期权都只是这里的两个 section，UI 读它、不加工它。
@MainActor
final class QuoteStore: ObservableObject {
    @Published private(set) var board: QuoteBoard
    @Published private(set) var activeSectionID: String
    @Published private(set) var settings: QuoteSettings
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var isRefreshing = false
    @Published private(set) var pinned: Bool
    @Published private(set) var alwaysOnTop: Bool
    @Published private(set) var opacity: Double

    var onPinChanged: ((Bool) -> Void)?
    var onTopChanged: ((Bool) -> Void)?
    var onOpacityChanged: ((Double) -> Void)?
    var onHide: (() -> Void)?

    var sectionIDs: [String] { board.sections.map(\.id) }

    var activeSection: QuoteSection {
        board.section(id: activeSectionID) ?? placeholder(for: activeSectionID, message: nil)
    }

    var errorMessage: String? { errors[activeSectionID] }

    private let sources: [QuoteSource]
    private let defaults: UserDefaults
    private var inflight = 0
    private var pending: Set<String> = []
    private var queued = false
    private var stopped = false
    private var revision: [String: Int] = [:]
    private var timers: [String: Timer] = [:]
    private var lastRefresh: Date?

    init(sources: [QuoteSource], defaults: UserDefaults = .standard) {
        self.sources = sources
        self.defaults = defaults
        let loaded = Self.loadSettings(defaults)
        settings = loaded
        activeSectionID = sources.first?.id ?? QuoteSectionID.futures
        pinned = defaults.bool(forKey: "macos.pinned")
        alwaysOnTop = defaults.object(forKey: "macos.top") as? Bool ?? true
        opacity = min(1, max(0.72, defaults.object(forKey: "macos.opacity") as? Double ?? 1))
        board = QuoteBoard(sections: sources.map { $0.placeholder(settings: loaded, message: nil) })
    }

    func start() {
        loadCache()
        refresh()
    }

    func stop() {
        stopped = true
        timers.values.forEach { $0.invalidate() }
        timers.removeAll()
    }

    func refreshOnReveal() {
        guard let lastRefresh, Date().timeIntervalSince(lastRefresh) >= 5 else { return }
        refresh()
    }

    func refresh(force: Bool = false) {
        guard !stopped, !sources.isEmpty else { return }
        if inflight > 0 {
            queued = queued || force
            return
        }
        if force { isRefreshing = true }
        lastRefresh = Date()
        timers.values.forEach { $0.invalidate() }
        timers.removeAll()
        for source in sources { load(source, force: force) }
    }

    func selectSection(_ id: String) {
        guard id != activeSectionID, board.section(id: id) != nil else { return }
        activeSectionID = id
    }

    func applyFacets(sectionID: String, facets: [String: [String]]) {
        var next = settings
        switch sectionID {
        case QuoteSectionID.options:
            next.options = QuoteCatalog.ordered(
                facets[QuoteFacetID.underlyings] ?? next.options, QuoteCatalog.options
            )
            if let raw = facets[QuoteFacetID.side]?.first, let side = OptionDisplaySide(rawValue: raw) {
                next.optionSide = side
            }
            next.optionMonth = facets[QuoteFacetID.month]?.first.flatMap { $0.isEmpty ? nil : $0 }
        case QuoteSectionID.indexOptions:
            next.indexOptions = QuoteCatalog.ordered(
                facets[QuoteFacetID.underlyings] ?? next.indexOptions, QuoteCatalog.indexOptions
            )
            if let raw = facets[QuoteFacetID.side]?.first, let side = OptionDisplaySide(rawValue: raw) {
                next.optionSide = side
            }
            next.optionMonth = facets[QuoteFacetID.month]?.first.flatMap { $0.isEmpty ? nil : $0 }
        default:
            next.futures = QuoteCatalog.ordered(
                facets[QuoteFacetID.underlyings] ?? next.futures, QuoteCatalog.futures
            )
        }
        guard next != settings else { return }
        settings = next
        persist()
        revision[sectionID, default: 0] += 1
        reload(sectionID)
    }

    func resetFacets(sectionID: String) {
        var next = settings
        switch sectionID {
        case QuoteSectionID.options:
            next.options = QuoteCatalog.defaultOptions
            next.optionSide = .call
            next.optionMonth = nil
        case QuoteSectionID.indexOptions:
            next.indexOptions = QuoteCatalog.defaultIndexOptions
            next.optionSide = .call
            next.optionMonth = nil
        default:
            next.futures = QuoteCatalog.defaultFutures
        }
        guard next != settings else { return }
        settings = next
        persist()
        revision[sectionID, default: 0] += 1
        reload(sectionID)
    }

    func setFuturesSelection(_ codes: [String]) {
        applyFacets(sectionID: QuoteSectionID.futures, facets: [QuoteFacetID.underlyings: codes])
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
        var sections: [QuoteSection] = []
        for source in sources {
            if let cached = source.cached(settings: settings, now: Date()) {
                sections.append(cached)
            } else {
                sections.append(source.placeholder(settings: settings, message: nil))
            }
        }
        board = QuoteBoard(sections: sections)
    }

    private func load(_ source: QuoteSource, force: Bool) {
        inflight += 1
        let sectionID = source.id
        let requestedRevision = revision[sectionID, default: 0]
        let requestedSettings = settings
        source.load(settings: requestedSettings, now: Date(), force: force) { [weak self] result in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.inflight -= 1
                if requestedRevision == self.revision[sectionID, default: 0] {
                    self.apply(result, for: sectionID, settings: requestedSettings)
                }
                if self.inflight == 0 { self.finishCycle() }
            }
        }
    }

    private func apply(_ result: Result<QuoteSection, Error>, for sectionID: String, settings: QuoteSettings) {
        switch result {
        case .success(let section):
            board.replace(section)
            errors[sectionID] = nil
        case .failure:
            errors[sectionID] = "行情暂未取得"
            guard var section = board.section(id: sectionID) else { return }
            section.status = QuoteStatus(text: "行情暂未取得", level: .error)
            board.replace(section)
        }
    }

    private func reload(_ sectionID: String) {
        guard let source = sources.first(where: { $0.id == sectionID }) else { return }
        // 先用引擎缓存按新设置即时重建一版，表格立刻反映选择变化；
        // 行情数值随后由下面的异步刷新补上。
        if let cached = source.cached(settings: settings, now: Date()) {
            board.replace(cached)
            errors[sectionID] = nil
        }
        if inflight > 0 {
            pending.insert(sectionID)
            return
        }
        load(source, force: true)
    }

    private func finishCycle() {
        isRefreshing = false
        if !pending.isEmpty {
            let ids = Array(pending)
            pending.removeAll()
            for id in ids {
                if let source = sources.first(where: { $0.id == id }) {
                    load(source, force: true)
                }
            }
            return
        }
        if queued {
            queued = false
            refresh(force: true)
        } else {
            schedule()
        }
    }

    /// 各页面按自己的 interval 独立排程，避免盘中期货的高频节奏
    /// 连带期权以同样频率轰炸东财接口触发限流。
    private func schedule() {
        for source in sources {
            timers[source.id]?.invalidate()
            let id = source.id
            let timer = Timer(timeInterval: max(1, source.interval), repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshSource(id) }
            }
            RunLoop.main.add(timer, forMode: .common)
            timers[id] = timer
        }
    }

    private func refreshSource(_ id: String) {
        guard !stopped, let source = sources.first(where: { $0.id == id }) else { return }
        // 上一轮还没收尾时直接跳过；本轮结束后 finishCycle 会重新排程
        guard inflight == 0 else { return }
        load(source, force: false)
    }

    private func placeholder(for sectionID: String, message: String?) -> QuoteSection {
        let source = sources.first { $0.id == sectionID }
        return source?.placeholder(settings: settings, message: message)
            ?? QuoteSection(id: sectionID, title: sectionID, columns: [])
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: "macos.settings")
    }

    private static func loadSettings(_ defaults: UserDefaults) -> QuoteSettings {
        guard
            let data = defaults.data(forKey: "macos.settings"),
            let decoded = try? JSONDecoder().decode(QuoteSettings.self, from: data)
        else {
            return .default
        }
        var settings = decoded
        settings.futures = QuoteCatalog.ordered(settings.futures, QuoteCatalog.futures)
        if settings.futures.isEmpty { settings.futures = QuoteCatalog.defaultFutures }
        settings.options = QuoteCatalog.ordered(settings.options, QuoteCatalog.options)
        if settings.options.isEmpty { settings.options = QuoteCatalog.defaultOptions }
        settings.indexOptions = QuoteCatalog.ordered(settings.indexOptions, QuoteCatalog.indexOptions)
        if settings.indexOptions.isEmpty { settings.indexOptions = QuoteCatalog.defaultIndexOptions }
        // 旧版本默认期权标的（50ETF+300ETF）在用户未自定义过时迁移到新默认（300ETF+500ETF）
        if settings.options == QuoteCatalog.legacyDefaultOptions {
            settings.options = QuoteCatalog.defaultOptions
        }
        return settings
    }
}
