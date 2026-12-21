import Foundation

/// 期货贴水适配器：把行情引擎的 MarketSnapshot 规范化成 QuoteSection。
/// 基差、年化、天数等计算全部留在引擎里，这里只做取值与格式化。
@MainActor
final class FuturesSource: QuoteSource {
    let id = QuoteSectionID.futures
    let title = "期货贴水"

    let columns: [QuoteColumn] = [
        QuoteColumn("code", "代码", 112, .leading),
        QuoteColumn("price", "价格", 75),
        QuoteColumn("changePct", "涨跌幅", 73),
        QuoteColumn("days", "天数", 51),
        QuoteColumn("basis", "基差", 73),
        QuoteColumn("annual", "年化", 84)
    ]

    private(set) var interval: TimeInterval = 15

    private let provider: MarketProviding?
    private var lastFailure: String?

    init(provider: MarketProviding?) {
        self.provider = provider
    }

    func placeholder(settings: QuoteSettings, message: String?) -> QuoteSection {
        QuoteSection(
            id: id, title: title, columns: columns, groups: [],
            facets: facets(settings),
            status: QuoteStatus(text: message ?? "连接中", level: message == nil ? .idle : .error)
        )
    }

    func cached(settings: QuoteSettings, now: Date) -> QuoteSection? {
        guard let provider, let snapshot = try? provider.snapshot(selected: settings.futures, now: now) else {
            return nil
        }
        return section(snapshot, settings: settings)
    }

    func load(
        settings: QuoteSettings, now: Date, force: Bool,
        completion: @escaping (Result<QuoteSection, Error>) -> Void
    ) {
        guard let provider else {
            completion(.failure(FuturesSourceError.unavailable))
            return
        }
        provider.refresh(selected: settings.futures, now: now, force: force) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let snapshot):
                self.interval = max(0.5, snapshot.nextRefreshMs / 1000)
                self.lastFailure = nil
                completion(.success(self.section(snapshot, settings: settings)))
            case .failure:
                self.lastFailure = "行情暂未取得"
                completion(.failure(FuturesSourceError.unavailable))
            }
        }
    }

    private func section(_ snapshot: MarketSnapshot, settings: QuoteSettings) -> QuoteSection {
        let groups = snapshot.groups.map { group -> QuoteGroup in
            let digits = Self.commodityDigits(group.code)
            let priceDigits = digits ?? 2
            let label = group.referenceCode ?? group.code
            let timestamp = QuoteFormat.stamp(group.stamp)
            let statusText = group.warning || timestamp.isEmpty
                ? (group.status.isEmpty ? "暂无报价" : group.status)
                : String(timestamp.suffix(8))
            return QuoteGroup(
                id: group.code,
                name: group.name,
                subtitle: label,
                cells: [
                    QuoteCell(QuoteFormat.number(group.price, priceDigits), strong: true),
                    QuoteCell(
                        QuoteFormat.number(group.changePct, 2, signed: true, suffix: "%"),
                        tone: QuoteFormat.tone(group.changePct)
                    ),
                    QuoteCell(
                        statusText,
                        tone: group.warning ? .warn : .muted,
                        small: true,
                        span: max(1, columns.count - 2)
                    )
                ],
                rows: group.rows.map { row in self.row(row, group: group, digits: digits) }
            )
        }

        return QuoteSection(
            id: id, title: title, columns: columns, groups: groups,
            facets: facets(settings),
            status: status(snapshot)
        )
    }

    private func row(_ row: MarketRow, group: MarketGroup, digits: Int?) -> QuoteRow {
        let dayText = row.days.map(String.init) ?? "—"
        let cells = [
            QuoteCell(
                row.code,
                tone: .normal,
                strong: true,
                badge: row.highlightCode == true,
                dot: row.stale || row.price == nil
            ),
            QuoteCell(QuoteFormat.number(row.price, digits ?? 1)),
            QuoteCell(
                QuoteFormat.number(row.changePct, 2, signed: true, suffix: "%"),
                tone: QuoteFormat.tone(row.changePct)
            ),
            QuoteCell(dayText, tone: .muted, small: row.estimated),
            QuoteCell(QuoteFormat.number(row.basis, digits ?? 2, signed: true), strong: true),
            QuoteCell(
                QuoteFormat.number(row.annual, 2, signed: true, suffix: "%"),
                strong: true,
                note: row.nearDelivery ? "临近交割" : nil,
                noteTone: .warn
            )
        ]
        return QuoteRow(id: row.code, cells: cells, detail: detail(row, group: group))
    }

    private func status(_ snapshot: MarketSnapshot) -> QuoteStatus {
        let date = snapshot.tradeDate.split(separator: "-").suffix(2).joined(separator: "-")
        let parts = [date, snapshot.mode].filter { !$0.isEmpty }
        return QuoteStatus(
            text: parts.isEmpty ? "连接中" : parts.joined(separator: " · "),
            level: snapshot.hasError ? .error : (snapshot.isLive ? .live : .stale)
        )
    }

    private func facets(_ settings: QuoteSettings) -> [QuoteFacet] {
        [
            QuoteFacet(
                id: QuoteFacetID.underlyings,
                title: "显示标的",
                kind: .multi,
                options: QuoteCatalog.futures.map {
                    QuoteFacetOption($0.id, "\($0.name) (\($0.id))", selected: settings.futures.contains($0.id))
                }
            )
        ]
    }

    private func detail(_ row: MarketRow, group: MarketGroup) -> [QuoteField] {
        let productDigits = Self.commodityDigits(group.code)
        let digits = productDigits ?? 2
        var fields = quoteFields(
            status: row.status, price: row.price, change: row.change, changePct: row.changePct,
            source: row.source, stampValue: row.stamp, tradeDate: row.tradeDate, digits: digits
        )
        fields += [
            QuoteField("基差", QuoteFormat.number(row.basis, digits, signed: true)),
            QuoteField("年化贴水", QuoteFormat.number(row.annual, 2, signed: true, suffix: "%"))
        ]
        if let basis = row.basis, let reference = row.referencePrice, reference > 0 {
            fields.append(QuoteField("贴水率", QuoteFormat.number(basis / reference * 100, 2, signed: true, suffix: "%")))
        }
        if !row.expiry.isEmpty {
            let label = productDigits == nil ? "交割日" : "个人持仓截止日"
            fields.append(QuoteField(label, row.expiry + (row.estimated ? "（预估）" : "")))
        }
        if let reference = row.referencePrice {
            let values = [
                row.referenceCode ?? "",
                QuoteFormat.number(reference, digits),
                row.referenceSource ?? "",
                QuoteFormat.stamp(row.referenceStamp)
            ]
            fields.append(QuoteField(
                productDigits == nil ? "配对现货" : "配对近月",
                values.filter { !$0.isEmpty }.joined(separator: " · ")
            ))
        }
        if let expiry = row.referenceExpiry {
            fields.append(QuoteField("近月持仓截止日", expiry))
        }
        return fields
    }

    private func quoteFields(
        status: String?,
        price: Double?,
        change: Double?,
        changePct: Double?,
        source: String?,
        stampValue: Double?,
        tradeDate: String?,
        digits: Int
    ) -> [QuoteField] {
        var fields = [QuoteField("价格", QuoteFormat.number(price, digits))]
        if let status, !status.isEmpty { fields.insert(QuoteField("状态", status), at: 0) }
        fields.append(QuoteField("涨跌额", QuoteFormat.number(change, digits == 0 ? 0 : 2, signed: true)))
        fields.append(QuoteField("涨跌幅", QuoteFormat.number(changePct, 2, signed: true, suffix: "%")))
        if let tradeDate, !tradeDate.isEmpty { fields.append(QuoteField("交易日", tradeDate)) }
        if let source, !source.isEmpty { fields.append(QuoteField("报价来源", source)) }
        let time = QuoteFormat.stamp(stampValue)
        if !time.isEmpty { fields.append(QuoteField("报价时间", time)) }
        return fields
    }

    private static func commodityDigits(_ code: String) -> Int? {
        switch code {
        case "I": return 1
        case "M": return 0
        default: return nil
        }
    }
}

private enum FuturesSourceError: LocalizedError {
    case unavailable

    var errorDescription: String? { "无法加载行情组件" }
}
