import Foundation
import SwiftUI

// MARK: - 弹幕（宿主层一份状态，两内核共用）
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
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
        let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return []}
        return parse(data)
    }

    static func parse(_ data: Data) -> [DanmakuItem] {
        let text = String(data: data, encoding:.utf8) ?? ""
        var items: [DanmakuItem] = []
        // Bilibili/danmu_api XML: <d p="time,mode,size,color,...">text</d>
        let pattern = #"<d p="([\d.]+),(\d+),([\d.]+),(\d+)[^"]*">([^<]*)</d>"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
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
        if out.contains("&#"), let regex = try? NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|\d+);"#) {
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

    private static func getJSON(_ urlString: String, timeout: TimeInterval) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        if urlString.contains("127.0.0.1:") { CatNode.authorize(&req) }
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

    /// 全部弹幕 API 基址（面板顺序：用户 API 在前、内置弹幕在后），去重。
    /// 猫 Node 刚起时 setting 可能还没好，失败隔 1.5 秒重试一次。
    static func bases() async -> [String] {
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

    /// 搜索关键词：去「· 集名」后缀、括号注、清晰度/语种词、集数尾巴；保留季标记。
    static func searchKeyword(_ raw: String) -> String {
        var s = raw.components(separatedBy: "·").first ?? raw
        s = s.components(separatedBy: " - ").first ?? s
        // 显式 [(String, String)]：首项曾写成单个 String 的异构数组，Swift 类型推断必挂（片A P0）
        let bracketPairs: [(String, String)] = [("【", "】"), ("[", "]"), ("(", ")"), ("（", "）")]
        for pair in bracketPairs {
            while let a = s.range(of: pair.0), let b = s.range(of: pair.1),
            a.lowerBound < b.upperBound {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        let noise = ["4K", "2160P", "1080P", "720P", "蓝光", "超清", "高清", "原画",
        "国语", "粤语", "中字", "字幕", "无删减", "完整版", "HDR", "杜比"]
        for w in noise { s = s.replacingOccurrences(of: w, with: " ")}
        s = stripEpisodeTail(s)
        // 尾随年份（剧名含年份搜不到番剧源条目）
        if let r = s.range(of: #"\s*(19|20)\d{2}\s*$"#, options:.regularExpression) {
            s.removeSubrange(r)
        }
        return s.split(whereSeparator: { $0.isWhitespace}).joined(separator: " ")
        .trimmingCharacters(in:.whitespaces)
    }

    /// 比对用规范形：小写、去标点空格，季标记统一成 sN（第二季/S02/Season 2 同形）。
    static func normalized(_ raw: String) -> String {
        var s = searchKeyword(raw).lowercased()
        if let season = seasonNumber(in: s) {
            s = stripSeason(s) + "s\(season)"
        }
        return String(s.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E7F
        })
    }

    static func seasonNumber(in s: String) -> Int? {
        if let m = firstMatch(#"第([一二三四五六七八九十\d]+)季"#, in: s) {
            return cnNumber(m)
        }
        if let m = firstMatch(#"(?i)\bseason\s*0*(\d{1,2})\b"#, in: s) { return Int(m) }
        if let m = firstMatch(#"\b[Ss]0*(\d{1,2})(?![0-9])"#, in: s) { return Int(m) }
        return nil
    }

    /// 集名集号：第X集/EPX/E X/纯数字。标题末数字组猜集已废弃（年份/体积误取）。
    static func episodeNumber(in s: String) -> Int? {
        if let m = firstMatch(#"第([一二三四五六七八九十百\d]+)[集话回]"#, in: s) {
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
        for pat in [#"\s*第[一二三四五六七八九十百\d]+[集话回]\s*$"#,
        #"(?i)\s*EP?\s*\d{1,4}\s*$"#] {
            if let r = out.range(of: pat, options:.regularExpression) {
                out.removeSubrange(r)
            }
        }
        return out
    }

    private static func stripSeason(_ s: String) -> String {
        var out = s
        for pat in [#"第[一二三四五六七八九十\d]+季"#,
        #"(?i)\bseason\s*\d{1,2}\b"#,
        #"(?i)\bs\d{1,2}\b"#] {
            while let r = out.range(of: pat, options:.regularExpression) {
                out.removeSubrange(r)
            }
        }
        return out
    }

    private static func firstMatch(_ pattern: String, in s: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil}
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
    @Published var panelMessage: String? = nil
    @Published private(set) var searching = false
    @Published private(set) var searchResults: [DanmakuAnime] = []
    @Published private(set) var searchDone = false

    // 设置与旧 key 同源落盘，两页同状态；改一处两页生效
    @Published var isOn: Bool { didSet { UserDefaults.standard.set(isOn, forKey: "danmakuOn")}}
    @Published var fontSize: Double { didSet { UserDefaults.standard.set(fontSize, forKey: "danmakuSize")}}
    @Published var opacity: Double { didSet { UserDefaults.standard.set(opacity, forKey: "danmakuOpacity")}}
    @Published var filter: String { didSet { UserDefaults.standard.set(filter, forKey: "danmakuFilter")}}
    @Published var density: Int { didSet { UserDefaults.standard.set(density, forKey: "danmakuDensity")}} // 0低/1中/2高/3不限，上限见 densityCap（中约十余条，照 Rex 录屏口径调低）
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
            return .system(size: size, weight: bold ? .bold : .regular)
        }
        return .custom(fontName, size: size).weight(bold ? .bold : .regular)
    }
    func resetDisplaySettings() {
        fontSize = 14; opacity = 1; density = 1; speed = 0.8; area = 1
        fixedOn = true; fixedToScroll = false; delaySeconds = 0
        laneMode = 0; laneCountManual = 12; laneSpacing = 4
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

    init() {
        let d = UserDefaults.standard
        isOn = d.object(forKey: "danmakuOn") as? Bool ?? true
        fontSize = d.object(forKey: "danmakuSize") as? Double ?? 14
        opacity = d.object(forKey: "danmakuOpacity") as? Double ?? 1
        filter = d.string(forKey: "danmakuFilter") ?? ""
        density = d.object(forKey: "danmakuDensity") as? Int ?? 1
        speed = d.object(forKey: "danmakuSpeed") as? Double ?? 0.8 // 默认中等偏稳：滚动约10秒过屏
        area = d.object(forKey: "danmakuArea") as? Int ?? 1
        fixedOn = d.object(forKey: "danmakuFixed") as? Bool ?? true
        fixedToScroll = d.object(forKey: "danmakuFixedToScroll") as? Bool ?? false
        delaySeconds = d.object(forKey: "danmakuDelay") as? Double ?? 0
        laneMode = d.object(forKey: "danmakuLaneMode") as? Int ?? 0
        laneCountManual = d.object(forKey: "danmakuLaneCount") as? Int ?? 12
        laneSpacing = d.object(forKey: "danmakuLaneSpacing") as? Double ?? 4
        fontName = d.string(forKey: "danmakuFontName") ?? ""
        bold = d.object(forKey: "danmakuBold") as? Bool ?? true
        preset = d.object(forKey: "danmakuPreset") as? Int ?? 0
        strokeSize = d.object(forKey: "danmakuStrokeSize") as? Double ?? 1
        strokeColor = d.object(forKey: "danmakuStrokeColor") as? Int ?? 0
        shadowOffset = d.object(forKey: "danmakuShadowOffset") as? Double ?? 1
        shadowSize = d.object(forKey: "danmakuShadowSize") as? Double ?? 2
        shadowColor = d.object(forKey: "danmakuShadowColor") as? Int ?? 0
        NotificationCenter.default.addObserver(forName: Notification.Name("DanmakuSettingsChanged"), object: nil, queue: .main) { [weak self] _ in
            let d = UserDefaults.standard
            self?.area = d.object(forKey: "danmakuArea") as? Int ?? 1
            self?.opacity = d.object(forKey: "danmakuOpacity") as? Double ?? 1
            self?.fontSize = d.object(forKey: "danmakuSize") as? Double ?? 14
        }
    }

    var episodeNumber: Int { episodeIndex + 1}
    var densityCap: Int { [8, 14, 28, 60][min(max(density, 0), 3)]} // 中=14约十余条不铺满；不限也硬上限60防卡顿。档位标定，用户选的档位索引不动
    var areaFraction: Double { [1.0, 0.5, 0.34][min(max(area, 0), 2)]}

    /// 进页/切集调用。切内核不调（同 key 直接返回，不重下不丢手动导入）。
    func prepare(title: String, episodeIndex: Int, isLive: Bool, providedURL: String?,
                 identity: String = "") {
        // identity 带模块/剧/线路/集唯一键：同名同集号的不同剧不得共用 lastKey 串弹幕
        let key = "\(identity)|\(title)|\(episodeIndex)|\(isLive)|\(providedURL ?? "")"
        guard key != lastKey else { return}
        lastKey = key
        queryTitle = title
        self.episodeIndex = episodeIndex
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
            let results = await DanmakuSearch.search(keyword: kw)
            guard gen == searchGeneration else { return}
            searching = false
            searchDone = true
            if let results {
                searchResults = results
                if results.isEmpty { panelMessage = "没搜到，换个剧名试试"}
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
        // 3) 搜索：规范化精确相等才自动选；模糊多候选列面板等点选，不上错番
        let keyword = DanmakuTitle.searchKeyword(queryTitle)
        guard !keyword.isEmpty else {
            statusText = "剧名为空，无法匹配"
            sourceText = "无"
            return
        }
        guard let results = await DanmakuSearch.search(keyword: keyword) else {
            guard gen == generation else { return}
            statusText = "无弹幕搜索源（\(DanmakuSearch.lastSourceDescription)）"
            sourceText = "无"
            return
        }
        guard gen == generation else { return}
        if results.isEmpty {
            statusText = "未匹配到《\(keyword)》"
            sourceText = "无"
            return
        }
        let target = DanmakuTitle.normalized(queryTitle)
        let exact = results.filter { DanmakuTitle.normalized($0.title) == target}
        if exact.count == 1 {
            if await loadFromAnime(exact[0], gen: gen, manual: false) {
                remember(exact[0])
            }
            return
        }
        if exact.count > 1 {
            candidates = exact
            statusText = "多个同名候选，点选匹配"
            sourceText = "待选番"
            return
        }
        // 无精确：唯一包含关系且集数够才自动选，其余待选
        let contains = results.filter {
            let n = DanmakuTitle.normalized($0.title)
            return n.contains(target) || target.contains(n)
        }
        if contains.count == 1,
        (contains[0].episodeCount ?? Int.max) >= episodeNumber {
            if await loadFromAnime(contains[0], gen: gen, manual: false) {
                remember(contains[0])
            }
            return
        }
        candidates = Array(results.prefix(10))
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
    // 宿主时钟整秒回调，本地锚点插值+30fps节流，消除1秒一跳的卡顿感；暂停停插值防飘移。
    // seek 对应：currentTime 跳变即重置 anchorTime/anchorDate（见 onChange），
    // layout 无状态、二分窗口按新时间重算，旧弹幕不残留。
    // 插值封顶 1.6 秒：seek 后缓冲/卡顿期 Aether 仍报 isPlaying=true 且整秒回调停发，
    // 无封顶会按墙钟跑到目标点之后数秒、回调恢复再回跳（未来弹幕闪现+旧弹幕重现）；
    // 正常回调间隔约1秒，封顶不影响顺播。拖动 scrubbing 期宿主停发回调同理冻结在+1.6。
    @State private var anchorTime: Double = 0
    // ResolvedText 缓存：每帧新建 Text+排版是卡顿大头，同一条只解析一次
    private struct TextKey: Hashable {
        let id: UUID; let fontSize: Double; let fontName: String
        let bold: Bool; let variant: Int; let colorValue: Int
    }
    private final class TextCache { var map: [TextKey: GraphicsContext.ResolvedText] = [:] }
    @State private var textCache = TextCache()
    @State private var anchorDate = Date()
    private func interpolatedTime(at date: Date) -> Double {
        anchorTime + min(max(date.timeIntervalSince(anchorDate), 0), 1.6)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !controller.isOn || !isPlaying)) { timeline in
            GeometryReader { geo in
                let t = isPlaying ? interpolatedTime(at: timeline.date) : anchorTime
                let placed = layout(width: geo.size.width, height: geo.size.height, at: t)
                Canvas { context, _ in
                    if textCache.map.count > 400 { textCache.map.removeAll() }
                    let fontNameSnapshot = controller.fontName
                    let boldSnapshot = controller.bold
                    for p in placed {
                        let font = controller.font(size: p.fontSize)
                        func resolved(_ variant: Int, _ colorValue: Int, _ make: () -> Text) -> GraphicsContext.ResolvedText {
                            let key = TextKey(id: p.item.id, fontSize: p.fontSize,
                                              fontName: fontNameSnapshot, bold: boldSnapshot,
                                              variant: variant, colorValue: colorValue)
                            if let hit = textCache.map[key] { return hit }
                            let r = context.resolve(make())
                            textCache.map[key] = r
                            return r
                        }
                        let mainText = resolved(0, p.item.colorValue) {
                            Text(p.item.text).font(font).foregroundStyle(p.item.color)
                        }
                        let darkText = resolved(1, 0) {
                            Text(p.item.text).font(font).foregroundStyle(Color.black)
                        }
                        var main = context
                        main.opacity = controller.opacity
                        if controller.preset == 1, controller.strokeSize > 0 {
                            // 描边预设：八方向偏移画描边色
                            let sc = DanmakuController.colorChoices[
                                min(max(controller.strokeColor, 0),
                                    DanmakuController.colorChoices.count - 1)].1
                            let r = controller.strokeSize
                            for (dx, dy) in [(-r, 0.0), (r, 0.0), (0.0, -r), (0.0, r),
                                             (-r, -r), (r, -r), (-r, r), (r, r)] {
                                main.draw(resolved(2, controller.strokeColor) {
                                              Text(p.item.text).font(font).foregroundStyle(sc)
                                          },
                                          at: CGPoint(x: p.x + dx, y: p.y + dy),
                                          anchor: .topLeading)
                            }
                        } else if controller.preset == 2 {
                            // 阴影预设：位置/大小/颜色按设置
                            let shc = DanmakuController.colorChoices[
                                min(max(controller.shadowColor, 0),
                                    DanmakuController.colorChoices.count - 1)].1
                            main.addFilter(.shadow(color: shc,
                                                   radius: controller.shadowSize,
                                                   x: controller.shadowOffset,
                                                   y: controller.shadowOffset))
                        } else {
                            // 默认预设：单层偏移黑边，省离屏渲染
                            main.draw(darkText,
                                      at: CGPoint(x: p.x + 1, y: p.y + 1),
                                      anchor: .topLeading)
                        }
                        main.draw(mainText,
                                  at: CGPoint(x: p.x, y: p.y), anchor: .topLeading)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: currentTime) { _, newValue in
            // 平滑校时：整秒回调与插值预测差<0.6s只吸收30%，不整段回跳（一顿一顿主因）；
            // seek/切集大跳变才硬重置。anchorDate 不动，保持相位连续。
            let predicted = interpolatedTime(at: Date())
            let err = newValue - predicted
            if abs(err) > 0.6 {
                anchorTime = newValue
                anchorDate = Date()
            } else {
                anchorTime += err * 0.3
            }
        }
        .onChange(of: isPlaying) { _, playing in
            if playing {
                anchorDate = Date()
            } else {
                anchorTime = interpolatedTime(at: Date()) // 暂停冻结同样封顶，卡顿后暂停不把跑偏时间锁死
                anchorDate = Date()
            }
        }
        .onAppear { anchorTime = currentTime; anchorDate = Date()}
    }

    private struct Placed: Identifiable {
        let item: DanmakuItem
        let x: CGFloat
        let y: CGFloat
        let fontSize: Double
        var id: UUID { item.id}
    }

    private func layout(width: CGFloat, height: CGFloat, at rawTime: Double) -> [Placed] {
        let items = controller.items
        guard controller.isOn, !items.isEmpty, width > 0, height > 0 else { return []}
        let currentTime = rawTime - controller.delaySeconds // 延迟显示：正数晚出
        let scrollDur = 8.0 / max(controller.speed, 0.1)
        let fixedDur = 4.0
        let areaH = height * controller.areaFraction
        let effFs = min(max(25 * controller.fontSize / 25 * min(max(width / 430, 1), 1.6), 13), 34)
        let laneH = max(effFs * 1.35, 18) + controller.laneSpacing
        let autoLanes = max(1, Int(areaH / laneH))
        let laneCount = controller.laneMode == 1
            ? min(max(controller.laneCountManual, 1), autoLanes) : autoLanes
        let words: [Substring] = controller.filter.isEmpty ? []
            : controller.filter.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces)[...] }
                .filter { !$0.isEmpty }

        // 可见窗口二分定位，不全表 filter
        let windowStart = currentTime - max(scrollDur, fixedDur)
        var lo = 0, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if items[mid].time < windowStart { lo = mid + 1} else { hi = mid}
        }
        var visible: [DanmakuItem] = []
        visible.reserveCapacity(min(items.count - lo, 256))
        var i = lo
        while i < items.count, items[i].time <= currentTime {
            let it = items[i]
            let isFixed = (it.mode == 4 || it.mode == 5) && !controller.fixedToScroll
            let dur = isFixed ? fixedDur : scrollDur
            if currentTime < it.time + dur,
            words.isEmpty || !words.contains(where: { it.text.contains($0)}) {
                visible.append(it)
            }
            i += 1
        }

        // 只排最新 cap*4 条：全窗口每帧 60fps 重排是卡顿大头（密弹幕窗口可达数百条）；
        // 最新窗口内排轨仍防重叠、哈希起点铺满区域，绘制再 suffix(cap)
        let work = visible.suffix(max(controller.densityCap * 4, controller.densityCap))
        var placed: [Placed] = []
        placed.reserveCapacity(work.count)
        let widthScale = min(max(width / 430, 1), 1.6)
        // 每条以自身 id 哈希为起点环形找空轨：均匀铺满区域且窗口滑动时轨道不乱跳
        var laneFreeAt = [Double](repeating: -1, count: laneCount) // 滚动轨：尾部进屏时刻
        var topLaneFreeAt = [Double](repeating: -1, count: laneCount)
        var bottomLaneFreeAt = [Double](repeating: -1, count: laneCount)
        for it in work {
            let fs = min(max(it.size * controller.fontSize / 25 * widthScale, 13), 34)
            let textW = CGFloat(it.text.count) * CGFloat(fs) * 0.95 + 8
            if (it.mode == 5 || it.mode == 4) && !controller.fixedToScroll {
                guard controller.fixedOn else { continue}
                let isTop = it.mode == 5
                // 直接改对应数组，避免每条固定弹幕整表拷贝 lane 数组
                let lane: Int?
                if isTop {
                    lane = topLaneFreeAt.firstIndex(where: { $0 <= it.time })
                    if let lane { topLaneFreeAt[lane] = it.time + fixedDur }
                } else {
                    lane = bottomLaneFreeAt.firstIndex(where: { $0 <= it.time })
                    if let lane { bottomLaneFreeAt[lane] = it.time + fixedDur }
                }
                guard let lane else { continue }
                let y = isTop
                ? CGFloat(lane) * laneH + 4
                : max(areaH - CGFloat(lane + 1) * laneH, 0)
                placed.append(Placed(item: it, x: max((width - textW) / 2, 0), y: y, fontSize: fs))
            } else {
                // 同轨后条等前条尾部进屏才进（防重叠/追尾），满轨丢弃不叠字
                // 从游标起环形找空轨，弹幕均匀铺满整个区域高度
                var lane: Int? = nil
                let startLane = abs(it.id.hashValue) % laneCount
                for k in 0..<laneCount {
                    let cand = (startLane + k) % laneCount
                    if laneFreeAt[cand] <= it.time { lane = cand; break }
                }
                guard let lane else { continue }
                let travel = Double(width + textW)
                laneFreeAt[lane] = it.time + scrollDur * Double(textW) / travel + 0.3
                let progress = (currentTime - it.time) / scrollDur
                let x = width - CGFloat(progress) * (width + textW)
                placed.append(Placed(item: it, x: x,
                y: CGFloat(lane) * laneH + 4, fontSize: fs))
            }
        }
        // 密度上限保留最新条目：旧版取最旧 cap 条全挤左边缘退出区，新弹幕永不进屏（真机录屏）
        return Array(placed.suffix(controller.densityCap))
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
                            Text("透明度").foregroundStyle(.white)
                            Slider(value: $controller.opacity, in: 0.3...1, step: 0.1)
                            Text(String(format: "%.1f", controller.opacity)).foregroundStyle(.white)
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
                                    ForEach(DanmakuController.fontChoices,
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
                            }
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
            .padding(18)
            .frame(width: min(320, UIScreen.main.bounds.width - 48))
            .frame(maxHeight:.infinity)
            .background(.ultraThinMaterial)
        }
        .transition(.move(edge:.trailing).combined(with:.opacity))
        .onAppear {
            if keyword.isEmpty { keyword = DanmakuTitle.searchKeyword(controller.queryTitle)}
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
                if controller.matchedAnimeId == anime.id {
                    Image(systemName: "checkmark").foregroundStyle(.white)
                }
            }
            .padding(12)
            .background(controller.matchedAnimeId == anime.id
            ? Theme.accent : Color.white.opacity(0.12),
            in: RoundedRectangle(cornerRadius: Theme.Radius.m))
        }
    }
}
