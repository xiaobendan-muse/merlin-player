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
                items.append(DanmakuItem(time: t, text: txt, color: color(c), mode: mode, size: size))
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
                    color: color(c), mode: mode, size: 25))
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

// MARK: - danmu_api 搜索（基址来自猫源 Node config 的 danmuSearchUrl）

struct DanmakuAnime: Identifiable {
    let id: Int
    let title: String
    var episodeCount: Int? = nil
    var typeDescription: String? = nil
}

enum DanmakuSearch {
    /// 基址不可用（猫 Node 未起/未配）返回 nil，调用方须明说原因，不静默 0 条。
    /// Node 刚起时 config 可能还没好，失败隔 1.5 秒重试一次。
    static func baseURL() async -> String? {
        for attempt in 0...1 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000)}
            guard let url = URL(string: "http://127.0.0.1:9988/config"),
            let (data, resp) = try? await URLSession.shared.data(from: url),
            (resp as? HTTPURLResponse)?.statusCode == 200,
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue}
            let video = obj["video"] as? [String: Any]
            var s = ((video?["danmuSearchUrl"] as? String) ?? (obj["danmuSearchUrl"] as? String))?
            .trimmingCharacters(in:.whitespacesAndNewlines)
            while s?.hasSuffix("/") == true { s?.removeLast()}
            if let s, s.hasPrefix("http") { return s}
            return nil // config 拿到了但没配弹幕源，重试无意义
        }
        return nil
    }

    /// 返回 nil = 基址不可用；空数组 = 搜了没结果。两者面板文案不同，不许混。
    static func search(keyword: String) async -> [DanmakuAnime]? {
        guard let base = await baseURL() else { return nil}
        var comps = URLComponents(string: "\(base)/api/v2/search/anime")
        // urlQueryAllowed 不编码 &/=，剧名含 & 会截断 keyword，必须走 queryItems
        comps?.queryItems = [URLQueryItem(name: "keyword", value: keyword)]
        guard let url = comps?.url,
        let (data, resp) = try? await URLSession.shared.data(from: url),
        (resp as? HTTPURLResponse)?.statusCode == 200,
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let arr = obj["animes"] as? [[String: Any]] else { return []}
        return arr.compactMap { o in
            guard let id = (o["animeId"] as? NSNumber)?.intValue,
            let t = o["animeTitle"] as? String else { return nil}
            return DanmakuAnime(id: id, title: t,
            episodeCount: (o["episodeCount"] as? NSNumber)?.intValue,
            typeDescription: o["typeDescription"] as? String)
        }
    }

    /// 集列表先按集名里的集号对位（第X集/EPX），对不上再按索引；越界返回 nil，
    /// 不回退第 1 集（旧版越界播第 1 集弹幕，错集静默上屏）。
    static func episodeCommentURL(animeId: Int, episode: Int) async -> (url: String, episodeId: Int)? {
        guard let base = await baseURL(),
        let url = URL(string: "\(base)/api/v2/bangumi/\(animeId)"),
        let (data, resp) = try? await URLSession.shared.data(from: url),
        (resp as? HTTPURLResponse)?.statusCode == 200,
        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let bangumi = obj["bangumi"] as? [String: Any],
        let eps = bangumi["episodes"] as? [[String: Any]], !eps.isEmpty else { return nil}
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
    @Published var density: Int { didSet { UserDefaults.standard.set(density, forKey: "danmakuDensity")}} // 0低15/1中30/2高60/3不限
    @Published var speed: Double { didSet { UserDefaults.standard.set(speed, forKey: "danmakuSpeed")}}
    @Published var area: Int { didSet { UserDefaults.standard.set(area, forKey: "danmakuArea")}} // 0全屏/1上半/2上1/3
    @Published var fixedOn: Bool { didSet { UserDefaults.standard.set(fixedOn, forKey: "danmakuFixed")}}

    private(set) var queryTitle = ""
    private var episodeIndex = 0
    private var isLive = false
    private var providedURL: String? = nil
    private var lastKey = ""
    private var generation = 0
    private var searchGeneration = 0 // 手动搜索独立代次：连搜/切集/导入/选番后旧结果不得回写
    private var manualAnimeId: Int? = nil // 本会话手动选番，切集沿用换集

    init() {
        let d = UserDefaults.standard
        isOn = d.object(forKey: "danmakuOn") as? Bool ?? true
        fontSize = d.object(forKey: "danmakuSize") as? Double ?? 15
        opacity = d.object(forKey: "danmakuOpacity") as? Double ?? 1
        filter = d.string(forKey: "danmakuFilter") ?? ""
        density = d.object(forKey: "danmakuDensity") as? Int ?? 1
        speed = d.object(forKey: "danmakuSpeed") as? Double ?? 1
        area = d.object(forKey: "danmakuArea") as? Int ?? 1
        fixedOn = d.object(forKey: "danmakuFixed") as? Bool ?? true
    }

    var episodeNumber: Int { episodeIndex + 1}
    var densityCap: Int { [15, 30, 60, Int.max][min(max(density, 0), 3)]}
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
        manualAnimeId = nil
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
                panelMessage = "弹幕搜索源不可用（猫源未启动或未配置），可用导入地址"
            }
        }
    }

    /// 手动选番：记住（本会话切集沿用 + 按剧名落盘），立即取当前集。
    func pick(_ anime: DanmakuAnime) {
        manualAnimeId = anime.id
        UserDefaults.standard.set(anime.id, forKey: memoryKey)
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
            let stub = DanmakuAnime(id: animeId, title: DanmakuTitle.searchKeyword(queryTitle))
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
            statusText = "无弹幕搜索源（猫源未启动或未配置）"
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
                UserDefaults.standard.set(exact[0].id, forKey: memoryKey)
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
                UserDefaults.standard.set(contains[0].id, forKey: memoryKey)
            }
            return
        }
        candidates = Array(results.prefix(10))
        statusText = "未精确匹配，点选候选"
        sourceText = "待选番"
    }

    private func loadFromAnime(_ anime: DanmakuAnime, gen: Int, manual: Bool) async -> Bool {
        guard let hit = await DanmakuSearch.episodeCommentURL(animeId: anime.id,
        episode: episodeNumber) else {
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

    var body: some View {
        GeometryReader { geo in
            let placed = layout(width: geo.size.width, height: geo.size.height)
            ZStack(alignment:.topLeading) {
                ForEach(placed) { p in
                    Text(p.item.text)
                    .font(.system(size: p.fontSize, weight:.bold))
                    .foregroundStyle(p.item.color.opacity(controller.opacity))
                    .shadow(color:.black, radius: 1, x: 1, y: 1)
                    .shadow(color:.black, radius: 1, x: -1, y: -1)
                    .lineLimit(1)
                    .fixedSize()
                    .offset(x: p.x, y: p.y)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private struct Placed: Identifiable {
        let item: DanmakuItem
        let x: CGFloat
        let y: CGFloat
        let fontSize: Double
        var id: UUID { item.id}
    }

    private func layout(width: CGFloat, height: CGFloat) -> [Placed] {
        let items = controller.items
        guard controller.isOn, !items.isEmpty, width > 0, height > 0 else { return []}
        let scrollDur = 8.0 / max(controller.speed, 0.1)
        let fixedDur = 4.0
        let areaH = height * controller.areaFraction
        let laneH = max(controller.fontSize * 1.4, 18)
        let laneCount = max(1, Int(areaH / laneH))
        let words = controller.filter.split(separator: ",")
        .map { $0.trimmingCharacters(in:.whitespaces)}.filter {!$0.isEmpty}

        // 可见窗口二分定位，不全表 filter
        let windowStart = currentTime - max(scrollDur, fixedDur)
        var lo = 0, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if items[mid].time < windowStart { lo = mid + 1} else { hi = mid}
        }
        var visible: [DanmakuItem] = []
        var i = lo
        while i < items.count, items[i].time <= currentTime {
            let it = items[i]
            let dur = (it.mode == 4 || it.mode == 5) ? fixedDur : scrollDur
            if currentTime < it.time + dur,
            words.isEmpty || !words.contains(where: { it.text.contains($0)}) {
                visible.append(it)
            }
            i += 1
        }

        var placed: [Placed] = []
        var laneFreeAt = [Double](repeating: -1, count: laneCount) // 滚动轨：尾部进屏时刻
        var topLaneFreeAt = [Double](repeating: -1, count: laneCount)
        var bottomLaneFreeAt = [Double](repeating: -1, count: laneCount)
        for it in visible {
            if placed.count >= controller.densityCap { break}
            let fs = min(max(it.size * controller.fontSize / 25, 11), 28)
            let textW = CGFloat(it.text.count) * CGFloat(fs) * 0.95 + 8
            if it.mode == 5 || it.mode == 4 {
                guard controller.fixedOn else { continue}
                let isTop = it.mode == 5
                var free = isTop ? topLaneFreeAt : bottomLaneFreeAt
                guard let lane = free.firstIndex(where: { $0 <= it.time}) else { continue}
                free[lane] = it.time + fixedDur
                if isTop { topLaneFreeAt = free} else { bottomLaneFreeAt = free}
                let y = isTop
                ? CGFloat(lane) * laneH + 4
                : max(areaH - CGFloat(lane + 1) * laneH, 0)
                placed.append(Placed(item: it, x: max((width - textW) / 2, 0), y: y, fontSize: fs))
            } else {
                // 同轨后条等前条尾部进屏才进（防重叠/追尾），满轨丢弃不叠字
                guard let lane = laneFreeAt.firstIndex(where: { $0 <= it.time}) else { continue}
                let travel = Double(width + textW)
                laneFreeAt[lane] = it.time + scrollDur * Double(textW) / travel + 0.3
                let progress = (currentTime - it.time) / scrollDur
                let x = width - CGFloat(progress) * (width + textW)
                placed.append(Placed(item: it, x: x,
                y: CGFloat(lane) * laneH + 4, fontSize: fs))
            }
        }
        return placed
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
        get: { steps.firstIndex(of: controller.speed) ?? 2},
        set: { controller.speed = steps[min(max($0, 0), steps.count - 1)]})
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
