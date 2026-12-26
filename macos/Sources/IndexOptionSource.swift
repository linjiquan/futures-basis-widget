import Foundation

/// 股指期权适配器：东财 IO/MO/HO 期权链，
/// 输出与 ETF 期权页完全同构的 QuoteSection（列定义与行口径都来自 OptionRows）。
@MainActor
final class IndexOptionSource: QuoteSource {
    let id = QuoteSectionID.indexOptions
    let title = "股指期权"

    let columns: [QuoteColumn] = OptionRows.columns

    private(set) var interval: TimeInterval = 20

    private let client = IndexOptionClient()
    private var chains: [String: IndexOptionChain] = [:]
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
        let ids = QuoteCatalog.ordered(settings.indexOptions, QuoteCatalog.indexOptions)
        Task {
            var fresh: [String: IndexOptionChain] = [:]
            var failures: [String] = []
            for (index, id) in ids.enumerated() {
                // 中金所文件较小，但仍是同一台机器在拉，标的之间留出间隔更稳
                if index > 0 { try? await Task.sleep(nanoseconds: 200_000_000) }
                do {
                    let chain = try await client.fetch(product: id)
                    fresh[id] = chain
                    // 认沽链失败时认沽/认购+认沽视图会缺一半数据，必须在状态里可见
                    if chain.missingPuts && settings.optionSide != .call {
                        failures.append("\(QuoteCatalog.name(id, QuoteCatalog.indexOptions))·认沽")
                    }
                } catch {
                    failures.append(QuoteCatalog.name(id, QuoteCatalog.indexOptions))
                    NSLog("股指期权行情获取失败 %@: %@", id, String(describing: error))
                }
            }
            for (id, chain) in fresh { chains[id] = chain }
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
        let ids = QuoteCatalog.ordered(settings.indexOptions, QuoteCatalog.indexOptions)
        let available = months(settings)
        let month = settings.optionMonth.flatMap { available.contains($0) ? $0 : nil }

        var groups: [QuoteGroup] = []
        for id in ids {
            guard
                let chain = chains[id],
                let item = QuoteCatalog.indexOptions.first(where: { $0.id == id })
            else { continue }

            let sideContracts = chain.contracts.filter { matchesSide($0, settings.optionSide) }
            // 同 ETF 期权：所选月份在该品种上没有合约时退回全部月份，避免整组消失
            let scope = month.flatMap { label in
                let filtered = sideContracts.filter { $0.monthLabel == label }
                return filtered.isEmpty ? nil : filtered
            } ?? sideContracts
            let ordered = scope.sorted { a, b in
                if a.expiry != b.expiry { return a.expiry < b.expiry }
                if a.strike != b.strike { return a.strike < b.strike }
                if a.isCall != b.isCall { return a.isCall }
                return a.code < b.code
            }
            let rows = OptionRows.rows(scope: ordered, contracts: chain.contracts, spot: chain.spot)
            guard !rows.isEmpty else { continue }

            groups.append(QuoteGroup(
                id: id,
                name: item.name,
                // 标的指数名称之外再标品种代码，IO/MO/HO 的合约月份口径不同
                subtitle: id,
                cells: [
                    QuoteCell(QuoteFormat.number(chain.spot, 2), strong: true),
                    QuoteCell(
                        QuoteFormat.number(chain.spotChangePct, 2, signed: true, suffix: "%"),
                        tone: QuoteFormat.tone(chain.spotChangePct)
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
                text: updatedAt.map { "股指期权 · " + QuoteFormat.time($0) } ?? "连接中",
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
                options: QuoteCatalog.indexOptions.map {
                    QuoteFacetOption($0.id, "\($0.name) (\($0.id))", selected: settings.indexOptions.contains($0.id))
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
        for id in QuoteCatalog.ordered(settings.indexOptions, QuoteCatalog.indexOptions) {
            guard let chain = chains[id] else { continue }
            for contract in chain.contracts where matchesSide(contract, settings.optionSide) {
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
}
