import Foundation

struct MarketSnapshot: Decodable {
    let groups: [MarketGroup]
    let nextRefreshMs: Double
    let mode: String
    let tradeDate: String
    let asOf: Double?
    let hasError: Bool
    let isLive: Bool
}

struct MarketGroup: Decodable, Identifiable {
    let code: String
    let name: String
    let price: Double?
    let change: Double?
    let changePct: Double?
    let stamp: Double?
    let source: String?
    let status: String
    let warning: Bool
    let tradeDate: String?
    let referenceCode: String?
    let referenceExpiry: String?
    let rows: [MarketRow]

    var id: String { code }
}

struct MarketRow: Decodable, Identifiable {
    let code: String
    let price: Double?
    let change: Double?
    let changePct: Double?
    let stamp: Double?
    let source: String?
    let days: Int?
    let basis: Double?
    let annual: Double?
    let referencePrice: Double?
    let referenceStamp: Double?
    let referenceSource: String?
    let referenceCode: String?
    let referenceExpiry: String?
    let expiry: String
    let estimated: Bool
    let stale: Bool
    let status: String
    let tradeDate: String?
    let nearDelivery: Bool
    let highlightCode: Bool?

    var id: String { code }
}

@MainActor
protocol MarketProviding: AnyObject {
    func snapshot(selected: [String], now: Date) throws -> MarketSnapshot
    func refresh(
        selected: [String], now: Date, force: Bool,
        completion: @escaping (Result<MarketSnapshot, Error>) -> Void
    )
}
