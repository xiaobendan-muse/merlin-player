import Foundation
import UIKit
import JavaScriptCore
import CommonCrypto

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
    func call<T: Decodable>(_ entry: String, params: [String: Any]) async throws -> T {
        let json = try await run(entry: entry, params: params)
        guard let data = json.data(using: .utf8) else { throw JSError.message("返回为空") }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw JSError.message("返回格式不对: \(error.localizedDescription)\n\(String(json.prefix(300)))") }
    }

    func meta() async throws -> (id: String, name: String, version: String, icon: String?, configSchemaJSON: String?, capabilities: [String]?, envPaths: [String]?, readme: String?) {
        let json = try await run(entry: "__meta", params: [:])
        let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        guard let id = obj["id"] as? String, !id.isEmpty,
              let name = obj["name"] as? String, !name.isEmpty else {
            throw JSError.message("模块 meta 无效（需要 apiVersion:3 + type:source + meta.id/name）")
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
            let re = try? NSRegularExpression(pattern: "^(cookies|custom)\\.[A-Za-z0-9_-]+$")
            for p in list {
                let ok = re?.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil
                if !ok { throw JSError.message("env 路径不合法: \(p)（须 cookies.xxx 或 custom.xxx）") }
            }
            envPaths = list
        }
        return (id, name, (obj["version"] as? String) ?? "1.0.0", obj["icon"] as? String, schemaJSON, caps, envPaths, obj["readme"] as? String)
    }

    // MARK: - 核心执行
    private func run(entry: String, params: [String: Any]) async throws -> String {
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
                let finish: (Result<String, Error>) -> Void = { r in
                    lock.lock()
                    if finished { lock.unlock(); return }
                    finished = true
                    lock.unlock()
                    cont.resume(with: r)
                }
                // 记录未捕获异常：handler 吞掉后 ctx.exception 可能为空，靠它兜底报错不挂 90 秒
                var recordedException: String?
                ctx.exceptionHandler = { _, exc in
                    recordedException = exc?.toString() ?? "未知 JS 异常"
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
                    finish(.failure(JSError.message("入口超时（90 秒）")))
                }
                self.installBridges(ctx: ctx, queue: queue)
                ctx.evaluateScript(Self.shim)
                // 网盘 Cookie 全集（NetdiskProvider 同口径）：canonical 名 + 常用别名
                var panCookies: [String: String] = [:]
                for name in ["uc", "xunlei", "quark", "baidu", "aliyun", "pan115", "pan123", "tianyi"] {
                    panCookies[name] = UserDefaults.standard.string(forKey: "cookie.\(name)") ?? ""
                }
                panCookies["ali"] = panCookies["aliyun"]
                panCookies["123"] = panCookies["pan123"]
                panCookies["189"] = panCookies["tianyi"]
                var envObj: [String: Any]
                if let paths = module.envPaths {
                    // 按声明注入：未声明不注入，无值给 null
                    var cookies: [String: Any] = [:]
                    var custom: [String: Any] = [:]
                    for p in paths {
                        let parts = p.split(separator: ".", maxSplits: 1).map(String.init)
                        guard parts.count == 2 else { continue }
                        if parts[0] == "cookies" {
                            let v: String? = panCookies[parts[1]]
                            cookies[parts[1]] = (v?.isEmpty == false) ? v! : NSNull()
                        } else {
                            let v = UserDefaults.standard.string(forKey: "env.custom.\(parts[1])")
                            custom[parts[1]] = (v?.isEmpty == false) ? v! : NSNull()
                        }
                    }
                    envObj = ["cookies": cookies, "custom": custom]
                } else {
                    // 未声明 env 的模块不注入任何 Cookie（P0-1：旧版给全部八家）
                    envObj = ["cookies": [String: Any](), "custom": [String: Any]()]
                }
                let envJSON = (try? JSONSerialization.data(withJSONObject: envObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                var cfgObj = UserDefaults.standard.dictionary(forKey: "moduleConfig.\(module.id)") ?? [:]
                // configSchema default 未打开配置页也注入（已保存值优先）
                if let schemaJSON = module.configSchemaJSON,
                   let data = schemaJSON.data(using: .utf8),
                   let fields = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                    for f in fields {
                        if let k = f["key"] as? String, cfgObj[k] == nil, let d = f["default"] {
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
                ctx.evaluateScript("$env.module.id = \(idJSON); $env.app.version = '\(appVersion)'; $env.app.build = '\(appBuild)'; Object.assign($env, \(envJSON));")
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
                      return JSON.stringify({id:h.meta.id, name:h.meta.name, version:h.meta.version, icon:h.meta.icon||null, configSchema:h.configSchema||null, capabilities:h.capabilities||null, env:h.env||null, readme:(h.meta&&h.meta.readme)||h.readme||null, present:present});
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
                let allowedEntries: Set<String> = ["home", "category", "search", "detail", "resolve", "lyrics", "lazyImage", "person", "personCredits", "__meta"]
                guard allowedEntries.contains(entry) else {
                    finish(.failure(JSError.message("入口不合法: \(entry)")))
                    return
                }
                let entryJSON = (try? JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                script = """
                (async function(){
                  var h = globalThis.hawk;
                  var __entry = \(entryJSON);
                  if (!h || typeof h[__entry] !== 'function') throw new Error('模块没有 ' + __entry + ' 入口');
                  var params = \(paramsJSON);
                  var context = {config:__config, instanceId:'default', requestId:'r'+Date.now(), forceRefresh:false};
                  var r = await h[__entry](params, context);
                  return JSON.stringify(r === undefined ? null : r);
                })()
                """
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
    private func installBridges(ctx: JSContext, queue: DispatchQueue) {
        let moduleId = module.id
        let moduleVersion = module.version
        // __native(name, payloadJSON, callback) callback(errString, resultJSON)
        let native: @convention(block) (String, String, JSValue) -> Void = { name, payload, cb in
            let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] ?? [:]
            func done(_ err: String?, _ result: Any?, sync: Bool = false) {
                let deliver = {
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
                Self.http(obj) { err, res in done(err, res) }
            case "sleep":
                let ms = min(max((obj["ms"] as? NSNumber)?.doubleValue ?? 0, 0), 60000)
                queue.asyncAfter(deadline: .now() + ms / 1000) { done(nil, ["ok": true]) }
            case "cacheGet":
                done(nil, ["value": KVStore.shared.cacheGet(moduleId, obj["key"] as? String ?? "") ?? NSNull()], sync: true)
            case "cacheSet":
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
                done(nil, ["value": KVStore.shared.storageGet(moduleId, obj["key"] as? String ?? "") ?? NSNull()], sync: true)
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
            case "toast":
                let msg = obj["msg"] as? String ?? ""
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Notification.Name("MerlinToast"), object: msg)
                }
                done(nil, ["ok": true], sync: true)
            case "openURL":
                guard let u = URL(string: obj["url"] as? String ?? ""),
                      let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https",
                      let host = u.host, !host.isEmpty, u.user == nil, u.password == nil else {
                    done("不支持的 URL（只许带 host、无账密的 http/https）", nil, sync: true)
                    break
                }
                DispatchQueue.main.async { UIApplication.shared.open(u) }
                done(nil, ["ok": true], sync: true)
            case "httpDownload":
                // $http.download(url, {key, ext, headers}) → {url: file://...}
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
            case "fileCachedURL":
                let hit = HamoFile.cachedURL(moduleId: moduleId, version: moduleVersion,
                                             key: obj["key"] as? String ?? "",
                                             ext: obj["ext"] as? String ?? "mp4")
                done(nil, ["url": hit ?? NSNull()] as [String: Any], sync: true)
            case "fileRead":
                if let data = HamoFile.read(moduleId: moduleId, version: moduleVersion,
                                            key: obj["key"] as? String ?? "",
                                            ext: obj["ext"] as? String ?? "mp4") {
                    done(nil, ["dataBase64": data.base64EncodedString()], sync: true)
                } else {
                    done(nil, ["dataBase64": NSNull()], sync: true)
                }
            case "fileWrite", "fileSave", "fileCreate":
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
        if let cs = charset?.lowercased(), cs.contains("gb") || cs.contains("18030") || cs.contains("2312") {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding("GB18030" as CFString)))
            if let s = String(data: body, encoding: enc) { return s }
        }
        return String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self)
    }

    // MARK: - HTTP
    private static func http(_ o: [String: Any], completion: @escaping (String?, Any?) -> Void) {
        guard let urlStr = o["url"] as? String, var comps = URLComponents(string: urlStr) else {
            completion("URL 无效", nil); return
        }
        if let params = o["params"] as? [String: Any], !params.isEmpty {
            var items = comps.queryItems ?? []
            for (k, v) in params {
                if let arr = v as? [Any] {
                    for e in arr { items.append(URLQueryItem(name: k, value: "\(e)")) }
                } else if v is [String: Any],
                          let d = try? JSONSerialization.data(withJSONObject: v),
                          let s = String(data: d, encoding: .utf8) {
                    items.append(URLQueryItem(name: k, value: s))
                } else if !(v is NSNull) {
                    items.append(URLQueryItem(name: k, value: "\(v)"))
                }
            }
            comps.queryItems = items
        }
        guard let url = comps.url else { completion("URL 无效", nil); return }
        var req = URLRequest(url: url)
        req.httpMethod = (o["method"] as? String ?? "GET").uppercased()
        req.timeoutInterval = min(max(((o["timeout"] as? NSNumber)?.doubleValue ?? 30000) / 1000, 1), 60)
        if let headers = o["headers"] as? [String: Any] {
            for (k, v) in headers { req.setValue("\(v)", forHTTPHeaderField: k) }
        }
        if let data = o["data"] {
            if let s = data as? String {
                if (o["dataEncoding"] as? String) == "base64" {
                    req.httpBody = Data(base64Encoded: s)
                } else {
                    req.httpBody = s.data(using: .utf8)
                }
            } else if (req.value(forHTTPHeaderField: "Content-Type") ?? "").contains("application/x-www-form-urlencoded"),
                      let dict = data as? [String: Any] {
                let body = dict.map { k, v in
                    "\(k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k)=\("\(v)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "\(v)")"
                }.joined(separator: "&")
                req.httpBody = body.data(using: .utf8)
            } else if let d = try? JSONSerialization.data(withJSONObject: data) {
                req.httpBody = d
                if req.value(forHTTPHeaderField: "Content-Type") == nil {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        session.dataTask(with: req) { data, resp, err in
            defer { session.finishTasksAndInvalidate() }
            if let err {
                completion(err.localizedDescription, nil); return
            }
            let http = resp as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            var headers: [String: String] = [:]
            http?.allHeaderFields.forEach { headers["\($0.key)"] = "\($0.value)" }
            let body = data ?? Data()
            if let maxB = (o["maxBytes"] as? NSNumber)?.intValue, body.count > maxB {
                completion("文件超过 \(maxB / 1024 / 1024)MiB 上限", nil); return
            }
            let type = o["responseType"] as? String ?? "auto"
            var result: [String: Any] = ["status": status, "headers": headers,
                                         "url": resp?.url?.absoluteString ?? urlStr]
            switch type {
            case "base64", "binary":
                result["dataBase64"] = body.base64EncodedString()
            case "text":
                result["data"] = Self.decodeText(body, charset: o["charset"] as? String)
            case "json":
                if let j = try? JSONSerialization.jsonObject(with: body) {
                    result["data"] = j
                } else {
                    completion("JSON 解析失败", nil); return
                }
            default:
                if let j = try? JSONSerialization.jsonObject(with: body) {
                    result["data"] = j
                } else {
                    result["data"] = Self.decodeText(body, charset: o["charset"] as? String)
                }
            }
            completion(nil, result)
        }.resume()
    }

    // MARK: - JS shim
    static let shim = #"""
    (function(){
      // JSCore 缺失的 Web 全局 polyfill
      if (typeof globalThis.atob !== 'function') {
        var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
        globalThis.btoa = function(s) {
          var out = '', i = 0;
          s = String(s);
          while (i < s.length) {
            var a = s.charCodeAt(i++), b = i < s.length ? s.charCodeAt(i++) : NaN, c = i < s.length ? s.charCodeAt(i++) : NaN;
            out += B64[a >> 2] + B64[((a & 3) << 4) | (isNaN(b) ? 0 : b >> 4)] +
                   (isNaN(b) ? '=' : B64[((b & 15) << 2) | (isNaN(c) ? 0 : c >> 6)]) +
                   (isNaN(c) ? '=' : B64[c & 63]);
          }
          return out;
        };
        globalThis.atob = function(s) {
          s = String(s).replace(/[^A-Za-z0-9+/=]/g, '');
          var out = '', i = 0;
          while (i < s.length) {
            var a = B64.indexOf(s[i++]), b = B64.indexOf(s[i++]);
            var c = s[i] === '=' ? -1 : B64.indexOf(s[i]); i++;
            var d = s[i] === '=' ? -1 : B64.indexOf(s[i]); i++;
            out += String.fromCharCode((a << 2) | (b >> 4));
            if (c >= 0) out += String.fromCharCode(((b & 15) << 4) | (c >> 2));
            if (d >= 0) out += String.fromCharCode(((c & 3) << 6) | d);
          }
          return out;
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
        globalThis.TextDecoder = function() {};
        globalThis.TextDecoder.prototype.decode = function(bytes) {
          var bin = '';
          var arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
          for (var i = 0; i < arr.length; i++) bin += String.fromCharCode(arr[i]);
          try { return decodeURIComponent(escape(bin)); } catch (e) { return bin; }
        };
      }
      if (typeof globalThis.URL !== 'function') {
        function parseURL(u) {
          var m = /^([a-zA-Z][a-zA-Z0-9+.-]*:)?(\/\/[^/?#]*)?([^?#]*)(\?[^#]*)?(#.*)?$/.exec(String(u));
          return {protocol: m[1] || '', host: (m[2] || '').slice(2), pathname: m[3] || '',
                  search: m[4] || '', hash: m[5] || ''};
        }
        globalThis.URLSearchParams = function(init) {
          this._pairs = [];
          var self = this;
          if (typeof init === 'string') {
            init.replace(/^\?/, '').split('&').forEach(function(p) {
              if (!p) return;
              var i = p.indexOf('=');
              self._pairs.push([decodeURIComponent((i < 0 ? p : p.slice(0, i)).replace(/\+/g, ' ')),
                                decodeURIComponent((i < 0 ? '' : p.slice(i + 1)).replace(/\+/g, ' '))]);
            });
          } else if (init && typeof init === 'object') {
            Object.keys(init).forEach(function(k) { self._pairs.push([k, String(init[k])]); });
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
          this.delete(k); this._pairs.push([k, String(v)]);
        };
        URLSearchParams.prototype.append = function(k, v) { this._pairs.push([k, String(v)]); };
        URLSearchParams.prototype.delete = function(k) {
          this._pairs = this._pairs.filter(function(p) { return p[0] !== k; });
        };
        URLSearchParams.prototype.forEach = function(fn) {
          this._pairs.forEach(function(p) { fn(p[1], p[0]); });
        };
        URLSearchParams.prototype.toString = function() {
          return this._pairs.map(function(p) {
            return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
          }).join('&');
        };
        globalThis.URL = function(url, base) {
          var u = String(url);
          if (base && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(u)) {
            var b = parseURL(base);
            if (u.slice(0, 2) === '//') u = b.protocol + u;
            else if (u[0] === '/') u = b.protocol + '//' + b.host + u;
            else if (u[0] === '?' || u[0] === '#') u = b.protocol + '//' + b.host + b.pathname + u;
            else {
              var dir = b.pathname.replace(/[^/]*$/, '');
              u = b.protocol + '//' + b.host + dir + u;
            }
            // 处理 ../ 与 ./
            var p = parseURL(u);
            var segs = [];
            p.pathname.split('/').forEach(function(seg) {
              if (seg === '..') segs.pop();
              else if (seg !== '.') segs.push(seg);
            });
            u = p.protocol + '//' + p.host + segs.join('/') + p.search + p.hash;
          }
          var parts = parseURL(u);
          if (!parts.protocol) throw new TypeError('Invalid URL: ' + u);
          this.protocol = parts.protocol;
          this.host = parts.host;
          this.hostname = parts.host.split(':')[0];
          this.port = parts.host.indexOf(':') >= 0 ? parts.host.split(':')[1] : '';
          this.pathname = parts.pathname || '/';
          this.hash = parts.hash;
          this.origin = parts.protocol + '//' + parts.host;
          this.searchParams = new URLSearchParams(parts.search);
          var self = this;
          Object.defineProperty(this, 'search', {get: function() {
            var q = self.searchParams.toString();
            return q ? '?' + q : '';
          }});
          Object.defineProperty(this, 'href', {get: function() {
            return self.protocol + '//' + self.host + self.pathname + self.search + self.hash;
          }});
        };
      }
      function call(name, payload){
        return new Promise(function(resolve, reject){
          __native(name, JSON.stringify(payload || {}), function(err, res){
            if (err) reject(new Error(String(err)));
            else resolve(res ? JSON.parse(res) : null);
          });
        });
      }
      function httpReq(o){
        return call('http', o).then(function(r){
          if (r && r.dataBase64 !== undefined) {
            var bin = atob(r.dataBase64);
            var bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            r.data = bytes;
            delete r.dataBase64;
          }
          r.config = o;
          return r;
        });
      }
      globalThis.$http = {
        request: function(o){ return httpReq(o || {}); },
        get: function(url, o){ o = o || {}; o.url = url; o.method = 'GET'; return httpReq(o); },
        head: function(url, o){ o = o || {}; o.url = url; o.method = 'HEAD'; return httpReq(o); },
        delete: function(url, o){ o = o || {}; o.url = url; o.method = 'DELETE'; return httpReq(o); },
        post: function(url, data, o){ o = o || {}; o.url = url; o.method = 'POST'; if (data !== undefined) o.data = data; return httpReq(o); },
        put: function(url, data, o){ o = o || {}; o.url = url; o.method = 'PUT'; if (data !== undefined) o.data = data; return httpReq(o); },
        patch: function(url, data, o){ o = o || {}; o.url = url; o.method = 'PATCH'; if (data !== undefined) o.data = data; return httpReq(o); },
        download: function(url, o){ o = o || {}; o.url = url; return call('httpDownload', o); }
      };
      function toB64(data){
        if (typeof data === 'string') return btoa(unescape(encodeURIComponent(data)));
        var bytes = (data instanceof Uint8Array) ? data : new Uint8Array(data);
        var bin = '';
        for (var i = 0; i < bytes.length; i += 8192) {
          bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
        }
        return btoa(bin);
      }
      globalThis.$file = {
        cachedURL: function(key, ext){ return call('fileCachedURL', {key: String(key), ext: ext || 'mp4'}).then(function(r){ return r ? r.url : null; }); },
        read: function(key, ext){
          return call('fileRead', {key: String(key), ext: ext || 'mp4'}).then(function(r){
            if (!r || r.dataBase64 == null) return null;
            var bin = atob(r.dataBase64), bytes = new Uint8Array(bin.length);
            for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
            return bytes;
          });
        },
        write: function(key, data, ext){ return call('fileWrite', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data)}); },
        save: function(key, data, ext){ return call('fileSave', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data)}); },
        create: function(key, data, ext){ return call('fileCreate', {key: String(key), ext: ext || 'mp4', dataBase64: toB64(data || '')}); },
        remove: function(key, ext){ return call('fileRemove', {key: String(key), ext: ext || 'mp4'}); }
      };
      globalThis.$sleep = function(ms){
        if (typeof ms !== 'number' || !isFinite(ms) || ms < 0 || ms > 60000) {
          return Promise.reject(new RangeError('$sleep ms 须为 0-60000'));
        }
        return call('sleep', {ms: ms}).then(function(){});
      };
      globalThis.$cache = {
        get: function(key, fallback){
          return call('cacheGet', {key: String(key)}).then(function(r){
            return (r && r.value !== null && r.value !== undefined) ? r.value : fallback;
          });
        },
        set: function(key, value, opts){
          return call('cacheSet', {key: String(key), value: value, ttl: (opts && opts.ttl !== undefined) ? opts.ttl : 3600}).then(function(){});
        },
        delete: function(key){ return call('cacheDelete', {key: String(key)}).then(function(){}); },
        clear: function(){ return call('cacheClear', {}).then(function(){}); },
        remember: function(key, a, b){
          var loader = (typeof a === 'function') ? a : b;
          var opts = (typeof a === 'function') ? {} : (a || {});
          var self = this;
          var load = function(){
            return Promise.resolve().then(loader).then(function(v){
              return self.set(key, v, opts).then(function(){ return v; });
            });
          };
          if (opts.forceRefresh) return load();
          return self.get(key).then(function(v){ return v !== undefined ? v : load(); });
        }
      };
      globalThis.$storage = {
        get: function(key, fallback){
          return call('storageGet', {key: String(key)}).then(function(r){
            return (r && r.value !== null && r.value !== undefined) ? r.value : fallback;
          });
        },
        set: function(key, value){ return call('storageSet', {key: String(key), value: value}).then(function(){}); },
        delete: function(key){ return call('storageDelete', {key: String(key)}).then(function(){}); },
        clear: function(){ return call('storageClear', {}).then(function(){}); }
      };
      function logFn(level){
        return function(){
          var parts = [];
          for (var i = 0; i < arguments.length; i++) {
            var a = arguments[i];
            try { parts.push(typeof a === 'string' ? a : JSON.stringify(a)); } catch (e) { parts.push(String(a)); }
          }
          call('log', {msg: level + ' ' + parts.join(' ')}).catch(function(){});
        };
      }
      globalThis.$log = {log: logFn('log'), debug: logFn('debug'), info: logFn('info'), warn: logFn('warn'), error: logFn('error')};
      globalThis.console = globalThis.$log;
      globalThis.$toast = {
        show: function(msg){ return call('toast', {msg: String(msg || '')}); },
        success: function(msg){ return call('toast', {msg: String(msg || '')}); },
        error: function(msg){ return call('toast', {msg: String(msg || '')}); }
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
        function bytesArg(v){
          if (v && typeof v === 'object' && v.value !== undefined) return v;
          if (typeof v === 'string') return {value: v, encoding: 'utf8'};
          if (v instanceof Uint8Array) {
            var bin = '';
            for (var i = 0; i < v.length; i++) bin += String.fromCharCode(v[i]);
            return {value: btoa(bin), encoding: 'base64'};
          }
          return {value: String(v), encoding: 'utf8'};
        }
        var c = {};
        ['md5','sha1','sha256','sha512'].forEach(function(alg){
          c[alg] = function(data, opts){ return sync('digest', {alg: alg, data: bytesArg(data), opts: opts || {}}); };
        });
        c.encode = function(data, opts){ return sync('encode', {data: bytesArg(data), opts: opts || {}}); };
        c.randomBytes = function(count, opts){ return sync('random', {count: count, opts: opts || {}}); };
        c.hmac = function(alg, data, key, opts){ return sync('hmac', {alg: alg, data: bytesArg(data), key: bytesArg(key), opts: opts || {}}); };
        c.aes = {
          encrypt: function(data, opts){ return sync('aesEncrypt', {data: bytesArg(data), opts: opts || {}}); },
          decrypt: function(data, opts){ return sync('aesDecrypt', {data: bytesArg(data), opts: opts || {}}); }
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
          var a = Object.keys(node.attrs).map(function(k){ return ' ' + k + '="' + node.attrs[k] + '"'; }).join('');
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
          var nthM = rest.match(/:nth-child\((\d+)\)/);
          if (nthM) {
            if (!node.parent) return false;
            var sibs = node.parent.children.filter(function(c){ return c.tag !== '#text'; });
            if (sibs.indexOf(node) !== parseInt(nthM[1], 10) - 1) return false;
            rest = rest.replace(nthM[0], '');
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
          var groups = selector.split(',').map(function(s){ return s.trim(); }).filter(Boolean);
          var result = [];
          groups.forEach(function(group){
            var parts = group.split(/\s*>\s*|\s+/).filter(Boolean);
            var childFlags = [];
            var tokens = group.match(/[^>\s]+|>/g) || [];
            parts = []; var pendingChild = false;
            tokens.forEach(function(tok){
              if (tok === '>') { pendingChild = true; }
              else { parts.push(tok); childFlags.push(pendingChild); pendingChild = false; }
            });
            var current = roots;
            parts.forEach(function(part, idx){
              var next = [];
              current.forEach(function(base){
                var pool = (idx > 0 && childFlags[idx])
                  ? base.children.filter(function(c){ return c.tag !== '#text'; })
                  : descendants(base, []);
                pool.forEach(function(n){ if (matchSimple(n, part) && next.indexOf(n) < 0) next.push(n); });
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
          sel.attr = function(name){ return nodes.length ? nodes[0].attrs[name.toLowerCase()] : undefined; };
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
      globalThis.$app = {
        openURL: function(url){ return call('openURL', {url: String(url || '')}); },
        toast: function(msg){ return call('toast', {msg: String(msg || '')}); },
        alert: function(msg){ return call('toast', {msg: String(msg || '')}); },
        confirm: function(){ return Promise.resolve(false); },
        prompt: function(){ return Promise.resolve(null); }
      };
    })();
    """#
}

// MARK: - KV 存储
final class KVStore {
    static let shared = KVStore()
    private let defaults = UserDefaults.standard
    private func key(_ module: String, _ kind: String, _ k: String) -> String { "kv.\(module).\(kind).\(k)" }

    func cacheGet(_ module: String, _ k: String) -> Any? {
        guard let raw = defaults.dictionary(forKey: key(module, "cache", k)) else { return nil }
        guard let exp = raw["exp"] as? Double, exp > Date().timeIntervalSince1970 else {
            cacheDelete(module, k)
            return nil
        }
        guard let json = raw["json"] as? String,
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        return obj
    }
    /// 返回 false = 值不可 JSON 序列化、未写入（调用方须回错误，不静默丢写）；nil/NSNull/ttl<=0 为删除语义，算成功
    @discardableResult
    func cacheSet(_ module: String, _ k: String, _ value: Any?, ttl: Double) -> Bool {
        if ttl <= 0 || value == nil || value is NSNull { cacheDelete(module, k); return true }
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return false }
        defaults.set(["exp": Date().timeIntervalSince1970 + ttl, "json": json],
                     forKey: key(module, "cache", k))
        return true
    }
    func cacheDelete(_ module: String, _ k: String) { defaults.removeObject(forKey: key(module, "cache", k)) }
    func cacheClear(_ module: String) { clearPrefix("kv.\(module).cache.") }
    func storageGet(_ module: String, _ k: String) -> Any? {
        guard let json = defaults.string(forKey: key(module, "storage", k)),
              let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        else { return nil }
        return obj
    }
    /// 返回 false = 值不可 JSON 序列化、未写入；nil/NSNull 为删除语义，算成功
    @discardableResult
    func storageSet(_ module: String, _ k: String, _ value: Any?) -> Bool {
        if value == nil || value is NSNull { storageDelete(module, k); return true }
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return false }
        defaults.set(json, forKey: key(module, "storage", k))
        return true
    }
    func storageDelete(_ module: String, _ k: String) { defaults.removeObject(forKey: key(module, "storage", k)) }
    func storageClear(_ module: String) { clearPrefix("kv.\(module).storage.") }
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
                return ["value": encode(out, opts["output"] as? String ?? "hex")]
            case "encode":
                let data = try bytes(o["data"])
                return ["value": encode(data, opts["output"] as? String ?? "hex")]
            case "random":
                let count = min(max((o["count"] as? NSNumber)?.intValue ?? 16, 1), 65536)
                var buf = [UInt8](repeating: 0, count: count)
                guard SecRandomCopyBytes(kSecRandomDefault, count, &buf) == errSecSuccess else {
                    throw JSError.message("随机数生成失败")
                }
                return ["value": encode(Data(buf), opts["output"] as? String ?? "hex")]
            case "hmac":
                let alg = o["alg"] as? String ?? "sha256"
                let data = try bytes(o["data"])
                let key = try bytes(o["key"])
                return ["value": encode(try hmac(alg, key: key, data: data), opts["output"] as? String ?? "hex")]
            case "aesEncrypt", "aesDecrypt":
                let data = try bytes(o["data"])
                let out = try aes(data, opts: opts, encrypt: op == "aesEncrypt")
                return ["value": encode(out, opts["output"] as? String ?? "base64")]
            default:
                return ["__error": "不支持的 crypto 操作: \(op)"]
            }
        } catch {
            return ["__error": error.localizedDescription]
        }
    }

    static func bytes(_ v: Any?) throws -> Data {
        guard let d = v as? [String: Any], let value = d["value"] as? String else {
            throw JSError.message("字节参数无效")
        }
        switch d["encoding"] as? String ?? "utf8" {
        case "hex":
            var data = Data()
            var idx = value.startIndex
            while idx < value.endIndex {
                let next = value.index(idx, offsetBy: 2, limitedBy: value.endIndex) ?? value.endIndex
                guard let b = UInt8(value[idx..<next], radix: 16) else { throw JSError.message("hex 无效") }
                data.append(b)
                idx = next
            }
            return data
        case "base64":
            guard let data = Data(base64Encoded: value) else { throw JSError.message("base64 无效") }
            return data
        default:
            return Data(value.utf8)
        }
    }

    static func encode(_ data: Data, _ output: String) -> String {
        switch output {
        case "base64": return data.base64EncodedString()
        case "utf8": return String(data: data, encoding: .utf8) ?? ""
        default: return data.map { String(format: "%02x", $0) }.joined()
        }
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
        var iv = (try? bytes(opts["iv"])) ?? Data()
        if iv.count < 16 { iv += Data(count: 16 - iv.count) }
        iv = iv.prefix(16)
        let mode = (opts["mode"] as? String ?? "CBC").uppercased()
        guard ["CBC", "ECB", "CTR"].contains(mode) else {
            throw JSError.message("不支持的 AES mode: \(mode)（只许 CBC/ECB/CTR）")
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
