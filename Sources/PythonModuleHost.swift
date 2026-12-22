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

    /// Python probe 静态扫描替代执行（0.3.115）：导入期不再 exec 未启用
    /// 代码（旧版 __meta 真跑顶层+getName，网络/文件副作用全无沙盒，
    /// 还把无 env 顶层缓存进子解释器）。meta 只需要名字+capabilities，
    /// 骨架扫描（注释/字符串抹除）静态提取：class Spider 存在性、
    /// 入口 def 清单、getName 字面量返回。语法深检留正式调用显形，
    /// 不冒充沙盒。正式入口仍走子解释器执行（用户启用后）。
    func meta() async throws -> (id: String, name: String, version: String, icon: String?,
                                 configSchemaJSON: String?, capabilities: [String]?,
                                 envPaths: [String]?, readme: String?, actionsJSON: String?,
                                 supportSections: Bool?) {
        let skel = EnvAccess.skeletonize(module.code, kind: .python)
        let text = skel.text
        func has(_ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        guard has(#"(?m)^\s*class\s+Spider\b"#) else {
            throw JSError.message("py 源里没有 class Spider")
        }
        // 括号配平粗检（骨架已抹字符串/注释）：明显截断的件导入期就报，
        // 不等用户点开才炸；配平不等于语法正确，不冒充完整解析。
        var depth: [Character: Int] = ["(": 0, "[": 0, "{": 0]
        let closers: [Character: Character] = [")": "(", "]": "[", "}": "{"]
        for ch in text {
            if depth[ch] != nil { depth[ch]! += 1 }
            if let open = closers[ch] {
                depth[open]! -= 1
                if depth[open]! < 0 {
                    throw JSError.message("py 源括号不配平（文件可能截断）")
                }
            }
        }
        if depth.values.contains(where: { $0 != 0 }) {
            throw JSError.message("py 源括号不配平（文件可能截断）")
        }
        var caps: [String] = []
        let capMap: [(String, String)] = [
            ("homeContent", "home"), ("categoryContent", "category"),
            ("searchContent", "search"), ("detailContent", "detail"),
            ("playerContent", "resolve"),
        ]
        for (defName, cap) in capMap
        where has("(?m)^\\s*(?:async\\s+)?def\\s+\(defName)\\s*\\(") {
            caps.append(cap)
        }
        // getName 字面量：def getName 后首个 return §n§
        var name = module.name
        if let defRange = text.range(
            of: #"(?m)^\s*(?:async\s+)?def\s+getName\s*\([^)]*\)\s*:"#,
            options: .regularExpression) {
            let tail = String(text[defRange.upperBound...].prefix(600))
            if let m = tail.range(of: #"return\s+§(\d+)§"#,
                                  options: .regularExpression) {
                let digits = tail[m].filter { $0.isNumber }
                if let idx = Int(digits),
                   skel.literals.indices.contains(idx) {
                    let literal = skel.literals[idx]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !literal.isEmpty { name = literal }
                }
            }
        }
        return (module.id, name, module.version, module.icon, nil,
                caps.isEmpty ? nil : caps, nil, nil, nil, nil)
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


    /// py env 注入（0.3.113 收紧）：只认锚定的 environ 访问表达式
    /// （os.getenv/os.environ[...] 等，注释/docstring/提示串不触发），
    /// 且过逐模块授权；只注模块实际读的键名，值走单槽读法。
    /// probe（__meta）不注入，顶层代码拿不到凭据。
    private func referencedEnv(entry: String) -> [String: String] {
        guard entry != "__meta" else { return [:] }
        var out: [String: String] = [:]
        for req in EnvAccess.allowedRequests(module: module) {
            guard let v = EnvAccess.value(forCanonical: req.canonical)
            else { continue }
            for slot in req.slots where slot.hasPrefix("environ:") {
                out[String(slot.dropFirst(8))] = v
            }
            // 声明槽（custom.x/cookies.x）对应 environ 键名 x：
            // py 源声明与 environ 读法同名时照样拿到
            for slot in req.slots where !slot.hasPrefix("environ:") {
                if let key = slot.split(separator: ".", maxSplits: 1).last {
                    out[String(key)] = v
                }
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
    // query 必须原样透传：旧版 queryItems 解码后用 .urlQueryAllowed 重编码，
    // 该集合不转义 &/=，嵌套签名里 %26 解成 & 后被拆成新参数、签名当场作废。
    // 原样串里 %26 仍是值内字符，注册侧按 & 切分才不会误拆。
    private func normalizeLoopback(_ raw: String) async throws -> String? {
        guard let u = URL(string: raw), let host = u.host?.lowercased(),
              ["http", "https"].contains(u.scheme?.lowercased() ?? ""),
              ["127.0.0.1", "localhost", "::1", "0.0.0.0"].contains(host)
        else { return nil }
        // 原始 query 子串（? 后、# 前）逐字保留，不解码不重编码
        var rawQuery = ""
        if let q = raw.firstIndex(of: "?") {
            let rest = raw[raw.index(after: q)...]
            rawQuery = String(rest.split(separator: "#", maxSplits: 1,
                                         omittingEmptySubsequences: false).first ?? "")
        }
        let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        // 收紧误判：路径段须恰为 proxy（/proxyfoo、/myproxy 不算），
        // 或 query 明确 do=py；普通回环地址不冒充 py 代理
        let pathSegs = u.path.split(separator: "/").map(String.init)
        // proxy 只认首段（/foo/proxy/bar 是普通回环页不误判）
        let isPyProxy = pathSegs.first == "proxy"
            || items.contains { $0.name == "do" && $0.value == "py" }
        if isPyProxy {
            // 已带 do=py 不重复拼；无 query 时只给 do=py
            let proxyURL = rawQuery.isEmpty ? "proxy://do=py"
                : (rawQuery == "do=py" || rawQuery.hasPrefix("do=py&")
                   ? "proxy://" + rawQuery
                   : "proxy://do=py&" + rawQuery)
            return try await PythonProxyServer.shared.register(
                module: module, proxyURL: proxyURL)
        }
        // 嵌入直链只认清洗/代理形态路径，普通回环页带 url 参数不误抽
        if let first = pathSegs.first, ["clean", "m3u8", "play"].contains(first) {
        for item in items where ["url", "u", "src"].contains(item.name) {
            if let v = item.value, v.hasPrefix("http") { return v }
        }
        }
        // 自起 /play 清单：路径段里嵌百分号编码的直链时解出来用；
        // 只有本机 id 的 /play/<id>.m3u8 无从还原（旧端口无服务），
        // 交 localProxy 按 path 参数试（spider 的 localProxy 常认 type/url，
        // 认不了会在播放器显形，不静默回死地址冒充可用）
        let segments = u.path.split(separator: "/").map(String.init)
        // 嵌入编码直链只在代理形态首段后认，普通回环路径不误抽
        let scanSegs = (segments.first.map {
            ["play", "clean", "m3u8", "proxy"].contains($0)
        } ?? false) ? Array(segments.dropFirst()) : []
        for seg in scanSegs {
            if let decoded = seg.removingPercentEncoding,
               decoded.hasPrefix("http://") || decoded.hasPrefix("https://") {
                return decoded
            }
        }
        if segments.first == "play" {
            let tail = segments.dropFirst().joined(separator: "/")
            // tail 原样拼 query 会被 &/#/?/空格拆参，逐段百分号编码保 / 分隔
            let encTail = tail.split(separator: "/", omittingEmptySubsequences: false)
                .map { $0.addingPercentEncoding(
                    withAllowedCharacters: .alphanumerics
                        .union(CharacterSet(charactersIn: "-._~"))) ?? String($0) }
                .joined(separator: "/")
            var q = "do=py&type=play&path=" + encTail
            // rawQuery 不许覆盖 path/type/do（后键覆盖前键会把 tail 换掉）
            let safeQuery = rawQuery.split(separator: "&").filter { pair in
                let k = pair.lowercased()
                return !k.hasPrefix("path=") && !k.hasPrefix("type=")
                    && !k.hasPrefix("do=")
            }.joined(separator: "&")
            if !safeQuery.isEmpty { q += "&" + safeQuery }
            return try await PythonProxyServer.shared.register(
                module: module, proxyURL: "proxy://" + q)
        }
        return nil
    }

    /// proxy:// / 回环单址归一（主链、档位、字幕、音轨、弹幕共用）
    private func rewriteOneURL(_ url: String) async throws -> String? {
        if url.hasPrefix("proxy://") {
            return try await PythonProxyServer.shared.register(
                module: module, proxyURL: url)
        }
        return try await normalizeLoopback(url)
    }

    private func rewriteProxyURLs(_ json: String) async throws -> String {
        let lowJSON = json.lowercased()
        guard lowJSON.contains("proxy://") || lowJSON.contains("127.0.0.1")
                || lowJSON.contains("localhost") || lowJSON.contains("::1")
                || lowJSON.contains("0.0.0.0"),
              var obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return json }
        if let url = obj["url"] as? String,
           let fixed = try await rewriteOneURL(url) {
            obj["url"] = fixed
            obj["parse"] = "0"
        }
        if var variants = obj["variants"] as? [[String: Any]] {
            for i in variants.indices {
                if let url = variants[i]["url"] as? String,
                   let fixed = try await rewriteOneURL(url) {
                    variants[i]["url"] = fixed
                }
            }
            obj["variants"] = variants
        }
        // 字幕/音轨/弹幕同为回环或 proxy:// 时一并归一：旧版只改主链与档位，
        // 字幕音轨仍指旧端口必连不上（无声/无字幕且不报错）
        if var subs = obj["subtitles"] as? [[String: Any]] {
            for i in subs.indices {
                if let url = subs[i]["url"] as? String,
                   let fixed = try await rewriteOneURL(url) {
                    subs[i]["url"] = fixed
                }
            }
            obj["subtitles"] = subs
        }
        if var audio = obj["audio"] as? [String: Any],
           let url = audio["url"] as? String,
           let fixed = try await rewriteOneURL(url) {
            audio["url"] = fixed
            obj["audio"] = audio
        }
        if let danmaku = obj["danmaku"] as? String,
           let fixed = try await rewriteOneURL(danmaku) {
            obj["danmaku"] = fixed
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
        // probe 期 ext 整串不给（顶层代码可经栈帧读 payload，
        // moduleConfig 回落份是用户凭据）；正式调用路径不变
        if entry == "__meta" { ext = "" }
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
        // proxy://do=py&k=v 形态无 ?，URLComponents.queryItems 恒 nil，
        // 旧版 params 恒空、localProxy 拿不到任何参数。手动按 & 切原始串：
        // 值内 %26/%3D 在切分时仍是编码形态不会误拆，切完再逐值解码，
        // 解出的 &/= 只进值本身。兼容 proxy://?k=v 与 proxy://host?k=v。
        var rawParams = proxyURL
        if let schemeEnd = rawParams.range(of: "://") {
            rawParams = String(rawParams[schemeEnd.upperBound...])
        }
        if let q = rawParams.firstIndex(of: "?") {
            rawParams = String(rawParams[rawParams.index(after: q)...])
        }
        if let hash = rawParams.firstIndex(of: "#") {
            rawParams = String(rawParams[..<hash])
        }
        for pair in rawParams.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1,
                                omittingEmptySubsequences: false)
            guard let rawKey = kv.first, !rawKey.isEmpty else { continue }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            if key == "do" { continue }
            let rawValue = kv.count > 1 ? String(kv[1]) : ""
            // 首键胜：我们拼的 path/type 在前，尾随 query 同名键不覆盖
            if params[key] == nil {
                params[key] = rawValue.removingPercentEncoding ?? rawValue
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
