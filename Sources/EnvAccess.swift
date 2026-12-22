import Foundation

// MARK: - 变量注入收紧（0.3.113，2/3/4号复核打回项1）
// 旧补扫认子串：注释/提示字符串/同名后缀（cookies.ucenter、.netease_cookie_extra）
// 都能触发凭据注入。现行口径：先把代码骨架化（注释抹掉、字符串字面量换占位符），
// 再只认锚定的真实 env 访问表达式。声明（hawk env 数组）仍算请求（协议契约、
// 清单可审计），但注入还要过逐模块授权（envGrants/envDenied，见 ModuleStore）。
// probe（__meta）期恒不注入，保持旧口径。

enum EnvAccess {
    enum Kind { case js, python }

    /// 一次引用请求：canonical 是授权单位（账号别名/_cookie 后缀归一），
    /// slots 是模块实际读的槽形态（cookies.x / custom.x / environ:<键名>），
    /// 只填它读的那一槽，不再双命名空间同发。
    struct Request: Equatable {
        var canonical: String
        var slots: Set<String> = []
        var provenance: Set<String> = []
    }

    // 账号目录单一正本（旧版 JS/py/drpy/环境页四份手写表互相不一致）
    static let accountIds = ["uc", "xunlei", "quark", "baidu", "aliyun",
                             "pan115", "pan123", "tianyi", "woniu", "pikpak",
                             "googledrive", "qishui", "netease", "youku",
                             "tencent", "iqiyi", "bilibili"]
    static let accountAliases: [String: String] = [
        "ali": "aliyun", "115": "pan115", "123": "pan123", "189": "tianyi",
    ]
    /// 已知非账号键（动态读+字面量清单时才认，裸字面量不触发）
    static let knownPlainKeys = ["javdb_user", "javdb_pass", "cf_clearance"]

    /// 键名归一到授权单位：netease_cookie/ali_cookie/115_cookie → netease/aliyun/pan115；
    /// 非账号键原样（javdb_user 不许被 dropLast 砍成 jav）。
    static func canonical(_ key: String) -> String {
        if accountIds.contains(key) { return key }
        if let id = accountAliases[key] { return id }
        if key.hasSuffix("_cookie") {
            let base = String(key.dropLast(7))
            if accountIds.contains(base) { return base }
            if let id = accountAliases[base] { return id }
        }
        return key
    }
    static func isAccountKey(_ key: String) -> Bool {
        accountIds.contains(canonical(key))
    }

    /// probe 期 config/ext 顶层不可读凭据类内容：键名像凭据的一律剥掉，
    /// 普通配置（画质/线路等）保留，meta 探测不因此变形。
    static func isCredentialLikeKey(_ key: String) -> Bool {
        if isAccountKey(key) || knownPlainKeys.contains(key) { return true }
        let k = key.lowercased()
        return ["cookie", "token", "passwd", "password", "secret",
                "api_key", "apikey", "auth", "credential", "_pass",
                "session", "pwd", "bearer", "private_key", "access_key",
                "accesskey"].contains { k.contains($0) }
    }
    /// 递归剥全：嵌套 dict/array 里的凭据类键同样剥（旧版只剥顶层，
    /// config={account:{cookie:…}} probe 期顶层代码照样能读走）。
    static func strippingCredentials(_ obj: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in obj where !isCredentialLikeKey(k) {
            out[k] = strippingValue(v)
        }
        return out
    }
    private static func strippingValue(_ v: Any) -> Any {
        if let d = v as? [String: Any] { return strippingCredentials(d) }
        if let a = v as? [Any] { return a.map(strippingValue) }
        // 无辜键名下藏凭据串（line="https://…?token=…"）同样剥值
        if let str = v as? String {
            let low = str.lowercased()
            let marks = ["token=", "cookie=", "password=", "passwd=",
                         "secret=", "api_key=", "apikey=", "auth=",
                         "bearer ", "session="]
            if marks.contains(where: { low.contains($0) }) { return "" }
        }
        return v
    }

    /// 授权绑来源指纹：有订阅直链认订阅直链（条目镜像换 host 不误伤），
    /// 无订阅认模块直链，都缺=本地手动件。换订阅来源/换直链重导指纹
    /// 即变，旧 grants 不许跟着同 id 新来源走；detach/attach 只动
    /// 文件夹归属、不动直链，指纹不变。
    static func originFingerprint(subscriptionURL: String?,
                                  sourceURL: String?) -> String {
        let sub = (subscriptionURL ?? "").trimmingCharacters(in: .whitespaces)
        if !sub.isEmpty { return "sub:" + sub }
        let src = (sourceURL ?? "").trimmingCharacters(in: .whitespaces)
        if !src.isEmpty { return "src:" + src }
        return "local"
    }
    static func originFingerprint(module: JSModule) -> String {
        originFingerprint(subscriptionURL: module.subscriptionURL,
                          sourceURL: module.sourceURL)
    }
    /// 存量迁移账期限（天）：到期未在环境页亲自确认即停注入、回待授权。
    static let legacyGrantDays = 30

    /// 唯一读法（单槽）：账号以账号中心 cookie.<id> 为正本，旧 env.custom
    /// 镜像只作回落；非账号只读 env.custom.<key>。环境页账号键只读展示，
    /// 不再生成可填副本行，双槽分叉从源头断掉。
    static func value(forCanonical c: String) -> String? {
        if accountIds.contains(c) {
            if let v = SecureStore.get("cookie.\(c)"), !v.isEmpty { return v }
            for k in [c + "_cookie", c] {
                if let v = SecureStore.get("env.custom.\(k)"), !v.isEmpty { return v }
            }
            for (alias, id) in accountAliases where id == c {
                for k in [alias + "_cookie", alias] {
                    if let v = SecureStore.get("env.custom.\(k)"), !v.isEmpty { return v }
                }
            }
            return nil
        }
        let v = SecureStore.get("env.custom.\(c)")
        return (v?.isEmpty == false) ? v : nil
    }

    // MARK: 扫描（按代码哈希缓存，入口调用不反复全码扫描）
    private static let cacheLock = NSLock()
    private static var cache: [String: [Request]] = [:]

    // 请求扫描缓存（0.3.120 卡死修）：scan 对模块全代码跑多条正则，
    // 变量页 body 每求值一遍就对全部模块重扫（pending/plain/account
    // 各算一遍 moduleRequests），147+111 源打开即卡死。按
    // id+version+code 长度+envPaths 缓存，代码变了长度/版本必变其一
    // （同长同版换代码的极端情形下次更新版本必升，兜底可接受）。
    private static let reqLock = NSLock()
    private static var reqCache: [String: [Request]] = [:]
    static func requests(module: JSModule) -> [Request] {
        let cacheKey = module.id + "|" + module.version + "|"
            + String(module.code.count) + "|"
            + (module.envPaths ?? []).joined(separator: ",")
        reqLock.lock()
        if let hit = reqCache[cacheKey] { reqLock.unlock(); return hit }
        reqLock.unlock()
        let kind: Kind = module.kind == "python" ? .python : .js
        var reqs = scan(code: module.code, kind: kind)
        // 声明算请求（provenance=declared）：模块可能经解构/动态形态读，
        // 扫描认不全时声明兜底；授权门与清单照样管它。
        for p in module.envPaths ?? [] {
            let parts = p.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, ["cookies", "custom"].contains(parts[0]) else { continue }
            merge(&reqs, key: parts[1], slot: p, provenance: "declared")
        }
        let sorted = reqs.sorted { $0.canonical < $1.canonical }
        reqLock.lock(); reqCache[cacheKey] = sorted; reqLock.unlock()
        return sorted
    }

    /// 禁用口径：模块关、订阅关、订阅记录不存在（孤儿）一律不注入
    /// 凭据，哪怕模块被封面代理/配置动作/已打开详情调用；授权账本身
    /// 不清，重新启用即恢复。订阅开关不在模块上，读落盘记录（mtime
    /// 缓存，开关落盘即失效）。记录读不出时 fail-closed。
    private static let subLock = NSLock()
    private static var subCacheStamp = ""
    private static var subEnabledIds: Set<String> = []
    static func injectionEnabled(module: JSModule) -> Bool {
        guard module.isEnabled else { return false }
        guard let sid = module.subscriptionId, !sid.isEmpty else {
            return true
        }
        let url = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("subscriptions.json")
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: url.path)
        let stamp = "\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1)|\((attrs?[.size] as? NSNumber)?.intValue ?? -1)"
        subLock.lock()
        if stamp != subCacheStamp {
            subCacheStamp = stamp
            if let data = try? Data(contentsOf: url),
               let records = try? JSONDecoder().decode(
                   [SubscriptionRecord].self, from: data) {
                subEnabledIds = Set(records.filter { $0.enabled }
                    .map { $0.id })
            } else {
                subEnabledIds = []
            }
        }
        let ok = subEnabledIds.contains(sid)
        subLock.unlock()
        return ok
    }

    /// 授权判定：grants=nil（未迁移/备份恢复绕过 load）fail-closed 不注入，
    /// 存量由 ModuleStore.load 迁移建账+30 天期限；期限到只剩逐键确认键，
    /// 来源指纹对不上停注入回待授权；denied 永不注入。forInjection 时
    /// 再过禁用闸；环境页看授权账本身（禁用期间可预确认、不注入）。
    static func allowedRequests(module: JSModule,
                                forInjection: Bool = true) -> [Request] {
        guard let grants = module.envGrants else { return [] }
        if forInjection, !injectionEnabled(module: module) { return [] }
        if let origin = module.envGrantOrigin,
           origin != originFingerprint(module: module) {
            return []
        }
        var granted = Set(grants)
        if let expire = module.envGrantsExpireAt, expire <= Date() {
            granted.formIntersection(
                Set(module.envGrantsConfirmed ?? []))
        }
        let denied = Set(module.envDenied ?? [])
        return requests(module: module).filter {
            granted.contains($0.canonical) && !denied.contains($0.canonical)
        }
    }
    /// 环境页/待授权判定：授权账口径（期限/来源/撤销全算，禁用不算
    /// 未授权——禁用只停注入，账面确认状态照常显示可点选）。
    static func isGranted(module: JSModule, canonical: String) -> Bool {
        allowedRequests(module: module, forInjection: false)
            .contains { $0.canonical == canonical }
    }

    static func scan(code: String, kind: Kind) -> [Request] {
        // 缓存键=全文+动态读依赖的自定义键清单：旧版只用 FNV 哈希+长度，
        // 撞哈希的异码会串请求；env.customKeys 后加的键也因缓存脱钩
        // 永远进不了动态读清单。全文作键靠 String 相等判同，零串账。
        let customKeys = (UserDefaults.standard
            .stringArray(forKey: "env.customKeys") ?? []).sorted()
        let cacheKey = "\(kind)\u{1}\(customKeys.joined(separator: ","))\u{1}\(code)"
        cacheLock.lock()
        if let hit = cache[cacheKey] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let result = scanUncached(code: code, kind: kind)
        cacheLock.lock()
        if cache.count > 32 { cache.removeAll() }
        cache[cacheKey] = result
        cacheLock.unlock()
        return result
    }

    private static func merge(_ reqs: inout [Request], key: String,
                              slot: String, provenance: String) {
        guard isValidKey(key) else { return }
        let c = canonical(key)
        if let i = reqs.firstIndex(where: { $0.canonical == c }) {
            reqs[i].slots.insert(slot)
            reqs[i].provenance.insert(provenance)
        } else {
            reqs.append(Request(canonical: c, slots: [slot],
                                provenance: [provenance]))
        }
    }

    static func isValidKey(_ key: String) -> Bool {
        // 特殊字符键照认：meta env 声明允许 $/-，括号读法还能读带点的键
        // （custom["my-key"]/custom["a.b"]）；旧版只认字母数字下划线，
        // 这类声明/引用被静默丢弃、环境页连行都不生成。
        guard !key.isEmpty, key.count <= 128 else { return false }
        if ["__proto__", "prototype", "constructor"].contains(key) { return false }
        if key.hasPrefix(".") || key.hasSuffix(".") || key.contains("..") {
            return false
        }
        return key.allSatisfy {
            $0.isLetter || $0.isNumber || "_-$.".contains($0)
        }
    }

    // MARK: 骨架化：注释抹成空格，字符串字面量换 §序号§ 占位符并记录原文。
    // 注释里的 ENV.get("x") 被抹、字符串里的 $env.custom.x 只剩占位符，
    // 而 ENV.get(§3§) 可回查字面量——误触发与引号参数的矛盾一次解开。
    struct Skeleton { var text: String; var literals: [String] }

    static func skeletonize(_ code: String, kind: Kind) -> Skeleton {
        let scanner = Skeletonizer(code: code, kind: kind)
        return scanner.run()
    }

    /// 骨架扫描器（0.3.115 补全）：转义解码（\x/\u/\U，ENV.get("netease\u005fcookie")
    /// 不再漏）、JS 正则字面量整段占位（/…$env.custom.x…/ 不误触发）、
    /// 模板/f-string 插值递归进骨架（插值里的字符串/注释不再裸奔）、
    /// Python 前缀串 r/b/f/u（raw 不解转义、f 串表达式是真代码）。
    private final class Skeletonizer {
        let chars: [Character]
        let kind: Kind
        var out: [Character] = []
        var literals: [String] = []
        var i = 0
        init(code: String, kind: Kind) {
            chars = Array(code)
            self.kind = kind
        }
        func run() -> Skeleton {
            scanCode(stopBrace: false)
            return Skeleton(text: String(out), literals: literals)
        }
        func placeholder(_ lit: String) {
            out.append(contentsOf: "§\(literals.count)§")
            literals.append(lit)
        }
        func peek(_ offset: Int) -> Character? {
            let j = i + offset
            return (j >= 0 && j < chars.count) ? chars[j] : nil
        }
        /// 转义解码：i 指向反斜杠，返回解码串并推进 i。
        func decodeEscape() -> String {
            // chars[i] == "\\"
            guard let e = peek(1) else { i += 1; return "\\" }
            switch e {
            case "n": i += 2; return "\n"
            case "r": i += 2; return "\r"
            case "t": i += 2; return "\t"
            case "b": i += 2; return "\u{08}"
            case "f": i += 2; return "\u{0C}"
            case "v": i += 2; return "\u{0B}"
            case "0": i += 2; return "\0"
            case "\n": i += 2; return ""  // 行续接
            case "x":
                var hex = ""
                var j = i + 2
                while j < chars.count, hex.count < 2, chars[j].isHexDigit {
                    hex.append(chars[j]); j += 1
                }
                if hex.count == 2, let v = UInt32(hex, radix: 16),
                   let scalar = Unicode.Scalar(v) {
                    i = j; return String(scalar)
                }
                i += 2; return "x"
            case "u", "U":
                if peek(2) == "{" {  // JS \u{1F600}
                    var hex = ""
                    var j = i + 3
                    while j < chars.count, chars[j] != "}", hex.count < 6 {
                        hex.append(chars[j]); j += 1
                    }
                    if j < chars.count, chars[j] == "}",
                       let v = UInt32(hex, radix: 16),
                       let scalar = Unicode.Scalar(v) {
                        i = j + 1; return String(scalar)
                    }
                }
                let want = e == "u" ? 4 : 8
                var hex = ""
                var j = i + 2
                while j < chars.count, hex.count < want, chars[j].isHexDigit {
                    hex.append(chars[j]); j += 1
                }
                if hex.count == want, let v = UInt32(hex, radix: 16),
                   let scalar = Unicode.Scalar(v) {
                    i = j; return String(scalar)
                }
                i += 2; return String(e)
            default:
                i += 2; return String(e)
            }
        }
        /// 扫字符串：i 指向开引号。raw 不解转义；interp 认插值表达式。
        func scanString(quote: Character, raw: Bool, interp: Bool,
                        triple: Bool) {
            var lit = ""
            i += triple ? 3 : 1
            while i < chars.count {
                let ch = chars[i]
                // raw 串里反斜杠仍转义引号定界（r'...[\"\']...'，
                // 109 个 py 源括号不配平误判根因）：不吃掉 \' 就会
                // 提前闭串、正则里的括号裸奔进骨架。lit 保留两字
                // 符与 Python raw 串实际值一致。
                if ch == "\\", peek(1) == quote {
                    lit.append(ch); lit.append(quote); i += 2
                    continue
                }
                if ch == "\\", !raw {
                    lit += decodeEscape()
                    continue
                }
                if interp, kind == .js, quote == "`", ch == "$",
                   peek(1) == "{" {
                    placeholder(lit); lit = ""
                    out.append(contentsOf: "+(")
                    i += 2
                    scanCode(stopBrace: true)
                    if peek(0) == "}" { i += 1 }
                    out.append(contentsOf: ")+")
                    continue
                }
                if interp, kind == .python, ch == "{" {
                    if peek(1) == "{" { lit.append("{"); i += 2; continue }
                    placeholder(lit); lit = ""
                    out.append(contentsOf: "+(")
                    i += 1
                    scanCode(stopBrace: true)
                    // f 串格式说明 :...} 与转换 !r}：骨架里留着不碍扫描，
                    // 但要吃到配平 } 为止
                    if peek(0) == ":" || peek(0) == "!" {
                        while i < chars.count, chars[i] != "}" { i += 1 }
                    }
                    if peek(0) == "}" { i += 1 }
                    out.append(contentsOf: ")+")
                    continue
                }
                if interp, kind == .python, ch == "}", peek(1) == "}" {
                    lit.append("}"); i += 2; continue
                }
                if triple {
                    if ch == quote, peek(1) == quote, peek(2) == quote {
                        i += 3
                        placeholder(lit)
                        return
                    }
                } else if ch == quote {
                    i += 1
                    placeholder(lit)
                    return
                }
                if ch == "\n", !triple, quote != "`" { break }
                lit.append(ch); i += 1
            }
            placeholder(lit)
        }
        /// JS 正则字面量判定：前一显著记号不许是值（标识符/数字/)]/}）。
        func regexAllowedHere() -> Bool {
            var j = out.count - 1
            while j >= 0, out[j] == " " || out[j] == "\n" || out[j] == "\t" {
                j -= 1
            }
            guard j >= 0 else { return true }
            let c = out[j]
            if "(,=:[!&|?{};+-*%<>^~".contains(c) { return true }
            if c.isLetter || c.isNumber || c == "_" || c == "$" {
                var word = ""
                var k = j
                while k >= 0, out[k].isLetter {
                    word = String(out[k]) + word; k -= 1
                }
                return ["return", "typeof", "case", "in", "of", "new",
                        "delete", "void", "yield", "await", "do", "else",
                        "instanceof"].contains(word)
            }
            return false
        }
        /// 试扫正则字面量：成功整段占位返回 true；同行无闭合回退除法。
        func tryScanRegex() -> Bool {
            var j = i + 1
            var inClass = false
            while j < chars.count {
                let ch = chars[j]
                if ch == "\n" { return false }
                if ch == "\\" { j += 2; continue }
                if ch == "[" { inClass = true }
                if ch == "]" { inClass = false }
                if ch == "/", !inClass {
                    j += 1
                    while j < chars.count, chars[j].isLetter { j += 1 }
                    i = j
                    placeholder("\u{0}regex")
                    return true
                }
                j += 1
            }
            return false
        }
        func scanCode(stopBrace: Bool) {
            var depth = 0
            while i < chars.count {
                let c = chars[i]
                let next = peek(1)
                if stopBrace {
                    if c == "{" { depth += 1 }
                    if c == "}" {
                        if depth == 0 { return }
                        depth -= 1
                    }
                }
                // 注释
                if kind == .js, c == "/", next == "/" {
                    while i < chars.count, chars[i] != "\n" {
                        out.append(" "); i += 1
                    }
                    continue
                }
                if kind == .js, c == "/", next == "*" {
                    out.append(contentsOf: "  "); i += 2
                    while i < chars.count,
                          !(chars[i] == "*" && peek(1) == "/") {
                        out.append(chars[i] == "\n" ? "\n" : " "); i += 1
                    }
                    if i < chars.count { out.append(contentsOf: "  "); i += 2 }
                    continue
                }
                if kind == .python, c == "#" {
                    while i < chars.count, chars[i] != "\n" {
                        out.append(" "); i += 1
                    }
                    continue
                }
                // JS 正则字面量（注释已先行排除）
                if kind == .js, c == "/", regexAllowedHere(), tryScanRegex() {
                    continue
                }
                // Python 前缀串 r/b/f/u 组合
                if kind == .python, "rRbBfFuU".contains(c),
                   i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber
                                || chars[i - 1] == "_") {
                    var j = i
                    var prefix = ""
                    while j < chars.count, prefix.count < 2,
                          "rRbBfFuU".contains(chars[j]) {
                        prefix.append(chars[j]); j += 1
                    }
                    if j < chars.count, chars[j] == "\"" || chars[j] == "'" {
                        let lower = prefix.lowercased()
                        let triple = j + 2 < chars.count
                            && chars[j + 1] == chars[j] && chars[j + 2] == chars[j]
                        i = j
                        scanString(quote: chars[j],
                                   raw: lower.contains("r"),
                                   interp: lower.contains("f"),
                                   triple: triple)
                        continue
                    }
                }
                // 普通字符串 / 模板 / 三引号
                if c == "\"" || c == "'" || (kind == .js && c == "`") {
                    let triple = kind == .python && next == c
                        && peek(2) == c
                    scanString(quote: c, raw: false,
                               interp: kind == .js && c == "`",
                               triple: triple)
                    continue
                }
                out.append(c)
                i += 1
            }
        }
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern)
    }

    private static func scanUncached(code: String, kind: Kind) -> [Request] {
        let skel = skeletonize(code, kind: kind)
        let text = skel.text
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var reqs: [Request] = []
        var dynamic = false

        func literal(_ range: NSRange) -> String? {
            guard range.location != NSNotFound,
                  let idx = Int(ns.substring(with: range)),
                  skel.literals.indices.contains(idx) else { return nil }
            return skel.literals[idx]
        }
        // 写赋值不算读：custom.x = ...（==/===/=> 不算写）
        func isWrite(_ match: NSTextCheckingResult) -> Bool {
            var j = match.range.location + match.range.length
            while j < ns.length, ns.character(at: j) == 32 { j += 1 }
            guard j < ns.length, ns.character(at: j) == 61 else { return false }  // =
            if j + 1 < ns.length {
                let after = ns.character(at: j + 1)
                if after == 61 || after == 62 { return false }  // == 或 =>
            }
            return true
        }
        // 拼接键：§a§ + §b§ 全字面量才拼；§a§ + 变量 = 动态读，
        // 不许把半截字面量当键误报。返回 (键, 是否动态)。
        func concatKey(first: String, after range: NSRange)
            -> (key: String?, dynamic: Bool) {
            var key = first
            var j = range.location + range.length
            while true {
                var k = j
                while k < ns.length,
                      [32, 9, 10, 13].contains(ns.character(at: k)) { k += 1 }
                guard k < ns.length, ns.character(at: k) == 43 else {
                    return (key, false)  // 无 +，普通字面量
                }
                k += 1
                while k < ns.length,
                      [32, 9, 10, 13].contains(ns.character(at: k)) { k += 1 }
                // + §n§ 继续拼；+ 其它（变量/括号/模板插值）判动态
                guard k < ns.length, ns.character(at: k) == 167 else {
                    return (nil, true)
                }
                var digits = ""
                var d = k + 1
                while d < ns.length, ns.character(at: d) >= 48,
                      ns.character(at: d) <= 57 {
                    digits.append(Character(Unicode.Scalar(
                        UInt8(ns.character(at: d)))))
                    d += 1
                }
                guard d < ns.length, ns.character(at: d) == 167,
                      let idx = Int(digits),
                      skel.literals.indices.contains(idx) else {
                    return (nil, true)
                }
                key += skel.literals[idx]
                j = d + 1
            }
        }
        func matches(_ pattern: String) -> [NSTextCheckingResult] {
            regex(pattern)?.matches(in: text, range: full) ?? []
        }

        if kind == .js {
            // 影子本地变量：本地声明/形参叫 cookies/custom/ENV/cfg/$env 的，
            // 裸形态不算宿主 env（const cookies={netease:1} 误触发凭据注入）；
            // 声明 RHS 是 $env… 的是别名，不算影子（别名链下面处理）。
            var shadowed: Set<String> = []
            for m in matches(#"(?:const|let|var|function)\s+([A-Za-z_$][\w$]*)"#) {
                let name = ns.substring(with: m.range(at: 1))
                guard ["cookies", "custom", "ENV", "cfg", "$env"]
                    .contains(name) else { continue }
                let tail = ns.substring(from: m.range.location
                                        + m.range.length)
                if tail.range(of: #"^\s*=\s*(?:(?:globalThis|window)\s*(?:\?\.|\.)\s*)?\$env\b"#,
                              options: .regularExpression) != nil {
                    continue
                }
                shadowed.insert(name)
            }
            for m in matches(#"function\s*[A-Za-z_$]?[\w$]*\s*\(([^)]*)\)|\(([^)]*)\)\s*=>"#) {
                for gi in 1...2 where m.range(at: gi).location != NSNotFound {
                    for param in ns.substring(with: m.range(at: gi))
                        .split(separator: ",") {
                        let name = param.split(whereSeparator: {
                            "=:. ".contains($0)
                        }).first.map(String.init) ?? ""
                        if ["cookies", "custom", "ENV", "cfg", "$env"]
                            .contains(name),
                           param.range(of: #"=\s*(?:(?:globalThis|window)\s*(?:\?\.|\.)\s*)?\$env\b"#,
                                       options: .regularExpression) == nil {
                            shadowed.insert(name)
                        }
                    }
                }
            }
            // $env.cookies.x / $env.custom.x（含 ?.）与裸 cookies.x / custom.x
            // 裸形态须左锚：前面不许是词字符/./$（obj.custom.x、mycustom.x 不算）
            let memberPatterns = [
                (#"(?<![\w$])\$env\s*(?:\?\.|\.)\s*(cookies|custom)\s*(?:\?\.|\.)\s*([A-Za-z_$][\w$]*)"#, "$env"),
                (#"(?<![\w$.])(cookies|custom)\s*(?:\?\.|\.)\s*([A-Za-z_$][\w$]*)"#, "bare"),
            ]
            for (pattern, prov) in memberPatterns {
                guard let re = regex(pattern) else { continue }
                for m in re.matches(in: text, range: full) where !isWrite(m) {
                    let slotKind = ns.substring(with: m.range(at: 1))
                    if prov == "$env", shadowed.contains("$env") { continue }
                    if prov == "bare", shadowed.contains(slotKind) { continue }
                    let key = ns.substring(with: m.range(at: 2))
                    merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                          provenance: prov)
                }
            }
            // $env["custom"].x / $env['cookies']['x'] 括号槽形态
            if !shadowed.contains("$env") {
                for m in matches(#"(?<![\w$])\$env\s*(?:\?\.)?\[\s*§(\d+)§\s*\]\s*(?:\?\.|\.)\s*([A-Za-z_$][\w$]*)"#)
                where !isWrite(m) {
                    guard let slotKind = literal(m.range(at: 1)),
                          ["cookies", "custom"].contains(slotKind)
                    else { continue }
                    let key = ns.substring(with: m.range(at: 2))
                    merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                          provenance: "$env")
                }
                for m in matches(#"(?<![\w$])\$env\s*(?:\?\.)?\[\s*§(\d+)§\s*\]\s*(?:\?\.)?\[\s*§(\d+)§"#)
                where !isWrite(m) {
                    guard let slotKind = literal(m.range(at: 1)),
                          ["cookies", "custom"].contains(slotKind),
                          let first = literal(m.range(at: 2)) else { continue }
                    let joined = concatKey(first: first, after: m.range)
                    if joined.dynamic { dynamic = true }
                    if let key = joined.key {
                        merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                              provenance: "$env")
                    }
                }
            }
            // $env.cookies["x"] / cookies['x'] 括号字面量形态
            let bracketPatterns = [
                (#"(?<![\w$])\$env\s*(?:\?\.|\.)\s*(cookies|custom)\s*(?:\?\.)?\[\s*§(\d+)§\s*\]"#, "$env"),
                (#"(?<![\w$.])(cookies|custom)\s*(?:\?\.)?\[\s*§(\d+)§\s*\]"#, "bare"),
            ]
            for (pattern, prov) in bracketPatterns {
                guard let re = regex(pattern) else { continue }
                for m in re.matches(in: text, range: full) where !isWrite(m) {
                    guard let key = literal(m.range(at: 2)) else { continue }
                    let slotKind = ns.substring(with: m.range(at: 1))
                    if prov == "$env", shadowed.contains("$env") { continue }
                    if prov == "bare", shadowed.contains(slotKind) { continue }
                    merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                          provenance: prov)
                }
            }
            // 括号拼接键 custom["netease"+"_cookie"] / $env.custom[§+§]
            for (pattern, prov) in [
                (#"(?<![\w$])\$env\s*(?:\?\.|\.)\s*(cookies|custom)\s*(?:\?\.)?\[\s*§(\d+)§\s*\+"#, "$env"),
                (#"(?<![\w$.])(cookies|custom)\s*(?:\?\.)?\[\s*§(\d+)§\s*\+"#, "bare"),
            ] {
                for m in matches(pattern) where !isWrite(m) {
                    let slotKind = ns.substring(with: m.range(at: 1))
                    if prov == "$env", shadowed.contains("$env") { continue }
                    if prov == "bare", shadowed.contains(slotKind) { continue }
                    guard let first = literal(m.range(at: 2)) else { continue }
                    // concatKey 从首占位后看 +，故 range 截到占位末尾
                    let head = NSRange(location: m.range.location,
                                       length: m.range(at: 2).location
                                           + m.range(at: 2).length + 1
                                           - m.range.location)
                    let joined = concatKey(first: first, after: head)
                    if joined.dynamic { dynamic = true }
                    if let key = joined.key {
                        merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                              provenance: prov)
                    }
                }
            }
            // 解构：const {javdb_user, netease: n, x = §0§, ...rest} = $env.custom
            // （...rest 是整对象动态读；默认值不许把键名解析成带 = 的废串）
            if !shadowed.contains("$env") {
                for m in matches(#"(?:const|let|var)\s*\{([^}]*)\}\s*=\s*(?:globalThis\s*(?:\?\.|\.)\s*)?\$env\s*(?:\?\.|\.)\s*(cookies|custom)\b"#) {
                    let slotKind = ns.substring(with: m.range(at: 2))
                    for part in ns.substring(with: m.range(at: 1))
                        .split(separator: ",") {
                        let trimmed = part.trimmingCharacters(
                            in: .whitespaces)
                        if trimmed.hasPrefix("...") { dynamic = true; continue }
                        // "my-key": v 引用键形态
                        if trimmed.hasPrefix("§"),
                           let close = trimmed.dropFirst().firstIndex(of: "§"),
                           let idx = Int(trimmed[trimmed.index(after: trimmed.startIndex)..<close]),
                           skel.literals.indices.contains(idx) {
                            let key = skel.literals[idx]
                            merge(&reqs, key: key,
                                  slot: "\(slotKind).\(key)",
                                  provenance: "destructure")
                            continue
                        }
                        let key = trimmed.split(whereSeparator: {
                            ":= ".contains($0)
                        }).first.map(String.init) ?? ""
                        merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                              provenance: "destructure")
                    }
                }
            }
            // 别名链：const e=$env; const c=e.custom; const d=c; d.netease /
            // const {custom: c} = $env; c['x']。别名被赋非 env 值即毒化撤销
            // （同名后赋本地对象再读不许冒充 env）。迭代三轮收链。
            var aliasKind: [String: String] = [:]  // 名 -> "env"/cookies/custom
            var poisoned: Set<String> = []
            if !shadowed.contains("$env") {
                for _ in 0..<3 {
                    // const {custom: c, cookies} = $env
                    for m in matches(#"(?:const|let|var)\s*\{([^}]*)\}\s*=\s*(?:globalThis\s*(?:\?\.|\.)\s*)?\$env\s*(?=[;\n,)])"#) {
                        for part in ns.substring(with: m.range(at: 1))
                            .split(separator: ",") {
                            let bits = part.split(separator: ":").map {
                                $0.trimmingCharacters(in: .whitespaces)
                            }
                            guard let slotKind = bits.first,
                                  ["cookies", "custom"].contains(slotKind)
                            else { continue }
                            let name = bits.count > 1 ? bits[1] : slotKind
                            if !poisoned.contains(name) {
                                aliasKind[name] = slotKind
                            }
                        }
                    }
                    // [const] x = $env[.kind] / x = 别名[.kind]
                    for m in matches(#"(?<![\w$.])(?:(?:const|let|var)\s+)?([A-Za-z_$][\w$]*)\s*=\s*(?:globalThis\s*(?:\?\.|\.)\s*)?(\$env|[A-Za-z_$][\w$]*)(?:\s*(?:\?\.|\.)\s*(cookies|custom))?\s*(?=[;\n,)])"#) {
                        let name = ns.substring(with: m.range(at: 1))
                        let rhs = ns.substring(with: m.range(at: 2))
                        let sub = m.range(at: 3).location == NSNotFound
                            ? nil : ns.substring(with: m.range(at: 3))
                        if rhs == "$env" {
                            if !poisoned.contains(name) {
                                aliasKind[name] = sub ?? "env"
                            }
                        } else if let base = aliasKind[rhs] {
                            if base == "env" {
                                if !poisoned.contains(name) {
                                    aliasKind[name] = sub ?? "env"
                                }
                            } else if sub == nil, !poisoned.contains(name) {
                                aliasKind[name] = base
                            }
                        }
                    }
                }
                // 毒化：别名名被赋非 env/非别名 RHS（本地对象/调用结果）
                for name in Array(aliasKind.keys) {
                    let esc = name.replacingOccurrences(of: "$", with: "\\$")
                    for m in matches("(?<![\\w$.])(?:(?:const|let|var)\\s+)?\(esc)\\s*=(?![=>])\\s*([^;\\n]+)") {
                        let rhs = ns.substring(with: m.range(at: 1))
                            .trimmingCharacters(in: .whitespaces)
                        let isEnvRHS = rhs.hasPrefix("$env")
                            || rhs.hasPrefix("globalThis.$env")
                            || rhs.hasPrefix("globalThis?.$env")
                            || aliasKind.keys.contains {
                                rhs == $0 || rhs.hasPrefix($0 + ".")
                                    || rhs.hasPrefix($0 + "?.")
                            }
                        if !isEnvRHS { poisoned.insert(name) }
                    }
                }
                for name in poisoned { aliasKind.removeValue(forKey: name) }
                for (name, kindOfAlias) in aliasKind {
                    let esc = name.replacingOccurrences(of: "$", with: "\\$")
                    if kindOfAlias == "env" {
                        for m in matches("(?<![\\w$.])\(esc)\\s*(?:\\?\\.|\\.)\\s*(cookies|custom)\\s*(?:\\?\\.|\\.)\\s*([A-Za-z_$][\\w$]*)")
                        where !isWrite(m) {
                            let slotKind = ns.substring(with: m.range(at: 1))
                            let key = ns.substring(with: m.range(at: 2))
                            merge(&reqs, key: key,
                                  slot: "\(slotKind).\(key)",
                                  provenance: "alias")
                        }
                        for m in matches("(?<![\\w$.])\(esc)\\s*(?:\\?\\.|\\.)\\s*(cookies|custom)\\s*(?:\\?\\.)?\\[\\s*§(\\d+)§")
                        where !isWrite(m) {
                            let slotKind = ns.substring(with: m.range(at: 1))
                            guard let first = literal(m.range(at: 2))
                            else { continue }
                            let joined = concatKey(first: first, after: m.range)
                            if joined.dynamic { dynamic = true }
                            if let key = joined.key {
                                merge(&reqs, key: key,
                                      slot: "\(slotKind).\(key)",
                                      provenance: "alias")
                            }
                        }
                        if !matches("(?<![\\w$.])\(esc)\\s*(?:\\?\\.|\\.)\\s*(?:cookies|custom)\\s*(?:\\?\\.)?\\[\\s*(?!§)[^\\s\\]]").isEmpty {
                            dynamic = true
                        }
                    } else {
                        for m in matches("(?<![\\w$.])\(esc)\\s*(?:\\?\\.|\\.)\\s*([A-Za-z_$][\\w$]*)")
                        where !isWrite(m) {
                            let key = ns.substring(with: m.range(at: 1))
                            merge(&reqs, key: key,
                                  slot: "\(kindOfAlias).\(key)",
                                  provenance: "alias")
                        }
                        for m in matches("(?<![\\w$.])\(esc)\\s*(?:\\?\\.)?\\[\\s*§(\\d+)§")
                        where !isWrite(m) {
                            guard let first = literal(m.range(at: 1))
                            else { continue }
                            let joined = concatKey(first: first, after: m.range)
                            if joined.dynamic { dynamic = true }
                            if let key = joined.key {
                                merge(&reqs, key: key,
                                      slot: "\(kindOfAlias).\(key)",
                                      provenance: "alias")
                            }
                        }
                        if !matches("(?<![\\w$.])\(esc)\\s*(?:\\?\\.)?\\[\\s*(?!§)[^\\s\\]]").isEmpty {
                            dynamic = true
                        }
                    }
                }
            }
            // ENV.get("x") / cfg("x")：明确按名读 env（宿主 shim / drpy 形态）；
            // obj.cfg / mycfg / function cfg 定义不算
            for (pattern, prov) in [
                (#"(?<![\w$.])(?:globalThis\s*\.\s*)?ENV\s*(?:\?\.|\.)\s*get\s*(?:\?\.)?\(\s*§(\d+)§"#, "ENV.get"),
                (#"(?<!function )(?<![\w$.])cfg\s*(?:\?\.)?\(\s*§(\d+)§"#, "cfg"),
            ] {
                if shadowed.contains(prov == "cfg" ? "cfg" : "ENV") {
                    continue
                }
                for m in matches(pattern) {
                    guard let first = literal(m.range(at: 1)) else { continue }
                    let joined = concatKey(first: first, after: m.range)
                    if joined.dynamic { dynamic = true }
                    if let key = joined.key {
                        merge(&reqs, key: key, slot: "custom.\(key)",
                              provenance: prov)
                    }
                }
            }
            // 动态读：ENV.get(变量)/cfg(变量)、括号变量键 $env.custom[k]/
            // custom[k]、$env[k]、整对象外传（Object.values/展开/return）。
            // 别名赋值 RHS 与解构 RHS 不是整对象外传，不误判动态。
            if !shadowed.contains("ENV"),
               !matches(#"(?<![\w$.])ENV\s*(?:\?\.|\.)\s*get\s*(?:\?\.)?\(\s*(?!§)[^\s)]"#).isEmpty {
                dynamic = true
            }
            if !shadowed.contains("cfg"),
               !matches(#"(?<![\w$.])cfg\s*(?:\?\.)?\(\s*(?!§)[^\s)]"#).isEmpty {
                dynamic = true
            }
            if !shadowed.contains("$env") {
                if !matches(#"\$env\s*(?:\?\.|\.)\s*(?:cookies|custom)\s*(?:\?\.)?\[\s*(?!§)[^\s\]]"#).isEmpty {
                    dynamic = true
                }
                if !matches(#"(?<![\w$])\$env\s*(?:\?\.)?\[\s*(?!§)[^\s\]]"#).isEmpty {
                    dynamic = true
                }
                for m in matches(#"\$env\s*(?:\?\.|\.)\s*(?:cookies|custom)(?!\s*(?:\.|\[|\?\.))"#) {
                    let lookBack = ns.substring(
                        with: NSRange(location: max(0, m.range.location - 48),
                                      length: min(48, m.range.location)))
                    if lookBack.range(
                        of: #"(?:(?:const|let|var)\s+[A-Za-z_$][\w$]*|\})\s*=\s*$"#,
                        options: .regularExpression) != nil {
                        continue  // 别名/解构 RHS，已按别名链处理
                    }
                    dynamic = true
                }
            }
            for slotKind in ["cookies", "custom"]
            where !shadowed.contains(slotKind) {
                if !matches("(?<![\\w$.])\(slotKind)\\s*(?:\\?\\.)?\\[\\s*(?!§)[^\\s\\]]").isEmpty {
                    dynamic = true
                }
            }
        } else {
            // Python：os.environ.get("x") / os.getenv("x") / os.environ["x"] /
            // "x" in os.environ；别名全认：import os as o、from os import
            // environ as env/getenv as g、e = os.environ。本地 def/赋值同名
            // getenv/environ/os 影子时裸形态不算（误触发防线）。
            var osNames: Set<String> = []
            if matches(#"(?m)^\s*os\s*=[^=]"#).isEmpty { osNames.insert("os") }
            for m in matches(#"import\s+os\s+as\s+([A-Za-z_]\w*)"#) {
                osNames.insert(ns.substring(with: m.range(at: 1)))
            }
            var environNames: Set<String> = []
            var getenvNames: Set<String> = []
            for m in matches(#"from\s+os\s+import\s+(\([^)]*\)|[^\n]+)"#) {
                let list = ns.substring(with: m.range(at: 1))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "()"))
                for part in list.split(separator: ",") {
                    let bits = part.split(separator: " ").map(String.init)
                        .filter { !$0.isEmpty }
                    guard let first = bits.first else { continue }
                    let local = (bits.count >= 3 && bits[1] == "as")
                        ? bits[2] : first
                    if first == "environ" { environNames.insert(local) }
                    if first == "getenv" { getenvNames.insert(local) }
                }
            }
            // 影子：本地定义/赋值同名且非 from os import 来源
            for name in Array(environNames) + Array(getenvNames) {
                if !matches("(?m)^\\s*(?:def\\s+\(name)\\b|\(name)\\s*=[^=])")
                    .isEmpty {
                    environNames.remove(name); getenvNames.remove(name)
                }
            }
            // environ 别名赋值 e = os.environ / e = environ（迭代收链）
            for _ in 0..<3 {
                let recvAlt = osNames.sorted().joined(separator: "|")
                let envAlt = environNames.sorted().joined(separator: "|")
                var sources: [String] = []
                if !recvAlt.isEmpty {
                    sources.append("(?:\(recvAlt))\\s*\\.\\s*environ")
                }
                if !envAlt.isEmpty { sources.append("(?:\(envAlt))") }
                guard !sources.isEmpty else { break }
                for m in matches("(?m)^\\s*([A-Za-z_]\\w*)\\s*=\\s*(?:\(sources.joined(separator: "|")))\\s*(?:#.*)?$") {
                    environNames.insert(ns.substring(with: m.range(at: 1)))
                }
            }
            // 接收者形态清单：os.environ / o.environ / environ / 别名 e
            var receivers: [String] = []
            for o in osNames.sorted() {
                receivers.append("\(o)\\s*\\.\\s*environ")
            }
            for e in environNames.sorted() { receivers.append(e) }
            var getenvReceivers: [String] = []
            for o in osNames.sorted() {
                getenvReceivers.append("\(o)\\s*\\.\\s*getenv")
            }
            for g in getenvNames.sorted() { getenvReceivers.append(g) }
            func scanPyLiteral(_ pattern: String) {
                for m in matches(pattern) {
                    guard let first = literal(m.range(at: 1)) else { continue }
                    let joined = concatKey(first: first, after: m.range)
                    if joined.dynamic { dynamic = true }
                    if let key = joined.key {
                        merge(&reqs, key: key, slot: "environ:\(key)",
                              provenance: "environ")
                    }
                }
            }
            for recv in receivers {
                scanPyLiteral("(?<![\\w.])\(recv)\\s*\\.\\s*get\\s*\\(\\s*§(\\d+)§")
                scanPyLiteral("(?<![\\w.])\(recv)\\s*\\[\\s*§(\\d+)§")
                scanPyLiteral("§(\\d+)§\\s+in\\s+(?<![\\w.])\(recv)\\b")
                if !matches("(?<![\\w.])\(recv)\\s*(?:\\.\\s*get\\s*\\(\\s*(?!§)[^\\s)]|\\[\\s*(?!§)[^\\s\\]])").isEmpty {
                    dynamic = true
                }
                if !matches("(?<![\\w.])\(recv)\\s*\\.\\s*(?:copy|items|keys|values)\\s*\\(").isEmpty {
                    dynamic = true
                }
                if !matches("dict\\s*\\(\\s*\(recv)\\s*\\)|\\*\\*\\s*\(recv)\\b").isEmpty {
                    dynamic = true
                }
            }
            for recv in getenvReceivers {
                scanPyLiteral("(?<![\\w.])\(recv)\\s*\\(\\s*§(\\d+)§")
                if !matches("(?<![\\w.])\(recv)\\s*\\(\\s*(?!§)[^\\s)]").isEmpty {
                    dynamic = true
                }
            }
        }

        // 动态读 + 字面量清单保活：for k in ["uc_cookie"]: os.getenv(k) 这类
        // 真写法，清单里的已知键/用户登记键计入请求；只有提示字符串、
        // 无动态读的文件不触发（负例守住）。
        if dynamic {
            var known = Set(knownPlainKeys)
            for id in accountIds {
                known.insert(id); known.insert(id + "_cookie")
            }
            for (alias, _) in accountAliases {
                known.insert(alias); known.insert(alias + "_cookie")
            }
            known.insert("115_cookie")
            for k in UserDefaults.standard.stringArray(forKey: "env.customKeys") ?? [] {
                known.insert(k)
            }
            for lit in skel.literals where known.contains(lit) {
                let slot = kind == .python ? "environ:\(lit)" : "custom.\(lit)"
                merge(&reqs, key: lit, slot: slot, provenance: "dynamic-list")
            }
        }
        return reqs.sorted { $0.canonical < $1.canonical }
    }
}
