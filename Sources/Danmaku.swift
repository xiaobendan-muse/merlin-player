import Foundation
import SwiftUI
import UIKit

// MARK: - 弹幕（宿主层一份状态，三内核共用）
//
// 根因记录（2026-12-18 Aether 恒 0 条）：旧链只在模块/猫源自带 danmaku URL 时
// 才加载（App resolved?.danmaku / Direct danmakuURL），绝大多数源不自带 → 恒空；
// 自动匹配（danmu_api 搜索）只存在于 Native 面板手动搜索，默认 Aether 路从不触发，
// Aether 面板也只有开关+条数。且.task(id: danmakuURL) 切集时 nil→nil 不重跑。
// 现按架构定案：DanmakuController 收状态/加载/匹配，宿主 overlay 一份渲染、
// 一份面板，Aether/Native/Remux 只剩「弹」入口回调；切内核不丢、切集 prepare 换源。

struct DanmakuItem: Identifiable {
    let id = UUID()
    let time: Double
    let text: String
    let color: Color
    var colorValue: Int = 16777215 // 缓存键用：同 id 换色不串旧 ResolvedText
    var mode: Int = 1 // 1-3 滚动 / 4 底部固定 / 5 顶部固定 / 6 逆向（按滚动处理）
    var size: Double = 25 // 源字号，渲染按用户档比例映射
}

enum DanmakuLoader {
    static func load(urlString: String) async -> [DanmakuItem] {
        let trimmed = urlString.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
        let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return []}
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
        forHTTPHeaderField: "User-Agent")
        // 猫源自带弹幕地址（/danmu-proxy 等本机动态端口）须带 token，
        // 旧版 loader 不带恒 401 空弹幕；只发精确 host/port，不外漏
        if DanmakuSearch.isCatNodeURL(url) { CatNode.authorize(&req) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
        let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return []}
        return parse(data)
    }

    static func parse(_ data: Data) -> [DanmakuItem] {
        let text = String(data: data, encoding:.utf8) ?? ""
        var items: [DanmakuItem] = []
        // Bilibili/danmu_api XML: <d p="time,mode,size,color,...">text</d>
        let pattern = #"<d p="([\d.]+),(\d+),([\d.]+),(\d+)[^"]*">([^<]*)</d>"#
        if let regex = RegexCache.regex(pattern) {
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let t = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let mode = Int(ns.substring(with: m.range(at: 2))) ?? 1
                let size = Double(ns.substring(with: m.range(at: 3))) ?? 25
                let c = Int(ns.substring(with: m.range(at: 4))) ?? 16777215
                let txt = decodeEntities(ns.substring(with: m.range(at: 5)))
                guard !txt.isEmpty else { continue}
                items.append(DanmakuItem(time: t, text: txt, color: color(c), colorValue: c, mode: mode, size: size))
            }
        }
        if items.isEmpty, let obj = try? JSONSerialization.jsonObject(with: data) {
            // danmu_api: {"danmuku":[[time,mode,color,uid,text],...]}；也认 comments/data/顶层数组、对象数组
            var rows: [Any] = []
            if let d = obj as? [String: Any] {
                for k in ["danmuku", "comments", "data", "list"] {
                    if let a = d[k] as? [Any] { rows = a; break}
                }
            } else if let a = obj as? [Any] { rows = a}
            for row in rows {
                if let a = row as? [Any], a.count >= 4 {
                    // 标准 5 元组 text 在 [4]；个别源 4 元组 [time,mode,color,text]
                    let txt = (a.count >= 5 ? a[4] as? String : nil) ?? (a.last as? String)
                    guard let t = number(a[0]), let txt, !txt.isEmpty else { continue}
                    let mode = Int(number(a[1]) ?? 1)
                    let c = colorValue(a[2])
                    items.append(DanmakuItem(time: t, text: decodeEntities(txt),
                    color: color(c), colorValue: c, mode: mode, size: 25))
                } else if let o = row as? [String: Any] {
                    let t = number(o["time"]) ?? number(o["p"])
                    let txt = (o["text"] as? String) ?? (o["m"] as? String) ?? (o["content"] as? String)
                    if let t, let txt, !txt.isEmpty {
                        items.append(DanmakuItem(time: t, text: decodeEntities(txt), color:.white,
                        mode: Int(number(o["mode"]) ?? 1), size: 25))
                    }
                }
            }
        }
        return items.sorted { $0.time < $1.time}
    }

    private static func color(_ c: Int) -> Color {
        Color(red: Double((c >> 16) & 255) / 255,
        green: Double((c >> 8) & 255) / 255,
        blue: Double(c & 255) / 255)
    }
    private static func number(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue}
        if let s = v as? String { return Double(s)}
        return nil
    }
    private static func colorValue(_ v: Any?) -> Int {
        if let n = number(v) { return Int(n)}
        if let s = v as? String {
            let hex = s.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            if let n = Int(hex, radix: 16) { return n}
        }
        return 16777215
    }
    private static func decodeEntities(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "&lt;", with: "<")
        .replacingOccurrences(of: "&gt;", with: ">")
        .replacingOccurrences(of: "&quot;", with: "\"")
        .replacingOccurrences(of: "&apos;", with: "'")
        // 数值实体 &#123; / &#x1F600;
        if out.contains("&#"), let regex = RegexCache.regex(#"&#(x[0-9a-fA-F]+|\d+);"#) {
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in regex.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let body = ns.substring(with: m.range(at: 1))
                let code = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
                if let code, let scalar = Unicode.Scalar(code) { result += String(scalar)}
                last = m.range.location + m.range.length
            }
            result += ns.substring(from: last)
            out = result
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }
}

// MARK: - danmu_api 搜索（基址来自猫源弹幕设置 /website/danmu/setting 的 urls）
//
// 实锤（猫源脚本 index.js + 本地起脚本实测）：config 的 video.danmuSearchUrl
// 是弹幕搜索前端页 http://127.0.0.1:9988/website/danmu/fe（HTML），不是 API 基址，
// 旧版拿它拼 /api/v2/search/anime 恒 404，内置弹幕永远调不通。
// 真 API 基址在 GET /website/danmu/setting 回包 data.urls[].address
// （面板「API 列表」：用户填的局域网 danmu_api + 内置弹幕 http://127.0.0.1:9999，
// 内置服务由猫源脚本自带监听）。autoPush 另走 play 的 extra.danmaku=/danmu-proxy。

struct DanmakuAnime: Identifiable {
    let id: Int // animeId，只在 base 那个源内有意义，跨源同 id 是不同番
    let title: String
    var episodeCount: Int? = nil
    var typeDescription: String? = nil
    var base: String? = nil // search 命中源基址，取集只查该源防跨源串台
}

enum DanmakuSearch {
    /// 最近一次基址来源诊断（面板明说，不静默）。
    private(set) static var lastSourceDescription = "未探测"

    /// X-Cat-Token 只发给猫源本机动态端口：按 URL 解析 host/port 精确判，
    /// 不用 hasPrefix 字符串前缀（127.0.0.1:99880 之类前缀撞口会漏 token
    /// 给同机其他服务，用户手填基址同理）。
    static func isCatNodeURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host),
              url.port == CatNode.port else { return false }
        return true
    }

    private static func getJSON(_ urlString: String, timeout: TimeInterval) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        // 猫源核心路由须 X-Cat-Token（2号复核 P0：移植丢了适配）
        if isCatNodeURL(url) { CatNode.authorize(&req) }
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
        (resp as? HTTPURLResponse)?.statusCode == 200,
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private static func normalizeBase(_ raw: String?) -> String? {
        var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        while s?.hasSuffix("/") == true { s?.removeLast() }
        guard let s, s.hasPrefix("http") else { return nil }
        // /website/danmu/fe 是前端页不是 API 基址，认了必 404
        if s.hasSuffix("/website/danmu/fe") || s.hasSuffix("/danmu/fe") { return nil }
        return s
    }

    /// 设置页手填基址（P1-9）：可填多个，逗号/分号/换行分隔。
    /// 填了就只用手填的（不装猫源也能匹配、也不等猫 Node 探测）；
    /// 留空才走猫源弹幕设置。非法项（非 http、/fe 前端页）丢弃。
    static func userBases() -> [String] {
        let raw = UserDefaults.standard.string(forKey: SettingsKey.danmakuBase) ?? ""
        var out: [String] = []
        for part in raw.components(separatedBy: CharacterSet(charactersIn: ",;，；\n")) {
            if let b = normalizeBase(part), !out.contains(b) { out.append(b) }
        }
        return out
    }

    /// 设置页连通测试：真打一次搜索接口，区分连不上/HTTP 错/回包不对。
    static func probe(base raw: String) async -> String {
        guard let base = normalizeBase(raw) else {
            return "地址不合法：须 http(s):// 开头的 danmu_api 基址（不要填 /website/danmu/fe 前端页）"
        }
        var comps = URLComponents(string: "\(base)/api/v2/search/anime")
        comps?.queryItems = [URLQueryItem(name: "keyword", value: "test")]
        guard let url = comps?.url else { return "地址不合法：拼不出搜索接口" }
        var req = URLRequest(url: url)
        if isCatNodeURL(url) { CatNode.authorize(&req) }
        req.timeoutInterval = 8
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else { return "连通但接口返回 HTTP \(code)，基址可能不对" }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["animes"] is [Any] else {
                return "连通但回包不是 danmu_api 搜索格式，基址可能不对"
            }
            return "连通正常（\(base)）"
        } catch {
            return "连不上：\(error.localizedDescription)"
        }
    }

    /// 全部弹幕 API 基址（面板顺序：用户 API 在前、内置弹幕在后），去重。
    /// 猫 Node 刚起时 setting 可能还没好，失败隔 1.5 秒重试一次。
    static func bases() async -> [String] {
        let user = userBases()
        if !user.isEmpty {
            lastSourceDescription = "设置页手填基址 " + user.joined(separator: "；")
            return user
        }
        for attempt in 0...1 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            var found: [String] = []
            var notes: [String] = []
            // 1) 弹幕设置 urls（真源）
            for path in ["/website/danmu/setting", "/danmu/setting"] {
                guard let obj = await getJSON(CatNode.base + path, timeout: 5) else { continue }
                let data = (obj["data"] as? [String: Any]) ?? obj
                let urls = data["urls"] as? [[String: Any]] ?? []
                for u in urls {
                    if let b = normalizeBase(u["address"] as? String), !found.contains(b) {
                        found.append(b)
                        notes.append("\(u["name"] as? String ?? "弹幕API") \(b)")
                    }
                }
                if !found.isEmpty { break }
            }
            // 2) config danmuSearchUrl 兜底（老脚本若给的是真 API 基址才认，/fe 前端页丢弃）
            if found.isEmpty,
            let obj = await getJSON(CatNode.base + "/config", timeout: 5) {
                let video = obj["video"] as? [String: Any]
                if let b = normalizeBase((video?["danmuSearchUrl"] as? String) ?? (obj["danmuSearchUrl"] as? String)) {
                    found.append(b)
                    notes.append("config.danmuSearchUrl \(b)")
                }
            }
            if !found.isEmpty {
                lastSourceDescription = notes.joined(separator: "；")
                return found
            }
            // setting/config 都拿不到多半 Node 没起好，重试；拿到了但无 urls 也重试一次无妨
            lastSourceDescription = "猫源弹幕设置无可用 API（/website/danmu/setting urls 为空）"
        }
        return []
    }

    static func baseURL() async -> String? { await bases().first }

    /// 返回 nil = 基址不可用；空数组 = 搜了没结果。两者面板文案不同，不许混。
    /// 多源按面板顺序逐个试（用户 API 死/空再试内置弹幕），首个非空结果为准。
    static func search(keyword: String) async -> [DanmakuAnime]? {
        let all = await bases()
        guard !all.isEmpty else { return nil }
        for base in all {
            var comps = URLComponents(string: "\(base)/api/v2/search/anime")
            // urlQueryAllowed 不编码 &/=，剧名含 & 会截断 keyword，必须走 queryItems
            comps?.queryItems = [URLQueryItem(name: "keyword", value: keyword)]
            guard let url = comps?.url,
            let obj = await getJSON(url.absoluteString, timeout: 15),
            let arr = obj["animes"] as? [[String: Any]] else { continue }
            let hits = arr.compactMap { o -> DanmakuAnime? in
                guard let id = (o["animeId"] as? NSNumber)?.intValue,
                let t = o["animeTitle"] as? String else { return nil }
                return DanmakuAnime(id: id, title: t,
                episodeCount: (o["episodeCount"] as? NSNumber)?.intValue,
                typeDescription: o["typeDescription"] as? String,
                base: base)
            }
            if !hits.isEmpty { return hits }
        }
        return []
    }

    /// 集列表先按集名里的集号对位（第X集/EPX），对不上再按索引；越界返回 nil，
    /// 不回退第 1 集（旧版越界播第 1 集弹幕，错集静默上屏）。
    /// 只查命中源：animeId 跨源不通用，逐源试同一 id 会取到别源同 id 的番（串台）。
    /// base 为 nil 仅旧版落盘记忆无源信息时兼容逐源试，新路径恒带 base。
    static func episodeCommentURL(animeId: Int, episode: Int, base: String? = nil) async -> (url: String, episodeId: Int)? {
        let targets: [String]
        if let base {
            // 带了命中源就只查它，基址非法也不逐源试同 id 串台
            targets = normalizeBase(base).map { [$0] } ?? []
        } else {
            targets = await bases()
        }
        for base in targets {
            if let hit = await episodeCommentURL(base: base, animeId: animeId, episode: episode) {
                return hit
            }
        }
        return nil
    }

    private static func episodeCommentURL(base: String, animeId: Int, episode: Int) async -> (url: String, episodeId: Int)? {
        guard let obj = await getJSON("\(base)/api/v2/bangumi/\(animeId)", timeout: 15),
        let bangumi = obj["bangumi"] as? [String: Any],
        let eps = bangumi["episodes"] as? [[String: Any]], !eps.isEmpty else { return nil }
        var pick: [String: Any]? = nil
        if episode > 1 || eps.count > 1 {
            pick = eps.first { ep in
                let name = (ep["episodeTitle"] as? String) ?? ""
                return DanmakuTitle.episodeNumber(in: name) == episode
            }
        }
        if pick == nil, eps.indices.contains(episode - 1) { pick = eps[episode - 1]}
        guard let pick, let eid = (pick["episodeId"] as? NSNumber)?.intValue else { return nil}
        return ("\(base)/api/v2/comment/\(eid)?format=xml", eid)
    }
}

// MARK: - 标题规范化 / 集号解析

enum DanmakuTitle {
    private static let cnDigits: [Character: Int] = [
    "一": 1, "二": 2, "三": 3, "四": 4, "五": 5,
    "六": 6, "七": 7, "八": 8, "九": 9, "十": 10,
    ]

    /// 搜索关键词（轻清洗）：去「· 集名」后缀、全角冒号副标题、括号注、
    /// 清晰度/语种词、集数尾巴；保留季标记与剧场版等形态词（强清洗在 normalized）。
    static func searchKeyword(_ raw: String) -> String {
        clean(raw, truncateColon: true)
    }

    /// 噪音/形态词只在词边界或尾部删：全局替换会误删剧名本体
    /// （先行者→者、高清世界→世界、剧场物语→物语，回归实锤）。
    /// 尾部贴字（庆余年国语版）与空格分隔（庆余年 国语版 4K）照删。
    private static func stripBoundaryWord(_ w: String, in s: String) -> String {
        let esc = NSRegularExpression.escapedPattern(for: w)
        let pat = "(^|\\s)\(esc)(?=\\s|$)|\(esc)\\s*$"
        return s.replacingOccurrences(of: pat, with: "$1 ",
                                      options: [.regularExpression, .caseInsensitive])
    }

    private static func clean(_ raw: String, truncateColon: Bool) -> String {
        // truncateColon=false 为全名模式：·/-/冒号都不截（副标题/季标记可能是本体）
        var s = raw
        if truncateColon {
            s = s.components(separatedBy: "·").first ?? s
            s = s.components(separatedBy: " - ").first ?? s
            // 只截全角冒号/冒号带空格的副标题；Re:Zero 这类无空格冒号是剧名本体不截
            s = s.components(separatedBy: "：").first ?? s
            s = s.components(separatedBy: " : ").first ?? s
            s = s.components(separatedBy: ": ").first ?? s
        }
        for ch in ["《", "》", "「", "」", "『", "』"] {
            s = s.replacingOccurrences(of: ch, with: " ")
        }
        let bracketPairs: [(String, String)] = [("【", "】"), ("[", "]"), ("(", ")"), ("（", "）")]
        for pair in bracketPairs {
            while let a = s.range(of: pair.0), let b = s.range(of: pair.1),
            a.lowerBound < b.upperBound {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        // 长词在前整词删，防删半截留残字（国语版→版、杜比视界→视界）
        let noise = ["杜比视界", "导演剪辑版", "未删减版", "无删减版", "国语版", "粤语版",
        "日语版", "韩语版", "英语版", "中字版", "高清版", "蓝光版", "修复版", "重制版",
        "加长版", "配音版", "内地版", "大陆版", "海外版", "国际版", "港版", "台版", "日版",
        "台配", "港配", "日配", "中配", "WEB-DL", "WEBDL", "BluRay", "BDRip", "REMUX",
        "HDTV", "x264", "x265", "HEVC", "10bit", "60帧",
        "4K", "2160P", "1080P", "720P", "480P", "蓝光", "超清", "高清", "原画",
        "国语", "粤语", "日语", "英语", "韩语", "双语", "中字", "字幕", "无删减", "未删减",
        "完整版", "HDR", "杜比", "简繁", "繁体", "简体", "内嵌", "外挂", "抢先", "先行"]
        for w in noise {
            s = stripBoundaryWord(w, in: s)
        }
        s = stripEpisodeTail(s)
        // 集尾手动直剥（run332/334）：CI 两轮报「某剧 第11集」未剥，
        // 而本地正则形态经字节核对无误、annotation 行号/Optional 形态
        // 与本地测试文件对不上。改不依赖任何正则引擎的确定性扫描：
        // 尾为 集/话/回 且其前为「第+数字/中文数字」整段剥掉，
        // 前缀为空（纯集名）不剥，防关键词变空。幂等无副作用。
        s = stripEpisodeTailManual(s)
        if let r = s.range(of: #"\s*(19|20)\d{2}\s*(年|版)?\s*$"#, options: .regularExpression),
           s[..<r.lowerBound].trimmingCharacters(in: .whitespaces).isEmpty == false {
            s.removeSubrange(r)
        }
        return s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    }

    /// 强清洗：完结/合集/年番/剧场版等形态尾巴。只用于比对与搜索变体，
    /// 不进首选关键词（剧场版与 TV 版可能是不同条目，首搜保留形态）。
    static func strongClean(_ s: String) -> String {
        var out = s
        let suffixes = ["已完结", "完结版", "全集版", "完结篇", "完结", "全集", "合集",
        "年番", "剧场版", "剧场", "特别篇", "番外篇", "番外", "总集篇", "真人版",
        "电影版", "动画版", "连载中", "更新中", "已更新", "独播", "首播", "热播",
        "上部", "下部", "上篇", "下篇", "前半", "后半"]
        for w in suffixes {
            out = stripBoundaryWord(w, in: out)
        }
        // OVA/SP 贴汉字时无词边界，尾锚定一并删；更新至容忍「第N集」
        for pat in [#"(?i)\b(OVA|OAD|SP)\b"#, #"(?i)(OVA|OAD|SP)\s*$"#,
                    #"更新至\s*第?\s*\d+\s*[集话]?"#, #"全\s*\d+\s*[集话]"#,
                    #"共\s*\d+\s*[集话]"#, #"\d+\s*[集话]全"#,
                    #"第[一二三四五六七八九十百千零\d]+部分"#, #"(?i)\bpart\s*\d+\b"#] {
            while let r = RegexCache.firstRange(pat, in: out) {
                out.removeSubrange(r)
            }
        }
        return out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    }

    /// 繁→简（比对双侧统一）/ 简→繁（搜索变体）。CFStringTransform 系统转换，不自备字表。
    static func converted(_ s: String, traditionalToSimplified: Bool) -> String {
        let m = NSMutableString(string: s)
        let name = traditionalToSimplified ? "Traditional-Simplified" : "Simplified-Traditional"
        CFStringTransform(m as CFMutableString, nil, name as CFString, false)
        return m as String
    }

    /// 搜索多候选（有序去重，封顶 8）：轻清洗 → 强清洗 → 全名强清洗 →
    /// 去季 → 繁简转换 → 去季繁转简 → 全名。副标题/季标记可能是本体，
    /// 全名变体排前段保位，不再被调用方上限截掉。
    static func searchKeywords(_ raw: String) -> [String] {
        let base = searchKeyword(raw)
        let strong = strongClean(base)
        let full = clean(raw, truncateColon: false)
        let noSeason = stripSeason(strong)
        var out: [String] = []
        for cand in [base, strong, strongClean(full), noSeason,
                     converted(strong, traditionalToSimplified: true),
                     converted(strong, traditionalToSimplified: false),
                     converted(noSeason, traditionalToSimplified: true),
                     full] {
            let c = cand.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if c.isEmpty == false, out.contains(c) == false { out.append(c) }
        }
        return Array(out.prefix(8))
    }

    /// 比对目标双轨：截断名 + 全名（冒号副标题/·后季标记可能是本体，
    /// 只认截断名会误命中第一季）。去空去重，精确/包含/相似度任一轨命中。
    static func normalizedTargets(_ raw: String) -> [String] {
        var out: [String] = []
        for t in [normalized(raw), normalizedFull(raw)]
        where t.isEmpty == false && out.contains(t) == false { out.append(t) }
        return out
    }

    private static func normalizedFull(_ raw: String) -> String {
        var s = strongClean(clean(raw, truncateColon: false)).lowercased()
        s = converted(s, traditionalToSimplified: true)
        if let season = seasonNumber(in: s) {
            s = stripSeason(s) + "s\(season)"
        }
        return String(s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E7F
        })
    }

    /// 比对用规范形：强清洗双侧同口径、繁简统一、小写去标点，季标记统一 sN。
    static func normalized(_ raw: String) -> String {
        var s = strongClean(searchKeyword(raw)).lowercased()
        s = converted(s, traditionalToSimplified: true)
        if let season = seasonNumber(in: s) {
            s = stripSeason(s) + "s\(season)"
        }
        return String(s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E7F
        })
    }

    /// 规范形相似度（bigram Dice，0...1）：无精确/包含时的兜底排序与自动选门槛。
    static func similarity(_ a: String, _ b: String) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1 }
        if a.contains(b) || b.contains(a) {
            return 0.85 + 0.15 * Double(min(a.count, b.count)) / Double(max(a.count, b.count))
        }
        func bigrams(_ s: String) -> Set<String> {
            let chars = Array(s)
            if chars.count < 2 { return [s] }
            var out = Set<String>()
            for i in 0..<(chars.count - 1) { out.insert(String(chars[i...(i + 1)])) }
            return out
        }
        let ba = bigrams(a), bb = bigrams(b)
        if ba.isEmpty || bb.isEmpty { return 0 }
        return 2.0 * Double(ba.intersection(bb).count) / Double(ba.count + bb.count)
    }

    static func seasonNumber(in s: String) -> Int? {
        if let m = firstMatch(#"第([一二三四五六七八九十百千零\d]+)季"#, in: s) {
            return cnNumber(m)
        }
        if let m = firstMatch(#"(?i)\bseason\s*0*(\d{1,2})\b"#, in: s) { return Int(m) }
        if let m = firstMatch(#"\b[Ss]0*(\d{1,2})(?![0-9])"#, in: s) { return Int(m) }
        return nil
    }

    /// 集名集号：第X集/EPX/E X/纯数字。标题末数字组猜集已废弃（年份/体积误取）。
    static func episodeNumber(in s: String) -> Int? {
        if let m = firstMatch(#"第([一二三四五六七八九十百千零\d]+)[集话回]"#, in: s) {
            return cnNumber(m)
        }
        if let m = firstMatch(#"(?i)\bS\d{1,2}E0*(\d{1,4})\b"#, in: s) { return Int(m) }
        if let m = firstMatch(#"(?i)\bEP?\s*0*(\d{1,4})\b"#, in: s) { return Int(m)}
        let t = s.trimmingCharacters(in:.whitespaces)
        if !t.isEmpty, t.allSatisfy({ $0.isNumber}) { return Int(t)}
        return nil
    }

    private static func stripEpisodeTail(_ s: String) -> String {
        var out = s
        // 更新至第N集须整段先删，防只删集尾留「更新至」；EP 前禁英文字母，
        // 防误吃英文词尾 e+年份（Subtitle 2024→Subtitl）
        for pat in [#"\s*更新至\s*第?\s*\d+\s*[集话]?\s*$"#,
        #"\s*第?\s*\d+\s*[-~至]\s*\d+\s*[集话]\s*$"#,
        #"\s*\d+\s*[集话]全\s*$"#,
        #"\s*第[一二三四五六七八九十百千零\d]+[集话回]\s*$"#,
        #"(?i)(?<![A-Za-z])\s*EP?\s*\d{1,4}\s*$"#] {
            if let r = RegexCache.firstRange(pat, in: out) {
                out.removeSubrange(r)
            }
        }
        return out
    }

    /// 确定性集尾剥离（无正则）：「某剧 第11集」「某剧第11集」
    /// 「某剧 第十二集」→「某剧」；纯「第11集」前缀为空不剥。
    private static func stripEpisodeTailManual(_ s: String) -> String {
        var chars = Array(s)
        while let last = chars.last, last.isWhitespace { chars.removeLast() }
        guard let tail = chars.last, "集话回".contains(tail) else { return s }
        var i = chars.count - 2
        let digits: Set<Character> = Set("0123456789一二三四五六七八九十百千零")
        var sawDigit = false
        while i >= 0, digits.contains(chars[i]) { sawDigit = true; i -= 1 }
        guard sawDigit, i >= 0, chars[i] == "第" else { return s }
        let prefix = String(chars[..<i])
            .trimmingCharacters(in: .whitespaces)
        return prefix.isEmpty ? s : prefix
    }

    private static func stripSeason(_ s: String) -> String {
        var out = s
        for pat in [#"第[一二三四五六七八九十百千零\d]+季"#,
        #"(?i)\bseason\s*\d{1,2}\b"#,
        #"(?i)\bs\d{1,2}\b"#] {
            while let r = RegexCache.firstRange(pat, in: out) {
                out.removeSubrange(r)
            }
        }
        return out
    }

    private static func firstMatch(_ pattern: String, in s: String) -> String? {
        guard let regex = RegexCache.regex(pattern) else { return nil}
        let ns = s as NSString
        guard let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
        m.numberOfRanges > 1 else { return nil}
        return ns.substring(with: m.range(at: 1))
    }

    private static func cnNumber(_ s: String) -> Int? {
        if let n = Int(s) { return n}
        // 十一/二十三/一百零五 的简化解析（季/集号够用）
        var total = 0, current = 0
        for ch in s {
            if let d = cnDigits[ch], d < 10 { current = d}
            else if ch == "十" { total += (current == 0 ? 1 : current) * 10; current = 0}
            else if ch == "百" { total += (current == 0 ? 1 : current) * 100; current = 0}
            else if ch == "千" { total += (current == 0 ? 1 : current) * 1000; current = 0}
            else if ch == "零" { current = 0}
            else { return nil}
        }
        let v = total + current
        return v > 0 ? v : nil
    }
}

// MARK: - 宿主控制器（状态/加载/匹配一份）

@MainActor
final class DanmakuController: ObservableObject {
    @Published private(set) var items: [DanmakuItem] = []
    @Published private(set) var statusText = "未加载"
    @Published private(set) var sourceText = "无"
    @Published private(set) var isLoading = false
    @Published private(set) var candidates: [DanmakuAnime] = []
    @Published private(set) var matchedAnimeId: Int? = nil
    // 与 matchedAnimeId 成对：animeId 跨源不通用，面板勾选只认 id
    // 会把别源同 id 候选一并勾上（串台显示），勾选须 id+base 双对。
    @Published private(set) var matchedBase: String? = nil
    @Published var panelMessage: String? = nil
    @Published private(set) var searching = false
    @Published private(set) var searchResults: [DanmakuAnime] = []
    @Published private(set) var searchDone = false

    // 设置与旧 key 同源落盘，两页同状态；改一处两页生效
    @Published var isOn: Bool { didSet { UserDefaults.standard.set(isOn, forKey: "danmakuOn")}}
    @Published var fontSize: Double { didSet { UserDefaults.standard.set(fontSize, forKey: "danmakuSize")}}
    @Published var opacity: Double { didSet { UserDefaults.standard.set(opacity, forKey: "danmakuOpacity")}}
    @Published var filter: String { didSet { UserDefaults.standard.set(filter, forKey: "danmakuFilter")}}
    @Published var density: Int { didSet { UserDefaults.standard.set(density, forKey: "danmakuDensity")}} // 0低/1中/2高/3不限，上限见 densityCap（低10/中24/高48/不限80）
    @Published var speed: Double { didSet { UserDefaults.standard.set(speed, forKey: "danmakuSpeed")}}
    @Published var area: Int { didSet { UserDefaults.standard.set(area, forKey: "danmakuArea")}} // 0全屏/1上半/2上1/3
    @Published var fixedOn: Bool { didSet { UserDefaults.standard.set(fixedOn, forKey: "danmakuFixed")}}
    @Published var fixedToScroll: Bool { didSet { UserDefaults.standard.set(fixedToScroll, forKey: "danmakuFixedToScroll")}}
    @Published var delaySeconds: Double { didSet { UserDefaults.standard.set(delaySeconds, forKey: "danmakuDelay")}}
    @Published var laneMode: Int { didSet { UserDefaults.standard.set(laneMode, forKey: "danmakuLaneMode")}} // 0自动/1手动
    @Published var laneCountManual: Int { didSet { UserDefaults.standard.set(laneCountManual, forKey: "danmakuLaneCount")}}
    @Published var laneSpacing: Double { didSet { UserDefaults.standard.set(laneSpacing, forKey: "danmakuLaneSpacing")}}
    @Published var fontName: String { didSet { UserDefaults.standard.set(fontName, forKey: "danmakuFontName")}}
    @Published var bold: Bool { didSet { UserDefaults.standard.set(bold, forKey: "danmakuBold")}}
    @Published var preset: Int { didSet { UserDefaults.standard.set(preset, forKey: "danmakuPreset")}} // 0默认/1描边/2阴影
    @Published var strokeSize: Double { didSet { UserDefaults.standard.set(strokeSize, forKey: "danmakuStrokeSize")}}
    @Published var strokeColor: Int { didSet { UserDefaults.standard.set(strokeColor, forKey: "danmakuStrokeColor")}}
    @Published var shadowOffset: Double { didSet { UserDefaults.standard.set(shadowOffset, forKey: "danmakuShadowOffset")}}
    @Published var shadowSize: Double { didSet { UserDefaults.standard.set(shadowSize, forKey: "danmakuShadowSize")}}
    @Published var shadowColor: Int { didSet { UserDefaults.standard.set(shadowColor, forKey: "danmakuShadowColor")}}

    static let fontChoices: [(String, String)] = [
        ("", "系统"), ("PingFangSC-Regular", "苹方"), ("Heiti SC", "黑体"),
        ("Songti SC", "宋体"), ("Kaiti SC", "楷体"), ("Yuanti SC", "圆体"),
        ("Menlo", "Menlo"),
    ]
    static let colorChoices: [(String, Color)] = [
        ("黑", .black), ("白", .white), ("红", .red),
        ("蓝", .blue), ("绿", .green), ("黄", .yellow),
    ]
    func font(size: Double) -> Font {
        if fontName.isEmpty {
            return .system(size: size, weight: bold ? .bold : .medium)
        }
        return .custom(fontName, size: size).weight(bold ? .bold : .medium)
    }
    // 默认参数靠齐 Rex 面板：不透明度 0.6 / 字号 18 / 粗体开 /
    // 速度 1.0 / 手动 5 行。旧默认（0.85/14/关/0.8/自动12行）
    // 只在 init 一次性迁移里作比对基准，不再是现行默认。
    static let defaultOpacity = 0.6
    static let defaultFontSize = 18.0
    static let defaultSpeed = 1.0
    static let defaultLaneCount = 5
    static let defaultLaneSpacing = 5.0 // Rex 行间距 5（监工 08:46 FAIL：旧 4 未靠齐）
    func resetDisplaySettings() {
        fontSize = Self.defaultFontSize; opacity = Self.defaultOpacity
        density = 1; speed = Self.defaultSpeed; area = 1
        fixedOn = true; fixedToScroll = false; delaySeconds = 0
        laneMode = 1; laneCountManual = Self.defaultLaneCount; laneSpacing = Self.defaultLaneSpacing
        fontName = ""; bold = true; preset = 0
        strokeSize = 1; strokeColor = 0
        shadowOffset = 1; shadowSize = 2; shadowColor = 0
    }

    private(set) var queryTitle = ""
    private var episodeIndex = 0
    private var isLive = false
    private var providedURL: String? = nil
    private var lastKey = ""
    private var generation = 0
    private var searchGeneration = 0 // 手动搜索独立代次：连搜/切集/导入/选番后旧结果不得回写
    private var manualAnimeId: Int? = nil // 本会话手动选番，切集沿用换集
    private var manualBase: String? = nil // 手动选番命中源，与 manualAnimeId 成对，防跨源串台

    /// 旧默认→Rex 默认一次性迁移（版本键 danmakuDefaultsVersion）：
    /// 只迁「无 key」或「存值恰为旧默认」者，用户改过的存值一律保留；
    /// 恰为旧默认者与「手动设回旧默认/旧版重置过」不可区分，按未改过
    /// 处理（已知边界）。迁移结果写回 UserDefaults，设置页 @AppStorage
    /// 读同一 key 即一致（设置页已同步 Rex 默认 18.0/0.6）。版本键先行落盘防重复迁移：
    /// 迁完用户再改回旧默认也不会被二次覆盖。
    private static func migrateDefaultsOnce(_ d: UserDefaults) {
        let version = d.object(forKey: "danmakuDefaultsVersion") as? Int ?? 0
        guard version < 2 else { return }
        d.set(2, forKey: "danmakuDefaultsVersion")
        func migrateDouble(_ key: String, old: Double, new: Double) {
            guard let v = d.object(forKey: key) as? Double else {
                d.set(new, forKey: key); return
            }
            if abs(v - old) < 0.001 { d.set(new, forKey: key) }
        }
        if version < 1 {
            migrateDouble("danmakuSize", old: 14, new: defaultFontSize)
            migrateDouble("danmakuOpacity", old: 1.0, new: defaultOpacity) // 本宿主旧默认 1.0
            migrateDouble("danmakuSpeed", old: 0.8, new: defaultSpeed)
            if (d.object(forKey: "danmakuBold") as? Bool ?? false) == false {
                d.set(true, forKey: "danmakuBold")
            }
            // 行数成对迁：已手动选行数（laneMode=1）或改过行数者整对保留
            let oldMode = d.object(forKey: "danmakuLaneMode") as? Int ?? 0
            let oldCount = d.object(forKey: "danmakuLaneCount") as? Int ?? 12
            if oldMode == 0, oldCount == 12 {
                d.set(1, forKey: "danmakuLaneMode")
                d.set(defaultLaneCount, forKey: "danmakuLaneCount")
            }
        }
        // v2：行距 4→5 靠齐 Rex；已改过行距（非 4）者保留
        migrateDouble("danmakuLaneSpacing", old: 4, new: defaultLaneSpacing)
    }

    init() {
        let d = UserDefaults.standard
        Self.migrateDefaultsOnce(d)
        isOn = d.object(forKey: "danmakuOn") as? Bool ?? true
        fontSize = d.object(forKey: "danmakuSize") as? Double ?? Self.defaultFontSize
        opacity = d.object(forKey: "danmakuOpacity") as? Double ?? Self.defaultOpacity
        filter = d.string(forKey: "danmakuFilter") ?? ""
        density = d.object(forKey: "danmakuDensity") as? Int ?? 1
        speed = d.object(forKey: "danmakuSpeed") as? Double ?? Self.defaultSpeed // 1.0：滚动约8秒过屏（scrollDur=8/speed）
        area = d.object(forKey: "danmakuArea") as? Int ?? 1
        fixedOn = d.object(forKey: "danmakuFixed") as? Bool ?? true
        fixedToScroll = d.object(forKey: "danmakuFixedToScroll") as? Bool ?? false
        delaySeconds = d.object(forKey: "danmakuDelay") as? Double ?? 0
        laneMode = d.object(forKey: "danmakuLaneMode") as? Int ?? 1 // 默认手动行数（Rex 5 行）
        laneCountManual = d.object(forKey: "danmakuLaneCount") as? Int ?? Self.defaultLaneCount
        laneSpacing = d.object(forKey: "danmakuLaneSpacing") as? Double ?? Self.defaultLaneSpacing
        fontName = d.string(forKey: "danmakuFontName") ?? ""
        bold = d.object(forKey: "danmakuBold") as? Bool ?? true // 默认粗体开（Rex 口径）
        preset = d.object(forKey: "danmakuPreset") as? Int ?? 0
        strokeSize = d.object(forKey: "danmakuStrokeSize") as? Double ?? 1
        strokeColor = d.object(forKey: "danmakuStrokeColor") as? Int ?? 0
        shadowOffset = d.object(forKey: "danmakuShadowOffset") as? Double ?? 1
        shadowSize = d.object(forKey: "danmakuShadowSize") as? Double ?? 2
        shadowColor = d.object(forKey: "danmakuShadowColor") as? Int ?? 0
        // 内核面板改透明度/字号/区域即时生效（移植丢了观察者，补回）
        NotificationCenter.default.addObserver(
            forName: Notification.Name("DanmakuSettingsChanged"),
            object: nil, queue: .main) { [weak self] _ in
            let d = UserDefaults.standard
            self?.area = d.object(forKey: "danmakuArea") as? Int ?? 1
            self?.opacity = d.object(forKey: "danmakuOpacity") as? Double ?? Self.defaultOpacity
            self?.fontSize = d.object(forKey: "danmakuSize") as? Double ?? Self.defaultFontSize
        }
    }

    var episodeNumber: Int { episodeIndex + 1}
    var densityCap: Int { [10, 24, 48, 80][min(max(density, 0), 3)]} // 1.1.22 中=24 铺满上半屏（旧14只占顶部约4行）；不限硬上限80防卡顿。只改档位标定，不动用户已存档位/字号
    var areaFraction: Double { [1.0, 0.5, 0.34][min(max(area, 0), 2)]}

    /// 进页/切集调用。切内核不调（同 key 直接返回，不重下不丢手动导入）。
    func prepare(title: String, episodeIndex: Int, isLive: Bool, providedURL: String?,
                 identity: String = "") {
        // identity 带模块/剧/线路/集唯一键：同名同集号的不同剧不得共用 lastKey 串弹幕
        let key = "\(identity)|\(title)|\(episodeIndex)|\(isLive)|\(providedURL ?? "")"
        guard key != lastKey else { return}
        lastKey = key
        // P1-播5 手动选番只属于选番时那部剧：换剧（规范化剧名变）清掉，
        // 否则 B 剧 loadChain 优先拿 A 剧 manualAnimeId 串弹幕。
        // 不用 identity 判换剧：两宿主 identity 都含集号（App progressKey 含
        // episode、Views2 拼 curEp），切集必变，拿它清会误杀切集沿用。
        // 同名异剧规范化后相同、仍会沿用，与 memoryKey 同口径（已知边界）。
        if manualAnimeId != nil,
           DanmakuTitle.normalized(title) != DanmakuTitle.normalized(queryTitle) {
            manualAnimeId = nil
            manualBase = nil
        }
        queryTitle = title
        // 集号解析出 0（EP0 等）时宿主传 -1：钳到第 1 集，
        // 不让 episodeNumber=0 去取集/报「第 0 集」。
        self.episodeIndex = max(episodeIndex, 0)
        self.isLive = isLive
        self.providedURL = providedURL
        startLoad(skipProvided: false)
    }

    /// 面板「重新匹配」：清记忆与手动选番，跳过自带源重走搜索。
    func rematch() {
        UserDefaults.standard.removeObject(forKey: memoryKey)
        UserDefaults.standard.removeObject(forKey: memoryKey + ".base")
        manualAnimeId = nil
        manualBase = nil
        matchedAnimeId = nil
        matchedBase = nil
        startLoad(skipProvided: true)
    }

    func importURL(_ s: String) {
        let u = s.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !u.isEmpty else { return}
        generation += 1
        invalidateSearch(clearResults: false) // 导入后旧搜索不得覆盖导入状态
        let gen = generation
        isLoading = true
        panelMessage = nil
        Task {
            let loaded = await DanmakuLoader.load(urlString: u)
            guard gen == generation else { return}
            isLoading = false
            if loaded.isEmpty {
                panelMessage = "导入失败：地址拉不到或格式不对（须 XML/JSON 弹幕）"
            } else {
                items = loaded
                isOn = true
                sourceText = "手动导入"
                statusText = "已导入 \(loaded.count) 条"
                candidates = []
                // 在屏已是导入弹幕，旧匹配勾选须清，不冒充当前来源
                matchedAnimeId = nil
                matchedBase = nil
            }
        }
    }

    /// 作废进行中的手动搜索（切集/重新匹配/导入/选番时调用）：
    /// 旧 Task 回来时 gen 对不上直接丢弃，这里同步清 searching 防面板卡「搜索中」。
    private func invalidateSearch(clearResults: Bool) {
        searchGeneration += 1
        searching = false
        if clearResults {
            searchResults = []
            searchDone = false
        }
    }

    func search(keyword: String) {
        let kw = keyword.trimmingCharacters(in:.whitespaces)
        guard !kw.isEmpty else { return}
        searchGeneration += 1
        let gen = searchGeneration
        searching = true
        searchDone = false
        panelMessage = nil
        Task {
            // 原词优先，搜空再试清洗变体（尾巴/繁简/冒号副标题）
            var variants = [kw]
            for v in DanmakuTitle.searchKeywords(kw) where variants.contains(v) == false {
                variants.append(v)
            }
            var results: [DanmakuAnime]? = nil
            var seen = Set<String>()
            // 全变体都搜不截断：原词+searchKeywords 封顶 8 共至多 9 个，
            // prefix(8) 会截掉末位全名变体（监工 FAIL 实锤），手动路全量
            for v in variants {
                guard let hits = await DanmakuSearch.search(keyword: v) else { break }
                if results == nil { results = [] }
                for hit in hits where seen.insert("\(hit.base ?? "")|\(hit.id)").inserted {
                    results?.append(hit)
                }
            }
            guard gen == searchGeneration else { return }
            searching = false
            searchDone = true
            if let results {
                searchResults = results
                if results.isEmpty { panelMessage = "没搜到，换个剧名试试" }
            } else {
                searchResults = []
                panelMessage = "弹幕搜索源不可用（\(DanmakuSearch.lastSourceDescription)），可用导入地址"
            }
        }
    }

    /// 手动选番：记住（本会话切集沿用 + 按剧名落盘），立即取当前集。
    func pick(_ anime: DanmakuAnime) {
        manualAnimeId = anime.id
        manualBase = anime.base
        remember(anime)
        generation += 1
        invalidateSearch(clearResults: false) // 选番后旧搜索不得覆盖取集状态，列表保留
        let gen = generation
        isLoading = true
        panelMessage = nil
        Task {
            let ok = await loadFromAnime(anime, gen: gen, manual: true)
            if gen == generation {
                isLoading = false
                if !ok { panelMessage = "《\(anime.title)》第 \(episodeNumber) 集弹幕取不到（集数越界或为空）"}
            }
        }
    }

    private var memoryKey: String {
        "danmakuMatch." + DanmakuTitle.normalized(queryTitle)
    }

    /// animeId 与命中源成对落盘：只存 id 切集/重进会拿别源同 id 串台。
    private func remember(_ anime: DanmakuAnime) {
        UserDefaults.standard.set(anime.id, forKey: memoryKey)
        if let base = anime.base {
            UserDefaults.standard.set(base, forKey: memoryKey + ".base")
        } else {
            UserDefaults.standard.removeObject(forKey: memoryKey + ".base")
        }
    }

    private func startLoad(skipProvided: Bool) {
        generation += 1
        invalidateSearch(clearResults: true) // 切集/重新匹配：旧手动搜索结果作废
        let gen = generation
        items = []
        candidates = []
        matchedAnimeId = nil
        matchedBase = nil
        panelMessage = nil
        if isLive {
            isLoading = false
            sourceText = "无"
            statusText = "直播无弹幕"
            return
        }
        isLoading = true
        statusText = "弹幕匹配中…"
        sourceText = "匹配中"
        Task { await loadChain(gen: gen, skipProvided: skipProvided)}
    }

    private func loadChain(gen: Int, skipProvided: Bool) async {
        defer { if gen == generation { isLoading = false}}
        // 1) 源自带最高优先；自带为空不死等，落自动匹配（旧版恒 0 条主因之一）
        if !skipProvided, let u = providedURL, !u.isEmpty {
            let loaded = await DanmakuLoader.load(urlString: u)
            guard gen == generation else { return}
            if !loaded.isEmpty {
                items = loaded
                sourceText = "模块自带"
                statusText = "自带弹幕 \(loaded.count) 条"
                return
            }
            statusText = "自带弹幕为空，自动匹配中…"
        }
        // 2) 记住的番（手动纠正过）直取集
        let remembered = manualAnimeId
        ?? (UserDefaults.standard.object(forKey: memoryKey) as? Int)
        if let animeId = remembered {
            let rememberedBase = manualAnimeId != nil ? manualBase
            : UserDefaults.standard.string(forKey: memoryKey + ".base")
            let stub = DanmakuAnime(id: animeId, title: DanmakuTitle.searchKeyword(queryTitle),
            base: rememberedBase)
            if await loadFromAnime(stub, gen: gen, manual: manualAnimeId != nil) { return}
            guard gen == generation else { return}
            // 记住的取不到（集越界等）落搜索，不静默
        }
        // 3) 搜索多候选：轻清洗→强清洗→全名强清洗→去季→繁简→全名逐个回退，
        // 合并去重后判精确；无精确走包含/相似度兜底，模糊多候选列面板不上错番
        let variants = DanmakuTitle.searchKeywords(queryTitle)
        guard let keyword = variants.first else {
            statusText = "剧名为空，无法匹配"
            sourceText = "无"
            return
        }
        let targets = DanmakuTitle.normalizedTargets(queryTitle)
        var results: [DanmakuAnime] = []
        var seenKeys = Set<String>()
        var searchedAny = false
        for variant in variants.prefix(8) {
            guard let hits = await DanmakuSearch.search(keyword: variant) else {
                if searchedAny == false {
                    guard gen == generation else { return }
                    statusText = "无弹幕搜索源（\(DanmakuSearch.lastSourceDescription)）"
                    sourceText = "无"
                    return
                }
                break
            }
            searchedAny = true
            for hit in hits {
                let key = "\(hit.base ?? "")|\(hit.id)"
                if seenKeys.contains(key) == false {
                    seenKeys.insert(key)
                    results.append(hit)
                }
            }
            guard gen == generation else { return }
            if results.contains(where: { targets.contains(DanmakuTitle.normalized($0.title)) }) { break }
            // 30 条只在已有包含命中时早停，防噪音结果挡住后续干净变体
            if results.count >= 30, results.contains(where: {
                let n = DanmakuTitle.normalized($0.title)
                return n.isEmpty == false && targets.contains(where: { $0.contains(n) || n.contains($0) })
            }) { break }
        }
        guard gen == generation else { return }
        if results.isEmpty {
            statusText = "未匹配到《\(keyword)》"
            sourceText = "无"
            return
        }
        // 自动选定取集失败（集越界/为空）不死等：候选列面板点选。
        // 旧版三路都直接 return、candidates 为空，点「重新匹配」
        // 只会重复同一失败，用户无路可选别番。
        func offerCandidates(_ list: [DanmakuAnime]) {
            guard gen == self.generation else { return }
            self.candidates = Array(list.prefix(10))
            self.statusText = "自动匹配集弹幕取不到，点选候选"
            self.sourceText = "待选番"
        }
        let exact = results.filter { targets.contains(DanmakuTitle.normalized($0.title)) }
        if exact.count == 1 {
            if await loadFromAnime(exact[0], gen: gen, manual: false) {
                remember(exact[0])
            } else {
                offerCandidates([exact[0]] + results.filter {
                    $0.id != exact[0].id || $0.base != exact[0].base
                })
            }
            return
        }
        if exact.count > 1 {
            candidates = exact
            statusText = "多个同名候选，点选匹配"
            sourceText = "待选番"
            return
        }
        let contains = results.filter {
            let n = DanmakuTitle.normalized($0.title)
            return n.isEmpty == false
                && targets.contains(where: { n.contains($0) || $0.contains(n) })
        }
        if contains.count == 1,
        (contains[0].episodeCount ?? Int.max) >= episodeNumber {
            if await loadFromAnime(contains[0], gen: gen, manual: false) {
                remember(contains[0])
            } else {
                offerCandidates([contains[0]] + results.filter {
                    $0.id != contains[0].id || $0.base != contains[0].base
                })
            }
            return
        }
        // 相似度兜底：最佳 >= 0.80 且明显领先第二名、集数够才自动选
        let scored = results
            .map { anime in
                let n = DanmakuTitle.normalized(anime.title)
                let score = targets.map { DanmakuTitle.similarity(n, $0) }.max() ?? 0
                return (anime: anime, score: score)
            }
            .sorted { $0.score > $1.score }
        if let best = scored.first, best.score >= 0.80,
           scored.count == 1 || scored[1].score < best.score - 0.08,
           (best.anime.episodeCount ?? Int.max) >= episodeNumber {
            if await loadFromAnime(best.anime, gen: gen, manual: false) {
                remember(best.anime)
            } else {
                offerCandidates(scored.map { $0.anime })
            }
            return
        }
        candidates = Array(scored.prefix(10).map { $0.anime })
        statusText = "未精确匹配，点选候选"
        sourceText = "待选番"
    }

    private func loadFromAnime(_ anime: DanmakuAnime, gen: Int, manual: Bool) async -> Bool {
        guard let hit = await DanmakuSearch.episodeCommentURL(animeId: anime.id,
        episode: episodeNumber, base: anime.base) else {
            if gen == generation {
                statusText = "《\(anime.title)》无第 \(episodeNumber) 集弹幕"
                sourceText = "无"
            }
            return false
        }
        let loaded = await DanmakuLoader.load(urlString: hit.url)
        guard gen == generation else { return false}
        guard !loaded.isEmpty else {
            statusText = "《\(anime.title)》第 \(episodeNumber) 集弹幕为空"
            sourceText = "无"
            return false
        }
        items = loaded
        matchedAnimeId = anime.id
        matchedBase = anime.base
        candidates = []
        sourceText = manual ? "手动匹配" : "自动匹配"
        statusText = "已匹配《\(anime.title)》第 \(episodeNumber) 集 · \(loaded.count) 条"
        return true
    }
}

// MARK: - 渲染（宿主 overlay 一份）

struct DanmakuOverlay: View {
    @ObservedObject var controller: DanmakuController
    let currentTime: Double
    var isPlaying: Bool = true
    // 宿主真实倍速直传（0=未传）：effectiveRate 直传优先，宿主增量
    // 估算（rateEstimate）只作未传时的兜底，不再是主路径。
    var playbackRate: Double = 0
    @Environment(\.scenePhase) private var scenePhase
    // 宿主时钟整秒回调只是校时样本，渲染走连续时钟（见 interpolatedTime）；
    // seek 由宿主增量判别硬重置，缓冲大误差慢吸收不回跳。
    @State private var anchorTime: Double = 0
    // 连续时钟（抽搐真修）：宿主整秒回调只是校时样本，渲染位置必须是
    // 墙钟的连续函数——旧版校时把锚点瞬间跳 30% 误差（每秒一次位置阶跃，
    // 右侧进屏处最显眼）、插值恒按 1 倍速（倍速播放每秒硬重置/阶跃）、
    // 1.6 秒硬封顶冻结后跳。现：误差以
    // pendingErr 二阶连续修正吸收（位置/速度跨tick连续），软封顶渐慢不冻跳。
    // 倍速取 effectiveRate（宿主直传优先、估算兜底），非恒 1 倍速。
    @State private var rateEstimate: Double = 1
    @State private var pendingErr: Double = 0
    // 校时修正的起始速度（渲染位置/墙钟秒）：重锚时取 tick 前总速度
    // 偏差作新修正的初速，速度跨 tick 真连续（见 interpolatedTime）。
    @State private var correctionVel0: Double = 0
    // ResolvedText 缓存：每帧新建 Text+排版是卡顿大头，同一条只解析一次
    private struct TextKey: Hashable {
        // id 哈希代替全文字符串哈希：每帧每条查 2-3 次，长文本哈希是帧耗时大头
        let id: UUID; let fontSize: Double; let fontName: String
        let bold: Bool; let variant: Int; let colorValue: Int
    }
    private final class TextCache { var map: [TextKey: GraphicsContext.ResolvedText] = [:] }
    @State private var textCache = TextCache()
    @State private var anchorDate = Date()
    @State private var lastHostTime: Double? = nil
    @State private var lastHostDate = Date()
    @State private var laneBox = LaneBox()
    // 发热/低电量状态必须进 @State 并订阅系统通知：旧版 body 里直读
    // ProcessInfo，SwiftUI 不观察它——凉时进页后烧到 serious 仍不限帧、
    // 热时进页凉下来仍钉 30fps，降帧只在进页瞬间成立（退修实锤）。
    @State private var thermalState = ProcessInfo.processInfo.thermalState
    @State private var isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var frameInterval: Double? {
        if thermalState == .critical { return 1.0 / 20.0 }
        if isLowPower || thermalState == .serious { return 1.0 / 30.0 }
        return nil
    }
    private var effectiveRate: Double {
        playbackRate > 0 ? playbackRate : rateEstimate
    }
    // 顶栏避让（片C）：宿主 ignoresSafeArea 全屏挂载，固定首轨偏移
    // 横60/竖112 只在 safeTop≤58 时恰避开顶栏（顶栏公式三内核同：
    // paddingTop=max(12,safeTop+4)、高44）。改按真实 safeTop 算
    // 顶栏底+6 间距，与定值取大，标题区全宽不被首轨压。
    private var windowSafeArea: UIEdgeInsets {
        // 1 秒 TTL 缓存：layout 每帧调用，不逐帧扫 connectedScenes；
        // 旋转后最多 1 秒用旧 safe 值，避让带随即跟上
        if Date().timeIntervalSince(laneBox.safeCacheAt) < 1 {
            return laneBox.safeCache
        }
        let v = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first?.windows.first?.safeAreaInsets ?? .zero
        laneBox.safeCache = v
        laneBox.safeCacheAt = Date()
        return v
    }
    private func topLaneOffset(width: CGFloat, height: CGFloat) -> CGFloat {
        let base: CGFloat = width > height ? 60 : 112
        let barBottom = max(12, windowSafeArea.top + 4) + 44 + 6
        return max(base, barBottom)
    }
    // 轨道几何单源（layout 排轨与 body 避让裁剪共用，防两处 laneH 漂移）：
    // 自动模式口径不变（areaFraction 扣除 topOffset 后按自然行高取整）；
    // 手动模式设定行数必达（监工 13:19 FAIL：横屏上半 areaH=195、
    // topOffset=62、自然 laneH≈32.9，旧 min(手动, autoLanes) 把手动
    // 5 行封顶 4 轨）。手动放不下时 laneH 收至可用高/设定行数，
    // 先收行间距、再收字号上限 effFs，首轨 topOffset 不动
    // （标题/按钮避让不压）；字号下限 12（既有 effFs 下限）对应
    // laneH 下限 12*1.15*1.25=17.25，极端组合（手动 20 行+上 1/3）
    // 可用高/行数低于下限时保行数与可读下限、末轨越出
    // areaFraction 区域（已知边界，不再静默封顶行数）。
    // effFs 收缩只钳单条字号上限 cap=effFs*1.15，常规字号条
    // （size=25，横屏 fs≈19.4 < cap≈21.3）字号不变、只行距变密。
    private func laneGeometry(width: CGFloat, height: CGFloat)
        -> (laneH: Double, laneCount: Int, effFs: Double) {
        let areaH = height * controller.areaFraction
        let widthScale = min(max(width / 620, 0.9), 1.08)
        let naturalEffFs = min(max(controller.fontSize * widthScale, 12), 30)
        // 行间距滑杆 0...20 全程生效（旧版 max(spacing,5) 使 <5 无效）
        // laneH 按单条字号上限 effFs*1.15 算行高，大字号条不压相邻轨
        let naturalLaneH = max(naturalEffFs * 1.15 * 1.25, 16)
            + max(controller.laneSpacing, 0)
        let topOffset = topLaneOffset(width: width, height: height)
        let autoLanes = max(1, Int(max(areaH - topOffset, naturalLaneH)
                                   / naturalLaneH))
        guard controller.laneMode == 1 else {
            return (naturalLaneH, autoLanes, naturalEffFs)
        }
        let manual = max(controller.laneCountManual, 1)
        let fitLaneH = max(Double(areaH - topOffset), 0) / Double(manual)
        guard fitLaneH < naturalLaneH else {
            return (naturalLaneH, manual, naturalEffFs)
        }
        let laneH = max(fitLaneH, 12 * 1.15 * 1.25)
        // 先收间距：laneH 仍容得下自然字号行高时 effFs 不动；
        // 容不下才按 laneH 反推 effFs（间距收至 0），下限 12。
        let fontLaneH = max(naturalEffFs * 1.15 * 1.25, 16)
        let effFs = laneH >= fontLaneH ? naturalEffFs
            : max(laneH / (1.15 * 1.25), 12)
        return (laneH, manual, effFs)
    }
    private func interpolatedTime(at date: Date, rateOverride: Double? = nil) -> Double {
        // 后台冻结：不拿后台墙钟插值，回前台 onChange 重锚等校时
        if scenePhase != .active { return anchorTime }
        let rate = rateOverride ?? effectiveRate
        let elapsed = max(date.timeIntervalSince(anchorDate), 0)
        // 软封顶：宿主回调间隔约 1/倍速 秒，封顶随倍速缩放（0.5 倍速时
        // 回调间隔 2 秒，固定 1.6 秒封顶会每周期冻结 0.4 秒）；超封顶后
        // 速度指数衰减趋零（缓冲期不跑太远），不出现冻结边缘的硬停硬跳。
        // 封顶须大于宿主整秒回调的最大间隔（FS 宿主门控可达约 1.5 秒，
        // 主线程 hitch 还会再拖）：旧封顶 1.3 秒会在正常顺播里周期性
        // 触发减速、校时 tick 到达再加速，即「平滑滑突然抽搐」。
        // 超封顶衰减：位置量纲渐近 0.9 秒（见下 advance 式），缓冲期渐慢不停死。
        // 封顶/衰减全在位置秒量纲（自审P1）：旧版超封顶项是墙钟秒再乘
        // 倍速，渐近前移 (cap+1)*倍速，3倍速跑到视频前5.7秒剧透+过期。
        // 现封顶位置1.9秒+渐近0.9秒，tau随倍速缩放保封顶处速度连续，
        // 任意倍速长缓冲最多领先2.8位置秒。
        let cap = 1.9 / max(rate, 0.1)
        let advance = elapsed <= cap ? elapsed * rate
            : 1.9 + 0.9 * (1 - exp(-(elapsed - cap) * rate / 0.9))
        return anchorTime + advance + correction(at: elapsed)
    }
    // 校时修正（二阶连续）：c(t)=E(1-e^(-t/tau)) + b*t*e^(-t/tau)，
    // b=correctionVel0-E/tau。c(0)=0（位置零阶跃）、c'(0)=correctionVel0
    // （重锚时置为 tick 前总速度偏差，速度跨 tick 连续）、c(inf)=E。
    // 旧 smoothstep T=1.4 大于整秒 tick 间隔：tick 到达时导数未归零
    // （u≈0.71 处导数峰值附近），重锚后导数瞬间归零＝每秒一次速度
    // 阶跃（监工 FAIL）。tau=0.55（仿真扫参：对齐速度与速度波纹折中），E 钳 0.65*倍速、初速钳 0.85*倍速，
    // 总速度恒在 [0.15, 1.85]*倍速量级不回跳不停死（仿真脚本验证）。
    private func correction(at elapsed: Double) -> Double {
        let tau = 0.55
        let b = correctionVel0 - pendingErr / tau
        return pendingErr * (1 - exp(-elapsed / tau))
            + b * elapsed * exp(-elapsed / tau)
    }
    // 当前渲染总速度（位置秒/墙钟秒）：重锚前取样作新修正初速，
    // 含软封顶衰减段的速度亏空，缓冲恢复 tick 也不阶跃加速。
    private func renderVelocity(at date: Date, rateOverride: Double? = nil) -> Double {
        let rate = rateOverride ?? effectiveRate
        let elapsed = max(date.timeIntervalSince(anchorDate), 0)
        let cap = 1.9 / max(rate, 0.1)
        let effDeriv = elapsed <= cap ? rate
            : rate * exp(-(elapsed - cap) * rate / 0.9)
        let tau = 0.55
        let b = correctionVel0 - pendingErr / tau
        let corrDeriv = exp(-elapsed / tau)
            * (pendingErr / tau + b * (1 - elapsed / tau))
        return effDeriv + corrDeriv
    }

    var body: some View {
        // 功耗：低电量/serious 降 30fps、critical 降 20fps+密度减半；
        // 常态不设上限、跟随屏幕刷新率（ProMotion 120Hz 上 60 上限本身一顿一顿）。
        // frameInterval 读 @State，系统通知改状态即重建 TimelineView 生效。
        TimelineView(.animation(
            minimumInterval: frameInterval,
            paused: !controller.isOn || !isPlaying || scenePhase != .active)) { timeline in
            GeometryReader { geo in
                // 单调钳制：小幅回退（<0.75 秒，校时/时钟抖动）钳住不回跳；
                // 大幅回退不在此钳（真 seek/回前台重锚后须能落到新位置，
                // seek 判别与排轨重建在 handleHostTime 的 seekGen）。
                let rawT = isPlaying ? interpolatedTime(at: timeline.date) : anchorTime
                let t: Double = {
                    if isPlaying, let last = laneBox.clockLast,
                       rawT < last, last - rawT < 0.75 { return last }
                    laneBox.clockLast = rawT
                    return rawT
                }()
                let placed = layout(width: geo.size.width, height: geo.size.height, at: t)
                // Canvas 闭包非 MainActor 隔离：先快照 controller 设置，闭包内不直读 @MainActor 属性
                let cfgFontName = controller.fontName
                let cfgBold = controller.bold
                let cfgOpacity = controller.opacity
                let cfgPreset = controller.preset
                let cfgStrokeSize = controller.strokeSize
                let cfgStrokeColor = controller.strokeColor
                let cfgShadowColor = controller.shadowColor
                let cfgShadowSize = controller.shadowSize
                let cfgShadowOffset = controller.shadowOffset
                let cfgStrokeUIColor = DanmakuController.colorChoices[
                    min(max(cfgStrokeColor, 0), DanmakuController.colorChoices.count - 1)].1
                let cfgShadowUIColor = DanmakuController.colorChoices[
                    min(max(cfgShadowColor, 0), DanmakuController.colorChoices.count - 1)].1
                // 避让（片C核：旧 120×60/112 不够且近乎死代码）：
                // ①宽不够：顶栏右簇=AirPlay44+10+弹44+10+更多44=152，
                //   再加 trailing=max(12,safeRight+4)（横屏刘海侧约51），
                //   实际占右约164（竖）~203（横），120 只盖弹+更多。
                // ②高不够：旧裁剪高恰=首轨偏移，首轨文字本就在其下方，
                //   裁剪只碰描边上探，压右上按钮/片源独播标的首轨
                //   右段从未被裁。现 L 形避让区：全宽标题带（高=首轨
                //   偏移，动态 safeTop 见 topLaneOffset）+右簇向下延
                //   一轨高，首轨右段滑到避让边缘被裁、不压钮/独播标，
                //   其余轨不受影响。L 形单子路径走偶奇裁剪，两矩形
                //   重叠会偶奇抵消成不裁，故拼多边形不叠 rect。
                let topOff = topLaneOffset(width: geo.size.width, height: geo.size.height)
                // 避让延一轨高须与 layout 实际 laneH 同源：手动收缩后
                // 用自然 laneH 会多裁第二轨右段（laneGeometry 单源）
                let laneH = laneGeometry(width: geo.size.width,
                                         height: geo.size.height).laneH
                let avoidW = min(geo.size.width,
                                 max(12, windowSafeArea.right + 4) + 152 + 8)
                let avoidPath: Path = {
                    var p = Path()
                    let w = geo.size.width
                    p.move(to: .zero)
                    p.addLine(to: CGPoint(x: w, y: 0))
                    p.addLine(to: CGPoint(x: w, y: topOff + laneH))
                    p.addLine(to: CGPoint(x: w - avoidW, y: topOff + laneH))
                    p.addLine(to: CGPoint(x: w - avoidW, y: topOff))
                    p.addLine(to: CGPoint(x: 0, y: topOff))
                    p.closeSubpath()
                    return p
                }()
                Canvas { context, _ in
                    var clipPath = Path(CGRect(origin: .zero, size: geo.size))
                    clipPath.addPath(avoidPath)
                    var clipped = context
                    clipped.clip(to: clipPath, style: FillStyle(eoFill: true))
                    // 增量淘汰：整清会在一帧内重解析全部在屏文本造成卡帧，
                    // 只淘汰一半旧条目（字典序任意，热条目下帧重解析一条）
                    if textCache.map.count > 1200 {
                        for k in Array(textCache.map.keys.prefix(600)) {
                            textCache.map.removeValue(forKey: k)
                        }
                    }
                    for p in placed {
                        let font: Font = cfgFontName.isEmpty ? .system(size: p.fontSize, weight: cfgBold ? .bold : .medium) : .custom(cfgFontName, size: p.fontSize).weight(cfgBold ? .bold : .medium)
                        func resolved(_ variant: Int, _ colorValue: Int, _ make: () -> Text) -> GraphicsContext.ResolvedText {
                            let key = TextKey(id: p.item.id, fontSize: p.fontSize,
                                              fontName: cfgFontName, bold: cfgBold,
                                              variant: variant, colorValue: colorValue)
                            if let hit = textCache.map[key] { return hit }
                            let r = clipped.resolve(make())
                            textCache.map[key] = r
                            return r
                        }
                        let mainText = resolved(0, p.item.colorValue) {
                            Text(p.item.text).font(font).foregroundStyle(p.item.color)
                        }
                        // 黑边层只有默认预设画：描边/阴影预设不白解析一份
                        let darkText = cfgPreset != 0 ? mainText : resolved(1, 0) {
                            Text(p.item.text).font(font).foregroundStyle(Color.black)
                        }
                        // 描边/阴影/黑边不透明度为正文的 0.7 倍（封顶 0.85）：
                        // 轮廓弱于正文一档，不抢字（现行实现口径）。
                        var outline = clipped
                        outline.opacity = min(0.85, cfgOpacity * 0.7)
                        var main = clipped
                        main.opacity = cfgOpacity
                        if cfgPreset == 1, cfgStrokeSize > 0 {
                            // 描边预设：八方向偏移画描边色
                            let sc = cfgStrokeUIColor
                            let r = cfgStrokeSize
                            let strokeText = resolved(2, cfgStrokeColor) {
                                Text(p.item.text).font(font).foregroundStyle(sc)
                            }
                            for (dx, dy) in [(-r, 0.0), (r, 0.0), (0.0, -r), (0.0, r),
                                             (-r, -r), (r, -r), (-r, r), (r, r)] {
                                outline.draw(strokeText,
                                          at: CGPoint(x: p.x + dx, y: p.y + dy),
                                          anchor: .topLeading)
                            }
                        } else if cfgPreset == 2 {
                            // 阴影预设：位置/大小/颜色按设置
                            outline.addFilter(.shadow(color: cfgShadowUIColor,
                                                   radius: cfgShadowSize,
                                                   x: cfgShadowOffset,
                                                   y: cfgShadowOffset))
                        } else {
                            // 默认预设：单层偏移黑边，省离屏渲染
                            outline.draw(darkText,
                                      at: CGPoint(x: p.x + 1, y: p.y + 1),
                                      anchor: .topLeading)
                        }
                        if cfgPreset == 2 {
                            outline.opacity = cfgOpacity
                            outline.draw(mainText,
                                         at: CGPoint(x: p.x, y: p.y), anchor: .topLeading)
                        } else {
                            main.draw(mainText,
                                      at: CGPoint(x: p.x, y: p.y), anchor: .topLeading)
                        }
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(
            for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermalState = ProcessInfo.processInfo.thermalState
            NSLog("[Danmaku] thermal=%ld lowPower=%@ frameInterval=%@",
                  thermalState.rawValue, isLowPower ? "yes" : "no",
                  frameInterval.map { String(format: "%.3f", $0) } ?? "none")
        }
        .onReceive(NotificationCenter.default.publisher(
            for: Notification.Name.NSProcessInfoPowerStateDidChange)) { _ in
            isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            NSLog("[Danmaku] thermal=%ld lowPower=%@ frameInterval=%@",
                  thermalState.rawValue, isLowPower ? "yes" : "no",
                  frameInterval.map { String(format: "%.3f", $0) } ?? "none")
        }
        .onChange(of: playbackRate) { oldRate, newRate in
            // 切倍速重锚（自审P0）：onChange时playbackRate已是新值，
            // 旧版拿新倍速回算锚点以来整段elapsed，1->2倍速瞬间前跳
            // 约0.9秒、2->1后跳冻结。须用旧倍速算预测点再重锚；
            // 暂停中改倍速不插值；剩余误差与速度偏差承接不清零。
            // oldRate=0（宿主此前未直传）时旧有效倍速是 rateEstimate，
            // 必须显式传：传 nil 会走 effectiveRate，而 playbackRate
            // 已是新值，0->2 倍速仍拿新速回算整段 elapsed 前跳。
            let now = Date()
            if isPlaying {
                let elapsed = max(now.timeIntervalSince(anchorDate), 0)
                let oldEff = oldRate > 0 ? oldRate : rateEstimate
                let velBefore = renderVelocity(at: now, rateOverride: oldEff)
                anchorTime = interpolatedTime(at: now, rateOverride: oldEff)
                pendingErr -= correction(at: elapsed)
                let newEff = newRate > 0 ? newRate : rateEstimate
                let velCap = 0.85 * newEff
                correctionVel0 = min(max(velBefore - newEff, -velCap), velCap)
            }
            anchorDate = now
            lastHostTime = currentTime
            lastHostDate = now
        }
        .onChange(of: scenePhase) { _, phase in
            let now = Date()
            if phase == .active {
                // 回前台：锚到宿主最新时刻等整秒校时，不追赶后台时长
                anchorTime = currentTime
                laneBox.clockLast = nil
                laneBox.seekGen += 1
            } else {
                anchorTime = interpolatedTime(at: now)
                laneBox.clockLast = anchorTime
            }
            anchorDate = now
            pendingErr = 0
            correctionVel0 = 0
            lastHostTime = currentTime
            lastHostDate = now
        }
        .onChange(of: currentTime) { _, v in handleHostTime(v) }
        .onChange(of: isPlaying) { _, playing in
            let now = Date()
            if playing == false {
                anchorTime = interpolatedTime(at: now)
                laneBox.clockLast = anchorTime
            }
            pendingErr = 0
            correctionVel0 = 0
            anchorDate = now
            lastHostTime = currentTime
            lastHostDate = now
        }
        .onChange(of: controller.queryTitle + "|" + String(controller.episodeNumber)) { _, _ in
            // 切集/换剧：锚点与排轨全重置，不沿用上一集相位
            anchorTime = currentTime
            anchorDate = Date()
            lastHostTime = currentTime
            lastHostDate = Date()
            laneBox.laneById.removeAll()
            laneBox.lastTime = nil
            laneBox.itemsSignature = ""
            laneBox.assigned = []
            laneBox.layoutSignature = ""
            laneBox.clockLast = nil
            laneBox.seekGen += 1
            pendingErr = 0
            correctionVel0 = 0
        }
        .onAppear {
            anchorTime = currentTime
            anchorDate = Date()
            lastHostTime = currentTime
            lastHostDate = Date()
        }
    }

    // 宿主整秒校时（抽出 body 控 type-check 跨度，逻辑见内注释）
    private func handleHostTime(_ newValue: Double) {
            // 非有限宿主时刻不进校时：NaN 误差经钳制会变成
            // -0.65*倍速的假修正，整批弹幕无依据回退吸收。
            guard newValue.isFinite else { return }
            let now = Date()
            let predicted = interpolatedTime(at: now)
            let err = newValue - predicted
            let wallDelta = now.timeIntervalSince(lastHostDate)
            let isFirstTick = lastHostTime == nil
            let hostDelta = lastHostTime.map { newValue - $0 } ?? wallDelta
            lastHostTime = newValue
            lastHostDate = now
            // 倍速估计：宿主增量/墙钟增量吸附常用档位，只更新估计，
            // 不参与 seek 判别（判别见下方 seekLike）。
            var ratio: Double? = nil
            var snappedRate: Double? = nil
            if wallDelta > 0.25, wallDelta < 3, hostDelta > 0.05 {
                let r = hostDelta / wallDelta
                if r > 0.3, r < 3.4 {
                    ratio = r
                    let known = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
                    if let snap = known.min(by: { abs($0 - r) < abs($1 - r) }),
                       abs(snap - r) < 0.07 {
                        snappedRate = snap
                    }
                }
            }
            // 切倍速不靠猜：两宿主都直传 playbackRate，onChange 同帧
            // 重锚并更新 lastHostTime，正常切倍速到这里 err≈0。旧版
            // isRateChange 豁免按增量比吸附档位判，+1~2 秒小前跳 seek
            // 的增量比恰吸附到高倍速档被误判切倍速、慢吸收拖影
            // （监工 FAIL）。豁免删除：snappedRate 只更新倍速估计，
            // 不挡 seek 硬重置；真切倍速若 onRateChange 迟到一 tick，
            // 硬重置落点即宿主位置，下 tick 增量比自洽不再跳。
            // seek 与缓冲/回调延迟的判别看宿主增量而非误差本身：
            // 缓冲恢复时宿主增量远小于墙钟*倍速（位置没走那么多），
            // 按 |err| 硬重置会把弹幕整批回跳（中间断开/重播）——
            // |err|>3 也不例外：2.5/3 倍速长缓冲恢复 err 必超 3，
            // 旧版无条件硬重置整批回跳（监工 FAIL）。大误差无
            // seekLike 一律慢吸收，永不回跳；切集由 queryTitle
            // 变化重置、初始锚点=currentTime，不靠大误差兜底。
            // 前跳 seek：宿主增量比墙钟多走 >0.65。后跳 seek 只认
            // 宿主位置真倒退（阈值 -0.05）：顺播/缓冲宿主位置永不倒退，
            // 真倒退必是 seek（或循环/切集，另有重置路），故下方硬重置
            // 不再叠 |err|>0.65 门——预测本就落后（缓冲软封顶）时小后跳
            // err 可 ≤0.65，旧门会漏判：不落点、不递增 seekGen，
            // dropped 条目不复活、排轨按旧相位续排（漏判带一）。
            // 漏判带二（不可判、维持慢吸收）：后跳量 s≤wallDelta*倍速+0.05
            // 时 hostDelta 仍 ≥-0.05，与缓冲恢复观测量同构，无宿主 seek
            // 事件不可区分；1 倍速整秒 tick 下 s∈(0.65,约1.05] 不硬重置，
            // pendingErr 钳 0.65*倍速/tick 约两 tick 吸收，代价拖影数 tick、
            // 已上屏条按 start 右移回位、dropped 条不复活。放宽判据必把
            // 缓冲恢复误判回跳整批重建（删第三条判据同因），不放宽。
            let expectedDelta = wallDelta * effectiveRate
            // 自审P0：删第三条「推进35%却落后」判据——宿主整秒门控下
            // 中度缓冲恢复hostDelta恰为+1，与小后跳seek观测量同构，
            // 第三条把缓冲恢复误判后跳整批回跳重建。无宿主seek事件
            // 时只认真倒退/真前跳，大误差慢吸收永不回跳；小后跳
            // (hostDelta仍正)慢吸收对齐，代价数tick拖影，优于回跳。
            let seekLike = !isFirstTick && (hostDelta > expectedDelta + 0.65
                || hostDelta < -0.05)
            if isPlaying == false {
                // 暂停中 seek：直接落点，不拿插值预测吸收
                anchorTime = newValue
                anchorDate = now
                pendingErr = 0
                correctionVel0 = 0
                laneBox.clockLast = newValue
                laneBox.seekGen += 1
            } else if hostDelta < -0.05 || (abs(err) > 0.65 && seekLike) {
                // 真 seek：硬重置（真倒退无条件；前跳须 |err|>0.65，
                // 防整秒抖动/倍速估计误差把小误差误判 seek 整批重建）。
                // 倍速估计保留（seek 不改变倍速），单调钳制解除，
                // 排轨按 seek 代次历史重建。
                anchorTime = newValue
                anchorDate = now
                pendingErr = 0
                correctionVel0 = 0
                // seek增量比不是倍速证据，不写rateEstimate（自审P2）
                laneBox.clockLast = nil
                laneBox.seekGen += 1
            } else {
                // 顺播校时：锚点钉在当前预测点（位置零阶跃），误差交给
                // pendingErr 衰减吸收——旧版插值恒 1 倍速且以
                // hostDelta-wallDelta 判跳变，1.5 倍速每秒都被判 seek
                // 硬重置，是抽搐主因。锚点赋值在下方取样后执行。
                // 死区+增益：宿主样本带整秒门控/取整的系统性抖动
                // （Native 整数秒、Aether 整秒跨越+轮询相位），小误差
                // 全量追赶只会把抖动放大成速度波纹；<0.08 不追，
                // 其余只吸收七成，剩余下个 tick 再判。
                // 初速承接 tick 前总速度偏差（须在改锚点/pendingErr
                // 前取样）：速度跨 tick 连续，钳 0.85*倍速保总速度恒正。
                let velBefore = renderVelocity(at: now)
                anchorTime = predicted
                anchorDate = now
                let errCap = 0.65 * effectiveRate
                pendingErr = abs(err) < 0.08 ? 0
                    : min(max(err * 0.7, -errCap), errCap)
                let velCap = 0.85 * effectiveRate
                // 死区清误差须同步衰减初速（自审P2）：否则c(t)无依据
                // 先冲出约0.17*倍速秒再回落触发单调钳制冻结
                let velScale = abs(err) < 0.08 ? abs(err) / 0.08 : 1.0
                correctionVel0 = min(max(velBefore - effectiveRate, -velCap), velCap) * velScale
                // seek/大误差 tick 增量比不是倍速证据，不污染估计
                if !seekLike && abs(err) <= 0.65 {
                    if let snappedRate {
                        rateEstimate = snappedRate
                    } else if let ratio {
                        rateEstimate = rateEstimate * 0.5 + ratio * 0.5
                    }
                }
            }
    }

    private struct Placed: Identifiable {
        let item: DanmakuItem
        let x: CGFloat
        let y: CGFloat
        let fontSize: Double
        let isFixed: Bool
        var id: UUID { item.id }
    }

    /// 已定轨条目（帧间复用）：轨道/字号/真实文本宽/纵坐标定死，
    /// 每帧只按连续时钟算 x，不再全窗口重排重测。
    private struct Assigned {
        let item: DanmakuItem
        let lane: Int
        let fs: Double
        let textW: CGFloat
        let y: CGFloat
        let isFixed: Bool
        let start: Double // 实际入轨时刻，x/过期按此算
    }

    // 增量排轨（映匣口径）：条目进屏时定轨、终身不换轨；旧版每帧全窗口重排，
    // 旧条占轨挤掉新条且窗口滑动时轨道乱跳。盒子引用型，layout 内改不触发重绘。
    private final class LaneBox {
        var safeCache: UIEdgeInsets = .zero // windowSafeArea 1 秒 TTL 缓存
        var safeCacheAt = Date.distantPast
        var laneById: [UUID: Int] = [:]
        var startById: [UUID: Double] = [:] // 实际入轨时刻（迟到条从右缘进，不按 item.time pop-in）
        var droppedIds: Set<UUID> = [] // 同词去重/每秒上限/无轨/超上限丢弃，防每帧重判
        var lastTime: Double? = nil
        var lastLaneCount: Int = 0
        var itemsSignature: String = ""
        var clockLast: Double? = nil
        // seek 代次：宿主 onChange 判真 seek/暂停 seek/切集/回前台时
        // 递增，layout 只认代次变化做历史重建。旧版 layout 以帧间
        // 时刻差 >0.65 判 seek——主线程 hitch/掉帧超过 0.65 秒就误判，
        // 清分配按 item.time 重建，已上屏条整批跳位/被密度截断消失，
        // 即「中间断开」。hitch 后时刻差再大也只续排不重建。
        var seekGen: Int = 0
        var layoutSeekGen: Int = -1
        // 排轨结果缓存：有效期 [assignedFrom, assignedUntil)，
        // until = 下一条进屏时刻与已排条目最早过期时刻的较小者；
        // 期内帧只算 x（旧版每帧二分+建 Set+过滤字典+排序，帧耗时抖动）。
        var assigned: [Assigned] = []
        var assignedFrom: Double = 0
        var assignedUntil: Double = -1
        var layoutSignature: String = ""
        var styleSignature: String = ""
        var geometrySignature: String = ""
        // 真实文本宽缓存（NSString 实测）：旧版按字数×字号×0.95 估宽，
        // 英文/数字/emoji 宽估错数倍，速度与占轨全错位。
        var widthCache: [WidthKey: CGFloat] = [:]
        // 上一排轨的滚动时长：样式变化（尤其改速度）保进度重锚
        // 入轨时刻用，见 layout 的 preservedStarts。
        var lastScrollDur: Double = 0
        struct WidthKey: Hashable {
            let id: UUID; let fsTenths: Int; let fontName: String; let bold: Bool
        }
    }

    private func layout(width: CGFloat, height: CGFloat, at rawTime: Double) -> [Placed] {
        let items = controller.items
        guard controller.isOn, items.isEmpty == false, width > 0, height > 0 else { return [] }
        let currentTime = rawTime - controller.delaySeconds
        guard currentTime.isFinite else { return [] }
        let scrollDur = 8.0 / max(controller.speed, 0.1)
        let fixedDur = 4.0
        let widthScale = min(max(width / 620, 0.9), 1.08)
        // 轨道整体下移避开顶栏（标题+弹幕/更多按钮）：首轨在顶栏下方，
        // topOffset 不因手动行数收缩而动；手动设定行数必达、laneH
        // 收缩适配（laneGeometry 单源，自动模式口径不变）。
        // 顶/底固定与滚动共用同一 lane 网格（y=topOffset+lane*laneH），
        // 旧版底固定 y 按 areaH 反推、与同索引滚动行错位约 17pt，
        // 互斥判的不是同一行。
        // 首轨偏移与避让裁剪同源（topLaneOffset）：定值横60/竖112
        // 与真实顶栏底（safeTop 公式）取大，标题区全宽避让
        let topOffset = topLaneOffset(width: width, height: height)
        let geometry = laneGeometry(width: width, height: height)
        let effFs = geometry.effFs
        let laneH = geometry.laneH
        let laneCount = geometry.laneCount
        let words: [Substring] = controller.filter.isEmpty ? []
            : controller.filter.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces)[...] }
                .filter { $0.isEmpty == false }

        // 排轨缓存：几何/设置/源签名不变且时刻在有效期内，直接复用
        // 已定轨结果、每帧只算 x。有效期到下条进屏或最早过期为止，
        // 期间无新条、无过期，复用与全量重排结果恒等。
        let signature = "\(items.count)|\(items.first?.id.uuidString ?? "")"
        // topOffset 进几何签名：safeTop 变化（同宽高）会改首轨偏移
        // 与 autoLanes，不进签名时排轨缓存继续用旧 y、lane 超出
        // 新 laneCount 的条目第一遍被跳过且永不重入轨（整条消失）。
        let geometrySig = "\(Int(width.rounded()))|\(Int(height.rounded()))"
            + "|\(Int(topOffset.rounded()))"
        let styleSig = "\(controller.fontSize)|\(controller.speed)|\(controller.density)"
            + "|\(controller.area)|\(controller.fixedOn)|\(controller.fixedToScroll)"
            + "|\(controller.laneMode)|\(controller.laneCountManual)"
            + "|\(controller.laneSpacing)|\(controller.filter)|\(controller.fontName)"
            + "|\(controller.bold)|\(controller.delaySeconds)"
        // thermal critical 进排轨签名（不进 styleSig）：只失效缓存
        // 重算入轨上限（密度减半立即拦新入轨、已上屏不中途驱逐），
        // 不走历史重建复活 dropped。旧版不进任何签名，减半要等
        // 下条进屏/最早过期才生效，稀疏段可拖满一个滚动周期。
        let layoutSig = "\(signature)|\(geometrySig)|\(styleSig)"
            + "|\(thermalState == .critical)"
        func place(_ a: Assigned) -> Placed {
            if a.isFixed {
                return Placed(item: a.item, x: max((width - a.textW) / 2, 0),
                              y: a.y, fontSize: a.fs, isFixed: true)
            }
            // x 按实际入轨时刻算：迟到入轨的条从右缘进，不半路 pop-in。
            // 吸附物理像素网格：慢速滚动每帧位移不足 1pt，分数坐标
            // 让字形栅格化逐帧漂移闪烁（抽搐感），吸附后步进均匀。
            let progress = (currentTime - a.start) / scrollDur
            let rawX = width - CGFloat(progress) * (width + a.textW)
            let scale = UIScreen.main.scale
            return Placed(item: a.item,
                          x: (rawX * scale).rounded() / scale,
                          y: a.y, fontSize: a.fs, isFixed: false)
        }
        if laneBox.layoutSignature == layoutSig,
           laneBox.layoutSeekGen == laneBox.seekGen,
           currentTime >= laneBox.assignedFrom,
           currentTime < laneBox.assignedUntil {
            laneBox.lastTime = currentTime
            return laneBox.assigned.map(place)
        }

        // 历史重建仅 seek/切集/换源/首帧/几何/样式变化触发（timeJump 只认 seekGen/lastTime==nil）：
        // 清分配后按 item.time 位置还原在屏条目（historical 含
        // styleChanged，见下）。旧版样式变化只失效缓存不清分配，
        // x 按新 scrollDur 从 item.time 重算，整批跳变/消失。
        // 只认seekGen（自审P2）：帧间>3秒是长hitch/开关重开，
        // 走历史重建会整批消失；续排按t算x位置不错
        let timeJump = laneBox.layoutSeekGen != laneBox.seekGen
            || laneBox.lastTime == nil
        let sourceChanged = laneBox.itemsSignature != signature
        let styleChanged = laneBox.styleSignature.isEmpty == false
            && laneBox.styleSignature != styleSig
            && sourceChanged == false && timeJump == false
        // 几何变化（旋转）走历史重建按位置还原在屏条，dropped 一并清后按位置复活
        let geometryChanged = laneBox.geometrySignature.isEmpty == false
            && laneBox.geometrySignature != geometrySig
        // 样式变化走历史重建按位置还原（自审P1）：旧版清轨+迟到
        // >0.6s全drop，拖字号/行距滑杆整屏消失约一个滚动周期
        let historical = timeJump || sourceChanged || geometryChanged || styleChanged
        // 样式变化保进度（自审残留）：旧版历史重建一律 start=item.time，
        // 改速度后 x 按新 scrollDur 从 item.time 重算，已上屏整批
        // 跳位（加速跳左/减速跳右，迟到入轨条还多跳迟到量）。
        // 清分配前快照已定轨条目的进度，换算成新时长下的等效
        // 入轨时刻：start' = t - (t-start)/旧Dur*新Dur，位置连续；
        // 固定条时长不变、start 原样。seek/换源/旋转不保（按
        // item.time 位置还原才是对的），只认 styleChanged。
        var preservedStarts: [UUID: Double] = [:]
        if styleChanged, laneBox.lastScrollDur > 0 {
            let byId = Dictionary(items.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
            for (id, oldStart) in laneBox.startById {
                guard let it = byId[id] else { continue }
                if it.mode == 4 || it.mode == 5 {
                    preservedStarts[id] = oldStart
                } else {
                    preservedStarts[id] = currentTime
                        - (currentTime - oldStart) / laneBox.lastScrollDur * scrollDur
                }
            }
        }
        if historical || styleChanged {
            laneBox.laneById.removeAll()
            laneBox.startById.removeAll()
            laneBox.droppedIds.removeAll()
        }
        laneBox.lastTime = currentTime
        laneBox.layoutSeekGen = laneBox.seekGen
        laneBox.lastLaneCount = laneCount
        laneBox.itemsSignature = signature

        // 窗口向后多留 0.6s：迟到入轨条的过期是 start+dur（start 最多
        // 迟到 0.6s），按 item.time+dur 截窗会让它在左缘提前消失。
        let windowStart = currentTime - max(scrollDur, fixedDur) - 0.6
        var lo = 0, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if items[mid].time < windowStart { lo = mid + 1 } else { hi = mid }
        }
        var visible: [DanmakuItem] = []
        visible.reserveCapacity(min(items.count - lo, 256))
        var i = lo
        while i < items.count, items[i].time <= currentTime {
            let it = items[i]
            let isFixed = (it.mode == 4 || it.mode == 5) && controller.fixedToScroll == false
            let dur = isFixed ? fixedDur : scrollDur
            if currentTime < it.time + dur + 0.6,
               words.isEmpty || words.contains(where: { it.text.contains($0) }) == false {
                visible.append(it)
            }
            i += 1
        }
        // 顺播不截断work（已上屏旧条不中途消失）；历史重建先截最新
        // cap*2再入轨（自审P1）：旧版全窗口数百条测宽+O(n^2)去重后
        // 才截cap，seek落密集段单帧卡死。cap*2留去重/无轨余量。
        let histCap = max((thermalState == .critical
            ? max(controller.densityCap / 2, 1) : controller.densityCap) * 2, 1)
        let work = historical && visible.count > histCap
            ? Array(visible.suffix(histCap)) : visible
        let workIds = Set(work.map { $0.id })
        laneBox.laneById = laneBox.laneById.filter { workIds.contains($0.key) }
        laneBox.startById = laneBox.startById.filter { workIds.contains($0.key) }
        laneBox.droppedIds = laneBox.droppedIds.intersection(workIds)

        // 占用表：每轨最后一条滚动 placement（start/width，防追尾双判据
        // 只验最后一辆即可：离屏时刻随 start 单调，对最后一辆成立则对
        // 更早的自动成立）；另记每轨全部滚动/固定占用，固定入轨双避
        // （避固定存活期+避滚动跨度重叠期），新入轨滚动按固定真实
        // 宽度绕开（scrollOK）。
        var laneLast = [(start: Double, width: CGFloat)?](repeating: nil, count: laneCount)
        // 每轨全部滚动占用（自审P1）：固定入轨只查最后一辆会压更早
        // 正处中央的滚动条数秒；scrollOK查全部fixed，此处对称
        var scrollOccupants = [[(start: Double, width: CGFloat)]](repeating: [], count: laneCount)
        var fixedOccupants = [[(start: Double, width: CGFloat)]](repeating: [], count: laneCount)

        func fontSize(of it: DanmakuItem) -> Double {
            // 量化到 0.5pt：字号连续浮动会让文本/测宽缓存键每帧漂移全miss。
            // 上限钳到 effFs*1.15：源 size 大字号条旧版可达 30pt，
            // 与按 effFs 算的 laneH 不匹配、纵向压相邻轨。
            let cap = max(effFs * 1.15, 12)
            let raw = min(max(it.size * controller.fontSize / 25 * widthScale, 12), cap)
            return (raw * 2).rounded() / 2
        }
        func textWidth(of it: DanmakuItem, fs: Double) -> CGFloat {
            // 真实测宽并缓存（进屏时测一次、终身复用）：旧版字数×字号×0.95
            // 对英文/数字估宽近两倍，滚动速度、占轨、固定居中全错位。
            let key = LaneBox.WidthKey(id: it.id, fsTenths: Int((fs * 10).rounded()),
                                       fontName: controller.fontName,
                                       bold: controller.bold)
            if let hit = laneBox.widthCache[key] { return hit }
            let uiFont: UIFont
            if controller.fontName.isEmpty {
                uiFont = .systemFont(ofSize: fs, weight: controller.bold ? .bold : .medium)
            } else {
                uiFont = UIFont(name: controller.fontName, size: fs)
                    ?? .systemFont(ofSize: fs, weight: controller.bold ? .bold : .medium)
            }
            let w = ceil((it.text as NSString)
                .size(withAttributes: [.font: uiFont]).width) + 4
            if laneBox.widthCache.count > 2400 {
                for k in Array(laneBox.widthCache.keys.prefix(1200)) {
                    laneBox.widthCache.removeValue(forKey: k)
                }
            }
            laneBox.widthCache[key] = w
            return w
        }
        func isFixedItem(_ it: DanmakuItem) -> Bool {
            (it.mode == 4 || it.mode == 5) && controller.fixedToScroll == false
        }
        func occupy(_ it: DanmakuItem, lane: Int, start: Double, textW: CGFloat) {
            if isFixedItem(it) {
                fixedOccupants[lane].append((start, textW))
            } else {
                scrollOccupants[lane].append((start, textW))
                if laneLast[lane] == nil || start >= laneLast[lane]!.start {
                    laneLast[lane] = (start, textW)
                }
            }
        }
        func makeAssigned(_ it: DanmakuItem, lane: Int, fs: Double,
                          start: Double, textW: CGFloat) -> Assigned {
            Assigned(item: it, lane: lane, fs: fs, textW: textW,
                     y: topOffset + CGFloat(lane) * laneH,
                     isFixed: isFixedItem(it), start: start)
        }
        // 防追尾双判据（gap=laneH 距离量纲，替代旧 0.3s/24pt）：
        // ①尾距：前车尾巴进屏且留 gap，dt ≥ Dur*(wPrev+gap)/(W+wPrev)；
        // ②追尾：新车头在前车离屏时仍留 gap，
        //   dt ≥ Dur*(wNew+gap)/(W+wNew)（长条更快，只看前车宽度必追尾：
        //   W=852/Dur=10 前50后600 旧版 dt≥0.854 放行、t=5 重叠180pt，
        //   双判据要求 dt≥4.30）。
        func tailGapOK(_ cand: Int, start: Double) -> Bool {
            guard let last = laneLast[cand] else { return true }
            let need = scrollDur * Double(last.width + laneH) / Double(width + last.width)
            return start - last.start >= need
        }
        func scrollOK(_ cand: Int, start: Double, textW: CGFloat) -> Bool {
            guard tailGapOK(cand, start: start) else { return false }
            let need = scrollDur * Double(textW + laneH) / Double(width + textW)
            if let last = laneLast[cand], start - last.start < need { return false }
            // 绕固定：按固定真实跨度算本条与其水平重叠的时间窗，
            // 与固定存活期相交则换轨（旧版 30%-70% 中央窗近似，
            // 宽固定边缘仍叠、窄固定过度拒绝）。
            let v = Double(width + textW) / scrollDur
            for f in fixedOccupants[cand] {
                let fx1 = max((width - f.width) / 2, 0)
                let fx2 = fx1 + f.width
                let overlapStart = start + Double(width - fx2) / v
                let overlapEnd = start + Double(width + textW - fx1) / v
                if overlapStart < f.start + fixedDur, f.start < overlapEnd {
                    return false
                }
            }
            return true
        }

        var placed: [Assigned] = []
        // thermal critical 密度临时减半（不写回设置，恢复自动还原）
        let densityCap = thermalState == .critical
            ? max(controller.densityCap / 2, 1) : controller.densityCap
        placed.reserveCapacity(min(work.count, densityCap))
        var assignedCount = 0
        // 第一遍：已定轨条目重建占用并出图（轨道终身不变）
        for it in work {
            guard let lane = laneBox.laneById[it.id], lane < laneCount else { continue }
            if isFixedItem(it), controller.fixedOn == false { continue }
            let start = laneBox.startById[it.id] ?? it.time
            let dur = isFixedItem(it) ? fixedDur : scrollDur
            guard currentTime < start + dur else { continue }
            let fs = fontSize(of: it)
            let textW = textWidth(of: it, fs: fs)
            occupy(it, lane: lane, start: start, textW: textW)
            assignedCount += 1
            placed.append(makeAssigned(it, lane: lane, fs: fs, start: start, textW: textW))
        }
        // 第二遍：新条入轨。历史重建 start=item.time 按位置还原，
        // 样式变化已定轨条用 preservedStarts 保进度；顺播
        // start=入轨时刻从右缘进，迟到 >0.6s 直接丢
        // （过期不补播）。无轨/超密度上限/固定关闭一律丢弃记 dropped，
        // 不再每帧重试。顺播每帧入轨预算 4、测宽预算 12，余下下一帧
        // （pending 使排轨缓存只活一帧），爆发不卡帧。
        var recentTexts: [(text: String, start: Double)] = placed.map {
            ($0.item.text, $0.start)
        }
        var startsLastSecond = placed.filter { $0.start > currentTime - 1 }.count
        var admittedThisFrame = 0
        var measuredThisFrame = 0
        var pendingBudget = false
        for it in work where laneBox.laneById[it.id] == nil && laneBox.droppedIds.contains(it.id) == false {
            let start = preservedStarts[it.id]
                ?? (historical ? it.time : currentTime)
            let dur = isFixedItem(it) ? fixedDur : scrollDur
            if historical {
                // 历史重建只还原仍在屏的，窗口多留的 0.6s 过期条不复活。
                // 过期按实际 start 判：保进度条 start≠item.time，
                // 加速后 item.time+新Dur 可已过期而条目仍在屏中段。
                if currentTime >= start + dur {
                    laneBox.droppedIds.insert(it.id); continue
                }
            } else if currentTime - it.time > 0.6 {
                laneBox.droppedIds.insert(it.id); continue
            }
            if historical == false, admittedThisFrame >= 4 {
                pendingBudget = true; break
            }
            // 同词去重（3 秒窗）+ 每秒起播上限 10：密集段不糊成一片
            if recentTexts.contains(where: { $0.text == it.text && start - $0.start < 3 && $0.start <= start }) {
                laneBox.droppedIds.insert(it.id); continue
            }
            // 每秒/密度上限只拦顺播新入轨；历史重建是位置还原不是起播，
            // 按旧到新填 cap 会把刚进屏的新条挤掉，重建后统一截最新。
            if historical == false, start > currentTime - 1, startsLastSecond >= 10 {
                laneBox.droppedIds.insert(it.id); continue
            }
            if historical == false, assignedCount >= densityCap {
                laneBox.droppedIds.insert(it.id); continue
            }
            if isFixedItem(it), controller.fixedOn == false {
                laneBox.droppedIds.insert(it.id); continue
            }
            // 先找轨后测宽：滚动条所有轨尾距都不满足则不测宽直接丢
            if isFixedItem(it) == false,
               (0..<laneCount).contains(where: { tailGapOK($0, start: start) }) == false {
                laneBox.droppedIds.insert(it.id); continue
            }
            if historical == false, measuredThisFrame >= 12 {
                pendingBudget = true; break
            }
            measuredThisFrame += 1
            let fs = fontSize(of: it)
            let textW = textWidth(of: it, fs: fs)
            var lane: Int? = nil
            if isFixedItem(it) {
                // 固定双避但只避真实重叠期：避同轨固定存活期、避已上屏
                // 滚动与固定跨度的水平重叠期（下方 busyScroll）；旧版
                // 双向互斥要求整轨 4 秒无滚动，密集源固定几乎永不显示。
                // 新入轨滚动按固定真实宽度绕开（scrollOK）。
                let order = it.mode == 5 ? Array(0..<laneCount)
                    : Array((0..<laneCount).reversed())
                for cand in order {
                    let busyFixed = fixedOccupants[cand].contains {
                        start < $0.start + fixedDur && $0.start < start + fixedDur
                    }
                    // 同轨已上屏滚动与固定跨度重叠期相交也不入（旧版固定
                    // 到达后压滚动数秒）；无空轨则丢，不叠字
                    var busyScroll = false
                    for occ in scrollOccupants[cand] {
                        let v = Double(width + occ.width) / scrollDur
                        let fx1 = Double(max((width - textW) / 2, 0))
                        let fx2 = fx1 + Double(textW)
                        let oStart = occ.start + (Double(width) - fx2) / v
                        let oEnd = occ.start + (Double(width + occ.width) - fx1) / v
                        if oStart < start + fixedDur && start < oEnd {
                            busyScroll = true; break
                        }
                    }
                    if busyFixed == false && busyScroll == false { lane = cand; break }
                }
            } else {
                // 稳定哈希散布起点（旧版 id.hashValue 每进程随机种子，
                // 重启后轨位全变）：FNV-1a over UUID 字符串
                var hash: UInt64 = 14695981039346656037
                for byte in it.id.uuidString.utf8 {
                    hash = (hash ^ UInt64(byte)) &* 1099511628211
                }
                let startLane = Int(hash % UInt64(laneCount))
                for k in 0..<laneCount {
                    let cand = (startLane + k) % laneCount
                    if scrollOK(cand, start: start, textW: textW) {
                        lane = cand
                        break
                    }
                }
            }
            guard let lane else {
                laneBox.droppedIds.insert(it.id); continue
            }
            recentTexts.append((it.text, start))
            if start > currentTime - 1 { startsLastSecond += 1 }
            admittedThisFrame += 1
            laneBox.laneById[it.id] = lane
            laneBox.startById[it.id] = start
            occupy(it, lane: lane, start: start, textW: textW)
            assignedCount += 1
            placed.append(makeAssigned(it, lane: lane, fs: fs, start: start, textW: textW))
        }
        // 历史重建超密度上限：重建瞬间保留最新 cap 条（此时尚未上屏，
        // 不是中途驱逐）；被截条记 dropped 不再入轨。顺播 placed
        // 本就 ≤cap（入轨时拦），已上屏条永不被截。
        if historical, placed.count > densityCap {
            let kept = Array(placed.sorted { $0.start < $1.start }
                .suffix(densityCap))
            let keptIds = Set(kept.map { $0.item.id })
            for a in placed where keptIds.contains(a.item.id) == false {
                laneBox.laneById.removeValue(forKey: a.item.id)
                laneBox.startById.removeValue(forKey: a.item.id)
                laneBox.droppedIds.insert(a.item.id)
            }
            placed = kept
        }
        // 固定条目最后画（压在滚动之上）
        let ordered = placed.filter { $0.isFixed == false } + placed.filter { $0.isFixed }
        // 写排轨缓存：有效期到下条进屏/最早过期（先到者），期内帧只算 x；
        // 有预算待入轨条目时只活一帧，下一帧继续入轨不迟到过期。
        var nlo = 0, nhi = items.count
        while nlo < nhi {
            let mid = (nlo + nhi) / 2
            if items[mid].time <= currentTime { nlo = mid + 1 } else { nhi = mid }
        }
        let nextStart = nlo < items.count ? items[nlo].time : Double.infinity
        let minExpiry = ordered.map {
            $0.start + ($0.isFixed ? fixedDur : scrollDur)
        }.min() ?? Double.infinity
        laneBox.assigned = ordered
        laneBox.assignedFrom = currentTime
        laneBox.assignedUntil = pendingBudget
            ? min(nextStart, minExpiry, currentTime + 0.017)
            : min(nextStart, minExpiry)
        laneBox.layoutSignature = layoutSig
        laneBox.styleSignature = styleSig
        laneBox.geometrySignature = geometrySig
        laneBox.lastScrollDur = scrollDur
        return ordered.map(place)
    }
}
// MARK: - 面板（宿主一份，两页同规格同顺序）

struct DanmakuPanel: View {
    @ObservedObject var controller: DanmakuController
    var onClose: () -> Void
    @State private var keyword = ""
    @State private var importText = ""

    var body: some View {
        ZStack(alignment:.trailing) {
            Color.black.opacity(0.35).ignoresSafeArea()
            .onTapGesture { onClose()}
            VStack(alignment:.leading, spacing: 14) {
                HStack {
                    Text("弹幕").font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { onClose()} label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.8))
                    }
                }
                panelScroll
            }
            .padding(18)
            .padding(.bottom, 34)
            .frame(width: min(320, UIScreen.main.bounds.width - 48))
            .frame(maxHeight:.infinity)
            .background(.regularMaterial) // 面板层统一 regular，与播放面板同材质
        }
        .transition(.move(edge:.trailing).combined(with:.opacity))
        .onAppear {
            if keyword.isEmpty { keyword = DanmakuTitle.searchKeyword(controller.queryTitle)}
        }
    }

    private var panelScroll: some View {
        ScrollView {
            VStack(alignment:.leading, spacing: 12) {
                Toggle("弹幕开关", isOn: $controller.isOn).foregroundStyle(.white)
                Text("当前 \(controller.items.count) 条 · \(controller.sourceText)")
                .font(.caption).foregroundStyle(.white.opacity(0.7))
                Text(controller.isLoading ? "匹配中…" : controller.statusText)
                .font(.caption).foregroundStyle(.white.opacity(0.7))
                if let msg = controller.panelMessage {
                    Text(msg).font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Text("字号").foregroundStyle(.white)
                    Slider(value: $controller.fontSize, in: 11...24, step: 1)
                    Text("\(Int(controller.fontSize))").foregroundStyle(.white)
                    .font(.caption.monospacedDigit())
                }
                HStack {
                    Text("不透明度").foregroundStyle(.white)
                    Slider(value: $controller.opacity, in: 0.3...1, step: 0.05)
                    Text("\(Int((controller.opacity * 100).rounded()))%").foregroundStyle(.white)
                    .font(.caption.monospacedDigit())
                }
                pickerRow("密度", selection: $controller.density,
                labels: ["低", "中", "高", "不限"])
                pickerRow("速度", selection: speedBinding,
                labels: ["0.5×", "0.75×", "1×", "1.25×", "1.5×"])
                pickerRow("区域", selection: $controller.area,
                labels: ["全屏", "上半", "上1/3"])
                Toggle("顶部/底部固定弹幕", isOn: $controller.fixedOn)
                .foregroundStyle(.white)
                Toggle("固定弹幕转滚动", isOn: $controller.fixedToScroll)
                .foregroundStyle(.white)
                sliderRow("延迟显示", value: $controller.delaySeconds,
                          range: -10...10, step: 0.5,
                          text: String(format: "%.1f秒", controller.delaySeconds))
                pickerRow("行数", selection: $controller.laneMode,
                labels: ["自动", "手动"])
                if controller.laneMode == 1 {
                    sliderRow("弹幕行数",
                              value: Binding(
                                get: { Double(controller.laneCountManual) },
                                set: { controller.laneCountManual = Int($0) }),
                              range: 1...20, step: 1,
                              text: "\(controller.laneCountManual)")
                }
                sliderRow("行间距", value: $controller.laneSpacing,
                          range: 0...20, step: 1,
                          text: "\(Int(controller.laneSpacing))")
                sliderRow("基础速度", value: $controller.speed,
                          range: 0.5...2, step: 0.05,
                          text: String(format: "%.2f×", controller.speed))
                HStack(spacing: 8) {
                    Text("字体").foregroundStyle(.white)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(FontLibraryStore.shared.allChoices,
                                    id: \.0) { choice in
                                Button(choice.1) {
                                    controller.fontName = choice.0
                                }
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(controller.fontName == choice.0
                                ? Theme.accent : Color.white.opacity(0.12),
                                in: Capsule())
                            }
                        }
                        .horizontalScrollSnapLayout()
                    }
                    .horizontalScrollSnap()
                }
                Toggle("粗体", isOn: $controller.bold)
                .foregroundStyle(.white)
                pickerRow("预设", selection: $controller.preset,
                labels: ["默认", "描边", "阴影"])
                if controller.preset == 1 {
                    sliderRow("描边大小", value: $controller.strokeSize,
                              range: 0...4, step: 0.5,
                              text: String(format: "%.1f", controller.strokeSize))
                    colorRow("描边颜色", selection: $controller.strokeColor)
                }
                if controller.preset == 2 {
                    sliderRow("阴影位置", value: $controller.shadowOffset,
                              range: 0...6, step: 0.5,
                              text: String(format: "%.1f", controller.shadowOffset))
                    sliderRow("阴影大小", value: $controller.shadowSize,
                              range: 0...8, step: 0.5,
                              text: String(format: "%.1f", controller.shadowSize))
                    colorRow("阴影颜色", selection: $controller.shadowColor)
                }
                Button("重置弹幕设置") { controller.resetDisplaySettings() }
                .foregroundStyle(.orange)
                TextField("过滤关键词（逗号分隔）", text: $controller.filter)
                .textFieldStyle(.roundedBorder)
                Divider().overlay(Color.white.opacity(0.2))
                HStack {
                    TextField("搜索弹幕（剧名）", text: $keyword)
                    .textFieldStyle(.roundedBorder)
                    Button(controller.searching ? "搜索中" : "搜索") {
                        controller.search(keyword: keyword)
                    }
                    .foregroundStyle(.white)
                    .disabled(controller.searching)
                }
                if controller.searching { ProgressView().tint(.white)}
                if controller.searchResults.isEmpty {
                    ForEach(controller.candidates) { anime in
                        animeRow(anime)
                    }
                }
                ForEach(controller.searchResults) { anime in
                    animeRow(anime)
                }
                if controller.searchDone, controller.searchResults.isEmpty,
                controller.candidates.isEmpty {
                    Text("无结果时检查猫源弹幕源配置；也可用下方导入地址。")
                    .font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                Button("重新匹配") { controller.rematch()}
                .foregroundStyle(.white)
                Divider().overlay(Color.white.opacity(0.2))
                TextField("导入弹幕地址（XML/JSON）", text: $importText)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("导入弹幕") { controller.importURL(importText)}
                .foregroundStyle(.white)
            }
        }
    }

    private var speedBinding: Binding<Int> {
        let steps = [0.5, 0.75, 1.0, 1.25, 1.5]
        return Binding(
        get: { steps.indices.min(by: { abs(steps[$0] - controller.speed) < abs(steps[$1] - controller.speed) }) ?? 2},
        set: { controller.speed = steps[min(max($0, 0), steps.count - 1)]})
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, step: Double,
                           text: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.white)
            Slider(value: value, in: range, step: step)
            Text(text).foregroundStyle(.white)
            .font(.caption.monospacedDigit())
        }
    }

    private func colorRow(_ title: String, selection: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.white)
            ForEach(Array(DanmakuController.colorChoices.enumerated()),
                    id: \.offset) { idx, choice in
                Button(choice.0) { selection.wrappedValue = idx }
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selection.wrappedValue == idx
                ? Theme.accent : Color.white.opacity(0.12),
                in: Capsule())
            }
        }
    }

    private func pickerRow(_ title: String, selection: Binding<Int>, labels: [String]) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.white)
            ForEach(Array(labels.enumerated()), id: \.offset) { idx, label in
                Button(label) { selection.wrappedValue = idx}
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selection.wrappedValue == idx
                ? Theme.accent : Color.white.opacity(0.12),
                in: Capsule())
            }
        }
    }

    private func animeRow(_ anime: DanmakuAnime) -> some View {
        Button {
            controller.pick(anime)
        } label: {
            HStack {
                VStack(alignment:.leading, spacing: 2) {
                    Text(anime.title).foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    let sub = [anime.typeDescription,
                    anime.episodeCount.map { "\($0) 集"}]
                    .compactMap { $0}.joined(separator: " · ")
                    if !sub.isEmpty {
                        Text(sub).font(.caption).foregroundStyle(.white.opacity(0.6))
                    }
                }
                Spacer()
                if controller.matchedAnimeId == anime.id,
                   controller.matchedBase == anime.base {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(controller.matchedAnimeId == anime.id
                        && controller.matchedBase == anime.base
            ? Theme.accent : Color.white.opacity(0.12),
            in: RoundedRectangle(cornerRadius: Theme.Radius.m))
        }
    }
}

extension View {
    // 横向 chips 滚动吸附（朋友原版面板依赖，iOS 17 scrollTarget）
    func horizontalScrollSnap() -> some View {
        scrollTargetBehavior(.viewAligned)
    }
    func horizontalScrollSnapLayout() -> some View {
        scrollTargetLayout()
    }
}
