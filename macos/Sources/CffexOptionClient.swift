import Foundation

struct IndexOptionChain {
    let spot: Double
    let spotChangePct: Double?
    let contracts: [OptionContract]
}

enum CffexOptionError: LocalizedError {
    case badResponse
    case empty

    var errorDescription: String? {
        switch self {
        case .badResponse: return "中金所股指期权接口返回异常"
        case .empty: return "股指期权暂无数据"
        }
    }
}

/// 中金所股指期权：官方只提供 http 文本文件（每行一个合约），
/// 标的指数现价取腾讯行情，与 ETF 期权使用同一套口径。
struct CffexOptionClient {
    /// 品种 → 标的指数（腾讯行情代码）
    static let spotCodes: [String: String] = [
        "IO": "sh000300",
        "MO": "sh000852",
        "HO": "sh000016"
    ]

    func fetch(product: String) async throws -> IndexOptionChain {
        let contracts = try await fetchContracts(product: product)
        let quote = try await fetchSpot(product: product)
        guard !contracts.isEmpty else { throw CffexOptionError.empty }
        return IndexOptionChain(spot: quote.price, spotChangePct: quote.changePct, contracts: contracts)
    }

    private func fetchContracts(product: String) async throws -> [OptionContract] {
        guard let url = URL(string: "http://www.cffex.com.cn/quote_\(product).txt") else {
            throw CffexOptionError.badResponse
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        // 中金所静态文件对无 UA / 无 Referer 的请求返回空内容
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.cffex.com.cn/", forHTTPHeaderField: "Referer")
        let (data, _) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)

        var contracts: [OptionContract] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",").map(String.init)
            // instrument,position,volume,lastprice,updown,bprice,bamount,sprice,samount
            guard fields.count >= 5, fields[0].hasPrefix(product) else { continue }
            let parts = fields[0].split(separator: "-").map(String.init)
            guard parts.count == 3, parts[1] == "C" || parts[1] == "P" else { continue }

            let month = parts[0].dropFirst(product.count)
            guard month.count == 4,
                  let year = Int(month.prefix(2)), let monthOfYear = Int(month.suffix(2)),
                  (1 ... 12).contains(monthOfYear),
                  let expiry = OptionMath.thirdFriday(year: 2000 + year, month: monthOfYear),
                  expiry >= OptionMath.tradingDay(),
                  let strike = Double(parts[2]),
                  let premium = Double(fields[3])
            else { continue }

            let updown = Double(fields[4]) ?? 0
            let previous = premium - updown
            let call = parts[1] == "C"
            contracts.append(OptionContract(
                code: fields[0],
                name: "\(month)\(call ? "认购" : "认沽")\(parts[2])",
                side: call ? .call : .put,
                strike: strike,
                expiry: expiry,
                monthLabel: String(month),
                premium: premium,
                changePct: previous > 0 ? updown / previous * 100 : nil,
                volume: Double(fields[2]) ?? 0,
                openInterest: Double(fields[1]) ?? 0,
                pairedCode: nil,
                strikeScale: 1,
                premiumDigits: 1,
                priceDigits: 1
            ))
        }

        // 中金所文件里没有同档配对字段，用「同月同档反向」自行拼出来
        let codes = Set(contracts.map(\.code))
        return contracts.map { contract in
            let mirror = contract.code.replacingOccurrences(
                of: contract.isCall ? "-C-" : "-P-",
                with: contract.isCall ? "-P-" : "-C-"
            )
            return OptionContract(
                code: contract.code, name: contract.name, side: contract.side,
                strike: contract.strike, expiry: contract.expiry, monthLabel: contract.monthLabel,
                premium: contract.premium, changePct: contract.changePct,
                volume: contract.volume, openInterest: contract.openInterest,
                pairedCode: codes.contains(mirror) ? mirror : nil,
                strikeScale: contract.strikeScale,
                premiumDigits: contract.premiumDigits,
                priceDigits: contract.priceDigits
            )
        }
    }

    private func fetchSpot(product: String) async throws -> (price: Double, changePct: Double?) {
        guard
            let code = Self.spotCodes[product],
            let url = URL(string: "https://qt.gtimg.cn/q=\(code)")
        else { throw CffexOptionError.badResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, _) = try await URLSession.shared.data(for: request)
        // 返回体是 GBK，但只取数值字段，按 UTF8 解码不影响数字
        let parts = String(decoding: data, as: UTF8.self)
            .split(separator: "~", omittingEmptySubsequences: false)
        guard parts.count > 32, let price = Double(parts[3]) else {
            throw CffexOptionError.badResponse
        }
        return (price, Double(parts[32]))
    }
}
