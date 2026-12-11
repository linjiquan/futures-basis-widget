import CoreFoundation
import Foundation
import JavaScriptCore

@MainActor
final class MarketClient: MarketProviding {
    typealias Transport = (
        _ request: URLRequest,
        _ completion: @escaping (_ data: Data?, _ response: URLResponse?, _ error: Error?) -> Void
    ) -> Void

    private let context: JSContext
    private let runtime: JSValue

    init(moduleDirectory: URL, defaults: UserDefaults = .standard, transport: Transport? = nil) throws {
        guard let context = JSContext() else { throw BridgeError.contextUnavailable }
        self.context = context
        context.exceptionHandler = { context, exception in context?.exception = exception }

        let send = transport ?? MarketHTTP.systemTransport()
        let request: @convention(block) (String, Bool, Double, JSValue) -> Void = {
            address, legacy, milliseconds, callback in
            MarketHTTP.request(address, legacy: legacy, milliseconds: milliseconds, send: send) { status, text in
                callback.call(withArguments: [status, text])
            }
        }
        let read: @convention(block) (String) -> String = { key in
            defaults.string(forKey: "macos." + key) ?? ""
        }
        let write: @convention(block) (String, String) -> Void = { key, json in
            defaults.set(json, forKey: "macos." + key)
        }
        context.setObject(request, forKeyedSubscript: "marketRequest" as NSString)
        context.setObject(read, forKeyedSubscript: "marketRead" as NSString)
        context.setObject(write, forKeyedSubscript: "marketWrite" as NSString)

        let runtime = try Self.checked(in: context) { context.evaluateScript(Self.bootstrap) }
        self.runtime = runtime
        for name in ["calendar", "sources", "engine"] {
            let url = moduleDirectory.appendingPathComponent(name + ".js")
            let contents: String
            do {
                contents = try String(contentsOf: url, encoding: .utf8)
            } catch {
                throw BridgeError.moduleUnavailable(name, error)
            }
            let factory = try Self.checked(in: context) {
                context.evaluateScript("(function (exports, require, module) {\n" + contents + "\n})", withSourceURL: url)
            }
            _ = try Self.checked(in: context) {
                runtime.invokeMethod("register", withArguments: ["./" + name, factory])
            }
        }
        _ = try Self.checked(in: context) { runtime.invokeMethod("start", withArguments: []) }
    }

    func snapshot(selected: [String], now: Date) throws -> MarketSnapshot {
        let json = try Self.checked(in: context) {
            runtime.invokeMethod("snapshot", withArguments: [selected, now.timeIntervalSince1970 * 1_000])
        }
        return try Self.decode(json)
    }

    func refresh(
        selected: [String],
        now: Date,
        force: Bool,
        completion: @escaping (Result<MarketSnapshot, Error>) -> Void
    ) {
        var completed = false
        let finish: (Result<MarketSnapshot, Error>) -> Void = { result in
            guard !completed else { return }
            completed = true
            // Leave JavaScriptCore before delivering UI work or starting another refresh.
            DispatchQueue.main.async { completion(result) }
        }
        let reply: @convention(block) (JSValue, JSValue) -> Void = { value, error in
            if error.isNull || error.isUndefined {
                finish(Result { try Self.decode(value) })
            } else {
                finish(.failure(BridgeError.script(error.toString() ?? "行情刷新失败")))
            }
        }
        do {
            _ = try Self.checked(in: context) {
                runtime.invokeMethod("refresh", withArguments: [selected, now.timeIntervalSince1970 * 1_000, force, reply])
            }
        } catch {
            finish(.failure(error))
        }
    }

    private static func decode(_ value: JSValue) throws -> MarketSnapshot {
        guard value.isString, let text = value.toString() else { throw BridgeError.missingSnapshot }
        return try JSONDecoder().decode(MarketSnapshot.self, from: Data(text.utf8))
    }

    private static func checked(in context: JSContext, _ operation: () -> JSValue?) throws -> JSValue {
        context.exception = nil
        let result = operation()
        if let exception = context.exception {
            context.exception = nil
            throw BridgeError.script(exception.toString() ?? "行情脚本执行失败")
        }
        guard let result else { throw BridgeError.script("行情脚本没有返回结果") }
        return result
    }

    private enum BridgeError: LocalizedError {
        case contextUnavailable
        case moduleUnavailable(String, Error)
        case script(String)
        case missingSnapshot

        var errorDescription: String? {
            switch self {
            case .contextUnavailable: return "无法初始化行情引擎"
            case let .moduleUnavailable(name, error): return "无法读取行情模块 \(name).js：\(error.localizedDescription)"
            case let .script(message): return message
            case .missingSnapshot: return "行情引擎返回了无效快照"
            }
        }
    }

    private static let bootstrap = """
    ((send, read, write) => {
      const factories = Object.create(null);
      const loaded = Object.create(null);
      let engine;
      function require(name) {
        if (typeof factories[name] !== 'function') throw new Error('未知行情模块 ' + name);
        if (!loaded[name]) {
          const module = { exports: {} };
          factories[name](module.exports, require, module);
          loaded[name] = module;
        }
        return loaded[name].exports;
      }
      const wx = {
        request(options) {
          send(options.url, options.responseType === 'arraybuffer', options.timeout || 5000, (status, text) => {
            if (status > 0) options.success({ statusCode: status, data: text });
            else options.fail({ errMsg: text });
          });
        }
      };
      const storage = {
        get(key) {
          const json = read(key);
          return json ? JSON.parse(json) : null;
        },
        set(key, value) { write(key, JSON.stringify(value)); }
      };
      return {
        register(name, factory) { factories[name] = factory; },
        start() {
          engine = require('./engine').createEngine(require('./sources').createSources(wx), storage);
        },
        snapshot(selected, now) { return JSON.stringify(engine.snapshot(selected, now)); },
        refresh(selected, now, force, finish) {
          engine.refresh(selected, now, force).then(value => JSON.stringify(value)).then(
            json => finish(json, null),
            error => finish(null, String(error && error.message || error))
          );
        }
      };
    })(marketRequest, marketRead, marketWrite)
    """
}

private enum MarketHTTP {
    private static let exchange = "www.cffex.com.cn"
    private static let sina = "hq.sinajs.cn"
    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))

    static func systemTransport() -> MarketClient.Transport {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
        return { request, completion in
            let reply = SystemReply(completion)
            session.dataTask(with: request) { data, response, error in
                reply.send(data, response, error)
            }.resume()
        }
    }

    // The only consumer of the callback is the main queue, even though
    // URLSession invokes its completion on a background queue.
    private final class SystemReply: @unchecked Sendable {
        private let completion: (Data?, URLResponse?, Error?) -> Void

        init(_ completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
            self.completion = completion
        }

        func send(_ data: Data?, _ response: URLResponse?, _ error: Error?) {
            DispatchQueue.main.async { self.completion(data, response, error) }
        }
    }

    static func request(
        _ address: String,
        legacy: Bool,
        milliseconds: Double,
        send: @escaping MarketClient.Transport,
        completion: @escaping (Int, String) -> Void
    ) {
        guard let url = URL(string: address), isAllowed(url), url.scheme == "https" else {
            completion(0, "行情地址不受支持")
            return
        }
        let timeout = milliseconds.isFinite ? min(max(milliseconds / 1_000, 1), 10) : 5
        let isExchange = url.host == exchange
        let firstTimeout = isExchange ? min(timeout / 2, 2) : timeout
        let request = makeRequest(url, timeout: firstTimeout)
        send(request) { data, response, error in
            let transportFailure = (error as? URLError)?.code
            if isExchange, [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains(transportFailure),
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                // The exchange's desktop data path also serves these two files over HTTP.
                components.scheme = "http"
                if let fallback = components.url {
                    send(makeRequest(fallback, timeout: timeout - firstTimeout)) { data, response, error in
                        deliver(data, response, error, legacy: legacy, completion: completion)
                    }
                    return
                }
            }
            deliver(data, response, error, legacy: legacy, completion: completion)
        }
    }

    private static func makeRequest(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        if url.host == sina { request.setValue("https://finance.sina.com.cn/", forHTTPHeaderField: "Referer") }
        return request
    }

    private static func deliver(
        _ data: Data?,
        _ response: URLResponse?,
        _ error: Error?,
        legacy: Bool,
        completion: @escaping (Int, String) -> Void
    ) {
        let result: (Int, String)
        if let response = response as? HTTPURLResponse, error == nil {
            let code = response.statusCode
            if !(200..<300).contains(code) {
                result = (code, "")
            } else if let data, data.count <= 8 * 1024 * 1024,
                      let text = decode(data, legacy: legacy) {
                result = (code, text)
            } else {
                result = (0, "行情响应无法读取")
            }
        } else {
            result = (0, error?.localizedDescription ?? "行情接口没有返回有效响应")
        }
        DispatchQueue.main.async { completion(result.0, result.1) }
    }

    private static func decode(_ data: Data, legacy: Bool) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        return legacy ? String(data: data, encoding: gb18030) : nil
    }

    private static func isAllowed(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else { return false }
        let path = url.path
        if url.host == exchange {
            guard url.scheme == "https" || url.scheme == "http", url.query == nil else { return false }
            return path.range(of: #"^/sj/(jycs/\d{6}/\d{2}/index\.xml|hqsj/rtj/\d{6}/\d{2}/\d{8}_1\.csv)$"#,
                              options: .regularExpression) != nil
        }
        guard url.scheme == "https" else { return false }
        switch url.host {
        case sina:
            return path.hasPrefix("/list=") && url.query == nil
        case "qt.gtimg.cn":
            return path.hasPrefix("/q=") && url.query == nil
        case "futsseapi.eastmoney.com":
            return path == "/list/CFFEX" || path == "/list/DCE"
        case "web.ifzq.gtimg.cn":
            return path == "/appstock/app/minute/query" || path == "/appstock/app/fqkline/get"
        case "fastly.jsdelivr.net", "cdn.jsdelivr.net", "gcore.jsdelivr.net":
            return path.hasPrefix("/gh/NateScarlet/holiday-cn@master/")
        case "raw.githubusercontent.com":
            return path.hasPrefix("/NateScarlet/holiday-cn/master/")
        default:
            return false
        }
    }

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let destination = request.url, destination.host == task.originalRequest?.url?.host,
                  destination.scheme == task.originalRequest?.url?.scheme, MarketHTTP.isAllowed(destination) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }
}
