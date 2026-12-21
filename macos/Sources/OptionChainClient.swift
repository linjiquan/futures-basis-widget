import Foundation

enum OptionChainError: LocalizedError {
    case badResponse
    case empty

    var errorDescription: String? {
        switch self {
        case .badResponse: return "期权行情接口返回异常"
        case .empty: return "期权行情暂无数据"
        }
    }
}

struct OptionChainPayload {
    let spot: Double
    let spotChangePct: Double?
    let spotName: String?
    let contracts: [OptionContract]
    /// 认沽链（spt=10）拉取失败时为 true，认购数据仍在
    var missingPuts: Bool = false
}

struct OptionChainClient {
    private static let fields = "f2,f3,f5,f12,f14,f108,f161,f334,f339"

    func fetch(secid: String) async throws -> OptionChainPayload {
        // 东财对高频轮询有限流，瞬时失败会表现为个别标的整条链拉不到；
        // 这里重试两次并逐次加大间隔，避免一次抖动让标的从表格里消失。
        var lastError: Error = OptionChainError.empty
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(800_000_000) * UInt64(attempt))
            }
            do {
                return try await fetchOnce(secid: secid)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func fetchOnce(secid: String) async throws -> OptionChainPayload {
        let code = secid.split(separator: ".").last.map(String.init) ?? secid
        // 东财的 spt=9 只返回认购链，spt=10 才是认沽链。
        // 认沽链必须单独重试：它失败时认购+认沽/认沽视图会整组空白。
        let calls = try await fetchChainWithRetry(secid: secid, spt: 9)
        let puts = try? await fetchChainWithRetry(secid: secid, spt: 10)
        let quote = try? await fetchQuote(code: code)
        let contracts = calls.contracts + (puts?.contracts ?? [])
        let spot = calls.spot ?? puts?.spot
        guard let spot, !contracts.isEmpty else { throw OptionChainError.empty }
        return OptionChainPayload(
            spot: spot,
            spotChangePct: quote,
            spotName: nil,
            contracts: contracts,
            missingPuts: puts == nil
        )
    }

    /// 期权链重试时轮换 push2 的镜像域名：单域名被限流时，换个入口还能继续取数
    private static let chainHosts = ["push2.eastmoney.com", "33.push2.eastmoney.com", "80.push2.eastmoney.com"]

    private func fetchChainWithRetry(secid: String, spt: Int) async throws -> OptionChainPayload {
        var lastError: Error = OptionChainError.empty
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(600_000_000) * UInt64(attempt))
            }
            do {
                return try await fetchChain(secid: secid, spt: spt, host: Self.chainHosts[attempt])
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// 东财的期权链只给标的现价，涨跌幅取腾讯 ETF 行情（同一交易日口径）
    private func fetchQuote(code: String) async throws -> Double? {
        let prefix = code.hasPrefix("15") ? "sz" : "sh"
        let url = URL(string: "https://qt.gtimg.cn/q=\(prefix)\(code)")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, _) = try await URLSession.shared.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        let parts = text.split(separator: "~", omittingEmptySubsequences: false)
        guard parts.count > 32 else { throw OptionChainError.badResponse }
        return Double(parts[32])
    }

    private func fetchChain(secid: String, spt: Int, host: String) async throws -> OptionChainPayload {
        var components = URLComponents(string: "https://\(host)/api/qt/slist/get")!
        components.queryItems = [
            URLQueryItem(name: "spt", value: String(spt)),
            URLQueryItem(name: "fltt", value: "2"),
            URLQueryItem(name: "invt", value: "2"),
            URLQueryItem(name: "fields", value: Self.fields),
            URLQueryItem(name: "secid", value: secid),
            URLQueryItem(name: "pn", value: "1"),
            URLQueryItem(name: "pz", value: "200")
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue("https://quote.eastmoney.com/", forHTTPHeaderField: "Referer")

        let (data, _) = try await URLSession.shared.data(for: request)
        guard
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let payload = root["data"] as? [String: Any],
            let diff = payload["diff"] as? [String: Any]
        else {
            throw OptionChainError.badResponse
        }

        var spot: Double?
        var premiums: [String: Double] = [:]
        var contracts: [OptionContract] = []
        contracts.reserveCapacity(diff.count)

        for case let item as [String: Any] in diff.values {
            let name = item["f14"] as? String ?? ""
            let code = item["f12"] as? String ?? ""
            guard !code.isEmpty, let side = parseSide(name) else { continue }
            if spot == nil { spot = number(item["f334"]) }
            let strike = number(item["f161"]) ?? 0
            let premium = number(item["f2"]) ?? 0
            guard strike > 0 else { continue }
            premiums[code] = premium

            guard
                let month = parseMonth(name),
                let expiry = expiryDate(month: month)
            else { continue }

            contracts.append(OptionContract(
                code: code,
                name: name,
                side: side,
                strike: strike,
                expiry: expiry,
                monthLabel: "\(month)月",
                premium: premium,
                changePct: number(item["f3"]),
                volume: number(item["f5"]) ?? 0,
                openInterest: number(item["f108"]) ?? 0,
                pairedCode: item["f339"] as? String
            ))
        }

        guard let spotValue = spot, !contracts.isEmpty else { throw OptionChainError.empty }
        let filled = contracts.map { contract -> OptionContract in
            OptionContract(
                code: contract.code, name: contract.name, side: contract.side,
                strike: contract.strike, expiry: contract.expiry, monthLabel: contract.monthLabel,
                premium: contract.premium, changePct: contract.changePct,
                volume: contract.volume, openInterest: contract.openInterest,
                pairedCode: contract.pairedCode.flatMap { premiums[$0] == nil ? nil : $0 }
            )
        }
        return OptionChainPayload(spot: spotValue, spotChangePct: nil, spotName: nil, contracts: filled)
    }

    private func parseSide(_ name: String) -> OptionSide? {
        if name.contains("购") { return .call }
        if name.contains("沽") { return .put }
        return nil
    }

    private func parseMonth(_ name: String) -> Int? {
        guard let marker = name.firstIndex(where: { $0 == "购" || $0 == "沽" }) else { return nil }
        let rest = name[name.index(after: marker)...]
        let digits = rest.prefix(while: { $0.isNumber })
        guard let month = Int(digits), (1 ... 12).contains(month) else { return nil }
        return month
    }

    private func expiryDate(month: Int) -> Date? {
        let now = Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let year = calendar.component(.year, from: now)
        if let candidate = OptionMath.fourthWednesday(year: year, month: month),
           candidate >= OptionMath.tradingDay() {
            return candidate
        }
        return OptionMath.fourthWednesday(year: year + 1, month: month)
    }

    private func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String, let value = Double(text) { return value }
        return nil
    }
}
