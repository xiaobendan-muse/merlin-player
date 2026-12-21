import Foundation
import UIKit
import JavaScriptCore
import CommonCrypto
import CryptoKit
import SafariServices

enum JSError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

/// Hamo 协议 (apiVersion 3) JS 宿主：每次调用新建 JSContext，顶层代码重跑，
/// 状态走 $cache/$storage（UserDefaults，按模块隔离）。
final class JSModuleHost {
    let module: JSModule
    init(module: JSModule) { self.module = module }

    // MARK: - 对外入口
    func call<T: Decodable>(_ entry: String, params: [String: Any], timeout: Double = 90,
                            forceRefresh: Bool = false) async throws -> T {
        let json = try await run(entry: entry, params: params, timeout: timeout,
                                 forceRefresh: forceRefresh)
        guard let data = json.data(using: .utf8) else { throw JSError.message("返回为空") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw JSError.message("返回格式不对: \(error.localizedDescription)\n\(String(json.prefix(300)))") }
    }

    func meta() async throws -> (id: String, name: String, version: String, icon: String?, configSchemaJSON: String?, capabilities: [String]?, envPaths: [String]?, readme: String?, actionsJSON: String?, supportSections: Bool?) {
        let json = try await run(entry: "__meta", params: [:])
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        guard let rawId = obj["id"] as? String,
              !rawId.trimmingCharacters(in: .whitespaces).isEmpty,
              let rawName = obj["name"] as? String,
              !rawName.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw JSError.message("模块 meta 无效（需要 apiVersion:3 + type:source + meta.id/name 非空）")
        }
        let id = rawId.trimmingCharacters(in: .whitespaces)
        let name = rawName.trimmingCharacters(in: .whitespaces)
        if let v = obj["version"], !(v is NSNull),
           (v as? String)?.trimmingCharacters(in: .whitespaces).isEmpty != false {
            throw JSError.message("meta.version 须为非空字符串")
        }
        var schemaJSON: String?
        if let schema = obj["configSchema"], !(schema is NSNull),
           let data = try? JSONSerialization.data(withJSONObject: schema) {
            schemaJSON = String(data: data, encoding: .utf8)
        }
        // capabilities 校验：声明了就必须在白名单内且函数真实存在；personCredits 须同声明 detail
        var caps: [String]?
        if let raw = obj["capabilities"], !(raw is NSNull) {
            guard let list = raw as? [String] else { throw JSError.message("capabilities 必须是字符串数组") }
            if list.isEmpty { throw JSError.message("capabilities 不能为空数组（不声明请整段省略）") }
            if Set(list).count != list.count { throw JSError.message("capabilities 有重复") }
            let allowed: Set<String> = ["home", "category", "search", "detail", "resolve", "lyrics", "lazyImage", "person", "personCredits"]
            let present = Set((obj["present"] as? [String]) ?? [])
            for c in list {
                if !allowed.contains(c) { throw JSError.message("capabilities 含不支持的入口: \(c)") }
                if !present.contains(c) { throw JSError.message("capabilities 声明了 \(c) 但模块没有该函数") }
            }
            if list.contains("personCredits") && !list.contains("detail") {
                throw JSError.message("声明 personCredits 必须同时声明 detail")
            }
            caps = list
        }
        // env 声明校验：路径形如 cookies.xxx / custom.xxx，≤128 条不重复
        var envPaths: [String]?
        if let raw = obj["env"], !(raw is NSNull) {
            guard let list = raw as? [String] else { throw JSError.message("env 必须是字符串数组") }
            if list.count > 128 { throw JSError.message("env 声明超过 128 条") }
            if Set(list).count != list.count { throw JSError.message("env 声明有重复") }
            // 协议口径：key 字母/_/$ 开头、≤128 字符、禁用 __proto__/prototype/constructor
            let re = try? NSRegularExpression(pattern: "^(cookies|custom)\\.[A-Za-z_$][A-Za-z0-9_$-]{0,127}$")
            for p in list {
                let key = String(p.split(separator: ".", maxSplits: 1).last ?? "")
                let ok = re?.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil
                    && !["__proto__", "prototype", "constructor"].contains(key)
                if !ok { throw JSError.message("env 路径不合法: \(p)（须 cookies.xxx 或 custom.xxx，key 字母/_/$ 开头）") }
            }
            envPaths = list
        }
        // hawk.actions 校验（协议 §2.3）：≤3 个、id 非空唯一、title 非空、
        // handler 为合法标识符且 globalThis 上真实存在函数（__meta 脚本回存在性）
        var actionsJSON: String?
        if let raw = obj["actions"], !(raw is NSNull) {
            guard let list = raw as? [[String: Any]] else {
                throw JSError.message("hawk.actions 必须是对象数组")
            }
            if list.count > 3 { throw JSError.message("hawk.actions 最多声明 3 个按钮") }
            let handlerExists = ((obj["actionHandlers"] as? [Any]) ?? [])
                .map { ($0 as? NSNumber)?.boolValue ?? false }
            let handlerRe = try? NSRegularExpression(pattern: "^[A-Za-z_$][A-Za-z0-9_$]*$")
            var seenIds: Set<String> = []
            var sanitized: [[String: String]] = []
            for (i, a) in list.enumerated() {
                guard let aid = a["id"] as? String,
                      !aid.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw JSError.message("hawk.actions[\(i)].id 须为非空字符串")
                }
                if !seenIds.insert(aid).inserted {
                    throw JSError.message("hawk.actions id 重复: \(aid)")
                }
                guard let title = a["title"] as? String,
                      !title.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw JSError.message("hawk.actions[\(i)].title 须为非空字符串")
                }
                guard let handler = a["handler"] as? String,
                      handlerRe?.firstMatch(in: handler,
                                            range: NSRange(handler.startIndex..., in: handler)) != nil else {
                    throw JSError.message("hawk.actions[\(i)].handler 不是合法函数名: \(a["handler"] ?? "nil")")
                }
                guard i < handlerExists.count, handlerExists[i] else {
                    throw JSError.message("hawk.actions handler \(handler) 在 globalThis 上不存在")
                }
                sanitized.append(["id": aid, "title": title, "handler": handler])
            }
            if !sanitized.isEmpty,
               let data = try? JSONSerialization.data(withJSONObject: sanitized) {
                actionsJSON = String(data: data, encoding: .utf8)
            }
        }
        return (id, name, (obj["version"] as? String) ?? "1.0.0", obj["icon"] as? String, schemaJSON, caps, envPaths, obj["readme"] as? String, actionsJSON, (obj["supportSections"] as? NSNumber)?.boolValue)
    }

    /// 映匣 getProxy 封面代理回调：模块 proxy(params) 回
    /// [status, mime, base64, headers, true] 或 {status,mimeType,base64}。
    func proxyImage(params: [String: Any]) async throws -> Data {
        let json = try await run(entry: "__proxy", params: params, timeout: 20)
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8))
        if let arr = obj as? [Any], arr.count >= 3 {
            let status = (arr[0] as? NSNumber)?.intValue ?? 200
            guard status < 400, let b64 = arr[2] as? String,
                  let data = Data(base64Encoded: b64), !data.isEmpty else {
                throw JSError.message("proxy 取图失败 HTTP \(status)")
            }
            return data
        }
        if let dict = obj as? [String: Any],
           let b64 = (dict["base64"] as? String) ?? (dict["data"] as? String),
           let data = Data(base64Encoded: b64), !data.isEmpty {
            return data
        }
        throw JSError.message("proxy 返回形态不对（须 [status,mime,base64,...]）")
    }

    /// 模块设置页自定义按钮（协议 §2.3）：调用 globalThis[handler]({id}, context)。
    /// config 为设置页当前配置（未保存的编辑值也算），schema default 由 run() 补齐。
    func runAction(handler: String, actionId: String, config: [String: Any]) async throws {
        let re = try? NSRegularExpression(pattern: "^[A-Za-z_$][A-Za-z0-9_$]*$")
        guard re?.firstMatch(in: handler, range: NSRange(handler.startIndex..., in: handler)) != nil else {
            throw JSError.message("按钮 handler 不合法: \(handler)")
        }
        _ = try await run(entry: "__action", params: [:],
                          configOverride: config,
                          action: (handler: handler, id: actionId))
    }

    // MARK: - 核心执行
    private func run(entry: String, params: [String: Any],
                     timeout: Double = 90,
                     configOverride: [String: Any]? = nil,
                     action: (handler: String, id: String)? = nil,
                     forceRefresh: Bool = false) async throws -> String {
        let module = self.module
        return try await withCheckedThrowingContinuation { cont in
            let queue: DispatchQueue = DispatchQueue(label: "js.host.\(module.id)")
            queue.async(execute: DispatchWorkItem {
                guard let ctx = JSContext() else {
                    cont.resume(throwing: JSError.message("JS 引擎初始化失败"))
                    return
                }
                let lock = NSLock()
                var finished = false
                // 句柄注册表随本次调用生灭：finish 时清理未保存暂存（协议 §11.1.1）
                let registry = HamoHandleRegistry()
                var timer: EntryTimer?
                let finish: (Result<String, Error>) -> Void = { r in
                    lock.lock()
                    if finished { lock.unlock(); return }
                    finished = true
                    lock.unlock()
                    timer?.stop()
                    registry.close()
                    cont.resume(with: r)
                }
                // 记录未捕获异常：handler 吞掉后 ctx.exception 可能为空，靠它兜底报错不挂 90 秒
                var recordedException: String?
                ctx.exceptionHandler = { _, exc in
                    recordedException = exc?.toString() ?? "未知 JS 异常"
                }
                // 入口时限默认 90 秒；resolve 首次 $http.download 时剩余时限重设为 15 分钟
                let entryTimer = EntryTimer { message in
                    finish(.failure(JSError.message(message)))
                }
                timer = entryTimer
                entryTimer.start(after: timeout, message: "入口超时（\(Int(timeout)) 秒）")
                self.installBridges(ctx: ctx, queue: queue, registry: registry,
                                    isFinished: {
                                        lock.lock(); defer { lock.unlock() }
                                        return finished
                                    },
                                    onFirstDownload: {
                                        if entry == "resolve" {
                                            entryTimer.extendOnce(after: 15 * 60,
                                                                  message: "入口超时（15 分钟，download 延时后）")
                                        }
                                    })
                ctx.evaluateScript(Self.shim)
                // 网盘 Cookie 全集（NetdiskProvider 同口径）：canonical 名 + 常用别名
                var panCookies: [String: String] = [:]
                for name in ["uc", "xunlei", "quark", "baidu", "aliyun", "pan115", "pan123", "tianyi", "woniu", "pikpak", "googledrive", "qishui", "netease", "youku", "tencent", "iqiyi", "bilibili"] {
                    panCookies[name] = SecureStore.get("cookie.\(name)") ?? ""
                }
                panCookies["ali"] = panCookies["aliyun"]
                panCookies["123"] = panCookies["pan123"]
                panCookies["189"] = panCookies["tianyi"]
                var envObj: [String: Any]
                // 存量模块 envPaths 是导入时扫描的旧表（蜗牛后补的键不在表里，
                // 填了也注入不到）：运行时按代码字面引用补扫已知键合并
                // 安全收口（2号复核）：__meta probe 期一律不注入任何 Cookie
                // （含已声明 envPaths），顶层代码在导入/更新探测时无从外发；
                // 补扫只认引号字面量/cookies.x 明确引用，裸子串不算声明
                var derivedPaths = entry == "__meta" ? [] : (module.envPaths ?? [])
                if entry != "__meta" {
                    // 全账号键（网盘+汽水/网易云/优酷/腾讯/爱奇艺/B站）：
                    // 存量模块 envPaths 旧表缺后补键，运行时按明确引用补扫
                    for k in ["woniu_cookie", "quark_cookie", "pan115_cookie",
                              "baidu_cookie", "uc_cookie", "ali_cookie",
                              "netease", "netease_cookie", "qishui", "qishui_cookie",
                              "youku", "youku_cookie", "tencent", "tencent_cookie",
                              "iqiyi", "iqiyi_cookie", "bilibili", "bilibili_cookie",
                              "googledrive", "googledrive_cookie",
                              "javdb_user", "javdb_pass", "cf_clearance"]
                    where (module.code.contains("\"" + k + "\"")
                           || module.code.contains("'" + k + "'")
                           || module.code.contains("." + k))
                        && !derivedPaths.contains("custom." + k) {
                        derivedPaths.append("custom." + k)
                    }
                    for pan in ["uc", "xunlei", "quark", "baidu", "aliyun", "pan115", "pan123", "tianyi",
                              "woniu", "pikpak", "googledrive", "qishui", "netease",
                              "youku", "tencent", "iqiyi", "bilibili"]
                    where module.code.contains("cookies." + pan)
                        && !derivedPaths.contains("cookies." + pan) {
                        derivedPaths.append("cookies." + pan)
                    }
                    // 所有变量同病一起修：代码里明确写 $env.custom.x /
                    // custom.x / cookies.x（或 ["x"] 形态）即算声明，
                    // 存量 envPaths 旧表缺谁补谁（javdb_user/pass 等），
                    // 不再逐键打补丁。只注入用户已填/账号中心的值，
                    // __meta probe 期上面已清空不注入。
                    if let re = try? NSRegularExpression(
                        pattern: "(?:custom|cookies)(?:\\.([A-Za-z_$][A-Za-z0-9_$]*)|\\[\\s*[\"']([A-Za-z_$][A-Za-z0-9_$]*)[\"']\\s*\\])") {
                        let ns = module.code as NSString
                        for m in re.matches(in: module.code,
                                            range: NSRange(location: 0, length: ns.length)) {
                            let whole = ns.substring(with: m.range)
                            let kind = whole.hasPrefix("cookies") ? "cookies" : "custom"
                            let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                            guard r.location != NSNotFound else { continue }
                            let key = ns.substring(with: r)
                            if ["__proto__", "prototype", "constructor"].contains(key) { continue }
                            let path = kind + "." + key
                            if !derivedPaths.contains(path) { derivedPaths.append(path) }
                        }
                    }
                    // 用户在环境变量页自己添加的键：代码引号/属性明确引用即注入
                    for k in UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? []
                    where (module.code.contains("\"" + k + "\"")
                           || module.code.contains("'" + k + "'")
                           || module.code.contains("." + k))
                        && !derivedPaths.contains("custom." + k) {
                        derivedPaths.append("custom." + k)
                    }
                }
                if !derivedPaths.isEmpty {
                    let paths = derivedPaths
                    // 只按声明/明确引用注入；probe 期 derivedPaths 已清空，顶层代码无从外发凭据
                    var cookies: [String: Any] = [:]
                    var custom: [String: Any] = [:]
                    for p in paths {
                        let parts = p.split(separator: ".", maxSplits: 1).map(String.init)
                        guard parts.count == 2 else { continue }
                        if parts[0] == "cookies" {
                            // 先查网盘 cookie.xxx；八家之外（如 cookies.netease、
                            // cookies.cf_clearance）回落设置页统一填的 env.custom.xxx
                            var v: String? = panCookies[parts[1]]
                            if v?.isEmpty != false {
                                v = SecureStore.get("env.custom.\(parts[1])")
                            }
                            cookies[parts[1]] = (v?.isEmpty == false) ? v! : NSNull()
                        } else {
                            var v = SecureStore.get("env.custom.\(parts[1])")
                            if v?.isEmpty != false {
                                // 网盘页填的 cookie.xxx 与 env.custom.xxx_cookie 同源回落
                                let base = parts[1].hasSuffix("_cookie")
                                    ? String(parts[1].dropLast(7)) : parts[1]
                                v = panCookies[base]
                            }
                            custom[parts[1]] = (v?.isEmpty == false) ? v! : NSNull()
                        }
                    }
                    envObj = ["cookies": cookies, "custom": custom]
                } else {
                    // 未声明 env 的模块不注入任何 Cookie（P0-1：旧版给全部八家）
                    envObj = ["cookies": [String: Any](), "custom": [String: Any]()]
                }
                let envJSON = (try? JSONSerialization.data(withJSONObject: envObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                var cfgObj = configOverride
                    ?? UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
                // configSchema default 未打开配置页也注入（已保存值优先）
                if let schemaJSON = module.configSchemaJSON,
                   let data = schemaJSON.data(using: .utf8),
                   let fields = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                    for f in fields {
                        guard let k = f["key"] as? String else { continue }
                        // 已存 null 与未存同等补默认（旧版 null 钉死不补）
                        if (cfgObj[k] == nil || cfgObj[k] is NSNull), let d = f["default"] {
                            cfgObj[k] = d
                        }
                        // select 型已存值不在 options 内回落默认，不把非法 config 喂模块
                        if (f["type"] as? String) == "select",
                           let opts = f["options"] as? [[String: Any]], !opts.isEmpty,
                           let cur = cfgObj[k] as? String,
                           !opts.contains(where: { ($0["value"] as? String) == cur }),
                           let d = f["default"] {
                            cfgObj[k] = d
                        }
                    }
                }
                let cfgJSON = (try? JSONSerialization.data(withJSONObject: cfgObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                ctx.evaluateScript("var __config = \(cfgJSON);")
                let idJSON = (try? JSONSerialization.data(withJSONObject: module.id, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\"" 
                let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
                let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
                let localeId = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
                ctx.evaluateScript("$env.module.id = \(idJSON); $env.app.version = '\(appVersion)'; $env.app.build = '\(appBuild)'; $env.app.locale = '\(localeId)'; Object.assign($env, \(envJSON));")
                ctx.evaluateScript(module.code)
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "模块加载失败")))
                    return
                }
                if let recordedException {
                    finish(.failure(JSError.message(recordedException)))
                    return
                }
                                guard let paramsJSON = (try? JSONSerialization.data(withJSONObject: params))
                    .flatMap({ String(data: $0, encoding: .utf8) }) else {
                    finish(.failure(JSError.message("params 序列化失败")))
                    return
                }
                let script: String
                if entry == "__meta" {
                    script = """
                    (function(){
                      var h = globalThis.hawk;
                      if (!h || h.apiVersion !== 3 || h.type !== 'source') throw new Error('不是 apiVersion 3 source 模块');
                      var names=['home','category','search','detail','resolve','lyrics','lazyImage','person','personCredits'];
                      var present=names.filter(function(n){return typeof h[n]==='function';});
                      var actions = (h.actions === undefined ? null : h.actions);
                      var actionHandlers = Array.isArray(actions) ? actions.map(function(a){
                        return !!(a && typeof a.handler === 'string' && typeof globalThis[a.handler] === 'function');
                      }) : null;
                      return JSON.stringify({id:h.meta.id, name:h.meta.name, version:h.meta.version, icon:h.meta.icon||null, configSchema:h.configSchema||null, capabilities:h.capabilities||null, env:h.env||null, readme:(h.meta&&h.meta.readme)||h.readme||null, supportSections:(h.meta&&typeof h.meta.supportSections==='boolean')?h.meta.supportSections:null, present:present, actions:actions, actionHandlers:actionHandlers});
                    })()
                    """
                    ctx.exception = nil
                    recordedException = nil
                    if let v = ctx.evaluateScript(script), !v.isUndefined {
                        finish(.success(v.toString() ?? "{}"))
                    } else if let exc = ctx.exception {
                        finish(.failure(JSError.message(exc.toString() ?? "meta 读取失败")))
                    } else if let recordedException {
                        finish(.failure(JSError.message(recordedException)))
                    } else {
                        finish(.failure(JSError.message("meta 执行无返回")))
                    }
                    return
                }
                let allowedEntries: Set<String> = ["home", "category", "search", "detail", "resolve", "lyrics", "lazyImage", "person", "personCredits", "__meta", "__action", "__proxy"]
                guard allowedEntries.contains(entry) else {
                    finish(.failure(JSError.message("入口不合法: \(entry)")))
                    return
                }
                let entryJSON = (try? JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                if let action {
                    // 自定义按钮：globalThis[handler]({id}, context)，错误经 promise 抛回设置页显示
                    let handlerJSON = (try? JSONSerialization.data(withJSONObject: action.handler,
                                                                   options: [.fragmentsAllowed]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                    let actionIdJSON = (try? JSONSerialization.data(withJSONObject: action.id,
                                                                    options: [.fragmentsAllowed]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                    script = """
                    (async function(){
                      var __handler = \(handlerJSON);
                      var fn = globalThis[__handler];
                      if (typeof fn !== 'function') throw new Error('按钮 handler 不存在: ' + __handler);
                      var context = {config:__config, instanceId:'default', requestId:'\(UUID().uuidString)', forceRefresh:\(forceRefresh)};
                      await fn({id: \(actionIdJSON)}, context);
                      return JSON.stringify(null);
                    })()
                    """
                } else if entry == "__proxy" {
                    script = """
                    (async function(){
                      var fn = (typeof globalThis.proxy === 'function') ? globalThis.proxy
                        : (globalThis.hawk && typeof globalThis.hawk.proxy === 'function') ? globalThis.hawk.proxy
                        : (typeof __drpyExports !== 'undefined' && __drpyExports && typeof __drpyExports.proxy === 'function') ? __drpyExports.proxy
                        : null;
                      if (!fn) throw new Error('模块没有 proxy 入口（getProxy 封面代理）');
                      var r = await fn(\(paramsJSON));
                      return JSON.stringify(r === undefined ? null : r);
                    })()
                    """
                } else {
                    script = """
                    (async function(){
                      var h = globalThis.hawk;
                      var __entry = \(entryJSON);
                      if (!h || typeof h[__entry] !== 'function') throw new Error('模块没有 ' + __entry + ' 入口');
                      var params = \(paramsJSON);
                      var context = {config:__config, instanceId:'default', requestId:'\(UUID().uuidString)', forceRefresh:\(forceRefresh)};
                      var r = await h[__entry](params, context);
                      return JSON.stringify(r === undefined ? null : r);
                    })()
                    """
                }
                ctx.exception = nil
                recordedException = nil
                guard let promise = ctx.evaluateScript(script) else {
                    finish(.failure(JSError.message(recordedException ?? ctx.exception?.toString() ?? "入口执行失败")))
                    return
                }
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "入口执行失败")))
                    return
                }
                if let recordedException {
                    finish(.failure(JSError.message(recordedException)))
                    return
                }
                let onOK: @convention(block) (JSValue) -> Void = { v in
                    finish(.success(v.toString() ?? "null"))
                }
                let onErr: @convention(block) (JSValue) -> Void = { v in
                    let msg = v.objectForKeyedSubscript("message")?.toString() ?? v.toString() ?? "未知错误"
                    finish(.failure(JSError.message(msg)))
                }
                promise.invokeMethod("then", withArguments: [unsafeBitCast(onOK, to: AnyObject.self),
                                                              unsafeBitCast(onErr, to: AnyObject.self)])
                // then 调用本身抛错时立即失败，不等 90 秒超时（finish 有防重入）
                if let exc = ctx.exception {
                    finish(.failure(JSError.message(exc.toString() ?? "入口 then 调用失败")))
                } else if let recordedException {
                    finish(.failure(JSError.message(recordedException)))
                }
            })
        }
    }

    // MARK: - 原生桥
    private func installBridges(ctx: JSContext, queue: DispatchQueue,
                                registry: HamoHandleRegistry,
                                isFinished: @escaping () -> Bool,
                                onFirstDownload: @escaping () -> Void) {
        let moduleId = module.id
        let moduleVersion = module.version
        // 挂起上限 128（协议 §12）：超限桥调用直接拒绝，不无上限并发打爆
        let pendingLock = NSLock()
        var pending = 0
        func acquirePending() -> Bool {
            pendingLock.lock(); defer { pendingLock.unlock() }
            if pending >= 128 { return false }
            pending += 1
            return true
        }
        func releasePending() {
            pendingLock.lock(); pending = max(0, pending - 1); pendingLock.unlock()
        }
        // __native(name, payloadJSON, callback) callback(errString, resultJSON)
        let native: @convention(block) (String, String, JSValue) -> Void = { name, payload, cb in
            let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] ?? [:]
            func done(_ err: String?, _ result: Any?, sync: Bool = false) {
                // 入口已结束/超时：迟到回调不再恢复 JS（防超时后写存储/弹窗/再发请求）
                if isFinished() { return }
                let deliver = {
                    if isFinished() { return }
                    var args: [Any] = [err ?? NSNull()]
                    if let result,
                       let data = try? JSONSerialization.data(withJSONObject: result),
                       let s = String(data: data, encoding: .utf8) {
                        args.append(s)
                    } else {
                        args.append(NSNull())
                    }
                    cb.call(withArguments: args)
                }
                if sync { deliver() } else { queue.async(execute: deliver) }
            }
            switch name {
            case "http":
                guard acquirePending() else { done("挂起请求超过 128 上限", nil); break }
                Self.http(obj) { err, res in releasePending(); done(err, res) }
            case "httpSync":
                // drpy prelude req 是同步的：在 JS 队列线程阻塞等结果（非主线程）
                let sem = DispatchSemaphore(value: 0)
                var syncErr: String?
                var syncRes: Any?
                Self.http(obj) { err, res in
                    syncErr = err; syncRes = res; sem.signal()
                }
                _ = sem.wait(timeout: .now() + 65)
                done(syncErr ?? (syncRes == nil ? "请求超时" : nil), syncRes, sync: true)
            case "sleep":
                guard acquirePending() else { done("挂起请求超过 128 上限", nil); break }
                let ms = min(max((obj["ms"] as? NSNumber)?.doubleValue ?? 0, 0), 60000)
                queue.asyncAfter(deadline: .now() + ms / 1000) { releasePending(); done(nil, ["ok": true]) }
            case "cacheGet":
                let v = KVStore.shared.cacheGet(moduleId, obj["key"] as? String ?? "")
                done(nil, ["hit": v != nil, "value": v ?? NSNull()], sync: true)
            case "cacheSet":
                if obj["ttl"] != nil && !(obj["ttl"] is NSNumber) {
                    done("KV ttl 须为数字", nil, sync: true); break
                }
                if KVStore.shared.cacheSet(moduleId, obj["key"] as? String ?? "",
                                           obj["value"], ttl: (obj["ttl"] as? NSNumber)?.doubleValue ?? 3600) {
                    done(nil, ["ok": true], sync: true)
                } else {
                    done("KV 写入失败：值不可 JSON 序列化", nil, sync: true)
                }
            case "cacheDelete":
                KVStore.shared.cacheDelete(moduleId, obj["key"] as? String ?? "")
                done(nil, ["ok": true], sync: true)
            case "cacheClear":
                KVStore.shared.cacheClear(moduleId)
                done(nil, ["ok": true], sync: true)
            case "storageGet":
                let v = KVStore.shared.storageGet(moduleId, obj["key"] as? String ?? "")
                done(nil, ["hit": v != nil, "value": v ?? NSNull()], sync: true)
            case "storageSet":
                if KVStore.shared.storageSet(moduleId, obj["key"] as? String ?? "", obj["value"]) {
                    done(nil, ["ok": true], sync: true)
                } else {
                    done("KV 写入失败：值不可 JSON 序列化", nil, sync: true)
                }
            case "storageDelete":
                KVStore.shared.storageDelete(moduleId, obj["key"] as? String ?? "")
                done(nil, ["ok": true], sync: true)
            case "storageClear":
                KVStore.shared.storageClear(moduleId)
                done(nil, ["ok": true], sync: true)
            case "crypto":
                done(nil, CryptoBridge.handle(obj), sync: true)
            case "decodeText":
                let data = Data(base64Encoded: obj["dataBase64"] as? String ?? "") ?? Data()
                done(nil, ["value": Self.decodeText(data, charset: obj["charset"] as? String)], sync: true)
            case "toast":
                let msg = obj["msg"] as? String ?? ""
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Notification.Name("MerlinToast"), object: msg)
                }
                done(nil, ["ok": true], sync: true)
            case "appCopy":
                // $app.copyToClipboard(text) → null；写入剪贴板并提示已复制
                guard let text = obj["text"] as? String else {
                    done("$app.copyToClipboard 参数须为字符串", nil, sync: true); break
                }
                DispatchQueue.main.async {
                    UIPasteboard.general.string = text
                    NotificationCenter.default.post(name: Notification.Name("MerlinToast"),
                                                    object: "已复制")
                    done(nil, ["value": NSNull()])
                }
            case "appOpenURL":
                // $app.openURL(url, {mode}) → null；inApp 内置网页关闭后回，browser 系统打开成功后回
                guard let u = URL(string: obj["url"] as? String ?? ""),
                      let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = u.host, !host.isEmpty, u.user == nil, u.password == nil else {
                    done("$app.openURL 地址无效（只许带 host、无账密的 http/https）", nil, sync: true)
                    break
                }
                let mode = obj["mode"] as? String ?? "inApp"
                guard mode == "inApp" || mode == "browser" else {
                    done("$app.openURL mode 只许 inApp/browser", nil, sync: true); break
                }
                AppBridgeUI.shared.openURL(u, mode: mode) { err in
                    done(err, ["value": NSNull()])
                }
            case "appAlert", "appConfirm", "appPrompt":
                // $app.alert/confirm/prompt({title, message?, placeholder?, defaultValue?})
                guard let title = obj["title"] as? String,
                      !title.trimmingCharacters(in: .whitespaces).isEmpty else {
                    done("$app 对话框 title 须为非空字符串", nil, sync: true); break
                }
                let message = obj["message"] as? String
                if name == "appAlert" {
                    AppBridgeUI.shared.alert(title: title, message: message) { err, value in
                        done(err, ["value": value])
                    }
                } else if name == "appConfirm" {
                    AppBridgeUI.shared.confirm(title: title, message: message) { err, value in
                        done(err, ["value": value])
                    }
                } else {
                    AppBridgeUI.shared.prompt(title: title, message: message,
                                              placeholder: obj["placeholder"] as? String,
                                              defaultValue: obj["defaultValue"] as? String) { err, value in
                        done(err, ["value": value])
                    }
                }
            case "httpDownload":
                onFirstDownload()
                if obj["key"] != nil || obj["ext"] != nil {
                    // 旧自创形态 $http.download(url, {key, ext, headers}) → {url, cached}（兼容保留）
                    let key = obj["key"] as? String ?? (obj["url"] as? String ?? "")
                    let ext = obj["ext"] as? String ?? "mp4"
                    if let hit = HamoFile.cachedURL(moduleId: moduleId, version: moduleVersion, key: key, ext: ext) {
                        done(nil, ["url": hit, "cached": true]); break
                    }
                    var dl = obj
                    dl["responseType"] = "base64"
                    dl["maxBytes"] = HamoFile.maxBytes
                    Self.http(dl) { err, res in
                        if let err { done(err, nil); return }
                        let r = res as? [String: Any] ?? [:]
                        guard let b64 = r["dataBase64"] as? String,
                              let data = Data(base64Encoded: b64) else {
                            done("下载为空", nil); return
                        }
                        if data.count > HamoFile.maxBytes {
                            done("文件超过 4MiB 上限", nil); return
                        }
                        if let saved = HamoFile.save(moduleId: moduleId, version: moduleVersion,
                                                     key: key, ext: ext, data: data) {
                            done(nil, ["url": saved, "cached": false])
                        } else {
                            done("保存失败（扩展名不在白名单？）", nil)
                        }
                    }
                } else {
                    // 协议形态 $http.download(url, {headers, params, timeout}) → {file, size}
                    // 流式写磁盘暂存，不整包进内存、无 4MiB 上限
                    Self.downloadToStaging(obj, registry: registry) { err, res in
                        done(err, res)
                    }
                }
            case "fileCreateHandle":
                // $file.create() → 空的可读写暂存句柄
                let url = registry.newStagingURL()
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    done("$file.create 创建暂存文件失败", nil, sync: true); break
                }
                if let id = registry.register(url: url, writable: true) {
                    done(nil, ["handle": id], sync: true)
                } else {
                    try? FileManager.default.removeItem(at: url)
                    done("调用已结束，句柄不可用", nil, sync: true)
                }
            case "fileReadHandle":
                guard let entry = registry.entry(obj["handle"] as? String ?? "") else {
                    done("文件句柄无效或已失效", nil, sync: true); break
                }
                guard let offset = Self.int64Value(obj["offset"]),
                      let length = Self.int64Value(obj["length"]) else {
                    done("file.read offset/length 须为非负整数", nil, sync: true); break
                }
                do {
                    let data = try HamoFile.readRange(url: entry.url, offset: offset, length: length)
                    done(nil, ["dataBase64": data.base64EncodedString()], sync: true)
                } catch {
                    done(error.localizedDescription, nil, sync: true)
                }
            case "fileWriteHandle":
                guard let entry = registry.entry(obj["handle"] as? String ?? "") else {
                    done("文件句柄无效或已失效", nil, sync: true); break
                }
                guard entry.writable else {
                    done("download 句柄只读，file.write 只许 $file.create() 句柄", nil, sync: true); break
                }
                guard let offset = Self.int64Value(obj["offset"]) else {
                    done("file.write offset 须为非负整数", nil, sync: true); break
                }
                guard let b64 = obj["dataBase64"] as? String,
                      let data = Data(base64Encoded: b64) else {
                    done("file.write bytes 无效", nil, sync: true); break
                }
                do {
                    try HamoFile.writeRange(url: entry.url, offset: offset, data: data)
                    done(nil, ["ok": true], sync: true)
                } catch {
                    done(error.localizedDescription, nil, sync: true)
                }
            case "fileSaveHandle":
                // $file.save(file, {key, extension}) → file:// URL；成功后句柄失效
                let handleId = obj["handle"] as? String ?? ""
                guard let entry = registry.entry(handleId) else {
                    done("文件句柄无效或已失效", nil, sync: true); break
                }
                do {
                    let saved = try HamoFile.saveHandleFile(
                        staging: entry.url, moduleId: moduleId, version: moduleVersion,
                        key: obj["key"] as? String ?? "",
                        ext: obj["extension"] as? String ?? "")
                    registry.unregister(handleId)
                    done(nil, ["url": saved], sync: true)
                } catch {
                    done(error.localizedDescription, nil, sync: true)
                }
            case "fileRemoveHandle":
                // $file.remove(file)：提前释放暂存；句柄已失效（如 save 后）报错不静默
                let handleId = obj["handle"] as? String ?? ""
                guard let entry = registry.unregister(handleId) else {
                    done("文件句柄无效或已失效", nil, sync: true); break
                }
                try? FileManager.default.removeItem(at: entry.url)
                done(nil, ["ok": true], sync: true)
            case "fileCachedURL":
                // 带 ext 为旧形态 cachedURL(key, ext)；不带 ext 为协议 cachedURL(key) 按映射查
                let hit: String?
                if let ext = obj["ext"] as? String {
                    hit = HamoFile.cachedURL(moduleId: moduleId, version: moduleVersion,
                                             key: obj["key"] as? String ?? "", ext: ext)
                } else {
                    hit = HamoFile.cachedURLByKey(moduleId: moduleId, version: moduleVersion,
                                                  key: obj["key"] as? String ?? "")
                }
                done(nil, ["url": hit ?? NSNull()] as [String: Any], sync: true)
            case "fileRead":
                // 旧形态 $file.read(key, ext)
                if let data = HamoFile.read(moduleId: moduleId, version: moduleVersion,
                                            key: obj["key"] as? String ?? "",
                                            ext: obj["ext"] as? String ?? "mp4") {
                    done(nil, ["dataBase64": data.base64EncodedString()], sync: true)
                } else {
                    done(nil, ["dataBase64": NSNull()], sync: true)
                }
            case "fileWrite", "fileSave", "fileCreate":
                // 旧形态 $file.write/save/create(key, data, ext)
                guard let b64 = obj["dataBase64"] as? String,
                      let data = Data(base64Encoded: b64) else {
                    done("dataBase64 无效", nil); break
                }
                if let saved = HamoFile.save(moduleId: moduleId, version: moduleVersion,
                                             key: obj["key"] as? String ?? "",
                                             ext: obj["ext"] as? String ?? "mp4", data: data) {
                    done(nil, ["url": saved], sync: true)
                } else {
                    done("保存失败（超 4MiB 或扩展名不在白名单）", nil)
                }
            case "fileRemove":
                // 旧形态 $file.remove(key, ext)
                HamoFile.remove(moduleId: moduleId, version: moduleVersion,
                                key: obj["key"] as? String ?? "",
                                ext: obj["ext"] as? String ?? "mp4")
                done(nil, ["ok": true], sync: true)
            case "log":
                print("[JS \(moduleId)] \(obj["msg"] ?? "")")
                done(nil, ["ok": true], sync: true)
            default:
                done("未知桥: \(name)", nil)
            }
        }
        ctx.setObject(unsafeBitCast(native, to: AnyObject.self), forKeyedSubscript: "__native" as NSString)
    }

    private static func decodeText(_ body: Data, charset: String?) -> String {
        // 通用 IANA charset（gb18030/big5/shift_jis/euc-kr…），旧版只认 gb 系其余有损
        if let cs = charset?.trimmingCharacters(in: .whitespaces), !cs.isEmpty {
            let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
            if cf != kCFStringEncodingInvalidId {
                let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: body, encoding: enc) { return s }
            }
        }
        return String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self)
    }

    /// 标量转字符串走 JSON 语义：布尔 true/false（旧版 NSNumber 插值变 1/0）
    private static func scalarString(_ v: Any) -> String {
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return n.boolValue ? "true" : "false"
        }
        return "\(v)"
    }

    // MARK: - HTTP
    /// JSON 数字 → Int64：非整数/负数/超范围回 nil（句柄 offset/length 校验用）
    private static func int64Value(_ v: Any?) -> Int64? {
        guard let n = v as? NSNumber else { return nil }
        let d = n.doubleValue
        guard d >= 0, d == d.rounded(), d <= 9_007_199_254_740_991 else { return nil }
        return n.int64Value
    }

    /// SSRF 堵：模块 $http 不许打回环/内网（含猫源本地服务）。
    /// 首跳（makeRequest）与每一跳重定向（delegate）共用同一判定。
    static func isBlockedHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasSuffix(".") { host = String(host.dropLast()) }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") {
            return true
        }
        // IPv6 回环/链路本地/唯一本地/IPv4 映射回环
        if host == "::1" || host == "::" || host.hasPrefix("fe80:")
            || host.hasPrefix("fc") && host.contains(":")
            || host.hasPrefix("fd") && host.contains(":")
            || host.hasPrefix("::ffff:127.") || host.hasPrefix("::ffff:0:") {
            return true
        }
        // 整数/十六进制 IPv4 形态（2130706433、0x7f000001 等绕过点分判定）
        if let n = UInt32(host) { return n >> 24 == 127 || n >> 24 == 10 || n >> 24 == 0 }
        if host.hasPrefix("0x"), let n = UInt32(host.dropFirst(2), radix: 16) {
            return n >> 24 == 127 || n >> 24 == 10 || n >> 24 == 0
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return false }
        let (a, b) = (parts[0], parts[1])
        return a == 127 || a == 10 || a == 0
            || (a == 192 && b == 168)
            || (a == 172 && (16...31).contains(b))
            || (a == 169 && b == 254)
            || (a == 100 && (64...127).contains(b))
    }

    /// $http 与 $http.download 共用请求构造：params 拼 query、headers、data 编码。
    private static func makeRequest(_ o: [String: Any], method: String? = nil) throws -> URLRequest {
        guard let rawURL = o["url"] as? String, !rawURL.isEmpty else {
            throw JSError.message("URL 无效")
        }
        // 未编码中文/空格 URL 先百分号编码再解析（旧版直接无效）
        let urlStr = URL(string: rawURL) != nil ? rawURL
            : (rawURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? rawURL)
        guard var comps = URLComponents(string: urlStr) else {
            throw JSError.message("URL 无效")
        }
        // scheme 只许 http/https 且 host 非空（file:// 读容器文件堵死）
        let scheme = comps.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https", let rawHost = comps.host, !rawHost.isEmpty else {
            throw JSError.message("URL 无效（只许带 host 的 http/https）")
        }
        if let params = o["params"] as? [String: Any], !params.isEmpty {
            var items = comps.queryItems ?? []
            // params 按键排序：字典序随机致签名接口间歇失败，确定性顺序
            for k in params.keys.sorted() {
                let v = params[k]!
                if let arr = v as? [Any] {
                    for e in arr { items.append(URLQueryItem(name: k, value: scalarString(e))) }
                } else if v is [String: Any],
                          let d = try? JSONSerialization.data(withJSONObject: v),
                          let s = String(data: d, encoding: .utf8) {
                    items.append(URLQueryItem(name: k, value: s))
                } else if !(v is NSNull) {
                    items.append(URLQueryItem(name: k, value: scalarString(v)))
                }
            }
            comps.queryItems = items
        }
        guard let url = comps.url, let host = url.host?.lowercased() else { throw JSError.message("URL 无效") }
        if Self.isBlockedHost(host) { throw JSError.message("不许访问内网地址") }
        var req = URLRequest(url: url)
        req.httpMethod = (method ?? (o["method"] as? String ?? "GET")).uppercased()
        // timeout 下限 0.1 秒：抢速亚秒探活可做（旧版钳 1 秒起）
        req.timeoutInterval = min(max(((o["timeout"] as? NSNumber)?.doubleValue ?? 30000) / 1000, 0.1), 60)
        if let headers = o["headers"] as? [String: Any] {
            for (k, v) in headers where !(v is NSNull) {
                req.setValue(scalarString(v), forHTTPHeaderField: k)
            }
        }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        }
        if let data = o["data"], !(data is NSNull) {
            if let s = data as? String {
                if (o["dataEncoding"] as? String) == "base64" {
                    guard let body = Data(base64Encoded: s) else {
                        throw JSError.message("data 不是合法 base64")
                    }
                    req.httpBody = body
                } else {
                    req.httpBody = s.data(using: .utf8)
                }
            } else if (req.value(forHTTPHeaderField: "Content-Type") ?? "").contains("application/x-www-form-urlencoded"),
                      let dict = data as? [String: Any] {
                let body = dict.keys.sorted().map { k in
                    let v = scalarString(dict[k]!)
                    return "\(k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v)"
                }.joined(separator: "&")
                req.httpBody = body.data(using: .utf8)
            } else if let d = try? JSONSerialization.data(withJSONObject: data, options: [.fragmentsAllowed]) {
                // 数字/布尔顶层 data 也序列化（旧版静默空体照发）
                req.httpBody = d
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            } else {
                throw JSError.message("data 不可序列化")
            }
            if let body = req.httpBody, body.count > 20 * 1024 * 1024 {
                throw JSError.message("请求体超过 20MiB 上限")
            }
        }
        return req
    }

    // 模块请求放行自签/过期/域名不符证书（站方证书常抽风，黄果镜像即是；
    // 只放模块 $http/req/download，不动 App 自身请求）
    private final class ModuleTLSDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
        // 重定向逐跳复查：外站 307/308 跳回环/内网不跟随（回 3xx 原响应给模块），
        // 否则首跳 SSRF 判定可被一跳重定向绕过打本地猫源服务写 profile。
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty,
                  !JSModuleHost.isBlockedHost(host) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
        func urlSession(_ session: URLSession,
                        didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition,
                                                      URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod
                == NSURLAuthenticationMethodServerTrust,
               let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }
    private static let tlsDelegate = ModuleTLSDelegate()
    private static func chineseNetError(_ err: Error) -> String {
        let e = err as NSError
        switch e.code {
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorSecureConnectionFailed:
            return "站方证书异常（已放行仍连不上）"
        case NSURLErrorTimedOut: return "请求超时"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "域名解析失败"
        case NSURLErrorCannotConnectToHost: return "连不上站方服务器"
        case NSURLErrorNetworkConnectionLost: return "连接中断"
        case NSURLErrorNotConnectedToInternet: return "无网络连接"
        default: return err.localizedDescription
        }
    }

    private static let sharedHTTPSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpShouldSetCookies = true
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        return URLSession(configuration: config, delegate: tlsDelegate,
                          delegateQueue: nil)
    }()

    private static func http(_ o: [String: Any], completion: @escaping (String?, Any?) -> Void) {
        let urlStr = o["url"] as? String ?? ""
        let req: URLRequest
        do {
            req = try makeRequest(o)
        } catch {
            completion(error.localizedDescription, nil); return
        }
        // 共用会话 + Cookie 罐：登录态跨请求保留、连接复用（旧版每请求 ephemeral
        // 且不存 Cookie，靠 Set-Cookie 的站全失效）。模块显式 Cookie 头优先于罐。
        let session = Self.sharedHTTPSession
        session.dataTask(with: req) { data, resp, err in
            if let err {
                completion(Self.chineseNetError(err), nil); return
            }
            Self.finishHTTP(o: o, urlStr: urlStr, data: data, resp: resp,
                            completion: completion)
        }.resume()
    }

    private static func finishHTTP(o: [String: Any], urlStr: String,
                                   data: Data?, resp: URLResponse?,
                                   completion: @escaping (String?, Any?) -> Void) {
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            var headers: [String: String] = [:]
            http?.allHeaderFields.forEach { headers["\($0.key)"] = "\($0.value)" }
            let body = data ?? Data()
            // 普通 $http 响应上限 20MiB（协议 §12），模块自带 maxBytes 取更小者
            let cap = min((o["maxBytes"] as? NSNumber)?.intValue ?? Int.max, 20 * 1024 * 1024)
            if body.count > cap {
                completion("响应超过 \(cap / 1024 / 1024)MiB 上限", nil); return
            }
            let type = o["responseType"] as? String ?? "auto"
            guard ["auto", "text", "json", "base64", "binary"].contains(type) else {
                completion("responseType 不合法: \(type)", nil); return
            }
            // charset：显式选项优先，其次响应头 Content-Type 的 charset
            var charset = o["charset"] as? String
            if charset == nil, let ct = headers.first(where: { $0.key.lowercased() == "content-type" })?.value,
               let r = ct.range(of: "charset=", options: .caseInsensitive) {
                charset = String(ct[r.upperBound...]).split(separator: ";").first
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            }
            var result: [String: Any] = ["status": status, "headers": headers,
                                         "ok": (200..<300).contains(status),
                                         "url": resp?.url?.absoluteString ?? urlStr]
            switch type {
            case "base64", "binary":
                result["dataBase64"] = body.base64EncodedString()
            case "text":
                result["data"] = Self.decodeText(body, charset: charset)
            case "json":
                if let j = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) {
                    result["data"] = j
                } else {
                    completion("JSON 解析失败", nil); return
                }
            default:
                if let j = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) {
                    result["data"] = j
                } else {
                    result["data"] = Self.decodeText(body, charset: charset)
                }
            }
            completion(nil, result)
    }

    /// 协议形态 $http.download：URLSession downloadTask 流式写磁盘暂存，
    /// 不整包进内存、无 4MiB 上限；非 200/空文件/网络错误拒绝。
    /// timeout（毫秒，钳 1000–60000，默认 30000）为请求无数据超时，
    /// 资源总时限放宽到 15 分钟与 resolve 延时后的入口时限对齐。
    private static func downloadToStaging(_ o: [String: Any], registry: HamoHandleRegistry,
                                          completion: @escaping (String?, Any?) -> Void) {
        guard let urlStr = o["url"] as? String,
              let u = URL(string: urlStr),
              let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = u.host, !host.isEmpty else {
            completion("$http.download 地址无效（只许带 host 的 http/https）", nil); return
        }
        var opts = o
        opts.removeValue(forKey: "data")
        opts.removeValue(forKey: "dataEncoding")
        let req: URLRequest
        do {
            req = try makeRequest(opts, method: "GET")
        } catch {
            completion(error.localizedDescription, nil); return
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = req.timeoutInterval
        config.timeoutIntervalForResource = 15 * 60
        let session = URLSession(configuration: config, delegate: Self.tlsDelegate,
                                 delegateQueue: nil)
        session.downloadTask(with: req) { tmpURL, resp, err in
            defer { session.finishTasksAndInvalidate() }
            if let err {
                if let tmpURL { try? FileManager.default.removeItem(at: tmpURL) }
                completion(Self.chineseNetError(err), nil); return
            }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let tmpURL else {
                if let tmpURL { try? FileManager.default.removeItem(at: tmpURL) }
                completion("$http.download 失败 HTTP \(status)", nil); return
            }
            // downloadTask 的临时文件在回调返回后即被系统删除，必须同步移走
            let staging = registry.newStagingURL()
            do {
                try FileManager.default.moveItem(at: tmpURL, to: staging)
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                completion("$http.download 落盘失败: \(error.localizedDescription)", nil); return
            }
            let size = HamoFile.fileSize(atPath: staging.path)
            guard size > 0 else {
                try? FileManager.default.removeItem(at: staging)
                completion("$http.download 下载为空", nil); return
            }
            guard let handle = registry.register(url: staging, writable: false) else {
                try? FileManager.default.removeItem(at: staging)
                completion("调用已结束，下载结果已丢弃", nil); return
            }
            completion(nil, ["handle": handle, "size": NSNumber(value: size)])
        }.resume()
    }

    // MARK: - JS shim
    static let shim = #"""
    (function(){
      // JSCore 缺失的 Web 全局 polyfill
      // btoa/atob 按 Web 语义：btoa 非 Latin1 抛错、atob 非法字符抛错（旧版给垃圾串）
      if (typeof globalThis.atob !== 'function') {
        var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
        globalThis.btoa = function(s) {
          s = String(s);
          var out = '', i = 0;
          while (i < s.length) {
            var a = s.charCodeAt(i++);
            if (a > 255) throw new Error('btoa: 字符串含非 Latin1 字符');
            var b = i < s.length ? s.charCodeAt(i++) : NaN;
            var c = i < s.length ? s.charCodeAt(i++) : NaN;
            if ((b === b && b > 255) || (c === c && c > 255)) {
              throw new Error('btoa: 字符串含非 Latin1 字符');
            }
            out += B64[a >> 2] + B64[((a & 3) << 4) | (isNaN(b) ? 0 : b >> 4)] +
                   (isNaN(b) ? '=' : B64[((b & 15) << 2) | (isNaN(c) ? 0 : c >> 6)]) +
                   (isNaN(c) ? '=' : B64[c & 63]);
          }
          return out;
        };
        globalThis.atob = function(s) {
          s = String(s).replace(/[\t\n\f\r ]/g, '');
          if (s.length % 4 === 1 || /[^A-Za-z0-9+/=]/.test(s)) {
            throw new Error('atob: 非法 base64');
          }
          s = s.replace(/=+$/, '');
          var out = '', i = 0;
          while (i < s.length) {
            var a = B64.indexOf(s[i++]), b = B64.indexOf(s[i++]);
            var c = i < s.length ? B64.indexOf(s[i++]) : -1;
            var d = i < s.length ? B64.indexOf(s[i++]) : -1;
            out += String.fromCharCode((a << 2) | (b >> 4));
            if (c >= 0) out += String.fromCharCode(((b & 15) << 4) | (c >> 2));
            if (d >= 0) out += String.fromCharCode(((c & 3) << 6) | d);
          }
          return out;
        };
      }
      // 映匣 drpy 常用全局：base64Encode/Decode（UTF-8 串），AVDB 等靠它
      if (typeof globalThis.base64Encode !== 'function') {
        globalThis.base64Encode = function(s) {
          var bytes = new TextEncoder().encode(String(s));
          var bin = '';
          for (var i = 0; i < bytes.length; i += 8192) {
            bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
          }
          return btoa(bin);
        };
        globalThis.base64Decode = function(s) {
          var bin = atob(String(s).replace(/\s/g, ''));
          var bytes = new Uint8Array(bin.length);
          for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
          return new TextDecoder().decode(bytes);
        };
      }
      if (typeof globalThis.TextEncoder !== 'function') {
        globalThis.TextEncoder = function() {};
        globalThis.TextEncoder.prototype.encode = function(s) {
          var utf8 = unescape(encodeURIComponent(String(s)));
          var bytes = new Uint8Array(utf8.length);
          for (var i = 0; i < utf8.length; i++) bytes[i] = utf8.charCodeAt(i);
          return bytes;
        };
      }
      if (typeof globalThis.TextDecoder !== 'function') {
        // label 真生效：非 utf-8 走原生 charset 解码（gb18030/big5/shift_jis…）
        globalThis.TextDecoder = function(label) {
          this.encoding = String(label || 'utf-8').toLowerCase();
        };
        globalThis.TextDecoder.prototype.decode = function(bytes) {
          var arr;
          if (bytes instanceof Uint8Array) arr = bytes;
          else if (typeof ArrayBuffer !== 'undefined' && bytes instanceof ArrayBuffer) arr = new Uint8Array(bytes);
          else if (typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView && ArrayBuffer.isView(bytes)) {
            arr = new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
          } else arr = new Uint8Array(bytes || []);
          if (this.encoding === 'utf-8' || this.encoding === 'utf8' || this.encoding === 'unicode-1-1-utf-8') {
            var bin = '';
            for (var i = 0; i < arr.length; i += 8192) {
              bin += String.fromCharCode.apply(null, arr.subarray(i, i + 8192));
            }
            try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
          }
          var bin2 = '';
          for (var j = 0; j < arr.length; j += 8192) {
            bin2 += String.fromCharCode.apply(null, arr.subarray(j, j + 8192));
          }
          var r = callSync('decodeText', {dataBase64: btoa(bin2), charset: this.encoding});
          return r ? r.value : '';
        };
      }
      if (typeof globalThis.URL !== 'function') {
        function safeDecode(s) {
          // 裸 % 不抛 URIError，原样保留
          try { return decodeURIComponent(s.replace(/\+/g, ' ')); }
          catch (e) { return s.replace(/\+/g, ' '); }
        }
        function encodePart(s) {
          return encodeURIComponent(s).replace(/%20/g, '+');
        }
        globalThis.URLSearchParams = function(init) {
          this._pairs = [];
          var self = this;
          if (init === undefined || init === null) return;
          if (typeof init === 'string') {
            init.replace(/^\?/, '').split('&').forEach(function(p) {
              if (!p) return;
              var i = p.indexOf('=');
              self._pairs.push([safeDecode(i < 0 ? p : p.slice(0, i)),
                                safeDecode(i < 0 ? '' : p.slice(i + 1))]);
            });
          } else if (Array.isArray(init)) {
            init.forEach(function(pair) {
              if (!pair || pair.length < 2) throw new TypeError('URLSearchParams 数组形态须为 [[k,v],...]');
              self._pairs.push([String(pair[0]), String(pair[1])]);
            });
          } else if (typeof init === 'object') {
            if (typeof init.forEach === 'function' && init._pairs) {
              init._pairs.forEach(function(p) { self._pairs.push([p[0], p[1]]); });
            } else {
              Object.keys(init).forEach(function(k) { self._pairs.push([k, String(init[k])]); });
            }
          }
        };
        URLSearchParams.prototype.get = function(k) {
          for (var i = 0; i < this._pairs.length; i++) if (this._pairs[i][0] === k) return this._pairs[i][1];
          return null;
        };
        URLSearchParams.prototype.getAll = function(k) {
          return this._pairs.filter(function(p) { return p[0] === k; }).map(function(p) { return p[1]; });
        };
        URLSearchParams.prototype.has = function(k) { return this.get(k) !== null; };
        URLSearchParams.prototype.set = function(k, v) {
          var done = false, out = [];
          this._pairs.forEach(function(p) {
            if (p[0] === k) { if (!done) { out.push([k, String(v)]); done = true; } }
            else out.push(p);
          });
          if (!done) out.push([k, String(v)]);
          this._pairs = out;
        };
        URLSearchParams.prototype.append = function(k, v) { this._pairs.push([k, String(v)]); };
        URLSearchParams.prototype.delete = function(k) {
          this._pairs = this._pairs.filter(function(p) { return p[0] !== k; });
        };
        URLSearchParams.prototype.forEach = function(fn, thisArg) {
          var self = this;
          this._pairs.forEach(function(p) { fn.call(thisArg, p[1], p[0], self); });
        };
        function makeIter(pairs, pick) {
          var i = 0;
          var it = {next: function() {
            return i < pairs.length ? {value: pick(pairs[i++]), done: false} : {done: true};
          }};
          if (typeof Symbol !== 'undefined' && Symbol.iterator) {
            it[Symbol.iterator] = function() { return it; };
          }
          return it;
        }
        URLSearchParams.prototype.keys = function() {
          return makeIter(this._pairs, function(p) { return p[0]; });
        };
        URLSearchParams.prototype.values = function() {
          return makeIter(this._pairs, function(p) { return p[1]; });
        };
        URLSearchParams.prototype.entries = function() {
          return makeIter(this._pairs, function(p) { return p.slice(); });
        };
        if (typeof Symbol !== 'undefined' && Symbol.iterator) {
          URLSearchParams.prototype[Symbol.iterator] = URLSearchParams.prototype.entries;
        }
        URLSearchParams.prototype.toString = function() {
          return this._pairs.map(function(p) {
            return encodePart(p[0]) + '=' + encodePart(p[1]);
          }).join('&');
        };
        URLSearchParams.prototype.sort = function() {
          this._pairs.sort(function(a, b) { return a[0] < b[0] ? -1 : (a[0] > b[0] ? 1 : 0); });
        };
        function parseAuthority(authority) {
          var userinfo = '', hostport = authority;
          var at = authority.lastIndexOf('@');
          if (at >= 0) { userinfo = authority.slice(0, at); hostport = authority.slice(at + 1); }
          var username = userinfo, password = '';
          var colon = userinfo.indexOf(':');
          if (colon >= 0) { username = userinfo.slice(0, colon); password = userinfo.slice(colon + 1); }
          var hostname = hostport, port = '';
          if (hostport[0] === '[') {
            var close = hostport.indexOf(']');
            hostname = hostport.slice(0, close + 1);
            if (hostport[close + 1] === ':') port = hostport.slice(close + 2);
          } else {
            var c2 = hostport.lastIndexOf(':');
            if (c2 >= 0 && /^\d*$/.test(hostport.slice(c2 + 1))) {
              hostname = hostport.slice(0, c2); port = hostport.slice(c2 + 1);
            }
          }
          return {username: username, password: password, hostname: hostname, port: port};
        }
        function normalizePath(path) {
          var segs = [];
          var trailing = /\/(\.|\.\.)?$/.test(path);
          path.split('/').forEach(function(seg) {
            if (seg === '..') segs.pop();
            else if (seg !== '.') segs.push(seg);
          });
          var out = segs.join('/');
          if (path[0] === '/' && out[0] !== '/') out = '/' + out;
          if (trailing && out.slice(-1) !== '/') out += '/';
          return out || '/';
        }
        globalThis.URL = function(url, base) {
          var u = String(url);
          var baseObj = null;
          if (base !== undefined && base !== null) {
            baseObj = (base instanceof globalThis.URL) ? base : new globalThis.URL(String(base));
          }
          var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/[^/?#]*)?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(u);
          var protocol = m[1] || '', authority = m[2] ? m[2].slice(2) : null;
          var path = m[3] || '', search = m[4] || '', hash = m[5] || '';
          if (!protocol) {
            if (!baseObj) throw new TypeError('Invalid URL: ' + u);
            protocol = baseObj.protocol;
            if (authority === null) {
              authority = baseObj._authority;
              if (path === '') {
                path = baseObj.pathname;
                if (!search) search = baseObj.search;
              } else if (path[0] !== '/') {
                path = baseObj.pathname.replace(/[^/]*$/, '') + path;
              }
            }
          }
          if (authority === null) authority = '';
          path = normalizePath(path || '/');
          var auth = parseAuthority(authority);
          this._protocol = protocol.toLowerCase();
          this._username = auth.username;
          this._password = auth.password;
          this._hostname = auth.hostname;
          this._port = auth.port;
          this._pathname = path;
          this._hash = hash;
          this.searchParams = new URLSearchParams(search);
          var self = this;
          function def(name, get, set) {
            Object.defineProperty(self, name, {get: get, set: set, enumerable: true});
          }
          def('protocol', function() { return self._protocol; },
              function(v) { v = String(v); self._protocol = v.slice(-1) === ':' ? v.toLowerCase() : v.toLowerCase() + ':'; });
          def('username', function() { return self._username; },
              function(v) { self._username = String(v); });
          def('password', function() { return self._password; },
              function(v) { self._password = String(v); });
          def('hostname', function() { return self._hostname; },
              function(v) { self._hostname = String(v).split(':')[0]; });
          def('port', function() { return self._port; },
              function(v) { self._port = String(v).replace(/\D/g, ''); });
          def('host', function() { return self._hostname + (self._port ? ':' + self._port : ''); },
              function(v) {
                var a = parseAuthority(String(v));
                self._hostname = a.hostname; self._port = a.port;
              });
          def('_authority', function() {
            var user = self._username
              ? self._username + (self._password ? ':' + self._password : '') + '@' : '';
            return user + self.host;
          }, function() {});
          def('pathname', function() { return self._pathname; },
              function(v) { v = String(v); self._pathname = normalizePath(v[0] === '/' ? v : '/' + v); });
          def('search', function() {
            var q = self.searchParams.toString();
            return q ? '?' + q : '';
          }, function(v) {
            v = String(v);
            self.searchParams = new URLSearchParams(v[0] === '?' ? v.slice(1) : v);
          });
          def('hash', function() { return self._hash; },
              function(v) { v = String(v); self._hash = v ? (v[0] === '#' ? v : '#' + v) : ''; });
          def('origin', function() { return self._protocol + '//' + self.host; }, function() {});
          def('href', function() {
            return self._protocol + '//' + self._authority + self._pathname + self.search + self._hash;
          }, function(v) {
            var n = new globalThis.URL(String(v));
            self._protocol = n._protocol; self._username = n._username;
            self._password = n._password; self._hostname = n._hostname;
            self._port = n._port; self._pathname = n._pathname;
            self._hash = n._hash; self.searchParams = n.searchParams;
          });
        };
        URL.prototype.toString = function() { return this.href; };
        URL.prototype.toJSON = function() { return this.href; };
      }
      function call(name, payload){
        return new Promise(function(resolve, reject){
          __native(name, JSON.stringify(payload || {}), function(err, res){
            if (err) reject(new Error(String(err)));
            else resolve(res ? JSON.parse(res) : null);
          });
        });
      }
      function callSync(name, payload){
        var out = null, errOut = null;
        __native(name, JSON.stringify(payload || {}), function(err, res){
          errOut = err; out = res ? JSON.parse(res) : null;
        });
        if (errOut) throw new Error(String(errOut));
        return out;
      }
      if (typeof globalThis.getProxy !== 'function') {
        // 映匣原生封面代理：模块拼 getProxy()+"&url="+encodeURIComponent(封面)，
        // 宿主封面管线认 fengproxy:// 标记、回调模块 proxy(params) 拿图。
        // 旧版回空串，封面地址拼成 &url=... 全占位。
        globalThis.getProxy = function(){
          var id = (globalThis.$env && $env.module && $env.module.id) || '';
          return 'fengproxy://proxy?module=' + encodeURIComponent(id);
        };
      }
      // 映匣 drpy prelude 兼容：同步 req / local / ENV / pdfa / pdfh / pd
      if (typeof globalThis.req !== 'function') {
        globalThis.req = function(url, opts){
          opts = opts || {};
          var headers = {};
          var srcHeaders = opts.headers || {};
          Object.keys(srcHeaders).forEach(function(k){ headers[k] = srcHeaders[k]; });
          // opts.cookies 透传（字符串或对象），模块自管会话靠它
          if (opts.cookies) {
            if (typeof opts.cookies === 'string') {
              if (!headers.Cookie && !headers.cookie) headers.Cookie = opts.cookies;
            } else if (typeof opts.cookies === 'object') {
              var pairs = Object.keys(opts.cookies).map(function(k){
                return k + '=' + opts.cookies[k];
              });
              if (pairs.length && !headers.Cookie && !headers.cookie) {
                headers.Cookie = pairs.join('; ');
              }
            }
          }
          var o = { url: String(url), method: opts.method || 'GET',
                    headers: headers,
                    responseType: (opts.buffer || opts.responseType === 'arraybuffer') ? 'base64' : 'text' };
          if (opts.bodyBase64 !== undefined) { o.data = opts.bodyBase64; o.dataEncoding = 'base64'; }
          else if (opts.body !== undefined) o.data = opts.body;
          if (opts.data !== undefined) o.data = opts.data;
          if (opts.timeout !== undefined) o.timeout = opts.timeout;
          if (opts.charset !== undefined) o.charset = opts.charset;
          try {
            var r = callSync('httpSync', o);
            var content = (r && r.dataBase64 !== undefined) ? r.dataBase64
                        : ((r && r.data !== undefined) ? r.data : '');
            // headers 键转小写（模块按 set-cookie 取），原键也保留
            var outHeaders = {};
            var rh = (r && r.headers) || {};
            Object.keys(rh).forEach(function(k){
              outHeaders[k] = rh[k];
              outHeaders[k.toLowerCase()] = rh[k];
            });
            return { code: (r && r.status) || 0, content: content,
                     headers: outHeaders, url: (r && r.url) || String(url) };
          } catch (e) {
            return { code: 0, content: '', headers: {}, url: String(url),
                     error: String(e && e.message || e) };
          }
        };
      }
      if (typeof globalThis.local !== 'object') {
        globalThis.local = {
          // 映匣两参形态 local.get(group,key)/set(group,key,value)（红果设备/明明 cookie）；
          // 一参形态 local.get(key) 兼容 drpy。旧版把 group 当 key、key 当默认值，
          // 设备资料永远存不下、读回的是键名本身。
          get: function(a, b){
            if (typeof b === 'string') {
              var r = callSync('storageGet', {key: 'drpy:' + String(a) + '|' + b});
              return (r && r.hit) ? r.value : null;
            }
            var r2 = callSync('storageGet', {key: 'drpy:' + String(a)});
            if (r2 && r2.hit) return r2.value;
            return b !== undefined ? b : null;
          },
          set: function(a, b, c){
            if (c !== undefined) {
              callSync('storageSet', {key: 'drpy:' + String(a) + '|' + String(b), value: c});
            } else {
              callSync('storageSet', {key: 'drpy:' + String(a), value: b});
            }
          },
          delete: function(a, b){
            if (typeof b === 'string') {
              callSync('storageDelete', {key: 'drpy:' + String(a) + '|' + b});
            } else {
              callSync('storageDelete', {key: 'drpy:' + String(a)});
            }
          }
        };
      }
      if (typeof globalThis.ENV !== 'object') {
        globalThis.ENV = {
          get: function(k){
            k = String(k);
            var env = globalThis.$env || {};
            var cookies = env.cookies || {}, custom = env.custom || {};
            if (custom[k]) return custom[k];
            var base = k.replace(/_cookie$/, '');
            if (cookies[base]) return cookies[base];
            if (cookies[k]) return cookies[k];
            return '';
          }
        };
      }
      if (typeof globalThis.pdfa !== 'function') {
        // drpy pdfa/pdfh/pd：映匣网盘源（玩偶/虎斑/多多）列表/详情全靠它解析，
        // 旧版抛错被源内 try 吞掉，列表恒空、分类点开没内容（0.3.55 修）。
        // 基于下方 $html 实现：pdfa 回 outerHTML 数组，pdfh 回首个命中
        // 的属性/&&Text/&&Html，无命中回空串（drpy 口径）。
        function pdfParts(selector){
          var s = String(selector || '');
          var at = s.indexOf('&&');
          if (at < 0) return {sel: s.trim(), attr: ''};
          return {sel: s.slice(0, at).trim(), attr: s.slice(at + 2).trim()};
        }
        function pdfValue($, found, attr){
          if (!found.length) return '';
          if (!attr || attr === 'Html') return found.html() || '';
          if (attr === 'Text') return found.text().trim();
          var v = found.attr(attr);
          return v === undefined || v === null ? '' : String(v);
        }
        globalThis.pdfa = function(html, selector){
          var p = pdfParts(selector);
          if (!p.sel) return [];
          var $ = globalThis.$html.load(String(html || ''));
          return $(p.sel).get().map(function(n){
            return p.attr ? pdfValue($, $(n), p.attr) : $(n).outerHtml();
          });
        };
        globalThis.pdfh = function(html, selector){
          var p = pdfParts(selector);
          var $ = globalThis.$html.load(String(html || ''));
          return pdfValue($, p.sel ? $(p.sel) : $.root(), p.attr);
        };
        globalThis.pd = function(html, selector, baseUrl){
          var v = globalThis.pdfh(html, selector);
          if (v && baseUrl && !/^(https?:)?\/\//i.test(v) && v.indexOf('data:') !== 0) {
            try { return new URL(v, String(baseUrl)).href; } catch (e) { return v; }
          }
          return v;
        };
      }
      // 二进制识别：Uint8Array/ArrayBuffer/其它 TypedArray/DataView 一律转
      // base64 + dataEncoding 过桥，避免 JSON.stringify 把字节变成 {"0":..} 对象
      function isBytes(v){
        return v instanceof Uint8Array || v instanceof ArrayBuffer ||
               (typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView && ArrayBuffer.isView(v));
      }
      function bytesView(v){
        if (v instanceof ArrayBuffer) return new Uint8Array(v);
        if (ArrayBuffer.isView(v)) return new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
        return new Uint8Array(v);
      }
      function bytesToB64(v){
        var bytes = bytesView(v);
        var bin = '';
        for (var i = 0; i < bytes.length; i += 8192) {
          bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
        }
        return btoa(bin);
      }
      function b64ToBytes(b64){
        var bin = atob(b64);
        var bytes = new Uint8Array(bin.length);
        for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
        return bytes;
      }
      function httpReq(o){
        o = o || {};
        if (isBytes(o.data)) {
          // 拷贝一份再改写，不动调用方的 opts 对象；post(url, bytes) 与
          // post(url, undefined, {data: bytes}) / request({data: bytes}) 同路
          var req = {};
          for (var k in o) req[k] = o[k];
          req.data = bytesToB64(o.data);
          req.dataEncoding = 'base64';
          o = req;
        }
        return call('http', o).then(function(r){
          if (r && r.dataBase64 !== undefined) {
            // 协议 §11.1：responseType "base64" 回字符串、"binary" 回 Uint8Array。
            // 旧版一律转字节，黄果 lazyImage 按官方示例 typeof data!=="string"
            // 直接抛错，封面全占位（0.3.38 修）。
            r.data = (o.responseType === 'base64') ? r.dataBase64
                                                   : b64ToBytes(r.dataBase64);
            delete r.dataBase64;
          }
          r.config = o;
          return r;
        });
      }
      function makeFileHandle(id){
        return {
          __hamoFileHandle: id,
          read: function(offset, length){
            if (!Number.isInteger(offset) || offset < 0 ||
                !Number.isInteger(length) || length < 0) {
              return Promise.reject(new RangeError('file.read offset/length 须为非负整数'));
            }
            if (length > 4 * 1024 * 1024) {
              return Promise.reject(new RangeError('file.read 单次最多 4MiB'));
            }
            return call('fileReadHandle', {handle: id, offset: offset, length: length})
              .then(function(r){ return b64ToBytes(r.dataBase64); });
          },
          write: function(offset, bytes){
            if (!Number.isInteger(offset) || offset < 0) {
              return Promise.reject(new RangeError('file.write offset 须为非负整数'));
            }
            if (!isBytes(bytes)) {
              return Promise.reject(new TypeError('file.write bytes 须为 Uint8Array'));
            }
            if (bytesView(bytes).length > 4 * 1024 * 1024) {
              return Promise.reject(new RangeError('file.write 单次最多 4MiB'));
            }
            return call('fileWriteHandle', {handle: id, offset: offset, dataBase64: bytesToB64(bytes)})
              .then(function(){ return undefined; });
          }
        };
      }
      function handleId(f){
        return (f && typeof f === 'object' && typeof f.__hamoFileHandle === 'string')
          ? f.__hamoFileHandle : null;
      }
      function copyOpts(o, url, method, data){
        var req = {};
        o = o || {};
        for (var k in o) req[k] = o[k];
        req.url = url; req.method = method;
        if (data !== undefined) req.data = data;
        return req;
      }
      globalThis.$http = {
        request: function(o){ return httpReq(copyOpts(o, o && o.url, (o && o.method) || 'GET')); },
        get: function(url, o){ return httpReq(copyOpts(o, url, 'GET')); },
        head: function(url, o){ return httpReq(copyOpts(o, url, 'HEAD')); },
        delete: function(url, o){ return httpReq(copyOpts(o, url, 'DELETE')); },
        post: function(url, data, o){ return httpReq(copyOpts(o, url, 'POST', data)); },
        put: function(url, data, o){ return httpReq(copyOpts(o, url, 'PUT', data)); },
        patch: function(url, data, o){ return httpReq(copyOpts(o, url, 'PATCH', data)); },
        download: function(url, o){
          o = o || {};
          var req = {url: String(url)};
          if (o.headers !== undefined) req.headers = o.headers;
          if (o.params !== undefined) req.params = o.params;
          if (o.timeout !== undefined) req.timeout = o.timeout;
          if (o.key !== undefined || o.ext !== undefined) {
            // 旧自创形态 download(url, {key, ext}) → {url, cached}，兼容保留
            if (o.key !== undefined) req.key = o.key;
            if (o.ext !== undefined) req.ext = o.ext;
            return call('httpDownload', req);
          }
          // 协议形态 download(url, {headers, params, timeout}) → {file, size}
          return call('httpDownload', req).then(function(r){
            return {file: makeFileHandle(r.handle), size: r.size};
          });
        }
      };
      function toB64(data){
        if (typeof data === 'string') return btoa(unescape(encodeURIComponent(data)));
        return bytesToB64(data);
      }
      globalThis.$file = {
        cachedURL: function(key, ext){
          // 协议 cachedURL(key) 按 key→扩展名映射查；旧形态 cachedURL(key, ext) 直查
          var payload = {key: String(key)};
          if (ext !== undefined) payload.ext = String(ext);
          return call('fileCachedURL', payload).then(function(r){ return r ? r.url : null; });
        },
        create: function(key, data, ext){
          if (arguments.length === 0) {
            // 协议 $file.create() → 空的可读写句柄
            return call('fileCreateHandle', {}).then(function(r){ return makeFileHandle(r.handle); });
          }
          // 旧形态 create(key, data, ext)
          return call('fileCreate', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data || '')});
        },
        save: function(a, b, ext){
          var id = handleId(a);
          if (id !== null) {
            // 协议 $file.save(file, {key, extension}) → file:// URL 字符串，句柄随之失效
            var opts = b || {};
            return call('fileSaveHandle', {
              handle: id,
              key: (opts.key === undefined || opts.key === null) ? '' : String(opts.key),
              extension: (opts.extension === undefined || opts.extension === null) ? '' : String(opts.extension)
            }).then(function(r){ return r.url; });
          }
          // 旧形态 save(key, data, ext) → {url}
          return call('fileSave', {key: String(a), ext: ext || 'mp4', dataBase64: toB64(b)});
        },
        remove: function(a, ext){
          var id = handleId(a);
          if (id !== null) {
            // 协议 $file.remove(file)
            return call('fileRemoveHandle', {handle: id}).then(function(){ return undefined; });
          }
          // 旧形态 remove(key, ext)
          return call('fileRemove', {key: String(a), ext: ext || 'mp4'});
        },
        // 以下为旧自创形态，协议无此 API，兼容保留
        read: function(key, ext){
          return call('fileRead', {key: String(key), ext: ext || 'mp4'}).then(function(r){
            if (!r || r.dataBase64 == null) return null;
            return b64ToBytes(r.dataBase64);
          });
        },
        write: function(key, data, ext){ return call('fileWrite', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data)}); }
      };
      // setTimeout/setInterval/fetch 补齐（旧版裸用 ReferenceError）
      (function(){
        var timers = {}, nextId = 1;
        function schedule(fn, ms, repeat, args){
          var id = nextId++;
          var delay = Math.min(Math.max(Number(ms) || 0, 0), 60000);
          var tick = function(){
            if (!timers[id]) return;
            if (!repeat) delete timers[id];
            try { fn.apply(null, args); } catch (e) {}
            if (repeat && timers[id]) {
              call('sleep', {ms: delay}).then(tick).catch(function(){});
            }
          };
          timers[id] = true;
          call('sleep', {ms: delay}).then(tick).catch(function(){});
          return id;
        }
        if (typeof globalThis.setTimeout !== 'function') {
          globalThis.setTimeout = function(fn, ms){
            return schedule(fn, ms, false, Array.prototype.slice.call(arguments, 2));
          };
          globalThis.clearTimeout = function(id){ delete timers[id]; };
          globalThis.setInterval = function(fn, ms){
            return schedule(fn, ms, true, Array.prototype.slice.call(arguments, 2));
          };
          globalThis.clearInterval = function(id){ delete timers[id]; };
        }
        if (typeof globalThis.fetch !== 'function') {
          globalThis.fetch = function(url, opts){
            opts = opts || {};
            var o = {url: String(url), method: opts.method || 'GET',
                     headers: opts.headers || {}, responseType: 'base64'};
            if (opts.body !== undefined && opts.body !== null) o.data = opts.body;
            return httpReq(o).then(function(r){
              var bytes = b64ToBytes(r.data || '');
              var text = null;
              return {
                ok: r.status >= 200 && r.status < 300,
                status: r.status,
                url: r.url,
                headers: {
                  get: function(k){
                    var h = r.headers || {};
                    for (var key in h) if (key.toLowerCase() === String(k).toLowerCase()) return h[key];
                    return null;
                  }
                },
                text: function(){
                  if (text === null) {
                    text = new TextDecoder().decode(bytes);
                  }
                  return Promise.resolve(text);
                },
                json: function(){
                  return this.text().then(function(t){ return JSON.parse(t); });
                },
                arrayBuffer: function(){
                  return Promise.resolve(bytes.buffer.slice(bytes.byteOffset,
                                                            bytes.byteOffset + bytes.byteLength));
                }
              };
            });
          };
        }
      })();
      globalThis.$sleep = function(ms){
        if (typeof ms !== 'number' || !isFinite(ms) || ms < 0 || ms > 60000) {
          return Promise.reject(new RangeError('$sleep ms 须为 0-60000'));
        }
        return call('sleep', {ms: ms}).then(function(){});
      };
      // KV 值校验：undefined/函数/Symbol/BigInt/非有限数拒绝（旧版静默删键/转 null），null 合法
      function kvValidate(v, seen){
        if (v === undefined) throw new TypeError('KV 值不能是 undefined（删除请用 delete）');
        var t = typeof v;
        if (t === 'function' || t === 'symbol' || t === 'bigint') {
          throw new TypeError('KV 值类型不支持: ' + t);
        }
        if (t === 'number' && !isFinite(v)) throw new TypeError('KV 值不能是非有限数字');
        if (v && t === 'object') {
          seen = seen || [];
          if (seen.indexOf(v) >= 0) throw new TypeError('KV 值不能循环引用');
          seen.push(v);
          if (Array.isArray(v)) v.forEach(function(e){ kvValidate(e, seen); });
          else Object.keys(v).forEach(function(k){ kvValidate(v[k], seen); });
          seen.pop();
        }
      }
      var rememberInflight = {};
      globalThis.$cache = {
        get: function(key, fallback){
          return call('cacheGet', {key: String(key)}).then(function(r){
            return (r && r.hit) ? r.value : fallback;
          });
        },
        set: function(key, value, opts){
          try {
            kvValidate(value);
            if (opts && opts.ttl !== undefined &&
                (typeof opts.ttl !== 'number' || !isFinite(opts.ttl))) {
              throw new TypeError('KV ttl 须为有限数字');
            }
          } catch (e) { return Promise.reject(e); }
          return call('cacheSet', {key: String(key), value: value, ttl: (opts && opts.ttl !== undefined) ? opts.ttl : 3600}).then(function(){});
        },
        delete: function(key){ return call('cacheDelete', {key: String(key)}).then(function(){}); },
        clear: function(){ return call('cacheClear', {}).then(function(){}); },
        remember: function(key, a, b){
          var loader = (typeof a === 'function') ? a : b;
          var opts = (typeof a === 'function') ? {} : (a || {});
          var self = this;
          var load = function(){
            // 在途去重：同 key 并发 remember 只跑一次 loader
            if (rememberInflight[key]) return rememberInflight[key];
            var p = Promise.resolve().then(loader).then(function(v){
              return self.set(key, v, opts).then(function(){ return v; });
            });
            rememberInflight[key] = p;
            var clear = function(){ if (rememberInflight[key] === p) delete rememberInflight[key]; };
            p.then(clear, clear);
            return p;
          };
          // ttl<=0 直跑 loader 不查缓存（协议口径，旧版仍先 get 命中）
          if (opts.forceRefresh || (opts.ttl !== undefined && opts.ttl <= 0)) return load();
          return call('cacheGet', {key: String(key)}).then(function(r){
            return (r && r.hit) ? r.value : load();
          });
        }
      };
      globalThis.$storage = {
        get: function(key, fallback){
          return call('storageGet', {key: String(key)}).then(function(r){
            return (r && r.hit) ? r.value : fallback;
          });
        },
        set: function(key, value){
          try { kvValidate(value); } catch (e) { return Promise.reject(e); }
          return call('storageSet', {key: String(key), value: value}).then(function(){});
        },
        delete: function(key){ return call('storageDelete', {key: String(key)}).then(function(){}); },
        clear: function(){ return call('storageClear', {}).then(function(){}); }
      };
      function logFn(level){
        return function(){
          var parts = [];
          for (var i = 0; i < arguments.length; i++) {
            var a = arguments[i];
            if (a instanceof Error) parts.push(a.stack || a.message || String(a));
            else try { parts.push(typeof a === 'string' ? a : JSON.stringify(a)); } catch (e) { parts.push(String(a)); }
          }
          call('log', {msg: level + ' ' + parts.join(' ')}).catch(function(){});
        };
      }
      globalThis.$log = {log: logFn('log'), debug: logFn('debug'), info: logFn('info'), warn: logFn('warn'), error: logFn('error')};
      globalThis.console = globalThis.$log;
      globalThis.$toast = {
        // 协议 Promise<boolean>，duration 钳 1-6 秒
        show: function(msg, opts){
          var d = (opts && typeof opts.duration === 'number') ? opts.duration : 2;
          d = Math.min(6, Math.max(1, d));
          return call('toast', {msg: String(msg || ''), duration: d}).then(function(){ return true; });
        },
        success: function(msg, opts){ return this.show(msg, opts); },
        error: function(msg, opts){ return this.show(msg, opts); }
      };
      globalThis.$url = {
        resolve: function(rel, base){
          try { return new URL(rel, base).href; } catch (e) { return rel; }
        },
        query: function(url, params){
          var u = new URL(url);
          Object.keys(params || {}).forEach(function(k){
            if (params[k] === null || params[k] === undefined) u.searchParams.delete(k);
            else u.searchParams.set(k, String(params[k]));
          });
          return u.href;
        }
      };
      globalThis.$env = {app: {version: '1.0.0', build: '1', platform: 'ios', locale: 'zh-CN'}, module: {id: ''}, library: {id: null}};
      // $crypto 同步桥：原生直接返回 JSON 字符串
      globalThis.$crypto = (function(){
        function sync(op, payload){
          var out = null, err = null;
          __native('crypto', JSON.stringify(Object.assign({op: op}, payload || {})), function(e, r){ err = e; out = r; });
          if (err) throw new Error(String(err));
          var r = out ? JSON.parse(out) : {};
          if (r && r.__error) throw new Error(r.__error);
          return r ? r.value : null;
        }
        function bytesArg(v, inputEncoding){
          if (v && typeof v === 'object' && v.value !== undefined &&
              !(typeof ArrayBuffer !== 'undefined' && ArrayBuffer.isView && ArrayBuffer.isView(v))) return v;
          if (typeof v === 'string') return {value: v, encoding: inputEncoding || 'utf8'};
          if (typeof ArrayBuffer !== 'undefined' &&
              (v instanceof ArrayBuffer || (ArrayBuffer.isView && ArrayBuffer.isView(v)))) {
            var bytes = (v instanceof ArrayBuffer) ? new Uint8Array(v)
                        : new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
            var bin = '';
            for (var i = 0; i < bytes.length; i += 8192) {
              bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
            }
            return {value: btoa(bin), encoding: 'base64'};
          }
          return {value: String(v), encoding: inputEncoding || 'utf8'};
        }
        function outBytes(opts, v){
          // output:'bytes' 回 Uint8Array（原生以 base64 过桥）
          if (opts && opts.output === 'bytes' && typeof v === 'string') {
            var bin = atob(v);
            var bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            return bytes;
          }
          return v;
        }
        var c = {};
        ['md5','sha1','sha256','sha512'].forEach(function(alg){
          c[alg] = function(data, opts){ opts = opts || {};
            return outBytes(opts, sync('digest', {alg: alg, data: bytesArg(data, opts.input), opts: opts})); };
        });
        c.encode = function(data, opts){ opts = opts || {};
          return outBytes(opts, sync('encode', {data: bytesArg(data, opts.input), opts: opts})); };
        c.randomBytes = function(count, opts){ opts = opts || {};
          if (!Number.isInteger(count) || count < 1 || count > 65536) {
            throw new RangeError('randomBytes count 须为 1-65536 整数');
          }
          return outBytes(opts, sync('random', {count: count, opts: opts})); };
        c.hmac = function(alg, data, key, opts){ opts = opts || {};
          return outBytes(opts, sync('hmac', {alg: alg, data: bytesArg(data, opts.input),
                                              key: bytesArg(key, opts.keyInput), opts: opts})); };
        function normOpts(opts){
          // key/iv/salt/tag/aad 统一 bytesArg 过桥（字符串/Uint8Array/{value,encoding} 都认）
          var o = {};
          for (var k in opts) o[k] = opts[k];
          ['key','iv','salt','tag','aad'].forEach(function(k){
            if (o[k] !== undefined && o[k] !== null) o[k] = bytesArg(o[k], opts[k + 'Input']);
          });
          return o;
        }
        c.aes = {
          encrypt: function(data, opts){ opts = opts || {};
            return outBytes(opts, sync('aesEncrypt', {data: bytesArg(data, opts.input), opts: normOpts(opts)})); },
          decrypt: function(data, opts){ opts = opts || {};
            return outBytes(opts, sync('aesDecrypt', {data: bytesArg(data, opts.input), opts: normOpts(opts)})); }
        };
        c.pbkdf2 = function(password, opts){ opts = opts || {};
          return outBytes(opts, sync('pbkdf2', {data: bytesArg(password, opts.input), opts: normOpts(opts)})); };
        c.rsa = {
          encrypt: function(data, opts){ opts = opts || {};
            return outBytes(opts, sync('rsaEncrypt', {data: bytesArg(data, opts.input), opts: normOpts(opts)})); },
          decrypt: function(data, opts){ opts = opts || {};
            return outBytes(opts, sync('rsaDecrypt', {data: bytesArg(data, opts.input), opts: normOpts(opts)})); }
        };
        return c;
      })();
      // $html: Cheerio 子集（静态解析）
      globalThis.$html = (function(){
        var VOID = {area:1,base:1,br:1,col:1,embed:1,hr:1,img:1,input:1,link:1,meta:1,param:1,source:1,track:1,wbr:1};
        function decodeEntities(s){
          return String(s).replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z]+);/g, function(m, e){
            if (e[0] === '#') {
              var code = (e[1] === 'x' || e[1] === 'X') ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
              return isNaN(code) ? m : String.fromCharCode(code);
            }
            return {amp:'&',lt:'<',gt:'>',quot:'"',apos:"'",nbsp:' '}[e] || m;
          });
        }
        function parse(html){
          var root = {tag:'#root', attrs:{}, children:[], parent:null};
          var stack = [root];
          var re = /<!--[\s\S]*?-->|<!\[CDATA\[([\s\S]*?)\]\]>|<(\/?)([a-zA-Z][\w:-]*)((?:\s+[\w:-]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>|([^<]+)/g;
          var m;
          while ((m = re.exec(html)) !== null) {
            var top = stack[stack.length - 1];
            if (m[1] !== undefined) { top.children.push({tag:'#text', text:m[1], attrs:{}, children:[], parent:top}); continue; }
            if (m[6] !== undefined) { top.children.push({tag:'#text', text:decodeEntities(m[6]), attrs:{}, children:[], parent:top}); continue; }
            if (m[3] === undefined) continue;
            var tag = m[3].toLowerCase();
            if (m[2] === '/') {
              for (var i = stack.length - 1; i > 0; i--) {
                if (stack[i].tag === tag) { stack.length = i; break; }
              }
              continue;
            }
            var attrs = {};
            var attrRe = /([\w:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
            var am;
            while ((am = attrRe.exec(m[4] || '')) !== null) {
              attrs[am[1].toLowerCase()] = decodeEntities(am[2] !== undefined ? am[2] : (am[3] !== undefined ? am[3] : (am[4] !== undefined ? am[4] : '')));
            }
            // 可选闭合标签：<li>a<li>b 不嵌套（旧版串标题）
            var OPTIONAL = {li:['li'], p:['p'], tr:['tr','td','th'], td:['td','th'],
                            th:['td','th'], option:['option'], dt:['dt','dd'], dd:['dt','dd']};
            if (OPTIONAL[tag]) {
              while (stack.length > 1 &&
                     OPTIONAL[tag].indexOf(stack[stack.length - 1].tag) >= 0) {
                stack.pop();
              }
              top = stack[stack.length - 1];
            }
            var node = {tag:tag, attrs:attrs, children:[], parent:top};
            top.children.push(node);
            if (tag === 'script' || tag === 'style') {
              var close = html.toLowerCase().indexOf('</' + tag, re.lastIndex);
              if (close >= 0) {
                node.children.push({tag:'#text', text:html.slice(re.lastIndex, close), attrs:{}, children:[], parent:node});
                re.lastIndex = close;
              }
              continue;
            }
            if (!VOID[tag] && m[5] !== '/') stack.push(node);
          }
          return root;
        }
        function textOf(node, own){
          if (node.tag === '#text') return node.text;
          var out = '';
          node.children.forEach(function(c){
            if (own && c.tag !== '#text') return;
            out += textOf(c, false);
          });
          return out;
        }
        function outerHtml(node){
          if (node.tag === '#text') return node.text;
          if (node.tag === '#root') return node.children.map(outerHtml).join('');
          var a = Object.keys(node.attrs).map(function(k){ return ' ' + k + '="' + String(node.attrs[k]).replace(/&/g, '&amp;').replace(/"/g, '&quot;') + '"'; }).join('');
          return '<' + node.tag + a + '>' + node.children.map(outerHtml).join('') + '</' + node.tag + '>';
        }
        function matchSimple(node, sel){
          if (node.tag === '#text' || node.tag === '#root') return false;
          var rest = sel;
          var notM = rest.match(/:not\(([^)]+)\)/);
          if (notM) { if (matchSimple(node, notM[1])) return false; rest = rest.replace(notM[0], ''); }
          var hasM = rest.match(/:has\(([^)]+)\)/);
          if (hasM) { if (!queryAll([node], hasM[1]).length) return false; rest = rest.replace(hasM[0], ''); }
          var containsM = rest.match(/:contains\(([^)]+)\)/);
          if (containsM) {
            var needle = containsM[1].replace(/^['"]|['"]$/g, '');
            if (textOf(node).indexOf(needle) < 0) return false;
            rest = rest.replace(containsM[0], '');
          }
          var nthM = rest.match(/:nth-child\(([^)]+)\)/);
          if (nthM) {
            if (!node.parent) return false;
            var sibs = node.parent.children.filter(function(c){ return c.tag !== '#text'; });
            var pos = sibs.indexOf(node) + 1;
            var expr = nthM[1].replace(/\s+/g, '').toLowerCase();
            var okNth = false;
            if (expr === 'odd') okNth = pos % 2 === 1;
            else if (expr === 'even') okNth = pos % 2 === 0;
            else if (/^-?\d+$/.test(expr)) okNth = pos === parseInt(expr, 10);
            else {
              var fm = expr.match(/^(-?\d*)n([+-]\d+)?$/);
              if (fm) {
                var a = fm[1] === '' || fm[1] === '+' ? 1 : (fm[1] === '-' ? -1 : parseInt(fm[1], 10));
                var b = fm[2] ? parseInt(fm[2], 10) : 0;
                if (a === 0) okNth = pos === b;
                else {
                  var n = (pos - b) / a;
                  okNth = n >= 0 && Math.floor(n) === n;
                }
              }
            }
            if (!okNth) return false;
            rest = rest.replace(nthM[0], '');
          }
          if (rest.indexOf(':first-child') >= 0) {
            if (!node.parent) return false;
            var fs = node.parent.children.filter(function(c){ return c.tag !== '#text'; });
            if (fs[0] !== node) return false;
            rest = rest.replace(':first-child', '');
          }
          if (rest.indexOf(':last-child') >= 0) {
            if (!node.parent) return false;
            var ls = node.parent.children.filter(function(c){ return c.tag !== '#text'; });
            if (ls[ls.length - 1] !== node) return false;
            rest = rest.replace(':last-child', '');
          }
          var tagM = rest.match(/^([a-zA-Z][\w-]*|\*)/);
          if (tagM) {
            if (tagM[1] !== '*' && node.tag !== tagM[1].toLowerCase()) return false;
            rest = rest.slice(tagM[0].length);
          }
          var tokenRe = /([#.])([\w-]+)|\[([\w:-]+)(?:([*^$~|]?=)("[^"]*"|'[^']*'|[^\]]+))?\]/g;
          var t, consumed = '';
          while ((t = tokenRe.exec(rest)) !== null) {
            consumed += t[0];
            if (t[1] === '#') { if (node.attrs.id !== t[2]) return false; }
            else if (t[1] === '.') {
              var cls = (node.attrs.class || '').split(/\s+/);
              if (cls.indexOf(t[2]) < 0) return false;
            } else if (t[3]) {
              var v = node.attrs[t[3].toLowerCase()];
              if (v === undefined) return false;
              if (t[4]) {
                var want = (t[5] || '').replace(/^['"]|['"]$/g, '');
                if (t[4] === '=' && v !== want) return false;
                if (t[4] === '*=' && v.indexOf(want) < 0) return false;
                if (t[4] === '^=' && v.indexOf(want) !== 0) return false;
                if (t[4] === '$=' && v.slice(-want.length) !== want) return false;
                if (t[4] === '~=' && v.split(/\s+/).indexOf(want) < 0) return false;
                if (t[4] === '|=' && !(v === want || v.indexOf(want + '-') === 0)) return false;
              }
            }
          }
          return consumed === rest;
        }
        function descendants(node, out){
          node.children.forEach(function(c){
            if (c.tag !== '#text') { out.push(c); descendants(c, out); }
          });
          return out;
        }
        function queryAll(roots, selector){
          // 分组逗号只在括号/方括号外切
          var groups = [], depth = 0, cur = '';
          String(selector).split('').forEach(function(ch){
            if (ch === '(' || ch === '[') depth++;
            if (ch === ')' || ch === ']') depth--;
            if (ch === ',' && depth === 0) { groups.push(cur); cur = ''; }
            else cur += ch;
          });
          if (cur.trim()) groups.push(cur);
          var result = [];
          groups.forEach(function(group){
            // 组合符 token 化：> 子、+ 相邻兄弟、~ 后续兄弟、空格后代（括号内不切）
            var parts = [], combinators = [], buf = '', d = 0, pending = null;
            function flush(){
              var t = buf.trim();
              if (t) {
                parts.push(t);
                combinators.push(pending || (parts.length === 1 ? null : ' '));
                pending = null;
              }
              buf = '';
            }
            group.split('').forEach(function(ch){
              if (ch === '(' || ch === '[') d++;
              if (ch === ')' || ch === ']') d--;
              if (d === 0 && (ch === '>' || ch === '+' || ch === '~')) {
                flush(); pending = ch;
              } else if (d === 0 && /\s/.test(ch)) {
                if (buf.trim()) { flush(); if (!pending) pending = ' '; }
              } else buf += ch;
            });
            flush();
            var current = roots;
            parts.forEach(function(part, idx){
              var comb = combinators[idx];
              var next = [];
              function push(n){ if (next.indexOf(n) < 0) next.push(n); }
              current.forEach(function(base){
                var pool;
                if (idx === 0) pool = descendants(base, []);
                else if (comb === '>') {
                  pool = base.children.filter(function(c){ return c.tag !== '#text'; });
                } else if (comb === '+' || comb === '~') {
                  pool = [];
                  if (base.parent) {
                    var sibs = base.parent.children.filter(function(c){ return c.tag !== '#text'; });
                    var at = sibs.indexOf(base);
                    if (comb === '+') { if (sibs[at + 1]) pool = [sibs[at + 1]]; }
                    else pool = sibs.slice(at + 1);
                  }
                } else pool = descendants(base, []);
                pool.forEach(function(n){ if (matchSimple(n, part)) push(n); });
              });
              current = next;
            });
            current.forEach(function(n){ if (result.indexOf(n) < 0) result.push(n); });
          });
          return result;
        }
        function wrap(nodes, root){
          var sel = function(arg){
            if (typeof arg === 'string') return wrap(queryAll([root], arg), root);
            if (Array.isArray(arg)) return wrap(arg, root);
            if (arg && arg.tag) return wrap([arg], root);
            return wrap([], root);
          };
          Object.defineProperty(sel, 'length', {value: nodes.length});
          sel.find = function(s){ return wrap(queryAll(nodes, s), root); };
          sel.first = function(){ return wrap(nodes.slice(0, 1), root); };
          sel.last = function(){ return wrap(nodes.slice(-1), root); };
          sel.eq = function(i){ return wrap(i < 0 ? nodes.slice(i, i + 1 || undefined) : nodes.slice(i, i + 1), root); };
          sel.get = function(i){ return i === undefined ? nodes.slice() : nodes[i < 0 ? nodes.length + i : i]; };
          sel.toArray = function(){ return nodes.slice(); };
          sel.text = function(){ return nodes.map(function(n){ return textOf(n); }).join(''); };
          sel.ownText = function(){ return nodes.map(function(n){ return textOf(n, true); }).join(''); };
          sel.attr = function(name, value){
            if (value === undefined) {
              return nodes.length ? nodes[0].attrs[String(name).toLowerCase()] : undefined;
            }
            nodes.forEach(function(n){ n.attrs[String(name).toLowerCase()] = String(value); });
            return sel;
          };
          sel.removeAttr = function(name){
            nodes.forEach(function(n){ delete n.attrs[String(name).toLowerCase()]; });
            return sel;
          };
          sel.html = function(){ return nodes.length ? nodes[0].children.map(outerHtml).join('') : null; };
          sel.outerHtml = function(){ return nodes.map(outerHtml).join(''); };
          sel.children = function(s){
            var kids = [];
            nodes.forEach(function(n){ n.children.forEach(function(c){ if (c.tag !== '#text') kids.push(c); }); });
            if (s) kids = kids.filter(function(c){ return matchSimple(c, s); });
            return wrap(kids, root);
          };
          sel.parent = function(){
            var ps = [];
            nodes.forEach(function(n){ if (n.parent && n.parent.tag !== '#root' && ps.indexOf(n.parent) < 0) ps.push(n.parent); });
            return wrap(ps, root);
          };
          sel.each = function(cb){
            for (var i = 0; i < nodes.length; i++) {
              if (cb.call(nodes[i], i, nodes[i]) === false) break;
            }
            return sel;
          };
          sel.map = function(cb){
            var out = [];
            nodes.forEach(function(n, i){
              var v = cb.call(n, i, n);
              if (v !== null && v !== undefined) out.push(v);
            });
            return { get: function(){ return out; }, length: out.length };
          };
          sel.root = function(){ return wrap([root], root); };
          return sel;
        }
        return {
          load: function(htmlText, opts){
            var root = parse(String(htmlText || ''));
            var $ = wrap([root], root);
            $.root = function(){ return wrap([root], root); };
            $.html = function(){ return outerHtml(root); };
            return $;
          }
        };
      })();
      globalThis.$xml = {
        parse: function(str){
          var $ = globalThis.$html.load(String(str || ''));
          function convert(node){
            var kids = node.children.filter(function(c){ return c.tag !== '#text'; });
            var text = node.children.filter(function(c){ return c.tag === '#text'; })
              .map(function(c){ return c.text; }).join('').trim();
            return {name: node.tag, attributes: node.attrs, text: text, children: kids.map(convert)};
          }
          var roots = $.root().children().get();
          return roots.length ? convert(roots[0]) : {name:'', attributes:{}, text:'', children:[]};
        }
      };
      // $app（协议 §2.3）：协议说仅自定义按钮可用，现行模块（如 AVDB）在
      // resolve 等入口里也用 prompt/alert/copy，宿主放宽到全入口可用，兼容优先。
      globalThis.$app = (function(){
        function appCall(name, payload){
          return call(name, payload).then(function(r){ return r ? r.value : null; });
        }
        function dialogPayload(arg, extraKeys){
          // 对象参数为协议形态；字符串为旧形态兼容（alert('x') → {title:'x'}）
          if (typeof arg === 'string') arg = {title: arg};
          if (!arg || typeof arg.title !== 'string' || !arg.title.trim()) {
            return null;
          }
          var payload = {title: arg.title};
          if (arg.message !== undefined && arg.message !== null) payload.message = String(arg.message);
          (extraKeys || []).forEach(function(k){
            if (arg[k] !== undefined && arg[k] !== null) payload[k] = String(arg[k]);
          });
          return payload;
        }
        return {
          copyToClipboard: function(text){
            if (typeof text !== 'string') {
              return Promise.reject(new TypeError('$app.copyToClipboard 参数须为字符串'));
            }
            return appCall('appCopy', {text: text});
          },
          openURL: function(url, opts){
            var mode = (opts && opts.mode !== undefined) ? opts.mode : 'inApp';
            if (mode !== 'inApp' && mode !== 'browser') {
              return Promise.reject(new RangeError('$app.openURL mode 只许 inApp/browser'));
            }
            return appCall('appOpenURL', {url: String(url || ''), mode: mode});
          },
          alert: function(arg){
            var payload = dialogPayload(arg);
            if (!payload) return Promise.reject(new TypeError('$app.alert title 须为非空字符串'));
            return appCall('appAlert', payload);
          },
          confirm: function(arg){
            var payload = dialogPayload(arg);
            if (!payload) return Promise.reject(new TypeError('$app.confirm title 须为非空字符串'));
            return appCall('appConfirm', payload);
          },
          prompt: function(arg){
            var payload = dialogPayload(arg, ['placeholder', 'defaultValue']);
            if (!payload) return Promise.reject(new TypeError('$app.prompt title 须为非空字符串'));
            return appCall('appPrompt', payload);
          },
          // 非协议旧形态，兼容保留
          toast: function(msg){ return call('toast', {msg: String(msg || '')}); }
        };
      })();
    })();
    """#
}

// MARK: - 入口时限
/// 入口超时计时器：默认 90 秒，resolve 首次 $http.download 时剩余时限
/// 重设为 15 分钟（extendOnce，只延一次，协议 §11.1.1）。
final class EntryTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?
    private var extended = false
    private var stopped = false
    private let fire: (String) -> Void

    init(fire: @escaping (String) -> Void) { self.fire = fire }

    func start(after seconds: TimeInterval, message: String) {
        lock.lock()
        defer { lock.unlock() }
        scheduleLocked(after: seconds, message: message)
    }

    @discardableResult
    func extendOnce(after seconds: TimeInterval, message: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if extended || stopped { return false }
        extended = true
        workItem?.cancel()
        scheduleLocked(after: seconds, message: message)
        return true
    }

    func stop() {
        lock.lock()
        stopped = true
        workItem?.cancel()
        workItem = nil
        lock.unlock()
    }

    private func scheduleLocked(after seconds: TimeInterval, message: String) {
        let item = DispatchWorkItem { [fire] in fire(message) }
        workItem = item
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }
}

// MARK: - $app 系统弹窗
/// $app 真实现（协议 §2.3）：系统弹窗从顶层 VC 呈现，串行队列一次只弹一个
/// （模块并行调 alert/prompt 时排队，不互相顶掉）；inApp 用 SFSafariViewController，
/// 关闭后才回值。全部状态只在主线程访问。
/// 注：协议说 $app 仅自定义按钮可用，现行模块在 resolve 等入口也用，
/// 宿主放宽到全入口可用（兼容优先）。
final class AppBridgeUI: NSObject, SFSafariViewControllerDelegate {
    static let shared = AppBridgeUI()
    private var jobs: [() -> Void] = []
    private var busy = false
    private var safariCompletions: [ObjectIdentifier: (String?) -> Void] = [:]

    private func enqueue(_ job: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.jobs.append(job)
            self.pump()
        }
    }

    private func pump() {
        guard !busy, !jobs.isEmpty else { return }
        busy = true
        jobs.removeFirst()()
    }

    private func finishJob() {
        busy = false
        pump()
    }

    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return (top?.view.window != nil) ? top : nil
    }

    func alert(title: String, message: String?,
               completion: @escaping (String?, Any) -> Void) {
        enqueue {
            guard let top = self.topViewController() else {
                completion("$app.alert 无可呈现的界面", NSNull())
                self.finishJob()
                return
            }
            let vc = UIAlertController(title: title, message: message, preferredStyle: .alert)
            vc.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completion(nil, NSNull())
                self.finishJob()
            })
            top.present(vc, animated: true)
        }
    }

    func confirm(title: String, message: String?,
                 completion: @escaping (String?, Any) -> Void) {
        enqueue {
            guard let top = self.topViewController() else {
                completion("$app.confirm 无可呈现的界面", NSNull())
                self.finishJob()
                return
            }
            let vc = UIAlertController(title: title, message: message, preferredStyle: .alert)
            vc.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                completion(nil, false)
                self.finishJob()
            })
            vc.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completion(nil, true)
                self.finishJob()
            })
            top.present(vc, animated: true)
        }
    }

    func prompt(title: String, message: String?, placeholder: String?, defaultValue: String?,
                completion: @escaping (String?, Any) -> Void) {
        enqueue {
            guard let top = self.topViewController() else {
                completion("$app.prompt 无可呈现的界面", NSNull())
                self.finishJob()
                return
            }
            let vc = UIAlertController(title: title, message: message, preferredStyle: .alert)
            vc.addTextField { field in
                field.placeholder = placeholder
                field.text = defaultValue
            }
            vc.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                completion(nil, NSNull())
                self.finishJob()
            })
            vc.addAction(UIAlertAction(title: "确定", style: .default) { [weak vc] _ in
                completion(nil, vc?.textFields?.first?.text ?? "")
                self.finishJob()
            })
            top.present(vc, animated: true)
        }
    }

    func openURL(_ url: URL, mode: String, completion: @escaping (String?) -> Void) {
        enqueue {
            if mode == "browser" {
                UIApplication.shared.open(url, options: [:]) { ok in
                    DispatchQueue.main.async {
                        completion(ok ? nil : "$app.openURL 打开浏览器失败")
                        self.finishJob()
                    }
                }
                return
            }
            guard let top = self.topViewController() else {
                completion("$app.openURL 无可呈现的界面")
                self.finishJob()
                return
            }
            let vc = SFSafariViewController(url: url)
            vc.delegate = self
            self.safariCompletions[ObjectIdentifier(vc)] = completion
            top.present(vc, animated: true)
        }
    }

    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        let completion = safariCompletions.removeValue(forKey: ObjectIdentifier(controller))
        controller.dismiss(animated: true) {
            completion?(nil)
            self.finishJob()
        }
    }
}

// MARK: - KV 存储
/// 键编码：moduleId 与 key 都百分号编码后拼，id 含点（如 victim.storage）
/// 不再串读他人命名空间，clear 前缀也不碰撞。值包一层 {v:…} 存 JSON，
/// null 是有效值存得进、与未存可区分（旧版 set null 静默删键）。
final class KVStore {
    static let shared = KVStore()
    private let defaults = UserDefaults.standard
    private static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }
    private func key(_ module: String, _ kind: String, _ k: String) -> String {
        "kv2.\(Self.enc(module)).\(kind).\(Self.enc(k))"
    }
    private func legacyKey(_ module: String, _ kind: String, _ k: String) -> String {
        "kv.\(module).\(kind).\(k)"
    }
    static let maxKeyLength = 256
    static let maxValueBytes = 1024 * 1024

    private func wrap(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: ["v": value]),
              data.count <= Self.maxValueBytes else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private func unwrap(_ json: String) -> Any? {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              obj.keys.contains("v") else { return nil }
        return obj["v"]
    }

    func cacheGet(_ module: String, _ k: String) -> Any? {
        if let raw = defaults.dictionary(forKey: key(module, "cache", k)) {
            guard let exp = raw["exp"] as? Double, exp > Date().timeIntervalSince1970 else {
                cacheDelete(module, k)
                return nil
            }
            guard let json = raw["json"] as? String else { return nil }
            return unwrap(json)
        }
        // 旧键迁移读：命中旧格式顺手搬到新键
        if let raw = defaults.dictionary(forKey: legacyKey(module, "cache", k)),
           let exp = raw["exp"] as? Double, exp > Date().timeIntervalSince1970,
           let json = raw["json"] as? String,
           let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) {
            _ = cacheSet(module, k, obj, ttl: exp - Date().timeIntervalSince1970)
            defaults.removeObject(forKey: legacyKey(module, "cache", k))
            return obj
        }
        return nil
    }
    /// 返回 false = 值不可序列化/超限，未写入（调用方回错误）；null 正常存。
    /// ttl<=0 为删除语义（remember 层已拦 ttl<=0 直跑 loader）。
    @discardableResult
    func cacheSet(_ module: String, _ k: String, _ value: Any?, ttl: Double) -> Bool {
        guard k.count <= Self.maxKeyLength else { return false }
        if ttl <= 0 { cacheDelete(module, k); return true }
        guard let value, let json = wrap(value) else { return false }
        let clampedTTL = min(ttl, 365 * 86400)
        defaults.set(["exp": Date().timeIntervalSince1970 + clampedTTL, "json": json],
                     forKey: key(module, "cache", k))
        return true
    }
    func cacheDelete(_ module: String, _ k: String) {
        defaults.removeObject(forKey: key(module, "cache", k))
        defaults.removeObject(forKey: legacyKey(module, "cache", k))
    }
    func cacheClear(_ module: String) { clearPrefix("kv2.\(Self.enc(module)).cache.") }
    func storageGet(_ module: String, _ k: String) -> Any? {
        if let json = defaults.string(forKey: key(module, "storage", k)) {
            return unwrap(json)
        }
        if let json = defaults.string(forKey: legacyKey(module, "storage", k)),
           let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) {
            _ = storageSet(module, k, obj)
            defaults.removeObject(forKey: legacyKey(module, "storage", k))
            return obj
        }
        return nil
    }
    @discardableResult
    func storageSet(_ module: String, _ k: String, _ value: Any?) -> Bool {
        guard k.count <= Self.maxKeyLength else { return false }
        guard let value, let json = wrap(value) else { return false }
        defaults.set(json, forKey: key(module, "storage", k))
        return true
    }
    func storageDelete(_ module: String, _ k: String) {
        defaults.removeObject(forKey: key(module, "storage", k))
        defaults.removeObject(forKey: legacyKey(module, "storage", k))
    }
    func storageClear(_ module: String) { clearPrefix("kv2.\(Self.enc(module)).storage.") }
    /// 删模块联动清理：该模块全部 KV（新旧键）
    func clearAll(module: String) {
        clearPrefix("kv2.\(Self.enc(module)).")
        clearPrefix("kv.\(module).")
    }
    /// 全模块 $cache 清理（storage 保留）：kv2.<mod>.cache.* 与旧 kv.<mod>.cache.*
    func clearAllCacheEntries() -> Int {
        var removed = 0
        for k in defaults.dictionaryRepresentation().keys
        where (k.hasPrefix("kv2.") && k.contains(".cache.")) || k.contains(".cache.") && k.hasPrefix("kv.") {
            defaults.removeObject(forKey: k)
            removed += 1
        }
        return removed
    }
    func cacheBytes() -> Int64 {
        var total: Int64 = 0
        for (k, v) in defaults.dictionaryRepresentation()
        where k.hasPrefix("kv2.") || k.hasPrefix("kv.") {
            total += Int64(k.utf8.count)
            if let s = v as? String { total += Int64(s.utf8.count) }
            else if let d = v as? Data { total += Int64(d.count) }
        }
        return total
    }
    private func clearPrefix(_ prefix: String) {
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) {
            defaults.removeObject(forKey: k)
        }
    }
}

// MARK: - Crypto 桥
enum CryptoBridge {
    static func handle(_ o: [String: Any]) -> [String: Any] {
        do {
            let op = o["op"] as? String ?? ""
            let opts = o["opts"] as? [String: Any] ?? [:]
            switch op {
            case "digest":
                let alg = o["alg"] as? String ?? "md5"
                let data = try bytes(o["data"])
                let out = try digest(alg, data)
                return ["value": try encodeStrict(out, opts["output"] as? String ?? "hex")]
            case "encode":
                let data = try bytes(o["data"])
                return ["value": try encodeStrict(data, opts["output"] as? String ?? "hex")]
            case "random":
                let count = min(max((o["count"] as? NSNumber)?.intValue ?? 16, 1), 65536)
                var buf = [UInt8](repeating: 0, count: count)
                guard SecRandomCopyBytes(kSecRandomDefault, count, &buf) == errSecSuccess else {
                    throw JSError.message("随机数生成失败")
                }
                return ["value": try encodeStrict(Data(buf), opts["output"] as? String ?? "hex")]
            case "hmac":
                let alg = o["alg"] as? String ?? "sha256"
                let data = try bytes(o["data"])
                let key = try bytes(o["key"])
                return ["value": try encodeStrict(try hmac(alg, key: key, data: data), opts["output"] as? String ?? "hex")]
            case "aesEncrypt", "aesDecrypt":
                let data = try bytes(o["data"])
                let out = try aes(data, opts: opts, encrypt: op == "aesEncrypt")
                return ["value": try encodeStrict(out, opts["output"] as? String ?? "base64")]
            case "pbkdf2":
                let password = try bytes(o["data"])
                let salt = try bytes(opts["salt"])
                let iterations = (opts["iterations"] as? NSNumber)?.intValue ?? 10000
                let keyLength = (opts["keyLength"] as? NSNumber)?.intValue ?? 32
                guard iterations >= 1, iterations <= 10_000_000,
                      keyLength >= 1, keyLength <= 1024 else {
                    throw JSError.message("pbkdf2 iterations/keyLength 超限")
                }
                let hash = normAlg(opts["hash"] as? String ?? "sha256")
                let prf: CCPseudoRandomAlgorithm
                switch hash {
                case "sha1": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)
                case "sha256": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
                case "sha512": prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
                default: throw JSError.message("pbkdf2 不支持的 hash: \(hash)")
                }
                var out = [UInt8](repeating: 0, count: keyLength)
                let status = password.withUnsafeBytes { pw in
                    salt.withUnsafeBytes { sl in
                        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                             pw.baseAddress?.assumingMemoryBound(to: Int8.self),
                                             password.count,
                                             sl.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                             salt.count, prf, UInt32(iterations),
                                             &out, keyLength)
                    }
                }
                guard status == kCCSuccess else { throw JSError.message("pbkdf2 失败 status=\(status)") }
                return ["value": try encodeStrict(Data(out), opts["output"] as? String ?? "hex")]
            case "rsaEncrypt", "rsaDecrypt":
                let data = try bytes(o["data"])
                let out = try rsa(data, opts: opts, encrypt: op == "rsaEncrypt")
                return ["value": try encodeStrict(out, opts["output"] as? String ?? "base64")]
            default:
                return ["__error": "不支持的 crypto 操作: \(op)"]
            }
        } catch {
            return ["__error": error.localizedDescription]
        }
    }

    static func bytes(_ v: Any?) throws -> Data {
        if let s = v as? String { return Data(s.utf8) }
        guard let d = v as? [String: Any], let value = d["value"] as? String else {
            throw JSError.message("字节参数无效")
        }
        switch (d["encoding"] as? String ?? "utf8").lowercased() {
        case "hex":
            guard value.count % 2 == 0 else { throw JSError.message("hex 长度须为偶数") }
            var data = Data()
            var idx = value.startIndex
            while idx < value.endIndex {
                let next = value.index(idx, offsetBy: 2)
                guard let b = UInt8(value[idx..<next], radix: 16) else { throw JSError.message("hex 无效") }
                data.append(b)
                idx = next
            }
            return data
        case "base64":
            guard let data = Data(base64Encoded: value) else { throw JSError.message("base64 无效") }
            return data
        case "utf8":
            return Data(value.utf8)
        default:
            throw JSError.message("encoding 不合法: \(d["encoding"] ?? "")")
        }
    }

    static func encodeStrict(_ data: Data, _ output: String) throws -> String {
        switch output.lowercased() {
        case "base64", "bytes": return data.base64EncodedString()
        case "utf8":
            guard let s = String(data: data, encoding: .utf8) else {
                throw JSError.message("输出不是合法 UTF-8")
            }
            return s
        case "hex": return data.map { String(format: "%02x", $0) }.joined()
        default: throw JSError.message("output 不合法: \(output)（只许 hex/base64/utf8/bytes）")
        }
    }

    static func rsa(_ data: Data, opts: [String: Any], encrypt: Bool) throws -> Data {
        // key: {value,encoding} 或 PEM 字符串；公钥 SPKI/PKCS1、私钥 PKCS8/PKCS1 都试
        var keyData = try bytes(opts["key"])
        if let pem = String(data: keyData, encoding: .utf8), pem.contains("-----BEGIN") {
            let b64 = pem.components(separatedBy: .newlines)
                .filter { !$0.hasPrefix("-----") }.joined()
            guard let d = Data(base64Encoded: b64) else { throw JSError.message("RSA PEM 无效") }
            keyData = d
        }
        let isPrivate = !encrypt
        func makeKey(_ d: Data) -> SecKey? {
            let attrs: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: isPrivate ? kSecAttrKeyClassPrivate : kSecAttrKeyClassPublic,
            ]
            var err: Unmanaged<CFError>?
            return SecKeyCreateWithData(d as CFData, attrs as CFDictionary, &err)
        }
        var key = makeKey(keyData)
        if key == nil {
            // SPKI 头 26 字节 / PKCS8 头 26 字节剥掉再试（常见 RSA-2048 形态）
            for strip in [26, 24, 22] where keyData.count > strip {
                key = makeKey(keyData.dropFirst(strip))
                if key != nil { break }
            }
        }
        guard let key else { throw JSError.message("RSA 密钥无效（须 DER/PEM）") }
        let padding = (opts["padding"] as? String ?? "PKCS1").uppercased()
        let algorithm: SecKeyAlgorithm
        switch padding {
        case "PKCS1", "PKCS#1", "RSAES-PKCS1-V1_5":
            algorithm = encrypt ? .rsaEncryptionPKCS1 : .rsaEncryptionPKCS1
        case "OAEP", "OAEP-SHA1":
            algorithm = .rsaEncryptionOAEPSHA1
        case "OAEP-SHA256":
            algorithm = .rsaEncryptionOAEPSHA256
        default:
            throw JSError.message("RSA padding 不支持: \(padding)")
        }
        guard SecKeyIsAlgorithmSupported(key, encrypt ? .encrypt : .decrypt, algorithm) else {
            throw JSError.message("RSA 密钥不支持该操作/填充")
        }
        var err: Unmanaged<CFError>?
        let result = encrypt
            ? SecKeyCreateEncryptedData(key, algorithm, data as CFData, &err)
            : SecKeyCreateDecryptedData(key, algorithm, data as CFData, &err)
        guard let result else {
            throw JSError.message("RSA \(encrypt ? "加密" : "解密")失败: \(err?.takeRetainedValue().localizedDescription ?? "")")
        }
        return result as Data
    }

    static func normAlg(_ alg: String) -> String {
        alg.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "")
    }
    static func digest(_ alg: String, _ data: Data) throws -> Data {
        var out: [UInt8]
        switch normAlg(alg) {
        case "sha1":
            out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &out) }
        case "sha256":
            out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &out) }
        case "sha512":
            out = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_SHA512($0.baseAddress, CC_LONG(data.count), &out) }
        case "md5":
            out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
            data.withUnsafeBytes { _ = CC_MD5($0.baseAddress, CC_LONG(data.count), &out) }
        default:
            throw JSError.message("不支持的 digest 算法: \(alg)")
        }
        return Data(out)
    }

    static func hmac(_ alg: String, key: Data, data: Data) throws -> Data {
        let algo: CCHmacAlgorithm
        let len: Int
        switch normAlg(alg) {
        case "sha1": algo = CCHmacAlgorithm(kCCHmacAlgSHA1); len = Int(CC_SHA1_DIGEST_LENGTH)
        case "sha256": algo = CCHmacAlgorithm(kCCHmacAlgSHA256); len = Int(CC_SHA256_DIGEST_LENGTH)
        case "sha512": algo = CCHmacAlgorithm(kCCHmacAlgSHA512); len = Int(CC_SHA512_DIGEST_LENGTH)
        case "md5": algo = CCHmacAlgorithm(kCCHmacAlgMD5); len = Int(CC_MD5_DIGEST_LENGTH)
        default: throw JSError.message("不支持的 hmac 算法: \(alg)")
        }
        var out = [UInt8](repeating: 0, count: len)
        key.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                CCHmac(algo, k.baseAddress, key.count, d.baseAddress, data.count, &out)
            }
        }
        return Data(out)
    }

    static func aes(_ data: Data, opts: [String: Any], encrypt: Bool) throws -> Data {
        let key = try bytes(opts["key"])
        guard [16, 24, 32].contains(key.count) else {
            throw JSError.message("AES key 长度须为 16/24/32 字节，实际 \(key.count)")
        }
        let mode = (opts["mode"] as? String ?? "CBC").uppercased()
        guard ["CBC", "ECB", "CTR", "GCM"].contains(mode) else {
            throw JSError.message("不支持的 AES mode: \(mode)（只许 CBC/ECB/CTR/GCM）")
        }
        var iv = Data()
        if opts["iv"] != nil {
            iv = try bytes(opts["iv"])
            // iv 严格校验不补零截断（旧版静默改 iv 解出垃圾）；ECB 不用 iv 豁免
            if mode == "GCM" {
                guard iv.count == 12 || iv.count == 16 else {
                    throw JSError.message("AES-GCM iv 须为 12/16 字节，实际 \(iv.count)")
                }
            } else if mode != "ECB" {
                guard iv.count == 16 else {
                    throw JSError.message("AES iv 须为 16 字节，实际 \(iv.count)")
                }
            }
        } else if mode != "ECB" {
            throw JSError.message("AES-\(mode) 须提供 iv")
        }
        if mode == "GCM" {
            return try aesGCM(data, key: key, iv: iv, opts: opts, encrypt: encrypt)
        }
        let paddingRaw = opts["padding"] as? String ?? "PKCS7"
        let padding = paddingRaw.uppercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        let usePKCS7: Bool
        switch padding {
        case "PKCS7", "PKCS5", "PKCS7PADDING", "PKCS5PADDING":
            usePKCS7 = true
        case "NONE", "NOPADDING", "NO":
            usePKCS7 = false
        default:
            throw JSError.message("不支持的 AES padding: \(paddingRaw)（只许 PKCS7/PKCS5/NONE）")
        }
        var options: CCOptions = 0
        if usePKCS7 && mode != "CTR" { options |= CCOptions(kCCOptionPKCS7Padding) }
        if mode == "ECB" { options |= CCOptions(kCCOptionECBMode) }
        let outCap = data.count + kCCBlockSizeAES128
        var out = Data(count: outCap)
        var moved = 0
        let status: CCCryptorStatus
        if mode == "CTR" {
            status = try aesCTR(data, key: key, iv: iv, out: &out, moved: &moved)
        } else {
            status = out.withUnsafeMutableBytes { outBuf in
                data.withUnsafeBytes { inBuf in
                    key.withUnsafeBytes { keyBuf in
                        iv.withUnsafeBytes { ivBuf in
                            CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                                    CCAlgorithm(kCCAlgorithmAES), options,
                                    keyBuf.baseAddress, key.count,
                                    iv.isEmpty ? nil : ivBuf.baseAddress,
                                    inBuf.baseAddress, data.count,
                                    outBuf.baseAddress, outCap, &moved)
                        }
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw JSError.message("AES 失败 status=\(status)") }
        return out.prefix(moved)
    }

    static func aesGCM(_ data: Data, key: Data, iv: Data, opts: [String: Any], encrypt: Bool) throws -> Data {
        let symKey = SymmetricKey(data: key)
        let nonce = try AES.GCM.Nonce(data: iv)
        let aad = (try? bytes(opts["aad"])) ?? Data()
        if encrypt {
            let sealed = try AES.GCM.seal(data, using: symKey, nonce: nonce, authenticating: aad)
            // 密文+tag16 拼接（与常见模块形态一致）；opts.tag 分离形态解密侧认
            return sealed.ciphertext + sealed.tag
        }
        let tag: Data
        let ciphertext: Data
        if let tagOpt = opts["tag"] {
            tag = try bytes(tagOpt)
            ciphertext = data
        } else {
            guard data.count > 16 else { throw JSError.message("AES-GCM 密文太短（缺 tag）") }
            ciphertext = data.dropLast(16)
            tag = data.suffix(16)
        }
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try AES.GCM.open(box, using: symKey, authenticating: aad)
    }

    static func aesCTR(_ data: Data, key: Data, iv: Data, out: inout Data, moved: inout Int) throws -> CCCryptorStatus {
        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR),
                                        CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                        ivBuf.baseAddress, keyBuf.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            }
        }
        guard createStatus == kCCSuccess, let cryptor else { return createStatus }
        defer { CCCryptorRelease(cryptor) }
        let outCount = out.count
        let dataCount = data.count
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                CCCryptorUpdate(cryptor, inBuf.baseAddress, dataCount,
                                outBuf.baseAddress, outCount, &moved)
            }
        }
        return status
    }
}
