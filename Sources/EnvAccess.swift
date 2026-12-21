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
                "session"].contains { k.contains($0) }
    }
    static func strippingCredentials(_ obj: [String: Any]) -> [String: Any] {
        obj.filter { !isCredentialLikeKey($0.key) }
    }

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

    static func requests(module: JSModule) -> [Request] {
        let kind: Kind = module.kind == "python" ? .python : .js
        var reqs = scan(code: module.code, kind: kind)
        // 声明算请求（provenance=declared）：模块可能经解构/动态形态读，
        // 扫描认不全时声明兜底；授权门与清单照样管它。
        for p in module.envPaths ?? [] {
            let parts = p.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, ["cookies", "custom"].contains(parts[0]) else { continue }
            merge(&reqs, key: parts[1], slot: p, provenance: "declared")
        }
        return reqs.sorted { $0.canonical < $1.canonical }
    }

    /// 授权判定：grants=nil 是存量未建账（grandfather 全放行、清单可撤销）；
    /// 建账后不在 grants 内的新键=待授权不注入；denied 永不注入。
    /// 播放永不弹窗，待授权只在环境变量页点选。
    static func allowedRequests(module: JSModule) -> [Request] {
        let denied = Set(module.envDenied ?? [])
        return requests(module: module).filter { r in
            if denied.contains(r.canonical) { return false }
            guard let grants = module.envGrants else { return true }
            return grants.contains(r.canonical)
        }
    }

    static func scan(code: String, kind: Kind) -> [Request] {
        var hash: UInt64 = 1469598103934665603
        for byte in code.utf8 { hash ^= UInt64(byte); hash = hash &* 1099511628211 }
        let cacheKey = "\(kind)-\(hash)-\(code.utf8.count)"
        cacheLock.lock()
        if let hit = cache[cacheKey] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let result = scanUncached(code: code, kind: kind)
        cacheLock.lock()
        if cache.count > 64 { cache.removeAll() }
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
        guard !key.isEmpty, key.count <= 64 else { return false }
        if ["__proto__", "prototype", "constructor"].contains(key) { return false }
        return key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    // MARK: 骨架化：注释抹成空格，字符串字面量换 §序号§ 占位符并记录原文。
    // 注释里的 ENV.get("x") 被抹、字符串里的 $env.custom.x 只剩占位符，
    // 而 ENV.get(§3§) 可回查字面量——误触发与引号参数的矛盾一次解开。
    struct Skeleton { var text: String; var literals: [String] }

    static func skeletonize(_ code: String, kind: Kind) -> Skeleton {
        let chars = Array(code)
        var out: [Character] = []
        var literals: [String] = []
        var i = 0
        func placeholder(_ lit: String) {
            out.append(contentsOf: "§\(literals.count)§")
            literals.append(lit)
        }
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            // 注释
            if kind == .js, c == "/", next == "/" {
                while i < chars.count, chars[i] != "\n" { out.append(" "); i += 1 }
                continue
            }
            if kind == .js, c == "/", next == "*" {
                out.append(contentsOf: "  "); i += 2
                while i < chars.count,
                      !(chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/") {
                    out.append(chars[i] == "\n" ? "\n" : " "); i += 1
                }
                if i < chars.count { out.append(contentsOf: "  "); i += 2 }
                continue
            }
            if kind == .python, c == "#" {
                while i < chars.count, chars[i] != "\n" { out.append(" "); i += 1 }
                continue
            }
            // Python 三引号（含 docstring，整段当字面量）
            if kind == .python, (c == "\"" || c == "'"),
               next == c, i + 2 < chars.count, chars[i + 2] == c {
                var lit = ""
                i += 3
                while i < chars.count,
                      !(chars[i] == c && i + 2 < chars.count
                        && chars[i + 1] == c && chars[i + 2] == c) {
                    if chars[i] == "\\", i + 1 < chars.count {
                        lit.append(chars[i + 1]); i += 2
                    } else { lit.append(chars[i]); i += 1 }
                }
                i = min(i + 3, chars.count)
                placeholder(lit)
                continue
            }
            // 普通字符串 / JS 模板字面量（${} 内表达式保留为代码）
            if c == "\"" || c == "'" || (kind == .js && c == "`") {
                var lit = ""
                i += 1
                var closed = false
                while i < chars.count {
                    let ch = chars[i]
                    if ch == "\\", i + 1 < chars.count {
                        let esc = chars[i + 1]
                        lit.append(esc == "n" ? "\n" : esc)
                        i += 2
                        continue
                    }
                    if kind == .js, c == "`", ch == "$",
                       i + 1 < chars.count, chars[i + 1] == "{" {
                        // 模板插值：字面量先落占位，表达式原样进骨架
                        placeholder(lit); lit = ""
                        out.append(contentsOf: "+(")
                        i += 2
                        var depth = 1
                        while i < chars.count, depth > 0 {
                            if chars[i] == "{" { depth += 1 }
                            if chars[i] == "}" {
                                depth -= 1
                                if depth == 0 { break }
                            }
                            out.append(chars[i]); i += 1
                        }
                        out.append(contentsOf: ")+")
                        i += 1  // 跳过 }
                        continue
                    }
                    if ch == c { closed = true; i += 1; break }
                    if ch == "\n", c != "`" { break }  // 未闭合串，按行尾截断
                    lit.append(ch); i += 1
                }
                _ = closed
                placeholder(lit)
                continue
            }
            out.append(c)
            i += 1
        }
        return Skeleton(text: String(out), literals: literals)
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

        if kind == .js {
            // $env.cookies.x / $env.custom.x（含 ?.）与裸 cookies.x / custom.x
            // 裸形态须左锚：前面不许是词字符/./$（obj.custom.x、mycustom.x 不算）
            let memberPatterns = [
                (#"(?<![\w$])\$env\s*(?:\?\.)?\.\s*(cookies|custom)\s*(?:\?\.)?\.\s*([A-Za-z_$][\w$]*)"#, "$env"),
                (#"(?<![\w$.])(cookies|custom)\s*(?:\?\.)?\.\s*([A-Za-z_$][\w$]*)"#, "bare"),
            ]
            for (pattern, prov) in memberPatterns {
                guard let re = regex(pattern) else { continue }
                for m in re.matches(in: text, range: full) where !isWrite(m) {
                    let slotKind = ns.substring(with: m.range(at: 1))
                    let key = ns.substring(with: m.range(at: 2))
                    merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                          provenance: prov)
                }
            }
            // $env.cookies["x"] / cookies['x'] 括号字面量形态
            let bracketPatterns = [
                (#"(?<![\w$])\$env\s*(?:\?\.)?\.\s*(cookies|custom)\s*\[\s*§(\d+)§\s*\]"#, "$env"),
                (#"(?<![\w$.])(cookies|custom)\s*\[\s*§(\d+)§\s*\]"#, "bare"),
            ]
            for (pattern, prov) in bracketPatterns {
                guard let re = regex(pattern) else { continue }
                for m in re.matches(in: text, range: full) where !isWrite(m) {
                    guard let key = literal(m.range(at: 2)) else { continue }
                    let slotKind = ns.substring(with: m.range(at: 1))
                    merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                          provenance: prov)
                }
            }
            // 解构：const {javdb_user, netease: n} = $env.custom
            if let re = regex(#"(?:const|let|var)\s*\{([^}]*)\}\s*=\s*\$env\s*(?:\?\.)?\.\s*(cookies|custom)\b"#) {
                for m in re.matches(in: text, range: full) {
                    let slotKind = ns.substring(with: m.range(at: 2))
                    for part in ns.substring(with: m.range(at: 1)).split(separator: ",") {
                        let key = part.split(separator: ":").first
                            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                        merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                              provenance: "destructure")
                    }
                }
            }
            // 一级别名：const c = $env.custom; c.netease / const e = $env; e.cookies.woniu
            if let re = regex(#"(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*\$env(?:\s*(?:\?\.)?\.\s*(cookies|custom))?\s*(?=[;\n,)])"#) {
                for m in re.matches(in: text, range: full) {
                    let alias = ns.substring(with: m.range(at: 1))
                        .replacingOccurrences(of: "$", with: "\\$")
                    let fixedKind = m.range(at: 2).location == NSNotFound
                        ? nil : ns.substring(with: m.range(at: 2))
                    let pat = fixedKind != nil
                        ? "(?<![\\w$.])\(alias)\\s*(?:\\?\\.)?\\.\\s*([A-Za-z_$][\\w$]*)"
                        : "(?<![\\w$.])\(alias)\\s*(?:\\?\\.)?\\.\\s*(cookies|custom)\\s*(?:\\?\\.)?\\.\\s*([A-Za-z_$][\\w$]*)"
                    guard let are = regex(pat) else { continue }
                    for am in are.matches(in: text, range: full) where !isWrite(am) {
                        if let fixedKind {
                            let key = ns.substring(with: am.range(at: 1))
                            merge(&reqs, key: key, slot: "\(fixedKind).\(key)",
                                  provenance: "alias")
                        } else {
                            let slotKind = ns.substring(with: am.range(at: 1))
                            let key = ns.substring(with: am.range(at: 2))
                            merge(&reqs, key: key, slot: "\(slotKind).\(key)",
                                  provenance: "alias")
                        }
                    }
                }
            }
            // ENV.get("x") / cfg("x")：明确按名读 env（宿主 shim / drpy 形态）；
            // obj.cfg / mycfg / function cfg 定义不算
            for (pattern, prov) in [
                (#"(?<![\w$.])(?:globalThis\s*\.\s*)?ENV\s*\.\s*get\s*\(\s*§(\d+)§"#, "ENV.get"),
                (#"(?<!function )(?<![\w$.])cfg\s*\(\s*§(\d+)§"#, "cfg"),
            ] {
                guard let re = regex(pattern) else { continue }
                for m in re.matches(in: text, range: full) {
                    guard let key = literal(m.range(at: 1)) else { continue }
                    merge(&reqs, key: key, slot: "custom.\(key)",
                          provenance: prov)
                }
            }
            // 动态读：ENV.get(变量) / $env.custom 整对象 / cfg(变量)
            if regex(#"(?<![\w$.])(?:ENV\s*\.\s*get|cfg)\s*\(\s*(?!§)[^\s)]"#)?
                .firstMatch(in: text, range: full) != nil { dynamic = true }
            if regex(#"\$env\s*(?:\?\.)?\.\s*(?:cookies|custom)(?!\s*(?:\.|\[|\?\.))"#)?
                .firstMatch(in: text, range: full) != nil { dynamic = true }
        } else {
            // Python：os.environ.get("x") / os.getenv("x") / os.environ["x"] /
            // "x" in os.environ；裸 getenv/environ 须有 from os import 才认
            let importedBare = regex(#"from\s+os\s+import\s+[^\n]*(?:getenv|environ)"#)?
                .firstMatch(in: text, range: full) != nil
            let recv = importedBare ? #"(?:os\s*\.\s*)?"# : #"os\s*\.\s*"#
            let patterns = [
                "\(recv)(?:environ\\s*\\.\\s*get|getenv)\\s*\\(\\s*§(\\d+)§",
                "\(recv)environ\\s*\\[\\s*§(\\d+)§\\s*\\]",
                "§(\\d+)§\\s+in\\s+\(recv)environ\\b",
            ]
            for pattern in patterns {
                guard let re = regex(pattern) else { continue }
                for m in re.matches(in: text, range: full) {
                    guard let key = literal(m.range(at: 1)) else { continue }
                    merge(&reqs, key: key, slot: "environ:\(key)",
                          provenance: "environ")
                }
            }
            if regex("\(recv)(?:environ\\s*\\.\\s*get|getenv)\\s*\\(\\s*(?!§)[^\\s)]")?
                .firstMatch(in: text, range: full) != nil { dynamic = true }
            if regex("\(recv)environ\\s*\\.\\s*(?:copy|items|keys|values)\\s*\\(")?
                .firstMatch(in: text, range: full) != nil { dynamic = true }
            if regex(#"dict\s*\(\s*(?:os\s*\.\s*)?environ\s*\)|\*\*\s*(?:os\s*\.\s*)?environ\b"#)?
                .firstMatch(in: text, range: full) != nil { dynamic = true }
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
