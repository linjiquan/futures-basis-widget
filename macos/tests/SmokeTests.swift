import CoreFoundation
import Foundation

@main
struct SmokeTests {
    @MainActor
    static func main() throws {
        try runMarketBridge()
        checkDockGeometry()
        print("macOS 行情桥接和吸附几何检查通过")
    }

    @MainActor
    private static func runMarketBridge() throws {
        let modules = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let suite = "futures-basis-smoke-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let day = "2026-12-09"
        let now = ISO8601DateFormatter().date(from: "2026-12-09T16:10:00+08:00")!
        let index = "sh000852"
        var tick = Array(repeating: "", count: 31)
        tick[2] = "000852"
        tick[3] = "6115.92"
        tick[30] = "20261209161000"
        var fields = Array(repeating: "", count: 38)
        fields[0] = "中证1000期货"
        fields[3] = "6104.6"
        fields[14] = "6156"
        fields[36] = day
        fields[37] = "15:00:00"
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        let sina = "var hq_str_nf_IM2612=\"\(fields.joined(separator: ","))\";".data(using: gb18030)!
        let tencent = try JSONSerialization.data(withJSONObject: [
            "data": [index: ["day": [["2026-12-08", "6100", "6175.06"], [day, "6120", "6115.92"]], "qt": [index: tick]]]
        ])
        let listings = [("IM2612", "20261218"), ("IM2701", "20270115"), ("IM2703", "20270319"), ("IM2706", "20270618")]
        let xml = listings.map { code, expiry in
            "<INDEX><INSTRUMENT_ID>\(code)</INSTRUMENT_ID><TRADING_DAY>20261209</TRADING_DAY><END_TRADING_DAY>\(expiry)</END_TRADING_DAY></INDEX>"
        }.joined()
        var requestedExchangeFallback = false
        var requestUsedSinaReferer = false
        let transport: MarketClient.Transport = { request, finish in
            let url = request.url!
            let body: Data?
            if url.host == "www.cffex.com.cn" && url.path.hasSuffix("index.xml") {
                if url.scheme == "https" {
                    finish(nil, nil, URLError(.timedOut))
                    return
                }
                requestedExchangeFallback = url.scheme == "http"
                body = Data(xml.utf8)
            } else if url.host == "web.ifzq.gtimg.cn" && url.path.hasSuffix("fqkline/get") {
                body = tencent
            } else if url.host == "hq.sinajs.cn" {
                requestUsedSinaReferer = request.value(forHTTPHeaderField: "Referer") == "https://finance.sina.com.cn/"
                body = sina
            } else {
                body = nil
            }
            finish(body, HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil), nil)
        }

        let client = try MarketClient(moduleDirectory: modules, defaults: defaults, transport: transport)
        let empty = try client.snapshot(selected: ["IM"], now: now)
        precondition(empty.groups.first?.price == nil)
        var pending: Result<MarketSnapshot, Error>?
        client.refresh(selected: ["IM"], now: now, force: true) { result in
            precondition(Thread.isMainThread)
            pending = result
        }
        let deadline = Date().addingTimeInterval(5)
        while pending == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(pending != nil, "行情桥未在限时内返回快照")
        let group = try pending!.get().groups.first!
        let row = group.rows.first { $0.code == "IM2612" }!
        precondition(requestedExchangeFallback && requestUsedSinaReferer)
        precondition(group.price == 6115.92 && row.price == 6104.6)
        precondition(row.days == 9 && !row.estimated && !row.stale)
        precondition(abs((row.basis ?? 0) - 11.32) < 0.000_001)
        precondition(abs((row.annual ?? 0) - 7.506_46) < 0.000_1)

        let reopened = try MarketClient(moduleDirectory: modules, defaults: defaults, transport: { _, _ in
            preconditionFailure("读取缓存时不应发出网络请求")
        })
        let saved = try reopened.snapshot(selected: ["IM"], now: now)
        precondition(saved.groups.first?.rows.first?.basis == row.basis)
    }

    private static func checkDockGeometry() {
        let left = DockDisplay(id: "left", frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                               visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 776))
        let right = DockDisplay(id: "right", frame: CGRect(x: 1000, y: 0, width: 1000, height: 800),
                                visibleFrame: CGRect(x: 1000, y: 0, width: 1000, height: 776))
        let window = CGRect(x: 575, y: 180, width: 426, height: 400)
        precondition(DockGeometry.edge(for: window, on: left, among: [left, right]) == .none)
        precondition(DockGeometry.edge(for: window, on: left, among: [left]) == .right)
        let docked = DockGeometry.positioned(window, in: left.visibleFrame, on: .top)
        precondition(docked.maxY == left.visibleFrame.maxY)
        let peek = DockGeometry.band(for: docked, edge: .top, thickness: 6)
        precondition(peek.maxY == docked.maxY && peek.height == 6)
    }
}
