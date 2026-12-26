import Foundation

/// ETF 期权与股指期权共用同一份列定义与行口径。
///
/// 两个页签的差别只在「合约从哪来」（东财 ETF 期权链 / 中金所股指期权文件），
/// 权利金、基差、年化、Delta、隐含波动率的算法必须完全一致，因此统一放在这里。
enum OptionRows {
    static let columns: [QuoteColumn] = [
        QuoteColumn("code", "代码", 96, .leading),
        QuoteColumn("premium", "权利金", 62),
        QuoteColumn("changePct", "涨跌", 54),
        QuoteColumn("days", "天数", 34),
        QuoteColumn("basis", "基差", 60),
        QuoteColumn("basisRate", "基差率", 56),
        QuoteColumn("annual", "年化", 58),
        QuoteColumn("delta", "Delta", 48),
        QuoteColumn("iv", "波动率", 56)
    ]

    /// scope 是当前展示范围（决定平值档位与虚实标记），contracts 是全部合约（用于同档配对）
    static func rows(scope: [OptionContract], contracts: [OptionContract], spot: Double) -> [QuoteRow] {
        let strikes = Array(Set(scope.map(\.strike))).sorted()
        guard
            !strikes.isEmpty,
            let atmIndex = strikes.indices.min(by: {
                abs(strikes[$0] - spot) < abs(strikes[$1] - spot)
            })
        else { return [] }
        let atmStrike = strikes[atmIndex]

        return scope.map { contract in
            row(
                contract, spot: spot, contracts: contracts,
                strikes: strikes, atmIndex: atmIndex, atmStrike: atmStrike
            )
        }
    }

    private static func row(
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
            QuoteField("标的价格", QuoteFormat.number(spot, contract.priceDigits)),
            QuoteField("基差", QuoteFormat.number(basis, contract.priceDigits, signed: true)),
            QuoteField("基差率", QuoteFormat.number(basisRate, 1, signed: true, suffix: "%")),
            QuoteField("内在价值", QuoteFormat.number(intrinsic, contract.premiumDigits)),
            QuoteField("时间价值", QuoteFormat.number(timeValue, contract.premiumDigits))
        ]
        if let vol { fields.append(QuoteField("隐含波动率", QuoteFormat.number(vol * 100, 1, suffix: "%"))) }
        if let delta { fields.append(QuoteField("Delta", QuoteFormat.number(delta, 2))) }
        if let paired { fields.append(QuoteField(contract.isCall ? "同档认沽" : "同档认购", QuoteFormat.number(paired, contract.premiumDigits))) }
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
                QuoteCell(QuoteFormat.number(contract.premium, contract.premiumDigits), strong: true),
                QuoteCell(
                    QuoteFormat.number(contract.changePct, 1, signed: true, suffix: "%"),
                    tone: QuoteFormat.tone(contract.changePct)
                ),
                QuoteCell("\(days)", tone: .muted),
                QuoteCell(QuoteFormat.number(basis, contract.priceDigits, signed: true), strong: true),
                QuoteCell(QuoteFormat.number(basisRate, 1, signed: true, suffix: "%")),
                QuoteCell(
                    QuoteFormat.number(annualized, 1, signed: true, suffix: "%"),
                    tone: annualized == nil ? .muted : .normal, strong: true
                ),
                QuoteCell(QuoteFormat.number(delta, 2), tone: .muted),
                QuoteCell(
                    QuoteFormat.number(vol.map { $0 * 100 }, 1, suffix: "%"),
                    tone: vol == nil ? .muted : .normal
                )
            ],
            detail: fields
        )
    }

    private static func shortCode(_ contract: OptionContract) -> String {
        let month = contract.monthLabel.replacingOccurrences(of: "月", with: "")
        let strike = Int((contract.strike * Double(contract.strikeScale)).rounded())
        // 除权调整合约（名称带 A）的合约乘数与标准合约不同，短代码必须保留 A 标记
        let adjusted = contract.name.hasSuffix("A") ? "A" : ""
        return "\(contract.isCall ? "C" : "P")\(month)-\(strike)\(adjusted)"
    }
}
