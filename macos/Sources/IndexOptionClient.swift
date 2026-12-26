import Foundation

struct IndexOptionChain {
    let spot: Double
    let spotChangePct: Double?
    let contracts: [OptionContract]
    /// 认沽链拉取失败时为 true，认购数据仍在
    var missingPuts: Bool = false
}

enum IndexOptionError: LocalizedError {
    case badResponse
    case empty

    var errorDescription: String? {
        switch self {
        case .badResponse: return "股指期权接口返回异常"
        case .empty: return "股指期权暂无数据"
        }
    }
}

/// 股指期权数据源：东财期权链（secid 直接用标的指数）。
///
/// 中金所官网只提供 http 文本文件，小程序/真机与 macOS 的 ATS 都过不去；
/// 东财把中金所期权放在指数 secid 下（IO=1.000300、MO=1.000852、HO=1.000016），
/// 走 https 且与 ETF 期权同一套接口，两端可以共用同一份口径。
struct IndexOptionClient {
    /// 品种 → 标的指数 secid
    static let spotCodes: [String: String] = [
        "IO": "1.000300",
        "MO": "1.000852",
        "HO": "1.000016"
    ]

    /// 品种 → 标的指数（腾讯行情，只用来取现价与涨跌幅）
    private static let indexQuotes: [String: String] = [
        "IO": "sh000300",
        "MO": "sh000852",
        "HO": "sh000016"
    ]

    private static let fields = "f2,f3,f5,f12,f14,f108,f161,f334,f339"
    private static let hosts = ["push2.eastmoney.com", "33.push2.eastmoney.com", "80.push2.eastmoney.com"]

    func fetch(product: String) async throws -> IndexOptionChain {
        guard let secid = Self.spotCodes[product] else { throw IndexOptionError.badResponse }
        let calls = try await fetchChain(secid: secid, spt: 9)
        let puts = try? await fetchChain(secid: secid, spt: 10)
        let merged = calls.contracts + (puts?.contracts ?? [])
        guard !merged.isEmpty else { throw IndexOptionError.empty }

        // 认购链与认沽链是两次请求，同档配对必须在合并后再判定；
        // 东财没给配对时，用「同月同档反向」的合约代码兜底
        let codes = Set(merged.map(\.code))
        let contracts = merged.map { contract -> OptionContract in
            let mirror = contract.code.replacingOccurrences(
                of: contract.isCall ? "-C-" : "-P-",
                with: contract.isCall ? "-P-" : "-C-"
            )
            let paired = contract.pairedCode.flatMap { codes.contains($0) ? $0 : nil }
                ?? (codes.contains(mirror) ? mirror : nil)
            return OptionContract(
                code: contract.code, name: contract.name, side: contract.side,
                strike: contract.strike, expiry: contract.expiry, monthLabel: contract.monthLabel,
                premium: contract.premium, changePct: contract.changePct,
                volume: contract.volume, openInterest: contract.openInterest,
                pairedCode: paired,
                strikeScale: contract.strikeScale,
                premiumDigits: contract.premiumDigits,
                priceDigits: contract.priceDigits
            )
        }

        // 合约链只带标的现价，指数涨跌幅取腾讯行情
        let quote = try? await fetchQuote(product: product)
        return IndexOptionChain(
            spot: quote?.price ?? calls.spot,
            spotChangePct: quote?.changePct,
            contracts: contracts,
            missingPuts: puts == nil
        )
    }

    private func fetchQuote(product: String) async throws -> (price: Double, changePct: Double?) {
        guard
            let code = Self.indexQuotes[product],
            let url = URL(string: "https://qt.gtimg.cn/q=\(code)")
        else { throw IndexOptionError.badResponse }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, _) = try await URLSession.shared.data(for: request)
        // 返回体是 GBK，但只取数值字段，按 UTF8 解码不影响数字
        let parts = String(decoding: data, as: UTF8.self)
            .split(separator: "~", omittingEmptySubsequences: false)
        guard parts.count > 32, let price = Double(parts[3]) else {
            throw IndexOptionError.badResponse
        }
        return (price, Double(parts[32]))
    }

    /// 单域名被限流时换镜像入口重试
    private func fetchChain(secid: String, spt: Int) async throws -> IndexOptionChain {
        var lastError: Error = IndexOptionError.empty
        for (attempt, host) in Self.hosts.enumerated() {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(500_000_000) * UInt64(attempt))
            }
            do {
                return try await fetchOnce(secid: secid, spt: spt, host: host)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func fetchOnce(secid: String, spt: Int, host: String) async throws -> IndexOptionChain {
        var components = URLComponents(string: "https://\(host)/api/qt/slist/get")!
        components.queryItems = [
            URLQueryItem(name: "spt", value: String(spt)),
            URLQueryItem(name: "fltt", value: "2"),
            URLQueryItem(name: "invt", value: "2"),
            URLQueryItem(name: "fields", value: Self.fields),
            URLQueryItem(name: "secid", value: secid),
            URLQueryItem(name: "pn", value: "1"),
            URLQueryItem(name: "pz", value: "400")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue("https://quote.eastmoney.com/", forHTTPHeaderField: "Referer")

        let (data, _) = try await URLSession.shared.data(for: request)
        guard
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let payload = root["data"] as? [String: Any],
            let diff = payload["diff"] as? [String: Any]
        else { throw IndexOptionError.badResponse }

        var spot: Double?
        var premiums: [String: Double] = [:]
        var contracts: [OptionContract] = []
        contracts.reserveCapacity(diff.count)

        for case let item as [String: Any] in diff.values {
            let code = item["f12"] as? String ?? ""
            let name = item["f14"] as? String ?? ""
            guard !code.isEmpty, let side = Self.parseSide(name) else { continue }
            if spot == nil { spot = Self.number(item["f334"]) }
            guard
                let strike = Self.number(item["f161"]), strike > 0,
                let premium = Self.number(item["f2"]),
                let month = Self.parseMonth(name)
            else { continue }
            premiums[code] = premium

            contracts.append(OptionContract(
                code: code,
                // 中金所文件/东财名称里的年份是两位，展示时用「2701认购3500」更直观
                name: "\(month.label)\(side == .call ? "认购" : "认沽")\(Int(strike))",
                side: side,
                strike: strike,
                expiry: month.expiry,
                monthLabel: month.label,
                premium: premium,
                changePct: Self.number(item["f3"]),
                volume: Self.number(item["f5"]) ?? 0,
                openInterest: Self.number(item["f108"]) ?? 0,
                pairedCode: item["f339"] as? String,
                strikeScale: 1,
                premiumDigits: 1,
                priceDigits: 1
            ))
        }

        guard let spotValue = spot, !contracts.isEmpty else { throw IndexOptionError.empty }
        let filled = contracts.map { contract -> OptionContract in
            OptionContract(
                code: contract.code, name: contract.name, side: contract.side,
                strike: contract.strike, expiry: contract.expiry, monthLabel: contract.monthLabel,
                premium: contract.premium, changePct: contract.changePct,
                volume: contract.volume, openInterest: contract.openInterest,
                pairedCode: contract.pairedCode.flatMap { premiums[$0] == nil ? nil : $0 },
                strikeScale: contract.strikeScale,
                premiumDigits: contract.premiumDigits,
                priceDigits: contract.priceDigits
            )
        }
        return IndexOptionChain(
            spot: spotValue, spotChangePct: nil, contracts: filled
        )
    }

    /// 名称形如「沪深300购27年1月3500」，购/沽之后是两位年份 + 年 + 月份 + 月
    private static func parseSide(_ name: String) -> OptionSide? {
        if name.contains("购") { return .call }
        if name.contains("沽") { return .put }
        return nil
    }

    private static func parseMonth(_ name: String) -> (label: String, expiry: Date)? {
        guard let marker = name.firstIndex(where: { $0 == "购" || $0 == "沽" }) else { return nil }
        let rest = name[name.index(after: marker)...]
        let digits = rest.prefix(while: { $0.isNumber })
        guard digits.count == 2 else { return nil }
        let afterYear = rest.dropFirst(digits.count)
        guard afterYear.first == "年" else { return nil }
        let monthDigits = afterYear.dropFirst().prefix(while: { $0.isNumber })
        guard
            let year = Int(digits), let month = Int(monthDigits), (1 ... 12).contains(month)
        else { return nil }
        // 中金所股指期权到期日：到期月的第三个星期五
        guard let expiry = OptionMath.thirdFriday(year: 2000 + year, month: month) else { return nil }
        let label = String(format: "%02d%02d", year, month)
        return (label, expiry)
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String, let value = Double(text) { return value }
        return nil
    }
}
