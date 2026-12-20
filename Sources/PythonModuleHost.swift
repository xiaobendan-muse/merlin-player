import Foundation
import Network

/// 模块宿主分发：JS（Hamo/drpy）走 JSModuleHost，Python 蜘蛛走 PythonModuleHost。
/// UI 只认这一层，返回形态统一 Hamo（home/category/detail/search/resolve）。
struct ModuleHost {
    let module: JSModule
    init(module: JSModule) { self.module = module }

    private var isPython: Bool { module.kind == "python" }

    func call<T: Decodable>(_ entry: String, params: [String: Any], timeout: Double = 90,
                            forceRefresh: Bool = false) async throws -> T {
        if isPython {
            // py 入口超时封顶 30 秒（串行解释器，拖太久整条队列堵死）
            return try await PythonModuleHost(module: module)
                .call(entry, params: params, timeout: min(timeout, 30))
        }
        return try await JSModuleHost(module: module)
            .call(entry, params: params, timeout: timeout, forceRefresh: forceRefresh)
    }

    func meta() async throws -> (id: String, name: String, version: String, icon: String?,
                                 configSchemaJSON: String?, capabilities: [String]?,
                                 envPaths: [String]?, readme: String?, actionsJSON: String?,
                                 supportSections: Bool?) {
        if isPython {
            return try await PythonModuleHost(module: module).meta()
        }
        return try await JSModuleHost(module: module).meta()
    }

    func proxyImage(params: [String: Any]) async throws -> Data {
        if isPython {
            return try await PythonModuleHost(module: module).proxyImage(params: params)
        }
        return try await JSModuleHost(module: module).proxyImage(params: params)
    }

    func runAction(handler: String, actionId: String, config: [String: Any]) async throws {
        if isPython {
            throw JSError.message("Python 源不支持自定义按钮")
        }
        try await JSModuleHost(module: module)
            .runAction(handler: handler, actionId: actionId, config: config)
    }
}

/// CPython 内嵌宿主：每源一个子解释器（FengPythonCallForModule）+
/// 每源一条串行队列，异源并行、一源网络堵死不堵其他源；
/// Spider 实例在各自子解释器内保留（init 一次、会话跨入口保留）。
/// 诚实边界：子解释器共享 GIL（own-GIL 下 _ssl/_socket 单相扩展
/// 无法导入、requests 栈失效），纯 CPU 死循环仍占 GIL；
/// 硬中断任意 Python 代码做不到，超时只放弃等待。
final class PythonModuleHost {
    let module: JSModule
    init(module: JSModule) { self.module = module }

    // 每源一条串行队列：同源保序（会话/Cookie），异源并行进各自子解释器
    private static let queueLock = NSLock()
    private static var queues: [String: DispatchQueue] = [:]
    private static func queue(for moduleId: String) -> DispatchQueue {
        queueLock.lock(); defer { queueLock.unlock() }
        if let q = queues[moduleId] { return q }
        let q = DispatchQueue(label: "feng.python.host.\(moduleId)")
        queues[moduleId] = q
        return q
    }
    // 熔断按源：连续超时计数+熔断截止（锁保护）。旧版全局熔断误伤健康源、
    // 成功不清 breakerUntil、排队未执行的无辜调用也计数——三处都改。
    private static let breakerLock = NSLock()
    // 冷启动账：本进程内该源子解释器/模块是否已完成过一次调用。
    // 首次调用含解释器+模块加载，搜索超时/耗时不许记沉底账（见 Views2）。
    private static var warmedModules: Set<String> = []
    static func isWarmed(moduleId: String) -> Bool {
        breakerLock.lock(); defer { breakerLock.unlock() }
        return warmedModules.contains(moduleId)
    }
    private static var timeoutCounts: [String: Int] = [:]
    private static var breakerUntilByModule: [String: Date] = [:]
    private static var bootstrap: String? = {
        guard let url = Bundle.main.url(forResource: "feng_python_host",
                                        withExtension: "py"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return text
    }()

    static func isPythonCode(_ code: String, sourceURL: String?) -> Bool {
        if let sourceURL,
           URL(string: sourceURL)?.pathExtension.lowercased() == "py" {
            return true
        }
        let head = code.prefix(200_000)
        return head.contains("class Spider")
            && (head.contains("def homeContent") || head.contains("def categoryContent")
                || head.contains("def playerContent") || head.contains("def detailContent"))
    }

    func call<T: Decodable>(_ entry: String, params: [String: Any],
                            timeout: Double = 30) async throws -> T {
        var json = try await run(entry: entry, params: params, timeout: timeout)
        if entry == "resolve" {
            json = try await rewriteProxyURLs(json)
            json = await sniffParsePage(json)
        }
        guard let data = json.data(using: .utf8) else {
            throw JSError.message("Python 源返回为空")
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch {
            throw JSError.message("Python 源返回格式不对: \(error.localizedDescription)\n\(String(json.prefix(300)))")
        }
    }

    func meta() async throws -> (id: String, name: String, version: String, icon: String?,
                                 configSchemaJSON: String?, capabilities: [String]?,
                                 envPaths: [String]?, readme: String?, actionsJSON: String?,
                                 supportSections: Bool?) {
        let json = try await run(entry: "__meta", params: [:], timeout: 30)
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespaces)
        return (module.id,
                (name?.isEmpty == false ? name! : module.name),
                module.version, module.icon, nil,
                obj["capabilities"] as? [String], nil, nil, nil, nil)
    }

    func proxyImage(params: [String: Any]) async throws -> Data {
        let json = try await run(entry: "__proxy", params: params, timeout: 30)
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        let status = (obj["status"] as? NSNumber)?.intValue ?? 200
        guard status < 400, let b64 = obj["base64"] as? String,
              let data = Data(base64Encoded: b64), !data.isEmpty else {
            throw JSError.message("Python localProxy 取图失败 HTTP \(status)")
        }
        return data
    }

    /// localProxy 原始调用（回环代理服务器用）：status/mime/body/headers
    func localProxy(params: [String: Any]) async throws
        -> (status: Int, mime: String, body: Data, headers: [String: String]) {
        let json = try await run(entry: "__proxy", params: params, timeout: 30)
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        let status = (obj["status"] as? NSNumber)?.intValue ?? 200
        let mime = obj["mimeType"] as? String ?? "application/octet-stream"
        let body = (obj["base64"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        var headers: [String: String] = [:]
        if let raw = obj["headers"] as? [String: Any] {
            for (k, v) in raw { headers[k] = "\(v)" }
        }
        return (status, mime, body, headers)
    }


    /// py env 注入：只注入代码里以引号字面量引用过的键（同 JS 声明口径，
    /// 不把全部网盘 Cookie 塞给任意源）；值取 env.custom.<key>，
    /// 网盘名回落 cookie.<name>。probe（__meta）不注入，顶层代码拿不到凭据。
    private func referencedEnv(entry: String) -> [String: String] {
        guard entry != "__meta" else { return [:] }
        var out: [String: String] = [:]
        let keys = UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? []
        for key in keys where module.code.contains("\"\(key)\"")
            || module.code.contains("'\(key)'") {
            if let v = SecureStore.get("env.custom.\(key)"), !v.isEmpty {
                out[key] = v
            }
        }
        for name in ["uc", "xunlei", "quark", "baidu", "aliyun", "pan115",
                     "pan123", "tianyi", "woniu", "pikpak"] {
            guard let v = SecureStore.get("cookie.\(name)"), !v.isEmpty else { continue }
            // 短键与 _cookie 长键都认：只存 cookie.pan115 的用户，
            // 蜘蛛读 pan115_cookie 也要拿得到（4号遗留）
            for key in [name, "\(name)_cookie"] where out[key] == nil
                && (module.code.contains("\"\(key)\"")
                    || module.code.contains("'\(key)'")) {
                out[key] = v
            }
        }
        return out
    }

    /// parse=1 嗅探：url 是播放页不是流，拉页抠 m3u8/mp4 直链；
    /// 抠不到保留原样（下游仍按 parse=1 显形，不假装直链）。
    private func sniffParsePage(_ json: String) async -> String {
        guard var obj = (try? JSONSerialization.jsonObject(
                with: Data(json.utf8))) as? [String: Any],
              let parse = obj["parse"] as? String, parse == "1",
              let page = obj["url"] as? String,
              let pageURL = URL(string: page),
              pageURL.scheme?.hasPrefix("http") == true else { return json }
        var req = URLRequest(url: pageURL, timeoutInterval: 15)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                     + "AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        if let headers = obj["headers"] as? [String: Any] {
            for (k, v) in headers { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let html = String(data: data, encoding: .utf8) else { return json }
        let text = html.replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "\\u0026", with: "&")
        let pattern = #"https?://[^\s"'<>\\]+?\.(?:m3u8|mp4)(?:\?[^\s"'<>\\]*)?"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return json }
        let range = NSRange(text.startIndex..., in: text)
        let found = re.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
        guard let stream = found.first(where: { $0.contains(".m3u8") })
                ?? found.first else { return json }
        obj["url"] = stream
        obj["parse"] = "0"
        if stream.contains(".m3u8") { obj["format"] = "hls" }
        var headers = obj["headers"] as? [String: Any] ?? [:]
        if headers["Referer"] == nil { headers["Referer"] = page }
        obj["headers"] = headers
        guard let out = try? JSONSerialization.data(withJSONObject: obj),
              let text2 = String(data: out, encoding: .utf8) else { return json }
        return text2
    }

    // 回环地址归一：spider 按 TVBox 本地服务拼 127.0.0.1:<旧端口>/proxy?do=py&…
    // 或自起清洗服务带 url= 直链参数，旧端口在本机无服务必 -1004 连不上。
    // proxy 形态转本机 PythonProxyServer 注册；带嵌入直链的取直链。
    private func normalizeLoopback(_ raw: String) async throws -> String? {
        guard let u = URL(string: raw), let host = u.host,
              host == "127.0.0.1" || host == "localhost" else { return nil }
        let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        if u.path.contains("proxy") {
            let q = items.map { item -> String in
                let v = item.value?.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) ?? ""
                return item.name + "=" + v
            }.joined(separator: "&")
            return try await PythonProxyServer.shared.register(
                module: module, proxyURL: "proxy://do=py&" + q)
        }
        for item in items where ["url", "u", "src"].contains(item.name) {
            if let v = item.value, v.hasPrefix("http") { return v }
        }
        return nil
    }

    private func rewriteProxyURLs(_ json: String) async throws -> String {
        guard json.contains("proxy://") || json.contains("127.0.0.1")
                || json.contains("localhost"),
              var obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return json }
        if let url = obj["url"] as? String, url.hasPrefix("proxy://") {
            obj["url"] = try await PythonProxyServer.shared.register(module: module, proxyURL: url)
            obj["parse"] = "0"
        } else if let url = obj["url"] as? String,
                  let fixed = try await normalizeLoopback(url) {
            obj["url"] = fixed
            obj["parse"] = "0"
        }
        if var variants = obj["variants"] as? [[String: Any]] {
            for i in variants.indices {
                if let url = variants[i]["url"] as? String, url.hasPrefix("proxy://") {
                    variants[i]["url"] = try await PythonProxyServer.shared
                        .register(module: module, proxyURL: url)
                } else if let url = variants[i]["url"] as? String,
                          let fixed = try await normalizeLoopback(url) {
                    variants[i]["url"] = fixed
                }
            }
            obj["variants"] = variants
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return json }
        return text
    }

    private func run(entry: String, params: [String: Any], timeout: Double) async throws -> String {
        guard let bootstrap = Self.bootstrap else {
            throw JSError.message("Python 宿主脚本不在包内（feng_python_host.py 缺失）")
        }
        var ext: Any = module.ext ?? ""
        if (module.ext ?? "").isEmpty,
           let cfg = UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)"),
           !cfg.isEmpty {
            ext = cfg
        }
        let payload: [String: Any] = [
            "moduleId": module.id,
            "code": module.code,
            "entry": entry,
            "params": params,
            "ext": ext,
            "nameHint": module.name,
            "env": referencedEnv(entry: entry),
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload),
              let payloadJSON = String(data: payloadData, encoding: .utf8) else {
            throw JSError.message("Python 调用参数序列化失败")
        }
        let moduleName = module.name
        let moduleId = module.id
        // meta/proxy 不受熔断拦（探活与分片拉取不该被业务入口连累）
        let breakerExempt = entry == "__meta" || entry == "__proxy"
        Self.breakerLock.lock()
        let breakerOpen = !breakerExempt
            && Date() < (Self.breakerUntilByModule[moduleId] ?? .distantPast)
        Self.breakerLock.unlock()
        if breakerOpen {
            throw JSError.message("Python 源「\(moduleName)」熔断中（本源连续超时）；稍后再试，其他 py 源不受影响")
        }
        return try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var finished = false
            let finish: (Result<String, Error>) -> Void = { result in
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                cont.resume(with: result)
            }
            var started = false
            Self.queue(for: moduleId).async {
                // 排队期间已超时放弃的任务不真执行，防僵尸调用堵队列
                lock.lock(); let alreadyDone = finished
                if !alreadyDone { started = true }
                lock.unlock()
                if alreadyDone { return }
                var error: NSString?
                let raw = FengPythonCallForModule(bootstrap, payloadJSON,
                                                  moduleId, &error)
                // 调用真正跑完（成败都算）即已热：后续搜索按热源记账
                Self.breakerLock.lock()
                Self.warmedModules.insert(moduleId)
                Self.breakerLock.unlock()
                // 回退主解释器等显形信息不许吞：成功也留日志
                if let error, raw != nil { NSLog("[PythonHost] %@", error as String) }
                guard let raw else {
                    finish(.failure(JSError.message(
                        "Python 运行时失败：\(error as String? ?? "未知错误")")))
                    return
                }
                guard let obj = (try? JSONSerialization.jsonObject(
                        with: Data(raw.utf8))) as? [String: Any],
                      let ok = obj["ok"] as? Bool else {
                    finish(.failure(JSError.message("Python 宿主返回不可解析")))
                    return
                }
                if ok {
                    // 成功清本源计数与熔断截止（旧版不清 breakerUntil，
                    // 健康源恢复后仍被拒满 60 秒）
                    if !breakerExempt {
                        Self.breakerLock.lock()
                        Self.timeoutCounts[moduleId] = 0
                        Self.breakerUntilByModule[moduleId] = nil
                        Self.breakerLock.unlock()
                    }
                    let result = obj["result"] ?? NSNull()
                    if let data = try? JSONSerialization.data(
                            withJSONObject: result, options: [.fragmentsAllowed]),
                       let text = String(data: data, encoding: .utf8) {
                        finish(.success(text))
                    } else {
                        finish(.failure(JSError.message("Python 源结果序列化失败")))
                    }
                } else {
                    let trace = obj["error"] as? String ?? "未知错误"
                    // 只报最后几行人话，完整 traceback 太长刷屏
                    let lines = trace.split(separator: "\n").suffix(4).joined(separator: "\n")
                    finish(.failure(JSError.message("Python 源「\(moduleName)」出错：\n\(lines)")))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                lock.lock(); let alreadyDone = finished
                let didStart = started
                lock.unlock()
                // 只数真正执行中超时：排队未跑的无辜调用不计数；
                // meta/proxy 超时不进熔断账
                if !alreadyDone && didStart && !breakerExempt {
                    Self.breakerLock.lock()
                    let count = (Self.timeoutCounts[moduleId] ?? 0) + 1
                    if count >= 3 {
                        Self.breakerUntilByModule[moduleId] =
                            Date().addingTimeInterval(60)
                        Self.timeoutCounts[moduleId] = 0
                    } else {
                        Self.timeoutCounts[moduleId] = count
                    }
                    Self.breakerLock.unlock()
                }
                finish(.failure(JSError.message(
                    "Python 源入口超时（\(Int(timeout)) 秒；解释器串行，后续调用要等它跑完）")))
            }
        }
    }
}

/// Python localProxy 回环服务器：proxy://do=py&... 注册成
/// http://127.0.0.1:<动态端口>/pyproxy/<token> 给播放器拉（清单/分片/密钥）。
final class PythonProxyServer {
    static let shared = PythonProxyServer()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private let lock = NSLock()
    private var targets: [String: (module: JSModule, params: [String: Any])] = [:]
    private var starting: Task<Bool, Never>?

    func register(module: JSModule, proxyURL: String) async throws -> String {
        guard await ensureStarted() else {
            throw JSError.message("Python 本地代理起不来，proxy:// 地址无法播放")
        }
        var params: [String: Any] = [:]
        if let comps = URLComponents(string: proxyURL) {
            for item in comps.queryItems ?? [] where item.name != "do" {
                params[item.name] = item.value ?? ""
            }
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        lock.lock()
        if targets.count > 4096 { targets.removeAll() }
        targets[token] = (module, params)
        lock.unlock()
        let suffix = proxyURL.contains("m3u8") ? ".m3u8" : ""
        return "http://127.0.0.1:\(port)/pyproxy/\(token)\(suffix)"
    }

    private func ensureStarted() async -> Bool {
        lock.lock()
        if listener != nil && port != 0 { lock.unlock(); return true }
        if let starting { lock.unlock(); return await starting.value }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.start()
        }
        starting = task
        lock.unlock()
        let ok = await task.value
        lock.lock(); starting = nil; lock.unlock()
        return ok
    }

    private func start() async -> Bool {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        guard let l = try? NWListener(using: params) else { return false }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            self?.serve(conn, buffer: Data())
        }
        let ok: Bool = await withCheckedContinuation { cont in
            var resumed = false
            let resume: (Bool) -> Void = { value in
                if !resumed { resumed = true; cont.resume(returning: value) }
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: resume(true)
                case .failed, .cancelled:
                    self?.lock.lock(); self?.listener = nil; self?.port = 0; self?.lock.unlock()
                    resume(false)
                default: break
                }
            }
            l.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { resume(false) }
        }
        guard ok, let p = l.port else { return false }
        lock.lock(); listener = l; port = p.rawValue; lock.unlock()
        return true
    }

    private func serve(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            let text = String(data: buf, encoding: .utf8) ?? ""
            if !text.contains("\r\n\r\n") && !isComplete && buf.count < 65536 {
                self.serve(conn, buffer: buf); return
            }
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            let range = text.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("range:") }
                .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            Task {
                let (status, mime, body, extra) = await self.response(path: path, range: range)
                var head = "HTTP/1.1 \(status)\r\nContent-Type: \(mime)\r\n"
                head += "Content-Length: \(body.count)\r\nCache-Control: no-cache\r\n"
                head += "Connection: close\r\n"
                for (k, v) in extra where !["content-length", "content-type", "connection"]
                    .contains(k.lowercased()) {
                    head += "\(k): \(v)\r\n"
                }
                head += "\r\n"
                var payload = Data(head.utf8); payload.append(body)
                conn.send(content: payload, isComplete: true,
                          completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private func response(path: String, range: String?)
        async -> (String, String, Data, [String: String]) {
        let clean = URLComponents(string: "http://x" + path)?.path ?? path
        let name = (clean as NSString).lastPathComponent
            .replacingOccurrences(of: ".m3u8", with: "")
        lock.lock(); let target = targets[name]; lock.unlock()
        guard let target else {
            return ("404 Not Found", "text/plain", Data(), [:])
        }
        var params = target.params
        if let range { params["_range"] = range }
        do {
            let r = try await PythonModuleHost(module: target.module)
                .localProxy(params: params)
            let statusText = HTTPURLResponse.localizedString(forStatusCode: r.status)
            return ("\(r.status) \(statusText)", r.mime, r.body, r.headers)
        } catch {
            return ("502 Bad Gateway", "text/plain",
                    Data(error.localizedDescription.utf8), [:])
        }
    }
}
