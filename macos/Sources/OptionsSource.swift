import Foundation

/// ETF 期权适配器：取全链、算 IV/Delta/年化，最后规范化成与期货页同构的 QuoteSection。
@MainActor
final class OptionsSource: QuoteSource {
    let id = QuoteSectionID.options
    let title = "ETF期权"

    let columns: [QuoteColumn] = [
        QuoteColumn("code", "代码", 96, .leading),
        QuoteColumn("premium", "权利金", 62),
        QuoteColumn("changePct", "涨跌", 54),
        QuoteColumn("days", "天数", 34),
        QuoteColumn("basis", "基差", 60),
        QuoteColumn("basisRate", "基差率", 56),
        QuoteColumn("annual", "年化", 58),
        QuoteColumn("delta", "Delta", 48)
    ]

    private(set) var interval: TimeInterval = 20

    private let client = OptionChainClient()
    private var chains: [String: OptionChainPayload] = [:]
    private var updatedAt: Date?

    func placeholder(settings: QuoteSettings, message: String?) -> QuoteSection {
        QuoteSection(
            id: id, title: title, columns: columns, groups: [],
            facets: facets(settings, months: months(settings), month: nil),
            status: QuoteStatus(text: message ?? "连接中", level: message == nil ? .idle : .error)
        )
    }

    func cached(settings: QuoteSettings, now: Date) -> QuoteSection? {
        guard !chains.isEmpty else { return nil }
        return build(settings)
    }

    func load(
        settings: QuoteSettings, now: Date, force: Bool,
        completion: @escaping (Result<QuoteSection, Error>) -> Void
    ) {
        let ids = QuoteCatalog.ordered(settings.options, QuoteCatalog.options)
        Task {
            var fresh: [String: OptionChainPayload] = [:]
            var failures: [String] = []
            for (index, id) in ids.enumerated() {
                // 标的之间留出间隔，避免短时间内打满东财的频率限制
                if index > 0 { try? await Task.sleep(nanoseconds: 250_000_000) }
                guard let secid = Self.secid(for: id) else { continue }
                do {
                    let payload = try await client.fetch(secid: secid)
                    fresh[id] = payload
                    // 认沽链拉取失败时，认沽/认购+认沽视图会缺一半数据，必须在状态里可见
                    if payload.missingPuts && settings.optionSide != .call {
                        failures.append("\(QuoteCatalog.name(id, QuoteCatalog.options))·认沽")
                        NSLog("期权认沽链获取失败 %@", id)
                    }
                } catch {
                    failures.append(QuoteCatalog.name(id, QuoteCatalog.options))
                    NSLog("期权行情获取失败 %@: %@", id, String(describing: error))
                }
            }
            for (id, payload) in fresh { chains[id] = payload }
            if fresh.isEmpty && chains.isEmpty {
                completion(.failure(OptionsSourceError.unavailable))
                return
            }
            if !fresh.isEmpty { updatedAt = Date() }
            var section = build(settings)
            if !failures.isEmpty {
                section.status = QuoteStatus(
                    text: "未取得: " + failures.joined(separator: "、"),
                    level: .stale
                )
            }
            completion(.success(section))
        }
    }

    private func build(_ settings: QuoteSettings) -> QuoteSection {
        let ids = QuoteCatalog.ordered(settings.options, QuoteCatalog.options)
        let available = months(settings)
        let month = settings.optionMonth.flatMap { available.contains($0) ? $0 : nil }

        var groups: [QuoteGroup] = []
        for id in ids {
            guard
                let payload = chains[id],
                let item = QuoteCatalog.options.first(where: { $0.id == id })
            else { continue }

            let contracts = payload.contracts
            let sideContracts = dedupe(contracts.filter { matchesSide($0, settings.optionSide) })
            let scope = month.map { label in sideContracts.filter { $0.monthLabel == label } } ?? sideContracts
            let strikes = Array(Set(scope.map(\.strike))).sorted()
            guard
                let atmIndex = strikes.indices.min(by: { abs(strikes[$0] - payload.spot) < abs(strikes[$1] - payload.spot) })
            else { continue }
            let atmStrike = strikes[atmIndex]

            // 展示所选范围内全部档位：先按到期月，再按行权价，同档认购在前
            let rows = scope
                .sorted { a, b in
                    if a.expiry != b.expiry { return a.expiry < b.expiry }
                    if a.strike != b.strike { return a.strike < b.strike }
                    if a.isCall != b.isCall { return a.isCall }
                    return a.code < b.code
                }
                .map { contract in
                    row(
                        contract, spot: payload.spot, contracts: contracts,
                        strikes: strikes, atmIndex: atmIndex, atmStrike: atmStrike
                    )
                }

            groups.append(QuoteGroup(
                id: id,
                name: item.name,
                // 标的名称已能唯一识别（50ETF/500ETF…），代码列还要放 8 列数据，
                // 再叠一行标的代码会被截断，这里不再重复显示。
                subtitle: "",
                cells: [
                    QuoteCell(QuoteFormat.number(payload.spot, 3), strong: true),
                    QuoteCell(
                        QuoteFormat.number(payload.spotChangePct, 2, signed: true, suffix: "%"),
                        tone: QuoteFormat.tone(payload.spotChangePct)
                    ),
                    QuoteCell(
                        QuoteFormat.time(updatedAt), tone: .muted, small: true,
                        span: max(1, columns.count - 2)
                    )
                ],
                rows: rows
            ))
        }

        return QuoteSection(
            id: id, title: title, columns: columns, groups: groups,
            facets: facets(settings, months: available, month: month),
            status: QuoteStatus(
                text: updatedAt.map { "期权 · " + QuoteFormat.time($0) } ?? "连接中",
                level: updatedAt == nil ? .idle : .live
            )
        )
    }

    private func row(
        _ contract: OptionContract,
        spot: Double,
        contracts: [OptionContract],
        strikes: [Double],
        atmIndex: Int,
        atmStrike: Double
    ) -> QuoteRow {
        let days = OptionMath.daysLeft(to: contract.expiry)
        let intrinsic = OptionMath.intrinsic(spot: spot, strike: contract.strike, call: contract.isCall)
        let timeValue = contract.premium - intrinsic
        let vol = OptionMath.impliedVol(
            premium: contract.premium, spot: spot, strike: contract.strike,
            days: days, call: contract.isCall
        )
        let delta = vol.flatMap {
            OptionMath.delta(spot: spot, strike: contract.strike, days: days, sigma: $0, call: contract.isCall)
        }
        let annualized: Double? = days > 0 && timeValue > 0
            ? timeValue / contract.strike * 365 / Double(days) * 100
            : nil

        let index = strikes.firstIndex(of: contract.strike) ?? atmIndex
        let distance = abs(index - atmIndex)
        let tag: String
        if distance == 0 {
            tag = "平"
        } else if contract.isCall {
            tag = index < atmIndex ? "实\(distance)" : "虚\(distance)"
        } else {
            tag = index > atmIndex ? "实\(distance)" : "虚\(distance)"
        }

        let paired = contract.pairedCode.flatMap { code in contracts.first { $0.code == code }?.premium }
        // 基差 = 行权价 - 标的现价，正值表示行权价高于现价；基差率 = 基差 / 现价
        let basis = contract.strike - spot
        let basisRate: Double? = spot > 0 ? basis / spot * 100 : nil
        var fields: [QuoteField] = [
            QuoteField("档位", tag),
            QuoteField("合约", "\(contract.name) · \(contract.code)"),
            QuoteField("到期日", QuoteFormat.date(contract.expiry)),
            QuoteField("剩余天数", "\(days) 天"),
            QuoteField("标的价格", QuoteFormat.number(spot, 3)),
            QuoteField("基差", QuoteFormat.number(basis, 3, signed: true)),
            QuoteField("基差率", QuoteFormat.number(basisRate, 1, signed: true, suffix: "%")),
            QuoteField("内在价值", QuoteFormat.number(intrinsic, 4)),
            QuoteField("时间价值", QuoteFormat.number(timeValue, 4))
        ]
        if let vol { fields.append(QuoteField("隐含波动率", QuoteFormat.number(vol * 100, 1, suffix: "%"))) }
        if let delta { fields.append(QuoteField("Delta", QuoteFormat.number(delta, 2))) }
        if let paired { fields.append(QuoteField(contract.isCall ? "同档认沽" : "同档认购", QuoteFormat.number(paired, 4))) }
        fields.append(QuoteField("成交量", "\(Int(contract.volume)) 张"))
        fields.append(QuoteField("持仓量", "\(Int(contract.openInterest)) 张"))
        if let annualized { fields.append(QuoteField("年化", QuoteFormat.number(annualized, 1, suffix: "%"))) }

        return QuoteRow(
            id: contract.code,
            cells: [
                QuoteCell(
                    shortCode(contract),
                    tone: contract.strike == atmStrike ? .accent : .normal,
                    strong: true
                ),
                QuoteCell(QuoteFormat.number(contract.premium, 4), strong: true),
                QuoteCell(
                    QuoteFormat.number(contract.changePct, 1, signed: true, suffix: "%"),
                    tone: QuoteFormat.tone(contract.changePct)
                ),
                QuoteCell("\(days)", tone: .muted),
                QuoteCell(QuoteFormat.number(basis, 3, signed: true), strong: true),
                QuoteCell(QuoteFormat.number(basisRate, 1, signed: true, suffix: "%")),
                QuoteCell(
                    QuoteFormat.number(annualized, 1, signed: true, suffix: "%"),
                    tone: annualized == nil ? .muted : .normal, strong: true
                ),
                QuoteCell(QuoteFormat.number(delta, 2), tone: .muted)
            ],
            detail: fields
        )
    }

    private func facets(_ settings: QuoteSettings, months: [String], month: String?) -> [QuoteFacet] {
        [
            QuoteFacet(
                id: QuoteFacetID.underlyings,
                title: "显示标的",
                kind: .multi,
                options: QuoteCatalog.options.map {
                    QuoteFacetOption($0.id, "\($0.name) (\($0.id))", selected: settings.options.contains($0.id))
                }
            ),
            QuoteFacet(
                id: QuoteFacetID.side,
                title: "方向",
                kind: .single,
                options: OptionDisplaySide.allCases.map {
                    QuoteFacetOption($0.rawValue, $0.title, selected: settings.optionSide == $0)
                }
            ),
            QuoteFacet(
                id: QuoteFacetID.month,
                title: "月份",
                kind: .single,
                options: [QuoteFacetOption("", "全部月份", selected: month == nil)]
                    + months.map { QuoteFacetOption($0, $0, selected: month == $0) }
            )
        ]
    }

    private func months(_ settings: QuoteSettings) -> [String] {
        var found: [String: Date] = [:]
        for id in QuoteCatalog.ordered(settings.options, QuoteCatalog.options) {
            guard let payload = chains[id] else { continue }
            for contract in payload.contracts where matchesSide(contract, settings.optionSide) {
                if found[contract.monthLabel] == nil { found[contract.monthLabel] = contract.expiry }
            }
        }
        return found.sorted { $0.value < $1.value }.map(\.key)
    }

    private func matchesSide(_ contract: OptionContract, _ side: OptionDisplaySide) -> Bool {
        switch side {
        case .all: return true
        case .call: return contract.side == .call
        case .put: return contract.side == .put
        }
    }

    /// 同一到期月里，除权调整过的合约（名称带 A）会和标准行权价并存，
    /// 两者只差几厘，表格里同时出现会造成重复档位，这里按 0.01 归并并优先保留标准合约。
    /// 合并键必须带上方向，否则「认购+认沽」视图里同一档位的认购、认沽会互相吞并。
    private func dedupe(_ contracts: [OptionContract]) -> [OptionContract] {
        var result: [String: OptionContract] = [:]
        for contract in contracts {
            let side = contract.isCall ? "C" : "P"
            let key = "\(contract.monthLabel)-\(side)-\(Int((contract.strike * 100).rounded()))"
            if let existing = result[key] {
                if existing.name.hasSuffix("A"), !contract.name.hasSuffix("A") {
                    result[key] = contract
                }
            } else {
                result[key] = contract
            }
        }
        return Array(result.values)
    }

    private func shortCode(_ contract: OptionContract) -> String {
        let month = contract.monthLabel.replacingOccurrences(of: "月", with: "")
        let strike = Int((contract.strike * 1000).rounded())
        // 除权调整合约（名称带 A）的合约乘数与标准合约不同，短代码必须保留 A 标记
        let adjusted = contract.name.hasSuffix("A") ? "A" : ""
        return "\(contract.isCall ? "C" : "P")\(month)-\(strike)\(adjusted)"
    }

    private static func secid(for id: String) -> String? {
        guard let payload = QuoteCatalog.options.first(where: { $0.id == id }) else { return nil }
        return (payload.id.hasPrefix("15") ? "0." : "1.") + payload.id
    }
}

private enum OptionsSourceError: LocalizedError {
    case unavailable

    var errorDescription: String? { "期权行情暂未取得" }
}
