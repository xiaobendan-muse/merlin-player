
import Foundation
import SwiftUI
import AetherKit

struct CatSite: Codable, Identifiable, Hashable {
    var key: String
    var name: String
    var type: Int?
    var api: String?
    var id: String { key }
    // 继续观看/历史记录的 moduleId：cat|<base>|<key>|<api>|<name>
    // 旧版只存 cat|<base>|<key>|<name>，丢了 api，点进 detail 只能按
    // /spider/<key>/3 猜地址，站方 api 与此不一致/已变更即 404「站源不存在」。
    func historyModuleId(base: String) -> String {
        "cat|\(base)|\(key)|\(api ?? "")|\(name)"
    }
    // 解析历史 moduleId（新旧两格式都认）；currentBase 非空时优先用现行猫源地址，
    // 记录里的旧 base（换过猫源/节点地址）不再把请求打到已不存在的服务。
    static func fromHistory(moduleId: String, currentBase: String) -> (base: String, site: CatSite)? {
        let parts = moduleId.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
        guard parts.first == "cat", parts.count >= 4 else { return nil }
        let base = currentBase.isEmpty ? parts[1] : currentBase
        // 新格式第 4 段是 api（空或 / 开头）；旧记录站名含 | 时第 4 段是站名前半截，不误认
        if parts.count == 5, parts[3].isEmpty || parts[3].hasPrefix("/") {
            return (base, CatSite(key: parts[2], name: parts[4], type: 3,
                                  api: parts[3].isEmpty ? nil : parts[3]))
        }
        let name = parts[3...].joined(separator: "|")
        return (base, CatSite(key: parts[2], name: name, type: 3, api: nil))
    }
}
struct CatConfig: Codable {
    var video: Video?
    struct Video: Codable { var sites: [CatSite]? }
    var sites: [CatSite]?
}
struct CatList: Codable {
    var class_: [CatClass]?
    var list: [CatItem]?
    var page: Int?
    var pagecount: Int?
    // CatVod home 回 filters: {tid: [{key,name,value:[{n,v}]}]}（FEAT-05 二级筛选）
    var filters: [String: [CatFilter]]?
    enum CodingKeys: String, CodingKey { case class_ = "class", list, page, pagecount, filters }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 主体字段形态异常仍抛错可见；filters 是可选增强，站方回 []/字符串等
        // 异常形态只丢筛选，不拖死整个 home/category 解码变空列表（FEAT-05）
        class_ = try c.decodeIfPresent([CatClass].self, forKey: .class_)
        list = try c.decodeIfPresent([CatItem].self, forKey: .list)
        page = try c.decodeIfPresent(Int.self, forKey: .page)
        pagecount = try c.decodeIfPresent(Int.self, forKey: .pagecount)
        filters = (try? c.decodeIfPresent([String: [CatFilter]].self, forKey: .filters)) ?? nil
        if filters?.isEmpty == true { filters = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(class_, forKey: .class_)
        try c.encodeIfPresent(list, forKey: .list)
        try c.encodeIfPresent(page, forKey: .page)
        try c.encodeIfPresent(pagecount, forKey: .pagecount)
        try c.encodeIfPresent(filters, forKey: .filters)
    }
}
struct CatFilter: Codable, Identifiable, Hashable {
    var key: String
    var name: String
    var options: [Option]
    var id: String { key }
    struct Option: Codable, Identifiable, Hashable {
        var n: String
        var v: String
        var id: String { v + "|" + n }
        enum CodingKeys: String, CodingKey { case n, v, name, value }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            n = (try? c.decode(String.self, forKey: .n)) ?? (try? c.decode(String.self, forKey: .name)) ?? ""
            v = (try? c.decode(String.self, forKey: .v))
                ?? (try? c.decode(Int.self, forKey: .v)).map(String.init)
                ?? (try? c.decode(String.self, forKey: .value))
                ?? (try? c.decode(Int.self, forKey: .value)).map(String.init) ?? ""
            if n.isEmpty { n = v }
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(n, forKey: .n); try c.encode(v, forKey: .v)
        }
    }
    enum CodingKeys: String, CodingKey { case key, name, value, options }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = (try? c.decode(String.self, forKey: .key)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? key
        options = (try? c.decode([Option].self, forKey: .value))
            ?? (try? c.decode([Option].self, forKey: .options)) ?? []
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key); try c.encode(name, forKey: .name)
        try c.encode(options, forKey: .value)
    }
}
struct CatClass: Codable, Identifiable, Hashable {
    var type_id: String
    var type_name: String
    var type_pid: String?
    var children: [CatClass]?
    var id: String { type_id }
    enum CodingKeys: String, CodingKey { case type_id, type_name, type_pid, children }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type_id = (try? c.decode(String.self, forKey: .type_id))
            ?? (try? c.decode(Int.self, forKey: .type_id)).map(String.init) ?? ""
        type_name = (try? c.decode(String.self, forKey: .type_name)) ?? ""
        type_pid = (try? c.decode(String.self, forKey: .type_pid))
            ?? (try? c.decode(Int.self, forKey: .type_pid)).map(String.init)
        children = try? c.decodeIfPresent([CatClass].self, forKey: .children) ?? nil
        if children?.isEmpty == true { children = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type_id, forKey: .type_id)
        try c.encode(type_name, forKey: .type_name)
        try c.encodeIfPresent(type_pid, forKey: .type_pid)
        try c.encodeIfPresent(children, forKey: .children)
    }
}
struct CatItem: Codable, Identifiable, Hashable {
    var vod_id: String
    var vod_name: String
    var vod_pic: String?
    var vod_remarks: String?
    var vod_year: String?
    var vod_content: String?
    var vod_play_from: String?
    var vod_play_url: String?
    // 苹果 CMS 站方评分/豆瓣分（可选字段，站方不给则评分行明说暂无）
    var vod_score: String?
    var vod_douban_score: String?
    var id: String { vod_id }
    enum CodingKeys: String, CodingKey {
        case vod_id, vod_name, vod_pic, vod_remarks, vod_year, vod_content, vod_play_from, vod_play_url
        case vod_score, vod_douban_score
    }
    init(vod_id: String, vod_name: String, vod_pic: String?, vod_remarks: String?,
         vod_year: String?, vod_content: String?, vod_play_from: String?, vod_play_url: String?,
         vod_score: String? = nil, vod_douban_score: String? = nil) {
        self.vod_id = vod_id; self.vod_name = vod_name; self.vod_pic = vod_pic
        self.vod_remarks = vod_remarks; self.vod_year = vod_year; self.vod_content = vod_content
        self.vod_play_from = vod_play_from; self.vod_play_url = vod_play_url
        self.vod_score = vod_score; self.vod_douban_score = vod_douban_score
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vod_id = (try? c.decode(String.self, forKey: .vod_id))
            ?? (try? c.decode(Int.self, forKey: .vod_id)).map(String.init) ?? ""
        vod_name = (try? c.decode(String.self, forKey: .vod_name)) ?? ""
        vod_pic = try? c.decode(String.self, forKey: .vod_pic)
        vod_remarks = try? c.decode(String.self, forKey: .vod_remarks)
        vod_year = (try? c.decode(String.self, forKey: .vod_year))
            ?? (try? c.decode(Int.self, forKey: .vod_year)).map(String.init)
        vod_content = try? c.decode(String.self, forKey: .vod_content)
        vod_play_from = try? c.decode(String.self, forKey: .vod_play_from)
        vod_play_url = try? c.decode(String.self, forKey: .vod_play_url)
        vod_score = (try? c.decode(String.self, forKey: .vod_score))
            ?? (try? c.decode(Double.self, forKey: .vod_score)).map { String($0) }
        vod_douban_score = (try? c.decode(String.self, forKey: .vod_douban_score))
            ?? (try? c.decode(Double.self, forKey: .vod_douban_score)).map { String($0) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(vod_id, forKey: .vod_id)
        try c.encode(vod_name, forKey: .vod_name)
        try c.encodeIfPresent(vod_pic, forKey: .vod_pic)
        try c.encodeIfPresent(vod_remarks, forKey: .vod_remarks)
        try c.encodeIfPresent(vod_year, forKey: .vod_year)
        try c.encodeIfPresent(vod_content, forKey: .vod_content)
        try c.encodeIfPresent(vod_play_from, forKey: .vod_play_from)
        try c.encodeIfPresent(vod_play_url, forKey: .vod_play_url)
        try c.encodeIfPresent(vod_score, forKey: .vod_score)
        try c.encodeIfPresent(vod_douban_score, forKey: .vod_douban_score)
    }
}

final class CatClient {
    let base: String
    init(base: String) { self.base = base.hasSuffix("/") ? String(base.dropLast()) : base }

    private func get(_ path: String) async throws -> Data {
        guard let url = URL(string: base + path) else { throw JSError.message("猫源地址无效") }
        var req = URLRequest(url: url)
        CatNode.authorize(&req)
        let (data, _) = try await URLSession.shared.data(for: req)
        return data
    }
    // 站源是 POST JSON 协议（沙箱实测，GET 返回 404）
    private func postOnce(_ site: CatSite, _ action: String, _ body: [String: Any],
                          timeout: TimeInterval) async throws -> (Data, Int) {
        let api = site.api ?? "/spider/\(site.key)/3"
        guard let url = URL(string: base + api + "/" + action) else {
            throw JSError.message("猫源地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        CatNode.authorize(&req)
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }
    // 按现行 /config 核对站源：先按 key、再按站名（key 改过时靠站名找回）。
    // 继续观看的旧记录只有 key/name、api 靠猜，站方 api 不一致即 404，必须先对表。
    func resolveSite(_ site: CatSite) async -> CatSite? {
        guard let live = try? await sites() else { return nil }
        return live.first { $0.key == site.key } ?? live.first { $0.name == site.name }
    }
    static var lastSiteError = ""
    private func post(_ site: CatSite, _ action: String, _ body: [String: Any],
                      timeout: TimeInterval = 60) async throws -> Data {
        // api 缺失（旧记录）先对表拿真 api，不猜 /spider/<key>/3
        var effective = site
        if effective.api == nil, let live = await resolveSite(site) { effective = live }
        let (data, status) = try await postOnce(effective, action, body, timeout: timeout)
        guard status == 404 else { return data }
        // 404 可能是记录里的 api 已变更：对表后 api 不同则用现行 api 重试一次
        if let live = await resolveSite(site) {
            if live.api != effective.api {
                let (retry, retryStatus) = try await postOnce(live, action, body, timeout: timeout)
                if retryStatus != 404 { return retry }
            }
            return data // 站源在现行配置里，404 是条目/动作问题，交调用方原样处理
        }
        // 站源已不在现行配置（下线/改名/换脚本）：明确报错，不再把 404 回包当详情空 list
        let msg = "站源不存在：「\(site.name)」已不在当前猫源配置中"
        CatClient.lastSiteError = msg
        throw JSError.message(msg)
    }
    // /config 短缓存：旧记录每次 post 都要对表，detail 多形态试探不能每发都拉配置
    private static var sitesCache: [String: (Date, [CatSite])] = [:]
    private static let sitesCacheLock = NSLock()
    func sites() async throws -> [CatSite] {
        CatClient.sitesCacheLock.lock()
        let cached = CatClient.sitesCache[base]
        CatClient.sitesCacheLock.unlock()
        if let cached, Date().timeIntervalSince(cached.0) < 30 { return cached.1 }
        let data = try await get("/config")
        let cfg = try JSONDecoder().decode(CatConfig.self, from: data)
        let list = (cfg.video?.sites ?? cfg.sites ?? []).filter { ($0.type ?? 3) == 3 }
        CatClient.sitesCacheLock.lock()
        CatClient.sitesCache[base] = (Date(), list)
        CatClient.sitesCacheLock.unlock()
        return list
    }
    // 封面归一化：猫源 vod_pic 形态杂——相对路径、协议相对 //cdn、带 @Referer 后缀、
    // 回环代理地址（spider 按 TVBox 本地服务端口拼的 127.0.0.1:<旧端口>/proxy?…，
    // 本机 Node 在 base 端口，不改写必连不上）。入口统一归一化，列表/详情/历史存的都是可用地址。
    func normalizePic(_ raw: String?) -> String? {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        var suffix = ""
        for marker in ["@Referer=", "@User-Agent=", "@Cookie=", "@Origin="] {
            if let r = t.range(of: marker) {
                suffix = String(t[r.lowerBound...]); t = String(t[..<r.lowerBound]); break
            }
        }
        if t.hasPrefix("//") { t = "https:" + t }
        if let fixed = normalizeLoopbackURL(t) {
            t = fixed
        } else if URL(string: t)?.scheme == nil, let baseURL = URL(string: base),
                  let u = URL(string: t, relativeTo: baseURL)?.absoluteURL {
            t = u.absoluteString
        }
        return t + suffix
    }
    /// 回环地址换到 Node base 的 host/port，path/query/fragment 原样透传：
    /// 不走 URLComponents 重组（query 会被解码重编码，%26 变 & 拆掉嵌套签名）。
    /// 已是 base 本身（host+port 相同）回 nil 表示不用改。
    func normalizeLoopbackURL(_ raw: String) -> String? {
        // 收紧误判：只认猫源代理形态（路径段恰为 proxy），
        // 本机其他服务（弹幕等回环地址）不误改到 Node base
        guard let u = URL(string: raw), let host = u.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "0.0.0.0"].contains(host),
              u.path.split(separator: "/").first == "proxy",
              let baseURL = URL(string: base), let baseHost = baseURL.host,
              baseHost != host || baseURL.port != u.port else { return nil }
        var out = (baseURL.scheme ?? "http") + "://" + baseHost
        if let port = baseURL.port { out += ":\(port)" }
        // path/query/fragment 从原始串逐字取（?/# 之后原样，含 %26/%3D）
        if let schemeEnd = raw.range(of: "://") {
            let rest = raw[schemeEnd.upperBound...]
            if let slash = rest.firstIndex(of: "/") {
                out += String(rest[slash...])
            } else if let q = rest.firstIndex(of: "?") {
                out += "/" + String(rest[q...])
            }
        }
        return out
    }
    private func normalize(_ list: CatList) -> CatList {
        var out = list
        out.list = list.list?.map { var it = $0; it.vod_pic = normalizePic(it.vod_pic); return it }
        return out
    }
    private func normalize(_ item: CatItem?) -> CatItem? {
        guard var it = item else { return nil }
        it.vod_pic = normalizePic(it.vod_pic); return it
    }
    func home(site: CatSite) async throws -> CatList {
        _ = try? await post(site, "init", [:])
        let data = try await post(site, "home", [:])
        return normalize(try JSONDecoder().decode(CatList.self, from: data))
    }
    func category(site: CatSite, tid: String, page: Int,
                  filters: [String: String] = [:]) async throws -> CatList {
        // FEAT-05：真传用户选的二级筛选（旧版写死空字典，站方筛选永远不生效）
        let data = try await post(site, "category",
                                  ["id": tid, "page": page, "filter": true, "filters": filters])
        return normalize(try JSONDecoder().decode(CatList.self, from: data))
    }
    static var lastDetailRaw = ""
    func detail(site: CatSite, id: String) async throws -> CatItem? {
        _ = try? await post(site, "init", [:])
        if let item = try await detailDirect(site: site, id: id) { return normalize(item) }
        // folder 型站（迷你影视实锤 2026-12-18）：列表条目 vod_tag=folder，
        // detail 恒回 {"list":[]}，须 category(id=vod_id) 下钻：
        // 影片 folder → 网盘分组 folder（百度/夸克）→ 资源叶子，叶子 detail 才有播放串。
        return normalize(try await detailFolder(site: site, id: id))
    }
    private func detailFolder(site: CatSite, id: String) async throws -> CatItem? {
        func folderList(_ fid: String) async -> [CatItem] {
            guard let data = try? await post(site, "category",
                    ["id": fid, "page": 1, "filter": true, "filters": [:] as [String: Any]]),
                  let list = (try? JSONDecoder().decode(CatList.self, from: data)).map { normalize($0) }?.list
            else { return [] }
            return list.filter { !$0.vod_id.isEmpty }
        }
        let first = await folderList(id)
        guard !first.isEmpty else { return nil }
        // 一级能再下钻的是分组，不能下钻的本身就是资源（归默认组）
        var groups: [(String, [CatItem])] = []
        var loose: [CatItem] = []
        for g in first.prefix(16) {
            let sub = await folderList(g.vod_id)
            if sub.isEmpty { loose.append(g) } else { groups.append((g.vod_name, Array(sub.prefix(100)))) }
        }
        if !loose.isEmpty { groups.insert(("资源", loose), at: 0) }
        guard !groups.isEmpty else { return nil }
        func clean(_ s: String) -> String {
            s.replacingOccurrences(of: "$", with: " ").replacingOccurrences(of: "#", with: " ")
        }
        var flags: [String] = []
        var urls: [String] = []
        var leafTries = 0
        for (flag, resources) in groups {
            var eps: [String] = []
            for r in resources {
                // 叶子先试真 detail（登录态下有播放串）；失败/未登录合成资源集，
                // 详情页至少出资源列表，点播时 play 报错可见，不再整页空 list
                if leafTries < 30 {
                    leafTries += 1
                    if let leaf = try? await detailDirect(site: site, id: r.vod_id),
                       let u = leaf.vod_play_url, !u.isEmpty {
                        eps.append(u.replacingOccurrences(of: "$$$", with: "#"))
                        continue
                    }
                }
                eps.append("\(clean(r.vod_name))$\(r.vod_id)")
            }
            if !eps.isEmpty { flags.append(clean(flag)); urls.append(eps.joined(separator: "#")) }
        }
        guard !urls.isEmpty else { return nil }
        return CatItem(vod_id: id, vod_name: "", vod_pic: nil, vod_remarks: nil,
                       vod_year: nil, vod_content: nil,
                       vod_play_from: flags.joined(separator: "$$$"),
                       vod_play_url: urls.joined(separator: "$$$"))
    }
    private func detailDirect(site: CatSite, id: String) async throws -> CatItem? {
        // 迷你影视类站 detail 入参/回包形态不一：id 字符串、id 数组各试，
        // 回包认 list/data 数组或顶层单对象
        var ids = [id]
        if let c = id.firstIndex(of: ":") { ids.append(String(id[id.index(after: c)...])) }
        for cand in ids {
            let std = cand.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            if let d = Data(base64Encoded: std + String(repeating: "=", count: (4 - std.count % 4) % 4)),
               let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                if let inner = o["id"] as? String { ids.append(inner) }
                else if let inner = o["id"] as? Int { ids.append(String(inner)) }
            }
        }
        for body in ids.flatMap({ [["id": $0] as [String: Any], ["id": [$0]] as [String: Any]] }) {
            guard let data = try? await post(site, "detail", body) else { continue }
            CatClient.lastDetailRaw = String(decoding: data.prefix(400), as: UTF8.self)
            if let item = (try? JSONDecoder().decode(CatList.self, from: data))?.list?.first,
               !(item.vod_play_url ?? "").isEmpty { return item }
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for key in ["list", "data"] {
                    if let arr = obj[key] as? [[String: Any]], let first = arr.first,
                       let d = try? JSONSerialization.data(withJSONObject: first),
                       let item = try? JSONDecoder().decode(CatItem.self, from: d),
                       !(item.vod_play_url ?? "").isEmpty { return item }
                }
                if obj["vod_play_url"] != nil,
                   let item = try? JSONDecoder().decode(CatItem.self, from: data) { return item }
                // 原始字段直取：解码因某字段类型不符全灭时，仍拿播放串
                func findPlay(_ o: Any) -> [String: Any]? {
                    if let d = o as? [String: Any] {
                        if let u = d["vod_play_url"] as? String, !u.isEmpty { return d }
                        for v in d.values { if let r = findPlay(v) { return r } }
                    } else if let a = o as? [Any] {
                        for v in a { if let r = findPlay(v) { return r } }
                    }
                    return nil
                }
                if let d = findPlay(obj) {
                    var item = CatItem(vod_id: id, vod_name: (d["vod_name"] as? String) ?? "",
                                       vod_pic: d["vod_pic"] as? String,
                                       vod_remarks: d["vod_remarks"] as? String,
                                       vod_year: nil, vod_content: d["vod_content"] as? String,
                                       vod_play_from: d["vod_play_from"] as? String,
                                       vod_play_url: d["vod_play_url"] as? String)
                    item.vod_id = id
                    return item
                }
            }
        }
        return nil
    }
    func search(site: CatSite, keyword: String, page: Int, timeout: TimeInterval = 60) async throws -> CatList {
        let data = try await post(site, "search", ["wd": keyword, "page": page], timeout: timeout)
        return normalize(try JSONDecoder().decode(CatList.self, from: data))
    }
    struct PlayResult {
        var url: String
        var headers: [String: String] = [:]
        var danmaku: String?
        var variants: [(String, String)] = []
        var subtitles: [AetherExternalSubtitle] = []
        // TVBox parse:1 = url 是播放页不是直链，须网页嗅探（与 drpy/Hamo 同路）。
        // 旧版不读 parse，HTML 当流喂内核全灭。
        var parse: String? = nil
        var needsParse: Bool { ["1", "true"].contains(parse?.lowercased() ?? "") }
    }
    func play(site: CatSite, flag: String, id: String) async throws -> PlayResult {
        let data = try await post(site, "play", ["flag": flag, "id": id])
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return PlayResult(url: id) }
        var result = PlayResult(url: id)
        if let s = obj["url"] as? String {
            result.url = s
        } else if let arr = obj["url"] as? [Any] {
            // [清晰度名, 地址, 清晰度名, 地址...] 成对
            var pairs: [(String, String)] = []
            var i = 0
            while i + 1 < arr.count {
                pairs.append(("\(arr[i])", "\(arr[i + 1])"))
                i += 2
            }
            result.variants = pairs
            func sc(_ l: String) -> Int { let s = l.lowercased()
                    // 预览/试看/转码档时长常只有几分钟（云初令 4:00），永不默认选
                    if s.contains("预览") || s.contains("试看") || s.contains("转码") { return -1 }
                    // 用户定版：默认走代理（原画直连播不了/卡），代理档最高优先
                    if s.contains("代理") { return 9999 }
                    if s.contains("原画") || s.contains("蓝光") { return 4320 }
                    if s.contains("4k") || s.contains("2160") { return 2160 }
                    if s.contains("1080") || s.contains("超清") { return 1080 }
                    if s.contains("720") { return 720 }
                    return 0 }
                if let best = pairs.max(by: { sc($0.0) < sc($1.0) }) { result.url = best.1 }
        }
        if let h = (obj["header"] as? [String: Any]) ?? (obj["headers"] as? [String: Any]) {
            result.headers = h.mapValues { "\($0)" }
        }
        // danmaku 形态：字符串 / [字符串] / [{url|api}] / {url|api}，extra 与顶层同认
        func danmakuURL(_ v: Any?) -> String? {
            if let s = v as? String { return s.hasPrefix("http") ? s : nil }
            if let a = v as? [Any] {
                for el in a { if let u = danmakuURL(el) { return u } }
                return nil
            }
            if let d = v as? [String: Any] {
                return danmakuURL(d["url"]) ?? danmakuURL(d["api"])
            }
            return nil
        }
        result.danmaku = danmakuURL((obj["extra"] as? [String: Any])?["danmaku"])
            ?? danmakuURL(obj["danmaku"])
        // 外挂字幕形态：字符串 / [字符串] / [{url,label|name|title,headers}]，extra 与顶层同认
        func parseSubs(_ v: Any?) -> [AetherExternalSubtitle] {
            if let str = v as? String, let u = URL(string: str), u.scheme?.hasPrefix("http") == true {
                return [AetherExternalSubtitle(url: u)]
            }
            if let a = v as? [Any] { return a.flatMap { parseSubs($0) } }
            if let d = v as? [String: Any], let str = d["url"] as? String,
               let u = URL(string: str), u.scheme?.hasPrefix("http") == true {
                let label = (d["label"] as? String) ?? (d["name"] as? String) ?? (d["title"] as? String)
                let hdrs = ((d["headers"] as? [String: Any]) ?? (d["header"] as? [String: Any]))?.mapValues { "\($0)" }
                return [AetherExternalSubtitle(url: u, label: label, headers: hdrs)]
            }
            return []
        }
        result.subtitles = parseSubs((obj["extra"] as? [String: Any])?["subtitles"])
        if result.subtitles.isEmpty { result.subtitles = parseSubs(obj["subtitles"]) }
        // parse 形态：数字 1 / 字符串 "1" / 布尔，extra 与顶层同认
        func parseFlag(_ v: Any?) -> String? {
            if let n = v as? NSNumber { return n.boolValue ? "1" : "0" }
            if let s = v as? String { return s }
            return nil
        }
        result.parse = parseFlag(obj["parse"])
            ?? parseFlag((obj["extra"] as? [String: Any])?["parse"])
        if result.url.hasPrefix("push://") {
            result.url = String(result.url.dropFirst(7))
        }
        // 主链/档位/字幕/弹幕回环旧端口一并换 Node base（query 原样透传），
        // 旧版只有封面归一，播放回环地址必连不上
        result.url = normalizeLoopbackURL(result.url) ?? result.url
        result.variants = result.variants.map {
            ($0.0, normalizeLoopbackURL($0.1) ?? $0.1)
        }
        result.subtitles = result.subtitles.map { sub in
            guard let fixed = normalizeLoopbackURL(sub.url.absoluteString),
                  let u = URL(string: fixed) else { return sub }
            return AetherExternalSubtitle(url: u, label: sub.label,
                                          headers: sub.headers)
        }
        if let dm = result.danmaku {
            result.danmaku = normalizeLoopbackURL(dm) ?? dm
        }
        return result
    }
}

// MARK: - 猫源 UI 入口（旧版只有客户端无入口，死代码）

struct CatHomeView: View {
    let base: String
    @State private var sites: [CatSite] = []
    @State private var error: String?
    @State private var loading = false
    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            if loading && sites.isEmpty {
                ProgressView().controlSize(.large)
            } else if let error, sites.isEmpty {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal)
                    Button("重试") { Task { await load() } }
                }
            } else {
                List(sites) { site in
                    NavigationLink { CatSiteView(base: base, site: site) } label: {
                        Text(site.name)
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("猫源")
        .navigationBarTitleDisplayMode(.inline)
        .task { if sites.isEmpty { await load() } }
    }
    private func load() async {
        loading = true; error = nil
        do { sites = try await CatClient(base: base).sites() }
        catch { self.error = "猫源连接失败：\(error.localizedDescription)" }
        loading = false
    }
}

struct CatSiteView: View {
    let base: String
    let site: CatSite
    @State private var classes: [CatClass] = []
    @State private var items: [CatItem] = []
    @State private var selected: CatClass?
    // FEAT-05 二级：子分类（children/type_pid 树）+ home filters 筛选
    @State private var selectedChild: CatClass?
    @State private var filterDefs: [String: [CatFilter]] = [:]
    @State private var selectedFilters: [String: String] = [:]
    // 筛选默认折叠（片C）：6 行筛选固定占上半屏，只留折叠条一行点开才展
    @State private var filterExpanded = false
    private var filterSummary: String {
        activeFilterDefs.compactMap { f -> String? in
            guard let v = selectedFilters[f.key], !v.isEmpty,
                  let opt = f.options.first(where: { $0.v == v }),
                  !["全部", "不限", "默认"].contains(opt.n) else { return nil }
            return "\(f.name):\(opt.n)"
        }.joined(separator: "·")
    }
    private var roots: [CatClass] {
        let ids = Set(classes.map { $0.type_id })
        let r = classes.filter { c in
            guard let pid = c.type_pid, !pid.isEmpty, pid != "0" else { return true }
            return !ids.contains(pid)
        }
        return r.isEmpty ? classes : r
    }
    private func childrenOf(_ root: CatClass) -> [CatClass] {
        if let ch = root.children, !ch.isEmpty { return ch }
        return classes.filter { $0.type_pid == root.type_id }
    }
    /// 严格推荐判定：id=home/index 是普通分类常见 id，不误判为推荐
    private func isRecClass(_ c: CatClass) -> Bool {
        let n = c.type_name.trimmingCharacters(in: .whitespaces)
        let i = c.type_id.lowercased()
        return n.contains("推荐") || n == "首页" || n == "精选"
            || i == "recommend" || i == "recommended"
    }
    private var effectiveClass: CatClass? { selectedChild ?? selected }
    private var activeFilterDefs: [CatFilter] {
        guard let eff = effectiveClass else { return [] }
        return filterDefs[eff.type_id] ?? (selected.flatMap { filterDefs[$0.type_id] } ?? [])
    }
    @State private var page = 1
    @State private var loading = false
    @State private var keyword = ""
    // 分页/搜索/分类共用 items+page，必须 generation 隔离：旧回包不覆盖新列表
    @State private var listGen = 0
    @State private var searching = false
    @State private var hasMore = false
    @State private var searchKeyword = ""
    // 首页态分区标题显「推荐」，不误标首个分类名（loadHome 预选首分类只为高亮）
    @State private var homeMode = true
    var body: some View {
        VStack(spacing: 0) {
            if !classes.isEmpty {
                VStack(spacing: 0) {
                    // 壳自带「推荐」chip 归一：站方推荐类分类不重复出，
                    // 首页态只亮推荐 chip（旧版预选首分类高亮、标题却写推荐，误标）
                    let visibleRoots = roots.filter { !isRecClass($0) }
                    chipRow([("推荐", homeMode && !searching)]
                            + visibleRoots.map {
                                ($0.type_name, !homeMode && selected?.id == $0.id)
                            }) { i in
                        if i == 0 {
                            // 回推荐重置筛选/子分类/落地
                            selectedFilters = [:]; filterExpanded = false
                            selectedChild = nil; page = 1
                            Task { await loadHome(resetToLanding: true) }
                        } else {
                            selected = visibleRoots[i - 1]; selectedChild = nil
                            selectedFilters = [:]; filterExpanded = false; page = 1
                            Task { await loadCategory(reset: true) }
                        }
                    }
                    if !homeMode, let root = selected {
                        let kids = childrenOf(root)
                        if !kids.isEmpty {
                            chipRow([("全部", selectedChild == nil)] + kids.map { ($0.type_name, selectedChild?.id == $0.id) }) { i in
                                selectedChild = i == 0 ? nil : kids[i - 1]
                                selectedFilters = [:]; filterExpanded = false; page = 1
                                Task { await loadCategory(reset: true) }
                            }
                        }
                    }
                    if !homeMode && !activeFilterDefs.isEmpty {
                        FilterCollapseBar(expanded: $filterExpanded, summary: filterSummary)
                    }
                    if !homeMode && filterExpanded && !activeFilterDefs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(activeFilterDefs) { f in
                                HStack(alignment: .center, spacing: 8) {
                                    Text(f.name).font(.caption.bold()).foregroundStyle(.secondary)
                                        .frame(width: 44, alignment: .leading)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(f.options) { opt in
                                                Button(opt.n) {
                                                    selectedFilters[f.key] = opt.v; page = 1
                                                    Task { await loadCategory(reset: true) }
                                                }
                                                .font(.subheadline)
                                                .padding(.horizontal, 12).padding(.vertical, 6)
                                                .background((selectedFilters[f.key] ?? "") == opt.v ? Theme.accent : Theme.accentSoft, in: Capsule())
                                                .foregroundStyle((selectedFilters[f.key] ?? "") == opt.v ? .white : .primary)
                                                .buttonStyle(PressableButtonStyle())
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 10)
                    }
                }
                .background(Theme.card)
                .overlay(alignment: .bottom) { Rectangle().fill(Theme.separator).frame(height: 1) }
            }
            if loading && !items.isEmpty {
                // 切分类/搜索：旧内容保留，顶部细进度（BUG-22）
                ProgressView().progressViewStyle(.linear).tint(Theme.accent)
            }
            ScrollViewReader { proxy in
            ScrollView {
                Color.clear.frame(height: 1).id("top")
                if !items.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(searching ? "搜索结果" : (homeMode ? "推荐" : (effectiveClass?.type_name ?? "推荐")))
                            .font(.title3.bold())
                        Text("\(items.count)").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16).padding(.top, 12)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12),
                                    GridItem(.flexible(), spacing: 12)], spacing: 16) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        NavigationLink { CatDetailView(base: base, site: site, item: item) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Color.clear
                                    .aspectRatio(0.72, contentMode: .fit)
                                    .overlay { PosterImage(urlString: item.vod_pic, baseURL: base) }
                                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.m))
                                Text(item.vod_name).font(.footnote.weight(.medium)).lineLimit(2)
                                if let r = item.vod_remarks {
                                    Text(r).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .onAppear {
                            // 提前 9 条触发；首页态走 continueHome 先探首分类重合度再续拉
                            // （旧版首页禁续拉，推荐第一批滚到底停死；直接 append 第 2 页又会串台），
                            // 搜索走自己的分页（旧版搜索只拉第一页）
                            guard idx >= items.count - 9, hasMore, !loading else { return }
                            if searching { Task { await search(reset: false) } }
                            else if homeMode { Task { await continueHome() } }
                            else { Task { await loadCategory(reset: false) } }
                        }
                    }
                }.padding(16)
                if loading { ProgressView().padding(.bottom, 20) }
                else if hasMore {
                    // 页脚兜底含首页态：自动触发失效可手动续拉，不停在第一批
                    Button("加载更多") {
                        Task {
                            if searching { await search(reset: false) }
                            else if homeMode { await continueHome() }
                            else { await loadCategory(reset: false) }
                        }
                    }
                    .padding(.bottom, 20)
                }
            }
            .onChange(of: selected?.id) { _ in proxy.scrollTo("top", anchor: .top) }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(site.name)
        .navigationBarTitleDisplayMode(.inline)
        // 搜索框常显（旧版默认 placement 滚动态才露，用户找不到）
        .searchable(text: $keyword,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "搜索")
        .onSubmit(of: .search) { Task { await search(reset: true) } }
        .task { if items.isEmpty { await loadHome() } }
    }
    private func chipRow(_ chips: [(String, Bool)], onTap: @escaping (Int) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(chips.enumerated()), id: \.offset) { i, chip in
                    Button(chip.0) { onTap(i) }
                        .font(.subheadline.bold())
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(chip.1 ? Theme.accent : Theme.accentSoft, in: Capsule())
                        .overlay(Capsule().stroke(chip.1 ? Color.clear : Theme.chipBorder, lineWidth: 1))
                        .foregroundStyle(chip.1 ? .white : .primary)
                        .buttonStyle(PressableButtonStyle())
                }
            }.padding(.horizontal, Theme.Space.m).padding(.vertical, 8)
        }
    }
    private func loadHome(resetToLanding: Bool = false) async {
        homeMode = true
        searching = false
        hasMore = false
        page = 1
        listGen += 1; let gen = listGen
        loading = true
        if let r = try? await CatClient(base: base).home(site: site) {
            guard gen == listGen else { return }
            classes = r.class_ ?? []
            if let f = r.filters, !f.isEmpty { filterDefs = f }
            items = r.list ?? []
            // 落地统一推荐优先、无推荐首分类（严格判定，id=home/index 不算）；
            // keep 不以 items 非空为条件：手动冷门分类刷新不弹回推荐，
            // 只有点推荐 chip 或首次落地才选 landing
            if !resetToLanding,
               let keep = roots.first(where: { $0.id == selected?.id }) {
                selected = keep
                selectedChild = childrenOf(keep).first { $0.id == selectedChild?.id }
            } else if let top = roots.first(where: isRecClass) {
                selected = top; selectedChild = nil
            } else if let parent = roots.first(where: {
                childrenOf($0).contains(where: isRecClass)
            }) {
                selected = parent
                selectedChild = childrenOf(parent).first(where: isRecClass)
            } else {
                selected = roots.first; selectedChild = nil
            }
            // 首页有条目且有分类即可续拉（continueHome 接落地分类分页）；
            // 无分类站 home 即全部，协议无分页入口，hasMore 保持 false
            hasMore = !items.isEmpty && selected != nil
            if items.isEmpty, selected != nil {
                // 首页无条目：落已选分类第一页；落推荐分类保持推荐 chip，
                // 手动冷门分类则显该分类（不弹回推荐）
                loading = false
                await loadCategory(reset: true,
                                   keepHomeMode: effectiveClass.map(isRecClass) ?? false)
                return
            }
        }
        if gen == listGen { loading = false }
    }
    // 首页续拉（BUG-24 片B，猫源同查）：home 只回推荐第一批、无分页语义，
    // 旧版 homeMode 禁续拉+藏页脚，首页滚到底停死。先探首分类第 1 页重合度：
    // 首页即该分类第一页则接第 2 页 append；不重合（精选推荐）切分类全表第一页，
    // 不把分类第 2 页混进推荐列表串台。失败留首页态、hasMore 保留可重试，不跳页。
    private func continueHome() async {
        guard let cls = effectiveClass, !loading else { return }
        listGen += 1; let gen = listGen
        loading = true
        let client = CatClient(base: base)
        if let first = try? await client.category(site: site, tid: cls.type_id, page: 1,
                                                  filters: selectedFilters) {
            guard gen == listGen else { return }
            if let f = first.filters, !f.isEmpty { filterDefs.merge(f) { _, new in new } }
            var seenFirst = Set<String>()
            let firstItems = (first.list ?? []).filter { seenFirst.insert($0.id).inserted }
            if firstItems.isEmpty {
                hasMore = false
            } else {
                let known = Set(items.map { $0.id })
                let overlap = firstItems.filter { known.contains($0.id) }.count
                if overlap * 2 >= firstItems.count && items.count >= firstItems.count {
                    if let second = try? await client.category(site: site, tid: cls.type_id, page: 2,
                                                               filters: selectedFilters) {
                        guard gen == listGen else { return }
                        if let f = second.filters, !f.isEmpty { filterDefs.merge(f) { _, new in new } }
                        var seenSecond = known
                        let fresh = (second.list ?? []).filter { seenSecond.insert($0.id).inserted }
                        items += fresh
                        homeMode = false
                        page = 2
                        hasMore = !fresh.isEmpty
                        if let pc = second.pagecount, pc > 0, page >= pc { hasMore = false }
                    }
                    // 第 2 页失败：不改 homeMode/page，页脚重试重新探，不跳页
                } else {
                    items = firstItems
                    homeMode = false
                    page = 1
                    hasMore = true
                    if let pc = first.pagecount, pc > 0, page >= pc { hasMore = false }
                }
            }
        }
        if gen == listGen { loading = false }
    }
    private func loadCategory(reset: Bool, keepHomeMode: Bool = false) async {
        guard let selected = effectiveClass else { return }
        // reset（切分类）不被在飞请求吞掉：新 generation 作废旧回包；分页则防重入
        if !reset && loading { return }
        listGen += 1; let gen = listGen
        homeMode = keepHomeMode
        searching = false
        loading = true
        if reset { page = 1 } else { page += 1 }
        let reqPage = page
        if let r = try? await CatClient(base: base).category(site: site, tid: selected.type_id, page: reqPage,
                                                              filters: selectedFilters) {
            guard gen == listGen else { return }
            if let f = r.filters, !f.isEmpty { filterDefs.merge(f) { _, new in new } }
            let list = r.list ?? []
            if reset {
                items = list
                hasMore = !list.isEmpty
            } else {
                let fresh = list.filter { n in !items.contains { $0.id == n.id } }
                items += fresh
                hasMore = !fresh.isEmpty
            }
            // 站方给了总页数就按它停，不多打空页
            if let pc = r.pagecount, pc > 0, reqPage >= pc { hasMore = false }
        } else if gen == listGen, !reset {
            page = max(1, page - 1) // 失败回滚页码，页脚重试不跳页
        }
        if gen == listGen { loading = false }
    }
    private func search(reset: Bool) async {
        if reset {
            let kw = keyword.trimmingCharacters(in: .whitespaces)
            guard !kw.isEmpty else { return }
            searchKeyword = kw
            page = 1
        } else {
            guard searching, hasMore, !loading, !searchKeyword.isEmpty else { return }
            page += 1
        }
        listGen += 1; let gen = listGen
        homeMode = false
        searching = true
        loading = true
        let reqPage = page
        if let r = try? await CatClient(base: base).search(site: site, keyword: searchKeyword, page: reqPage) {
            guard gen == listGen else { return }
            let list = r.list ?? []
            if reset {
                items = list
                hasMore = !list.isEmpty
            } else {
                let fresh = list.filter { n in !items.contains { $0.id == n.id } }
                items += fresh
                hasMore = !fresh.isEmpty
            }
            if let pc = r.pagecount, pc > 0, reqPage >= pc { hasMore = false }
        } else if gen == listGen, !reset {
            page = max(1, page - 1)
        }
        if gen == listGen { loading = false }
    }
}

struct CatDetailView: View {
    let base: String
    let site: CatSite
    let item: CatItem
    // 继续观看带入：原 progressKey+秒数+强制起播（不受自动播/记住进度门控）
    var resumeKey: String? = nil
    var resumeSeconds: Int = 0
    var forcePlay: Bool = false
    var resumeEpisodeId: String? = nil
    @Environment(\.dismiss) private var dismissDetail
    @State private var detail: CatItem?
    @State private var playURL: String?
    @State private var playHeaders: [String: String] = [:]
    @State private var playDanmaku: String? = nil
    @State private var playSubtitles: [AetherExternalSubtitle] = []
    @State private var playVariants: [(String, String)] = []
    @State private var playTitle = ""
    @State private var groupIndex = -1
    // 九段模板选集：选中集 key（集号优先、无集号按集名），资源区按此过滤
    @State private var selectedEpisodeKey: String?
    // 猫源全量档位折叠态：nil=默认只展开第一档大组，用户点过后以集合为准
    @State private var expandedCatDriveGroups: Set<String>?
    @ObservedObject private var watchlist = WatchlistStore.shared
    @State private var detailError: String?
    @State private var detailLoading = true
    // 点资源立即转场解析页（BUG-22）：不等 play 接口回来才弹播放页
    @State private var resolvingTitle: String? = nil
    @State private var resolvingEp: (String, String, String)? = nil
    @State private var resolveGen = 0
    // 解析上下文快照（0.3.113 竞态修）：点击时打包线路/集表/站源，
    // 窗口集表/进度key/切集闭包全读快照，旧解析永不配新线路；
    // 切资源先真取消旧任务再起新解析。
    private struct CatPlayContext {
        var gen: Int
        var groupIndex: Int
        var flag: String
        var episodes: [(String, String, String)]
        var ep: (String, String, String)
        var site: CatSite
        var itemId: String
    }
    @State private var playContext: CatPlayContext? = nil
    @State private var resolveTask: Task<Void, Never>? = nil
    // 继续观看旧记录的站源可能已下线/改名：loadDetail 对表或按标题搜回后，
    // 后续 play/切集/历史更新都走找回的站源与条目 id（进度 key 仍用原记录保续播）
    @State private var activeSite: CatSite?
    @State private var activeItemId: String?
    // 详情成功对应的条目 id：groups 只认这份详情，失败/未到时不拿
    // 列表 item 自带的旧 vod_play_url 播（旧数据串播）
    @State private var detailLoadedId: String? = nil
    @State private var manualEpisodePick = false
    @State private var playerFullscreen = false
    // 本页控件显隐来源：下传内嵌播放器三核，悬浮返回只认这份广播
    @State private var controlsSource = UUID()
    private var effSite: CatSite { activeSite ?? site }
    private var effItemId: String { activeItemId ?? item.vod_id }
    // 详情图优先、空则回列表图：folder 型 detail 合成条目 vod_pic=nil、
    // 部分站 detail 不回图，旧版 (detail ?? item).vod_pic 用空图盖掉列表图，
    // 详情/资源行/继续观看全占位
    private var effectivePic: String? {
        if let p = detail?.vod_pic, !p.trimmingCharacters(in: .whitespaces).isEmpty { return p }
        return item.vod_pic
    }
    // 五类详情统一：猫源与源/豆瓣/TMDB/Emby 同一顶部播放窗（黑顶带+
    // 16:9 窗+三核同一控件），不再大海报头图+全屏弹播放页
    var body: some View {
        GeometryReader { geo in
            let safeTop = max(geo.safeAreaInsets.top,
                UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.windows.first?.safeAreaInsets.top ?? 0)
            let playerHeight = playerFullscreen ? geo.size.height : geo.size.width * 9 / 16
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: playerFullscreen ? 0
                                      : max(safeTop - 11, 44) + playerHeight)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.vod_name).font(.title2.bold()).lineLimit(2)
                    if !catMetaLine.isEmpty {
                        Text(catMetaLine).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20).padding(.top, 16)
                VStack(alignment: .leading, spacing: 20) {
                // 九段模板：头图→播放行+收藏→简介→评分行→(选季猫源无数据隐藏)→选集横滚
                // →资源画质分组横滚（网盘大组已在资源段内，不再另起网盘段重复）
                // →(演员/剧照无数据隐藏)
                playRow
                if let c = (detail ?? item).vod_content, !c.isEmpty {
                    ExpandableText(text: c)
                }
                DetailRatingRow(primaryLabel: "站方评分",
                                primaryValue: (detail ?? item).vod_score.flatMap(Double.init),
                                doubanValue: (detail ?? item).vod_douban_score.flatMap(Double.init))
                if groups.isEmpty {
                    if let detailError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("播放源加载失败：\(detailError)").font(.subheadline).foregroundStyle(.secondary)
                            Button("重试") { Task { await loadDetail() } }
                        }
                    } else if detailLoading {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("加载播放源中…").font(.subheadline).foregroundStyle(.secondary)
                            ForEach(0..<3, id: \.self) { _ in
                                SkeletonBlock(height: 56, radius: Theme.Radius.m)
                            }
                        }
                    } else {
                        Text("暂无播放源（站方未返回）")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    episodeSection
                    fullResourceSection
                }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32 + geo.safeAreaInsets.bottom)
            }
        }
        .opacity(playerFullscreen ? 0 : 1)
        .allowsHitTesting(!playerFullscreen)
                }
                catWindow(width: geo.size.width, height: playerHeight, safeTop: safeTop)
                // 结构常驻保显隐态：全屏只透明不吃触摸（全屏 chrome
                // 返回是唯一返回），退回小窗不重建、不闪常显
                FloatingBackButton(onDark: true, followsControls: true,
                                   controlsSource: controlsSource) { dismissDetail() }
                    .padding(.leading, 4)
                    .padding(.top, 39) /*三钮再下移3pt中心61*/
                    .zIndex(20)
                    .opacity(playerFullscreen ? 0 : 1)
                    .allowsHitTesting(!playerFullscreen)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .ignoresSafeArea() // 与源/TMDB/Emby 详情同口径：全屏铺满不留底安全区黑边
        .statusBarHidden(playerFullscreen)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .tabBar)
        // 黑顶带状态栏白字真修（0.3.117）：导航栏不隐藏+透明背景
        // visible+dark scheme，barStyle=.black 定白字；空 bar 触摸
        // 由 detailLightStatusBar 关掉，不拦截三钮（见 App.swift 定义）。
        // 全屏/非内嵌 bar 隐藏、状态栏随全屏隐藏。
        .toolbar(!playerFullscreen ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(Color.clear, for: .navigationBar)
        .toolbarBackground(!playerFullscreen ? .visible : .hidden, for: .navigationBar)
        .toolbarColorScheme(!playerFullscreen ? .dark : nil, for: .navigationBar)
        .detailLightStatusBar(active: !playerFullscreen)
        .edgeSwipeBack(enabled: !playerFullscreen)
        .task { if detail == nil { await loadDetail() } }
        .onDisappear {
            // 退出详情取消解析：不写历史、不在后台继续解析（状态栏随页恢复）
            resolveTask?.cancel(); resolveTask = nil
            resolveGen += 1
        }
    }
    @ViewBuilder
    private func catWindow(width: CGFloat, height: CGFloat, safeTop: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Color.black.frame(width: width,
                              height: playerFullscreen ? height : max(safeTop - 11, 44) + height)
            ZStack {
                if let playURL, let ctx = playContext {
                    DirectPlayerPage(title: playTitle, urlString: playURL,
                                     episodeTitles: ctx.episodes.map { "\(item.vod_name) · \($0.0)" },
                                     startEpisode: ctx.episodes.firstIndex { $0.0 == ctx.ep.0 && $0.2 == ctx.ep.2 } ?? 0,
                                     variantLabels: playVariants.map { $0.0 }, variantURLs: playVariants.map { $0.1 },
                                     startVariant: playVariants.firstIndex { $0.1 == playURL } ?? 0,
                                     headers: playHeaders, danmakuURL: playDanmaku,
                                     externalSubtitles: playSubtitles,
                                     progressKey: "cat|\(site.key)|\(item.vod_id)|\(ctx.flag)",
                                     forceResumeSeconds: {
                                         // 按集 key 对位不按集序：best 线路与原线路
                                         // 集表顺序/条数不同，集序比对恒错位丢秒数
                                         guard Self.episodeKey(name: ctx.ep.0) == resumeEpisodeKey
                                             || selectedChoice?.key == resumeEpisodeKey
                                         else { return 0 }
                                         return resumeSeconds > 0 ? resumeSeconds : historyExactSeconds
                                     }(),
                                     historyId: "cat|\(site.name)|\(item.vod_id)", historyTitle: item.vod_name,
                                     historyPoster: effectivePic, historyModuleId: ctx.site.historyModuleId(base: base),
                                     historyItemId: ctx.itemId,
                                     episodeIds: ctx.episodes.map { Self.episodeKey(name: $0.0) },
                                     resolveEpisodeURL: { idx in
                                         let eps = ctx.episodes
                                         guard eps.indices.contains(idx) else { return nil }
                                         let r = try? await CatClient(base: base).play(site: ctx.site, flag: eps[idx].1, id: eps[idx].2)
                                         if let sn = await CatDetailView.sniffIfNeeded(r) {
                                             return EpisodeResolution(
                                                 url: sn.url, headers: sn.headers,
                                                 subtitles: r?.subtitles ?? [],
                                                 danmakuURL: .some(r?.danmaku),
                                                 variantLabels: sn.variants.map { $0.0 },
                                                 variantURLs: sn.variants.map { $0.1 })
                                         }
                                         return EpisodeResolution(url: eps[idx].2, headers: [:],
                                                                  subtitles: [], danmakuURL: .some(nil))
                                     },
                                     inlineEmbedded: true,
                                     onFullscreenChange: { playerFullscreen = $0 },
                                     controlsSource: controlsSource)
                    .id("\(ctx.gen)|\(ctx.flag)|\(ctx.ep.2)|" + playURL)
                } else if resolvingTitle != nil {
                    PlayerLoadingView(stage: "解析地址…", timeout: 10,
                                      onCancel: { cancelResolve() },
                                      onRetry: { if let ep = resolvingEp { beginPlay(ep, groupIndex: playContext?.groupIndex ?? groupIndex) } },
                                      hideClose: true)
                } else {
                    UnifiedDetailWindow(posterURL: effectivePic, posterBaseURL: base,
                                        playLabel: detailLoading ? "加载播放源中…" : "播放",
                                        canPlay: !detailLoading && selectedChoice != nil) {
                        if let choice = selectedChoice, let hit = bestPlayHit(choice: choice) {
                            beginPlay(hit.1, groupIndex: hit.0)
                        }
                    }
                }
            }
            .frame(width: width, height: height)
            .padding(.top, playerFullscreen ? 0 : max(safeTop - 11, 44))
        }
    }
    // MARK: - 九段模板（选集/画质资源/收藏）
    private struct CatEpisodeChoice: Identifiable {
        var key: String
        var name: String
        var number: Int?
        var index: Int
        var id: String { key }
    }
    private static func episodeKey(name: String) -> String {
        if let n = DanmakuTitle.episodeNumber(in: name) { return "n\(n)" }
        return "name:\(name)"
    }
    // 选集清单：以集数最多线路为序，余线路独有集追加；同集号/同名去重
    private var episodeChoices: [CatEpisodeChoice] {
        guard let baseGroup = groups.max(by: { $0.1.count < $1.1.count }) else { return [] }
        var seen = Set<String>()
        var out: [CatEpisodeChoice] = []
        for ep in baseGroup.1 {
            let key = Self.episodeKey(name: ep.0)
            if seen.insert(key).inserted {
                out.append(CatEpisodeChoice(key: key, name: ep.0,
                                            number: DanmakuTitle.episodeNumber(in: ep.0),
                                            index: out.count))
            }
        }
        for g in groups {
            for ep in g.1 {
                let key = Self.episodeKey(name: ep.0)
                if seen.insert(key).inserted {
                    out.append(CatEpisodeChoice(key: key, name: ep.0,
                                                number: DanmakuTitle.episodeNumber(in: ep.0),
                                                index: out.count))
                }
            }
        }
        return out
    }
    private var historyEntry: HistoryEntry? {
        HistoryStore.shared.entries.first { $0.id == "cat|\(site.name)|\(item.vod_id)" }
    }
    private var historyExactSeconds: Int {
        guard UserDefaults.standard.object(forKey: SettingsKey.rememberProgress) as? Bool ?? true
        else { return 0 }
        return historyEntry.map { HistoryStore.shared.exactProgressSeconds($0) } ?? 0
    }
    private var resumeEpisodeKey: String? {
        // 稳定集 key 优先（继续观看带入/历史条目），集序只作旧记录兜底
        if let resumeEpisodeId { return resumeEpisodeId }
        if let hid = historyEntry?.resumeEpisodeId { return hid }
        let key = resumeKey ?? historyEntry?.progressKey
        guard let key else { return nil }
        // progressKey: cat|site.key|vod_id|flag|集序
        let parts = key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5, let idx = Int(parts[parts.count - 1]) else { return nil }
        let flag = parts[parts.count - 2]
        if let g = groups.first(where: { $0.0 == flag }), g.1.indices.contains(idx) {
            return Self.episodeKey(name: g.1[idx].0)
        }
        return episodeChoices.indices.contains(idx) ? episodeChoices[idx].key : nil
    }
    private var selectedChoice: CatEpisodeChoice? {
        let choices = episodeChoices
        if let key = selectedEpisodeKey, let hit = choices.first(where: { $0.key == key }) {
            return hit
        }
        return choices.first
    }
    // 某线路里复数对位选中集：同集多清晰度变体（百度/夸克一集多文件）全量返回，
    // 不再 first 截断；集号匹配优先，无集号同名全量，线路集名全无集号才按集序；
    // 对不上返回空跳过不展开全部。去重只去完全相同条目（同 flag+同 id/url）
    private func matchedEpisodes(in group: (String, [(String, String, String)]),
                                 choice: CatEpisodeChoice) -> [(String, String, String)] {
        let hits: [(String, String, String)]
        if let n = choice.number {
            hits = group.1.filter { DanmakuTitle.episodeNumber(in: $0.0) == n }
            if hits.isEmpty {
                let anyNumbered = group.1.contains { DanmakuTitle.episodeNumber(in: $0.0) != nil }
                if anyNumbered { return [] }
                return group.1.indices.contains(choice.index) ? [group.1[choice.index]] : []
            }
        } else {
            hits = group.1.filter { $0.0 == choice.name }
            if hits.isEmpty {
                return group.1.indices.contains(choice.index) ? [group.1[choice.index]] : []
            }
        }
        var seen = Set<String>()
        return hits.filter { seen.insert($0.1 + "|" + $0.2).inserted }
    }
    // 播放行默认目标：全量候选里选画质最高（同画质先比格式再比大小）的一个，
    // 猫源不归池不留三，资源区全量展示（范围更正：归池留三只模块 Hamo/TMDB）
    private func bestPlayHit(choice: CatEpisodeChoice) -> (Int, (String, String, String))? {
        var best: (drive: Int, rank: Int, format: Int, size: Double, hit: (Int, (String, String, String)))?
        for (i, g) in groups.enumerated() {
            for ep in matchedEpisodes(in: g, choice: choice) {
                let drive = NetdiskLinePrefs.driveRank(lineName: g.0)
                let rank = NetdiskLinePrefs.qualityRank(text: g.0 + " " + ep.0)
                let format = QualityBucket.formatRank(g.0 + " " + ep.0)
                let size = QualityBucket.parseSize(ep.0)
                if best == nil || drive < best!.drive
                    || (drive == best!.drive && rank < best!.rank)
                    || (drive == best!.drive && rank == best!.rank && format < best!.format)
                    || (drive == best!.drive && rank == best!.rank && format == best!.format && size > best!.size) {
                    best = (drive, rank, format, size, (i, ep))
                }
            }
        }
        return best?.hit
    }
    private var favoriteModuleId: String { effSite.historyModuleId(base: base) }
    private var favoriteItem: Item {
        Item(id: effItemId, title: item.vod_name, poster: effectivePic)
    }
    private var playRow: some View {
        HStack(spacing: 12) {
            Button {
                watchlist.toggleModule(moduleId: favoriteModuleId, item: favoriteItem)
            } label: {
                Image(systemName: watchlist.containsModule(moduleId: favoriteModuleId, item: favoriteItem)
                      || watchlist.contains(item.vod_name) ? "bookmark.fill" : "bookmark")
                    .font(.title3)
                    .frame(width: 58, height: 54)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.xl))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("收藏")
        }
    }
    // 选集横滚：168×94 卡+集号角标，选中 accent 描边并滚入视野；单集（电影）整段隐藏
    @ViewBuilder private var episodeSection: some View {
        let choices = episodeChoices
        if choices.count > 1 {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("选集").font(.title3.bold())
                    Spacer()
                    if let sel = selectedChoice {
                        Text("已选\(sel.name)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(choices) { choice in
                                Button {
                                    selectedEpisodeKey = choice.key
                                    manualEpisodePick = true
                                    expandedCatDriveGroups = nil
                                    // 已播/解析中选集直接换集起播（旧解析作废），
                                    // 未起播只定位与 TMDB 面口径一致
                                    if playURL != nil || resolvingTitle != nil,
                                       let hit = bestPlayHit(choice: choice) {
                                        beginPlay(hit.1, groupIndex: hit.0)
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        PosterImage(urlString: effectivePic, baseURL: base,
                                                    fallbackEpisode: choice.number ?? (choice.index + 1))
                                            .frame(width: 168, height: 94)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.l))
                                            .overlay(alignment: .bottomLeading) {
                                                Text("\(choice.number ?? (choice.index + 1))")
                                                    .font(.caption2.bold()).foregroundStyle(.white)
                                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                                    .background(.black.opacity(0.55), in: Capsule())
                                                    .padding(6)
                                            }
                                            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.l)
                                                .stroke(selectedChoice?.key == choice.key ? Theme.accent : .clear,
                                                        lineWidth: 3))
                                        Text(choice.name)
                                            .font(.subheadline.weight(.medium)).lineLimit(1)
                                            .foregroundStyle(selectedChoice?.key == choice.key ? Theme.accent : .primary)
                                    }
                                    .frame(width: 168, alignment: .leading)
                                }
                                .buttonStyle(PressableButtonStyle())
                                .id(choice.key)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .onAppear {
                        if let sel = selectedChoice { proxy.scrollTo(sel.key, anchor: .center) }
                    }
                    .onChange(of: selectedEpisodeKey) { _, newKey in
                        guard let newKey else { return }
                        withAnimation { proxy.scrollTo(newKey, anchor: .center) }
                    }
                }
            }
        }
    }
    // 同壳不同策·猫源全量：不归池留三、不截断——选中集对位资源全量按
    // 网盘大组→档位子组分组，默认只展开第一档大组、其余折叠（点组头
    // 展开/收起），组内再按画质 4K→1080P→720P→其他分组横滚。
    // 与模块精选共用 DetailResourceCard/组头壳，策略只差全量+折叠
    private struct CatResourceEntry: Identifiable {
        var id: String
        var groupIndex: Int
        var line: String
        var ep: (String, String, String)
        var bucket: String
    }
    @ViewBuilder private var fullResourceSection: some View {
        if let choice = selectedChoice {
            let allEntries: [CatResourceEntry] = groups.enumerated().flatMap { i, g in
                matchedEpisodes(in: g, choice: choice).enumerated().map { j, ep in
                    CatResourceEntry(
                        id: "\(i)|\(j)|\(ep.1)|\(ep.2)|\(ep.0)",
                        groupIndex: i,
                        line: g.0.isEmpty ? "线路\(i + 1)" : g.0,
                        ep: ep,
                        bucket: QualityBucket.bucket(g.0 + " " + ep.0))
                }
            }
            let driveGroups = DriveGroup.groupTwoLevel(allEntries,
                line: { $0.line },
                bucket: { $0.bucket },
                size: { QualityBucket.parseSize($0.ep.0) },
                formatRank: { QualityBucket.formatRank($0.line + " " + $0.ep.0) })
            // 默认展开第一档：expandedCatDriveGroups 为 nil 时只认首个大组
            let expandedMajors: Set<String> = expandedCatDriveGroups
                ?? Set(driveGroups.first.map { [$0.major] } ?? [])
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("资源").font(.title3.bold())
                    Text("\(allEntries.count)个").font(.caption).foregroundStyle(.secondary)
                }
                if driveGroups.isEmpty {
                    Text("该集暂无资源").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(driveGroups, id: \.major) { drive in
                    let driveTotal = drive.subs.reduce(0) { $0 + $1.entries.count }
                    let driveExpanded = expandedMajors.contains(drive.major)
                    VStack(alignment: .leading, spacing: 10) {
                        Button {
                            var next = expandedMajors
                            if driveExpanded { next.remove(drive.major) }
                            else { next.insert(drive.major) }
                            expandedCatDriveGroups = next
                        } label: {
                            HStack(spacing: 8) {
                                Text(drive.major).font(.headline)
                                Text("\(driveTotal)").font(.caption).foregroundStyle(.secondary)
                                Image(systemName: driveExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption.bold()).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        if driveExpanded {
                            ForEach(drive.subs, id: \.sub) { subGroup in
                                VStack(alignment: .leading, spacing: 8) {
                                    // 组内画质分组：4K→1080P→720P→其他，空档不显
                                    ForEach(QualityBucket.order, id: \.self) { bucket in
                                        let bucketEntries = subGroup.entries.filter { $0.bucket == bucket }
                                        if !bucketEntries.isEmpty {
                                            VStack(alignment: .leading, spacing: 6) {
                                                ScrollView(.horizontal, showsIndicators: false) {
                                                    HStack(spacing: 10) {
                                                        ForEach(bucketEntries) { entry in
                                                            Button {
                                                                beginPlay(entry.ep, groupIndex: entry.groupIndex)
                                                            } label: {
                                                                DetailResourceCard(
                                                                    icon: "externaldrive.fill",
                                                                    title: entry.ep.0,
                                                                    subtitle: entry.line,
                                                                    detail: entry.bucket,
                                                                    badgeText: entry.line + " " + entry.ep.0)
                                                            }
                                                            .buttonStyle(PressableButtonStyle())
                                                        }
                                                    }
                                                    .padding(.trailing, 4)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    private var catMetaLine: String {
        let d = detail ?? item
        var parts: [String] = []
        if let y = d.vod_year, !y.isEmpty { parts.append(y) }
        if let r = DetailTextCleaner.status(d.vod_remarks) { parts.append(r) }
        parts.append(site.name)
        return parts.joined(separator: " · ")
    }
    private func loadDetail() async {
        detailLoading = true
        // 先清旧详情/旧播放态：本次失败不许拿上次或列表 item 的旧串播
        detail = nil
        detailLoadedId = nil
        playURL = nil; resolvingTitle = nil; resolvingEp = nil
        resolveTask?.cancel(); resolveTask = nil
        playContext = nil
        resolveGen += 1
        let loadGen = resolveGen
        groupIndex = -1
        if !manualEpisodePick { selectedEpisodeKey = nil }
        defer {
            detailLoading = false
            if groupIndex < 0, !groups.isEmpty { groupIndex = 0 }
            if selectedEpisodeKey == nil {
                // 默认选中续播集（历史 progressKey 集序对位），无则第 1 集
                selectedEpisodeKey = resumeEpisodeKey ?? episodeChoices.first?.key
            }
            // 自动播放开关真生效（猫源同口径，都播不分单集剧集）：
            // 只在本次详情成功（id 守卫通过）且非手动选集时播
            if (AutoPlayPref.enabled || forcePlay), !manualEpisodePick,
               detailLoadedId == effItemId,
               let choice = selectedChoice, let hit = bestPlayHit(choice: choice) {
                beginPlay(hit.1, groupIndex: hit.0)
            }
        }
        detailError = nil
        CatClient.lastSiteError = ""
        let client = CatClient(base: base)
        do {
            let requestedId = effItemId
            let fetched = try await client.detail(site: effSite, id: requestedId)
            guard loadGen == resolveGen, !Task.isCancelled else { return }
            detail = fetched
            if detail != nil { detailLoadedId = requestedId }
        } catch {
            detail = nil
            detailLoadedId = nil
            if CatClient.lastSiteError.isEmpty { detailError = error.localizedDescription }
        }
        if detail == nil, !CatClient.lastSiteError.isEmpty {
            // 站源已不在现行配置：按标题在现行站源里搜回同名条目再取详情
            if await recoverByTitle(client: client) { return }
            detailError = "\(CatClient.lastSiteError)，按标题也未搜回，重新从猫源列表进入播放一次即可更新记录"
            return
        }
        if detail == nil, detailError == nil {
            detailError = "站方未返回详情 id=\(effItemId) 回包:\(CatClient.lastDetailRaw)"
        }
    }
    private func recoverByTitle(client: CatClient) async -> Bool {
        let title = item.vod_name.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, let live = try? await client.sites() else { return false }
        for s in live {
            guard let r = try? await client.search(site: s, keyword: title, page: 1, timeout: 10),
                  let hit = (r.list ?? []).first(where: { $0.vod_name == title && !$0.vod_id.isEmpty })
            else { continue }
            if let d = try? await client.detail(site: s, id: hit.vod_id) {
                activeSite = s
                activeItemId = hit.vod_id
                detail = d
                detailLoadedId = hit.vod_id
                detailError = nil
                return true
            }
        }
        return false
    }
    private struct PlayItem: Identifiable { let url: String; let title: String; var id: String { title } }
    /// parse:1 嗅探：url 是播放页时走 WebSniffer（与 Hamo parse:1 同路），
    /// 直链后缀标错的跳过嗅探；嗅不到回原 url 让播放器报错显形，不吞。
    /// 合成 Referer=播放页（CDN 校验播放页 Referer 时分片才不 403）。
    static func sniffIfNeeded(_ r: CatClient.PlayResult?) async -> (url: String, headers: [String: String], variants: [(String, String)])? {
        guard let r else { return nil }
        var headers = r.headers
        let ext = URL(string: r.url)?.pathExtension.lowercased() ?? ""
        guard r.needsParse, !["m3u8", "mp4", "flv", "mpd"].contains(ext),
              let page = URL(string: r.url), page.host != nil else {
            return (r.url, headers, r.variants)
        }
        if headers.keys.allSatisfy({ $0.lowercased() != "referer" }) {
            headers["Referer"] = r.url
        }
        if let found = await WebSniffer().sniff(url: page, headers: headers) {
            // 嗅探只救主链；variants 里多半也是播放页，切档会再把 HTML 当流，清掉
            return (found, headers, [])
        }
        return (r.url, headers, [])
    }
    // vod_play_url: 线路$$$线路，集#集，名$地址
    // 只认本次成功详情（id 守卫）：详情失败/未到回空，不播 item 旧串
    private var groups: [(String, [(String, String, String)])] {
        guard let d = detail, detailLoadedId == effItemId,
              let playUrl = d.vod_play_url, !playUrl.isEmpty else { return [] }
        let flags = (d.vod_play_from ?? "").components(separatedBy: "$$$")
        return playUrl.components(separatedBy: "$$$").enumerated().map { i, group in
            let flag = flags.indices.contains(i) ? flags[i] : ""
            let eps: [(String, String, String)] = group.split(separator: "#").compactMap { ep in
                let kv = ep.split(separator: "$", maxSplits: 1)
                return kv.count == 2 ? (String(kv[0]), flag, String(kv[1])) : nil
            }
            return (flag, eps)
        }.filter { !$0.1.isEmpty }
    }
    private var episodes: [(String, String, String)] {
        guard let d = detail, detailLoadedId == effItemId,
              let playUrl = d.vod_play_url, !playUrl.isEmpty else { return [] }
        let flags = (d.vod_play_from ?? "").components(separatedBy: "$$$")
        var result: [(String, String, String)] = []
        for (i, group) in playUrl.components(separatedBy: "$$$").enumerated() {
            let flag = flags.indices.contains(i) ? flags[i] : ""
            for ep in group.split(separator: "#") {
                let kv = ep.split(separator: "$", maxSplits: 1)
                if kv.count == 2 {
                    result.append((String(kv[0]), flag, String(kv[1])))
                }
            }
        }
        return result
    }
    // 同步进解析态再发请求：点击<200ms 转场；切资源先真取消旧解析
    // （任务句柄+代次双守卫），旧结果永不配新线路集表/进度 key。
    private func cancelResolve() {
        resolveTask?.cancel(); resolveTask = nil
        resolveGen += 1
        resolvingTitle = nil
        resolvingEp = nil
    }
    private func beginPlay(_ ep: (String, String, String), groupIndex gi: Int) {
        resolveTask?.cancel()
        playURL = nil  // 内嵌窗切资源：先卸旧播放器再解析新地址
        resolveGen += 1
        let gen = resolveGen
        groupIndex = gi
        let ctx = CatPlayContext(
            gen: gen, groupIndex: gi,
            flag: groups.indices.contains(gi) ? groups[gi].0 : ep.1,
            episodes: groups.indices.contains(gi) ? groups[gi].1 : episodes,
            ep: ep, site: effSite, itemId: effItemId)
        playContext = ctx
        resolvingEp = ep
        resolvingTitle = "\(item.vod_name) · \(ep.0)"
        resolveTask = Task { await play(ctx) }
    }
    private func play(_ ctx: CatPlayContext) async {
        let ep = ctx.ep
        let r = try? await CatClient(base: base).play(site: ctx.site, flag: ep.1, id: ep.2)
        if Task.isCancelled { return }
        // parse:1 先嗅探再上屏，期间取消/切资源迟到结果作废（代次复查）
        let sniffed = await Self.sniffIfNeeded(r)
        guard !Task.isCancelled, ctx.gen == resolveGen,
              resolvingTitle != nil else { return }
        // 历史等真播出时间再记（DirectPlayerPage recordHistory），
        // 解析成功但播不了不冲掉继续观看原集
        playHeaders = sniffed?.headers ?? r?.headers ?? [:]
        playDanmaku = r?.danmaku
        playSubtitles = r?.subtitles ?? []
        playVariants = sniffed?.variants ?? r?.variants ?? []
        playTitle = "\(item.vod_name) · \(ep.0)"
        playURL = sniffed?.url ?? r?.url ?? ep.2
        resolvingTitle = nil
    }
}
