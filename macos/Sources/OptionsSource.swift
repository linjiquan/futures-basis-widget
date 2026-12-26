import Foundation

/// ETF 期权适配器：取全链、算 IV/Delta/年化，最后规范化成与期货页同构的 QuoteSection。
@MainActor
final class OptionsSource: QuoteSource {
    let id = QuoteSectionID.options
    let title = "ETF期权"

    let columns: [QuoteColumn] = OptionRows.columns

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
                completion(.failure(OptionQuoteError.unavailable))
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
            // 所选月份在这个标的上不存在时（各标的挂牌月份不一致），退回该标的全部月份，
            // 否则整组会因为筛不出合约而整块消失，看起来像「只有某一只标的有数据」
            let scope = month.flatMap { label in
                let filtered = sideContracts.filter { $0.monthLabel == label }
                return filtered.isEmpty ? nil : filtered
            } ?? sideContracts

            // 展示所选范围内全部档位：先按到期月，再按行权价，同档认购在前
            let ordered = scope.sorted { a, b in
                if a.expiry != b.expiry { return a.expiry < b.expiry }
                if a.strike != b.strike { return a.strike < b.strike }
                if a.isCall != b.isCall { return a.isCall }
                return a.code < b.code
            }
            let rows = OptionRows.rows(scope: ordered, contracts: contracts, spot: payload.spot)
            guard !rows.isEmpty else { continue }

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

    private static func secid(for id: String) -> String? {
        guard let payload = QuoteCatalog.options.first(where: { $0.id == id }) else { return nil }
        return (payload.id.hasPrefix("15") ? "0." : "1.") + payload.id
    }
}
