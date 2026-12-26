import Foundation

/// 跨端统一的行情快照契约。
///
/// 数据层（各端适配器）只负责把行情规范化成这个结构，UI 层只负责按
/// columns / cells 渲染，任何行情计算（基差、年化、IV、Delta）都不允许出现在 UI 里。
/// 期货页与期权页输出的是同一种形状，因此可以共用同一套表格渲染器。
struct QuoteBoard: Codable {
    var version: Int
    var asOf: Double
    var sections: [QuoteSection]

    init(
        version: Int = 1,
        asOf: Double = Date().timeIntervalSince1970 * 1000,
        sections: [QuoteSection] = []
    ) {
        self.version = version
        self.asOf = asOf
        self.sections = sections
    }

    func section(id: String) -> QuoteSection? {
        sections.first { $0.id == id }
    }

    mutating func replace(_ section: QuoteSection) {
        if let index = sections.firstIndex(where: { $0.id == section.id }) {
            sections[index] = section
        } else {
            sections.append(section)
        }
        asOf = Date().timeIntervalSince1970 * 1000
    }
}

struct QuoteSection: Codable, Identifiable {
    var id: String
    var title: String
    var columns: [QuoteColumn]
    var groups: [QuoteGroup]
    var facets: [QuoteFacet]
    var status: QuoteStatus

    init(
        id: String,
        title: String,
        columns: [QuoteColumn],
        groups: [QuoteGroup] = [],
        facets: [QuoteFacet] = [],
        status: QuoteStatus = QuoteStatus(text: "连接中", level: .idle)
    ) {
        self.id = id
        self.title = title
        self.columns = columns
        self.groups = groups
        self.facets = facets
        self.status = status
    }
}

struct QuoteStatus: Codable {
    var text: String
    var level: Level

    enum Level: String, Codable {
        case live, stale, error, idle
    }
}

struct QuoteColumn: Codable, Identifiable {
    var id: String
    var title: String
    var width: Double
    var align: Align

    enum Align: String, Codable {
        case leading, trailing
    }

    init(_ id: String, _ title: String, _ width: Double, _ align: Align = .trailing) {
        self.id = id
        self.title = title
        self.width = width
        self.align = align
    }
}

struct QuoteGroup: Codable, Identifiable {
    var id: String
    var name: String
    var subtitle: String
    var cells: [QuoteCell]
    var rows: [QuoteRow]
}

struct QuoteRow: Codable, Identifiable {
    var id: String
    var cells: [QuoteCell]
    var detail: [QuoteField]
}

struct QuoteCell: Codable {
    var text: String
    var tone: QuoteTone
    var strong: Bool
    var small: Bool
    var badge: Bool
    var dot: Bool
    var span: Int
    var note: String?
    var noteTone: QuoteTone?

    init(
        _ text: String,
        tone: QuoteTone = .normal,
        strong: Bool = false,
        small: Bool = false,
        badge: Bool = false,
        dot: Bool = false,
        span: Int = 1,
        note: String? = nil,
        noteTone: QuoteTone? = nil
    ) {
        self.text = text
        self.tone = tone
        self.strong = strong
        self.small = small
        self.badge = badge
        self.dot = dot
        self.span = span
        self.note = note
        self.noteTone = noteTone
    }
}

enum QuoteTone: String, Codable {
    case normal, muted, up, down, warn, accent
}

struct QuoteField: Codable, Identifiable {
    var label: String
    var value: String

    var id: String { label }

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

struct QuoteFacet: Codable, Identifiable {
    var id: String
    var title: String
    var kind: Kind
    var options: [QuoteFacetOption]

    enum Kind: String, Codable {
        case multi, single
    }

    init(id: String, title: String, kind: Kind, options: [QuoteFacetOption]) {
        self.id = id
        self.title = title
        self.kind = kind
        self.options = options
    }
}

struct QuoteFacetOption: Codable, Identifiable {
    var id: String
    var title: String
    var selected: Bool

    init(_ id: String, _ title: String, selected: Bool) {
        self.id = id
        self.title = title
        self.selected = selected
    }
}

enum QuoteSectionID {
    static let futures = "futures"
    static let options = "options"
    static let indexOptions = "indexOptions"
}

enum QuoteFacetID {
    static let underlyings = "underlyings"
    static let side = "side"
    static let month = "month"
}

enum OptionDisplaySide: String, Codable, CaseIterable {
    case all, call, put

    var title: String {
        switch self {
        case .all: return "认购+认沽"
        case .call: return "认购"
        case .put: return "认沽"
        }
    }
}

/// 各端共用的标的目录，顺序即列出的顺序。
enum QuoteCatalog {
    struct Item: Codable, Identifiable {
        var id: String
        var name: String
    }

    static let futures: [Item] = [
        Item(id: "IH", name: "上证50"), Item(id: "IF", name: "沪深300"),
        Item(id: "IC", name: "中证500"), Item(id: "IM", name: "中证1000"),
        Item(id: "I", name: "铁矿石"), Item(id: "M", name: "豆粕")
    ]

    static let options: [Item] = [
        Item(id: "510050", name: "50ETF"),
        Item(id: "510300", name: "300ETF"),
        Item(id: "510500", name: "500ETF"),
        Item(id: "159915", name: "创业板ETF"),
        Item(id: "588000", name: "科创50ETF")
    ]

    /// 中金所股指期权，id 即合约代码前缀
    static let indexOptions: [Item] = [
        Item(id: "IO", name: "沪深300"),
        Item(id: "MO", name: "中证1000"),
        Item(id: "HO", name: "上证50")
    ]

    static let defaultFutures = ["IC", "IM", "I"]
    static let defaultOptions = ["510300", "510500"]
    static let defaultIndexOptions = ["IO", "MO", "HO"]
    /// 旧版本的期权默认标的，升级时迁移到新默认
    static let legacyDefaultOptions = ["510050", "510300"]

    static func ordered(_ ids: [String], _ catalog: [Item]) -> [String] {
        catalog.map(\.id).filter { ids.contains($0) }
    }

    static func name(_ id: String, _ catalog: [Item]) -> String {
        catalog.first { $0.id == id }?.name ?? id
    }
}

struct QuoteSettings: Codable, Equatable {
    var futures: [String]
    var options: [String]
    var indexOptions: [String]
    var optionSide: OptionDisplaySide
    var optionMonth: String?

    init(
        futures: [String],
        options: [String],
        indexOptions: [String],
        optionSide: OptionDisplaySide,
        optionMonth: String?
    ) {
        self.futures = futures
        self.options = options
        self.indexOptions = indexOptions
        self.optionSide = optionSide
        self.optionMonth = optionMonth
    }

    private enum CodingKeys: String, CodingKey {
        case futures, options, indexOptions, optionSide, optionMonth
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        futures = try container.decode([String].self, forKey: .futures)
        options = try container.decode([String].self, forKey: .options)
        // 旧版本没有股指期权字段，缺省时落到默认目录，避免整份设置解码失败
        indexOptions = (try? container.decode([String].self, forKey: .indexOptions))
            ?? QuoteCatalog.defaultIndexOptions
        optionSide = try container.decode(OptionDisplaySide.self, forKey: .optionSide)
        optionMonth = try container.decodeIfPresent(String.self, forKey: .optionMonth)
    }

    static let `default` = QuoteSettings(
        futures: QuoteCatalog.defaultFutures,
        options: QuoteCatalog.defaultOptions,
        indexOptions: QuoteCatalog.defaultIndexOptions,
        optionSide: .call,
        optionMonth: nil
    )
}

/// 跨端统一的数值/时间格式化，保证同一份数据在各端显示一致。
enum QuoteFormat {
    static let shanghai = TimeZone(identifier: "Asia/Shanghai") ?? .current

    private static let full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = shanghai
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = shanghai
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = shanghai
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func number(_ value: Double?, _ digits: Int, signed: Bool = false, suffix: String = "") -> String {
        guard let value, value.isFinite else { return "—" }
        let factor = pow(10, Double(digits))
        let magnitude = (abs(value) * factor).rounded() / factor
        let sign = magnitude == 0 ? "" : (value < 0 ? "-" : (signed ? "+" : ""))
        return sign + String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, magnitude) + suffix
    }

    static func stamp(_ milliseconds: Double?) -> String {
        guard let milliseconds, milliseconds.isFinite, milliseconds > 0 else { return "" }
        return full.string(from: Date(timeIntervalSince1970: milliseconds / 1000))
    }

    static func time(_ date: Date?) -> String {
        guard let date else { return "—" }
        return clock.string(from: date)
    }

    static func date(_ date: Date) -> String {
        day.string(from: date)
    }

    static func tone(_ value: Double?) -> QuoteTone {
        guard let value, value.isFinite, abs(value) >= 1e-9 else { return .normal }
        return value > 0 ? .up : .down
    }
}
