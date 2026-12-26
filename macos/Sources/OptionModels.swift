import Foundation

enum OptionSide: String, CaseIterable {
    case call = "认购"
    case put = "认沽"
}

struct OptionContract: Identifiable {
    let code: String
    let name: String
    let side: OptionSide
    let strike: Double
    let expiry: Date
    let monthLabel: String
    let premium: Double
    let changePct: Double?
    let volume: Double
    let openInterest: Double
    let pairedCode: String?
    /// 行权价在短代码里的小数位数：ETF 期权精确到 0.001，股指期权是整数点
    var strikeScale: Int = 1000
    /// 权利金与基差的小数位数：ETF 期权以元计价、股指期权以指数点计价
    var premiumDigits: Int = 4
    var priceDigits: Int = 3

    var id: String { code }
    var isCall: Bool { side == .call }
}

enum OptionQuoteError: LocalizedError {
    case unavailable

    var errorDescription: String? { "期权行情暂未取得" }
}

enum OptionMath {
    private static var shanghaiCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return calendar
    }()

    static func tradingDay() -> Date {
        shanghaiCalendar.startOfDay(for: Date())
    }

    /// 到期日规则：到期月的第四个星期三
    static func fourthWednesday(year: Int, month: Int) -> Date? {
        guard let first = shanghaiCalendar.date(from: DateComponents(year: year, month: month, day: 1)) else {
            return nil
        }
        let weekday = shanghaiCalendar.component(.weekday, from: first)
        let offset = (4 - weekday + 7) % 7
        return shanghaiCalendar.date(byAdding: .day, value: offset + 21, to: first)
    }

    /// 中金所股指期权到期日规则：到期月的第三个星期五
    static func thirdFriday(year: Int, month: Int) -> Date? {
        guard let first = shanghaiCalendar.date(from: DateComponents(year: year, month: month, day: 1)) else {
            return nil
        }
        let weekday = shanghaiCalendar.component(.weekday, from: first)
        let offset = (6 - weekday + 7) % 7
        return shanghaiCalendar.date(byAdding: .day, value: offset + 14, to: first)
    }

    static func daysLeft(to expiry: Date) -> Int {
        let days = shanghaiCalendar.dateComponents([.day], from: tradingDay(), to: shanghaiCalendar.startOfDay(for: expiry)).day ?? 0
        return max(0, days)
    }

    private static func normCDF(_ x: Double) -> Double {
        0.5 * erfc(-x / 1.4142135623730951)
    }

    static func price(spot: Double, strike: Double, years: Double, sigma: Double, call: Bool) -> Double {
        guard years > 0, sigma > 0, spot > 0, strike > 0 else {
            return max(0, call ? spot - strike : strike - spot)
        }
        let root = sigma * sqrt(years)
        let d1 = (log(spot / strike) + 0.5 * sigma * sigma * years) / root
        let d2 = d1 - root
        return call
            ? spot * normCDF(d1) - strike * normCDF(d2)
            : strike * normCDF(-d2) - spot * normCDF(-d1)
    }

    static func impliedVol(premium: Double, spot: Double, strike: Double, days: Int, call: Bool) -> Double? {
        let years = Double(days) / 365
        guard premium > 0, years > 0 else { return nil }
        var low = 0.005
        var high = 3.0
        guard price(spot: spot, strike: strike, years: years, sigma: high, call: call) > premium else { return nil }
        for _ in 0 ..< 48 {
            let mid = (low + high) / 2
            if price(spot: spot, strike: strike, years: years, sigma: mid, call: call) > premium {
                high = mid
            } else {
                low = mid
            }
        }
        return (low + high) / 2
    }

    static func delta(spot: Double, strike: Double, days: Int, sigma: Double, call: Bool) -> Double? {
        let years = Double(days) / 365
        guard years > 0, sigma > 0, spot > 0, strike > 0 else { return nil }
        let root = sigma * sqrt(years)
        let d1 = (log(spot / strike) + 0.5 * sigma * sigma * years) / root
        return call ? normCDF(d1) : normCDF(d1) - 1
    }

    static func intrinsic(spot: Double, strike: Double, call: Bool) -> Double {
        max(0, call ? spot - strike : strike - spot)
    }
}
